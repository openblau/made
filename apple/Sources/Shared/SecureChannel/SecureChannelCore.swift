import CryptoKit
import Foundation
import Observation

/// Thin `@MainActor @Observable` UI facade for the peer-to-peer secure channel.
/// All `NWConnection` socket I/O, Noise IK handshaking, AEAD sealing/opening,
/// monotonic replay protection, and reliable delivery timers execute off
/// `@MainActor` inside ``SecureChannelEngine`` on a private serial queue.
@MainActor
@Observable
final class SecureChannelCore {
    enum Role: CaseIterable, Equatable, Sendable {
        case initiator
        case responder

        func sendKey(from keys: TransportKeys) -> (key: SymmetricKey, nonce: Data) {
            switch self {
            case .initiator:
                (keys.initiatorToResponderKey, keys.initiatorToResponderBaseNonce)
            case .responder:
                (keys.responderToInitiatorKey, keys.responderToInitiatorBaseNonce)
            }
        }

        func receiveKey(from keys: TransportKeys) -> (key: SymmetricKey, nonce: Data) {
            switch self {
            case .initiator:
                (keys.responderToInitiatorKey, keys.responderToInitiatorBaseNonce)
            case .responder:
                (keys.initiatorToResponderKey, keys.initiatorToResponderBaseNonce)
            }
        }
    }

    struct LogEntry: Identifiable, Sendable {
        let id = UUID()
        let date = Date()
        let text: String
    }

    private(set) var state: ConnectionState = .signaling
    private(set) var log: [LogEntry] = []

    let role: Role
    private let staticKey: Curve25519.KeyAgreement.PrivateKey
    /// Where identity rotations come from (issue #429): `.stored` in the
    /// apps, a private source in tests, `nil` for a key that is not the
    /// device identity.
    private let identityChanges: DeviceIdentity.ChangeSource?
    @ObservationIgnored private var identitySubscription: IdentityChangeSubscription?
    /// Set once `staticKey` stopped being the stored identity. Absorbing: the
    /// channel never connects again, and the UI builds a new one that loads
    /// the current key.
    @ObservationIgnored private var identityRetired = false
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var engine: SecureChannelEngine?

    nonisolated static let identityRotatedReason =
        "This device's identity key changed. Connect again to prove the new key."

    init(
        role: Role,
        signaling: SignalingClient,
        token: String,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        peerStatic: Curve25519.KeyAgreement.PublicKey,
        identityChanges: DeviceIdentity.ChangeSource?,
        localPort: UInt16 = SecureChannelCore.randomEphemeralPort(),
        socketReadinessTimeout: Duration = .seconds(8),
        handshakeSchedule: HandshakeRetrySchedule = HandshakeRetrySchedule(),
        suite: NoiseSuite = .ik25519,
        psk: SymmetricKey? = nil,
        usesPacketV2: Bool = false,
        rekeyPolicy: TransportRekeyPolicy = .default
    ) {
        self.role = role
        self.staticKey = staticKey
        self.identityChanges = identityChanges
        self.engine = SecureChannelEngine(
            role: role,
            signaling: signaling,
            token: token,
            staticKey: staticKey,
            peerStatic: peerStatic,
            localPort: localPort,
            socketReadinessTimeout: socketReadinessTimeout,
            handshakeSchedule: handshakeSchedule,
            suite: suite,
            psk: psk,
            usesPacketV2: usesPacketV2,
            rekeyPolicy: rekeyPolicy
        ) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.apply(event)
            }
        }
        if let center = identityChanges?.center {
            identitySubscription = IdentityChangeSubscription(center: center) { [weak self] in
                // `SecureIdentity.regenerate()` posts on the main thread, so
                // the channel closes before the rotation call returns.
                if Thread.isMainThread {
                    MainActor.assumeIsolated { self?.identityDidChange() }
                } else {
                    Task { @MainActor in self?.identityDidChange() }
                }
            }
        }
    }

    static func randomEphemeralPort() -> UInt16 {
        UInt16.random(in: 20_000...60_000)
    }

    func connect() {
        guard !isActive else { return }
        // Closes the window between the caller loading `staticKey` and this
        // channel subscribing to rotations: a stale key never starts.
        guard identityIsCurrent() else {
            retireIdentity()
            return
        }
        isActive = true
        engine?.connect()
    }

    func disconnect() {
        isActive = false
        engine?.disconnect(emitDisconnectedLog: false)
        if !identityRetired {
            state = .signaling
        }
        appendLog("Disconnected.")
    }

    func sendText(_ text: String) {
        guard state.isConnected else {
            appendLog("Not connected; can't send.")
            return
        }
        engine?.sendText(text)
    }

    func sendTestBlob() {
        guard state.isConnected else {
            appendLog("Not connected; can't send blob.")
            return
        }
        engine?.sendTestBlob()
    }

    /// The device identity rotated (issue #429). The handshake proves
    /// `staticKey`, so once that is no longer the stored key the channel
    /// (connected, mid-handshake with retries pending, or idle) is closed for
    /// good instead of continuing to prove the rotated-out key.
    private func identityDidChange() {
        guard !identityIsCurrent() else { return }
        retireIdentity()
    }

    /// Fails closed: an unreadable stored identity counts as rotated.
    private func identityIsCurrent() -> Bool {
        guard !identityRetired else { return false }
        guard let identityChanges else { return true }
        guard let stored = try? identityChanges.load() else { return false }
        return stored.publicKey.rawRepresentation == staticKey.publicKey.rawRepresentation
    }

    private func retireIdentity() {
        identityRetired = true
        isActive = false
        engine?.retire(reason: Self.identityRotatedReason)
        state = .failed(reason: Self.identityRotatedReason)
        appendLog("Failed: \(Self.identityRotatedReason)")
    }

    private func apply(_ event: SecureChannelEngine.Event) {
        switch event {
        case .stateChanged(let next):
            if identityRetired {
                state = .failed(reason: Self.identityRotatedReason)
                return
            }
            if next.isFailed {
                isActive = false
            }
            state = next
        case .log(let text):
            appendLog(text)
        }
    }

    private func appendLog(_ text: String) {
        log.append(LogEntry(text: text))
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }
}

/// Owns one identity-rotation observer and removes it when the channel that
/// holds it is released (issue #429).
private final class IdentityChangeSubscription: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: any NSObjectProtocol

    init(center: NotificationCenter, _ handler: @escaping @Sendable () -> Void) {
        self.center = center
        token = DeviceIdentity.observeChanges(center: center, handler)
    }

    deinit {
        center.removeObserver(token)
    }
}
