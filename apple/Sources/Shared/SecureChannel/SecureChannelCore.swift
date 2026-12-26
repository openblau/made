import CryptoKit
import Foundation
import Network
import Observation

/// One role-parameterized secure-channel transport used by both Pilot and
/// Walkie. Socket lifecycle, deadlines, reliability, replay protection,
/// diagnostics, and cleanup live here; only Noise handshake direction and
/// directional transport keys vary by role.
@MainActor
@Observable
final class SecureChannelCore {
    enum Role: CaseIterable, Equatable, Sendable {
        case initiator
        case responder

        func sendKey(from keys: TransportKeys) -> (key: SymmetricKey, nonce: BaseNonce) {
            switch self {
            case .initiator:
                (keys.initiatorToResponderKey, keys.initiatorToResponderBaseNonce)
            case .responder:
                (keys.responderToInitiatorKey, keys.responderToInitiatorBaseNonce)
            }
        }

        func receiveKey(from keys: TransportKeys) -> (key: SymmetricKey, nonce: BaseNonce) {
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

    let role: Role
    private(set) var state: ConnectionState = .signaling
    private(set) var log: [LogEntry] = []
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private let engine: SecureChannelEngine
    @ObservationIgnored private let identityChanges: DeviceIdentity.ChangeSource?
    @ObservationIgnored private let staticKey: Curve25519.KeyAgreement.PrivateKey
    @ObservationIgnored private var identitySubscription: IdentityChangeSubscription?
    @ObservationIgnored private var identityRetired = false
    @ObservationIgnored private var observer: Task<Void, Never>?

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
        handshakeSchedule: HandshakeRetrySchedule = HandshakeRetrySchedule()
    ) {
        let updates = AsyncStream<SecureChannelEngine.Snapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.role = role
        self.identityChanges = identityChanges
        self.staticKey = staticKey
        self.engine = SecureChannelEngine(
            role: role, signaling: signaling, token: token, staticKey: staticKey, peerStatic: peerStatic,
            localPort: localPort, socketReadinessTimeout: socketReadinessTimeout,
            handshakeSchedule: handshakeSchedule, updates: updates.continuation
        )
        observer = Task { [weak self, stream = updates.stream] in
            for await snapshot in stream { self?.apply(snapshot) }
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

    nonisolated static func randomEphemeralPort() -> UInt16 {
        UInt16.random(in: 20_000...60_000)
    }

    func connect() {
        guard identityIsCurrent() else { retireIdentity(); return }
        engine.enqueue { $0.connect() }
    }

    func disconnect() {
        apply(engine.synchronize { $0.disconnect() })
    }

    func sendText(_ text: String) { engine.enqueue { $0.sendText(text) } }
    func sendTestBlob() { engine.enqueue { $0.sendTestBlob() } }

    private func apply(_ snapshot: SecureChannelEngine.Snapshot) {
        guard snapshot.revision > revision else { return }
        revision = snapshot.revision
        state = snapshot.state
        log = snapshot.log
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
        apply(engine.synchronize { $0.retireIdentity() })
    }

    deinit {
        observer?.cancel()
        engine.enqueue { $0.disconnect() }
    }
}

private actor SecureChannelEngine {
    typealias Role = SecureChannelCore.Role
    typealias LogEntry = SecureChannelCore.LogEntry

    struct Snapshot: Sendable {
        let revision: UInt64
        let state: ConnectionState
        let log: [LogEntry]
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor { socketQueue.asUnownedSerialExecutor() }
    private let updates: AsyncStream<Snapshot>.Continuation
    private var revision: UInt64 = 0
    private var snapshot: Snapshot { Snapshot(revision: revision, state: state, log: log) }

    nonisolated func enqueue(_ body: @escaping @Sendable (isolated SecureChannelEngine) -> Void) {
        socketQueue.async { self.assumeIsolated(body) }
    }

    nonisolated func synchronize(_ body: @Sendable (isolated SecureChannelEngine) -> Void) -> Snapshot {
        socketQueue.sync { self.assumeIsolated { engine in body(engine); return engine.snapshot } }
    }

    private struct TextEnvelope: Codable {
        let msgID: UInt64
        let text: String
    }

    private(set) var state: ConnectionState = .signaling
    private(set) var log: [LogEntry] = []

    let role: Role
    private let signaling: SignalingClient
    private let token: String
    private let staticKey: Curve25519.KeyAgreement.PrivateKey
    private let peerStatic: Curve25519.KeyAgreement.PublicKey
    private let localPort: UInt16
    private let socketReadinessTimeout: Duration
    private let handshakeSchedule: HandshakeRetrySchedule
    private var connection: NWConnection?
    private var socketReady: CheckedContinuation<Void, Error>?
    private var initiatorHandshake: NoiseIK.Initiator?
    private var handshakePacket: Data?
    private var handshakeRetryTask: Task<Void, Never>?
    private var handshakeDeadlineTask: Task<Void, Never>?
    private var handshakeResponseCache = HandshakeResponseCache()
    private var transportKeys: TransportKeys?

    private var sendCounter: UInt64 = 0
    private var replay = ReplayWindow()
    private var messenger = ReliableMessenger()
    private var ackTracker = AckTracker()
    private var retransmitTask: Task<Void, Never>?
    private var lifecycleTask: Task<Void, Never>?
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

    nonisolated private let socketQueue = DispatchSerialQueue(label: "app.blau.secure-channel.socket", qos: .userInitiated)
    private let clockOrigin = ContinuousClock.now
    private var nowSeconds: Double {
        clockOrigin.duration(to: ContinuousClock.now).seconds
    }

    init(
        role: Role,
        signaling: SignalingClient,
        token: String,
        staticKey: Curve25519.KeyAgreement.PrivateKey,
        peerStatic: Curve25519.KeyAgreement.PublicKey,
        localPort: UInt16 = SecureChannelCore.randomEphemeralPort(),
        socketReadinessTimeout: Duration = .seconds(8),
        handshakeSchedule: HandshakeRetrySchedule,
        updates: AsyncStream<Snapshot>.Continuation
    ) {
        self.role = role
        self.signaling = signaling
        self.token = token
        self.staticKey = staticKey
        self.peerStatic = peerStatic
        self.localPort = localPort
        self.socketReadinessTimeout = socketReadinessTimeout
        self.handshakeSchedule = handshakeSchedule
        self.updates = updates
    }

    func connect() {
        guard lifecycleTask == nil else { return }
        appendLog("Connecting (local UDP port \(localPort))…")
        lifecycleTask = Task { [weak self] in
            await self?.runLifecycle()
        }
    }

    func disconnect() {
        clearTransport()
        state = .signaling
        appendLog("Disconnected.")
    }

    private func clearTransport() {
        lifecycleTask?.cancel()
        lifecycleTask = nil
        resolveSocketReady(with: .failure(CancellationError()))
        handshakeRetryTask?.cancel()
        handshakeRetryTask = nil
        handshakeDeadlineTask?.cancel()
        handshakeDeadlineTask = nil
        retransmitTask?.cancel()
        retransmitTask = nil
        connection?.cancel()
        connection = nil
        initiatorHandshake = nil
        handshakePacket = nil
        handshakeResponseCache.reset()
        transportKeys = nil
        sendCounter = 0
        replay.reset()
        messenger = ReliableMessenger()
        ackTracker = AckTracker()
    }

    func sendText(_ text: String) {
        guard state.isConnected, transportKeys != nil else {
            appendLog("Not connected; can't send.")
            return
        }
        let id = messenger.enqueue(Data(), now: nowSeconds).id
        let envelope = TextEnvelope(msgID: id, text: text)
        guard let json = try? jsonEncoder.encode(envelope) else {
            messenger.acknowledge(id)
            return
        }
        messenger.replacePayload(id: id, payload: json)
        appendLog("→ text #\(id): \(text)")
        scheduleRetransmit()
    }

    func sendTestBlob() {
        guard state.isConnected, let keys = transportKeys else {
            appendLog("Not connected; can't send blob.")
            return
        }
        let blob = Data((0..<256).map { UInt8($0 & 0xFF) })
        appendLog("→ best-effort blob (\(blob.count) bytes)")
        transmit(type: .bestEffortBlob, plaintext: blob, keys: keys)
    }

    func retireIdentity() {
        clearTransport()
        state = .failed(reason: SecureChannelCore.identityRotatedReason)
        appendLog("Failed: \(SecureChannelCore.identityRotatedReason)")
    }

    private func runLifecycle() async {
        do {
            let myKey = staticKey.publicKey.rawRepresentation.base64EncodedString()
            appendLog("Registering with rendezvous…")
            var peer = try await signaling.register(
                token: token,
                publicKeyBase64: myKey,
                port: localPort
            )
            try Task.checkCancellation()
            if peer == nil {
                appendLog("Waiting for peer to register…")
                peer = try await signaling.waitForPeer(token: token, publicKeyBase64: myKey)
            }
            try Task.checkCancellation()
            guard let peer else {
                fail("Peer never registered.")
                return
            }
            appendLog("Peer endpoint: \(peer.ip):\(peer.port)")

            transition(to: .holePunching)
            try await openSocket(to: peer)
            appendLog("Hole punching…")
            try Task.checkCancellation()
            sendRaw(Data([0x00]))

            transition(to: .handshake)
            switch role {
            case .initiator:
                try startInitiatorHandshake()
            case .responder:
                appendLog("Waiting for handshake from initiator…")
                startResponderHandshakeDeadline()
            }
        } catch is CancellationError {
            // Explicit disconnect owns user-facing state reset.
        } catch {
            guard !Task.isCancelled else { return }
            fail(error.localizedDescription)
        }
    }

    private func openSocket(to peer: SignalingClient.PeerEndpoint) async throws {
        let host = NWEndpoint.Host(peer.ip)
        guard let port = NWEndpoint.Port(rawValue: peer.port) else {
            throw SignalingClient.SignalingError.decode
        }

        let parameters = NWParameters.udp
        if let localPort = NWEndpoint.Port(rawValue: localPort) {
            let wildcard: NWEndpoint.Host = peer.ip.contains(":") ? "::" : "0.0.0.0"
            parameters.requiredLocalEndpoint = .hostPort(host: wildcard, port: localPort)
        }
        parameters.allowLocalEndpointReuse = true

        let connection = NWConnection(host: host, port: port, using: parameters)
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] networkState in
            guard let self, let connection else { return }
            self.assumeIsolated { engine in
                guard connection === engine.connection else { return }
                engine.handleSocketState(networkState)
            }
        }

        try await SecureChannelDeadline.run(
            timeout: socketReadinessTimeout,
            timeoutError: .socketReadinessTimedOut
        ) { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.waitForSocketReady(connection)
        }
        startReceiveLoop(on: connection)
    }

    private func waitForSocketReady(_ connection: NWConnection) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                socketReady = continuation
                connection.start(queue: socketQueue)
            }
        } onCancel: {
            self.enqueue { engine in
                guard connection === engine.connection else { return }
                connection.cancel()
                engine.resolveSocketReady(with: .failure(CancellationError()))
            }
        }
    }

    private func resolveSocketReady(with result: Result<Void, Error>) {
        guard let continuation = socketReady else { return }
        socketReady = nil
        switch result {
        case .success:
            continuation.resume()
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }

    private func handleSocketState(_ networkState: NWConnection.State) {
        switch networkState {
        case .ready:
            resolveSocketReady(with: .success(()))
        case .failed(let error):
            if socketReady != nil {
                resolveSocketReady(with: .failure(error))
            } else {
                fail("Socket failed: \(error.localizedDescription)")
            }
        case .cancelled:
            resolveSocketReady(with: .failure(CancellationError()))
        default:
            break
        }
    }

    private func startReceiveLoop(on connection: NWConnection) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection else { return }
            self.assumeIsolated { engine in
                guard connection === engine.connection else { return }
                if let data, !data.isEmpty {
                    engine.handleInbound(data)
                }
                if error == nil {
                    engine.startReceiveLoop(on: connection)
                } else {
                    engine.fail("Receive failed: \(error?.localizedDescription ?? "unknown error")")
                }
            }
        }
    }

    private func sendRaw(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func startInitiatorHandshake() throws {
        let started = try NoiseIK.Initiator.start(
            staticKey: staticKey,
            responderStatic: peerStatic
        )
        let message = started.message
        let state = started.state
        initiatorHandshake = consume state
        appendLog("→ handshake msg1 (\(message.count) bytes)")
        var packet = Data(capacity: PacketCodec.headerLength + message.count)
        packet.append(PacketCodec.encodeHeader(type: .handshake, counter: 0))
        packet.append(message)
        handshakePacket = packet
        sendRaw(packet)
        startInitiatorHandshakeRetries()
    }

    private func startInitiatorHandshakeRetries() {
        handshakeRetryTask?.cancel()
        let schedule = handshakeSchedule
        handshakeRetryTask = Task {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: schedule.timeout)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: schedule.interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.transportKeys == nil else { return }
                guard clock.now < deadline else {
                    self.handshakeRetryTask = nil
                    self.handshakePacket = nil
                    self.connection?.cancel()
                    self.fail(SecureChannelAttemptError.handshakeTimedOut.localizedDescription)
                    return
                }
                guard let packet = self.handshakePacket else { return }
                self.appendLog("↻ handshake msg1")
                self.sendRaw(packet)
            }
        }
    }

    private func startResponderHandshakeDeadline() {
        handshakeDeadlineTask?.cancel()
        let timeout = handshakeSchedule.timeout
        handshakeDeadlineTask = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled, self.transportKeys == nil else { return }
            self.handshakeDeadlineTask = nil
            self.connection?.cancel()
            self.fail(SecureChannelAttemptError.handshakeTimedOut.localizedDescription)
        }
    }

    /// Transport keys are installed only while in `.handshake`, so holding
    /// `transportKeys` always means the channel reached `.connected` (#427).
    /// The receive loop starts during `.holePunching`, and an initiator retry
    /// can land inside the responder's hole-punch window; such a packet is
    /// dropped here (the initiator keeps retrying) instead of installing keys
    /// whose `.holePunching -> .connected` edge the state machine rejects.
    private func handleHandshake(_ body: Data) {
        switch role {
        case .initiator:
            handleInitiatorHandshakeReply(body)
        case .responder:
            handleResponderHandshakeInit(body)
        }
    }

    private func handleInitiatorHandshakeReply(_ body: Data) {
        guard state == .handshake, transportKeys == nil, let handshake = initiatorHandshake.take() else {
            return
        }
        do {
            transportKeys = try handshake.receive(body).keys
            handshakePacket = nil
            handshakeRetryTask?.cancel()
            handshakeRetryTask = nil
            transition(to: .connected)
            appendLog("Handshake complete — channel encrypted.")
        } catch {
            fail("Handshake failed: \(error)")
        }
    }

    private func handleResponderHandshakeInit(_ body: Data) {
        if transportKeys != nil {
            if state.isConnected, let response = handshakeResponseCache.response(for: body) {
                appendLog("↻ duplicate handshake msg1; re-sending msg2")
                sendRaw(response)
            }
            return
        }
        guard state == .handshake else {
            appendLog("Ignored handshake msg1 outside the handshake state.")
            return
        }
        do {
            let responder = try NoiseIK.Responder.receive(
                staticKey: staticKey,
                message: body,
                expectedInitiator: peerStatic
            )
            let (keys, message) = try responder.respond()
            var packet = PacketCodec.encodeHeader(type: .handshake, counter: 0)
            packet.append(message)
            transportKeys = keys
            handshakeResponseCache.record(request: body, response: packet)
            appendLog("← handshake msg1 (\(body.count) bytes); peer authenticated.")
            sendRaw(packet)
            appendLog("→ handshake msg2 (\(message.count) bytes)")
            handshakeDeadlineTask?.cancel()
            handshakeDeadlineTask = nil
            transition(to: .connected)
            appendLog("Handshake complete — channel encrypted.")
        } catch NoiseIK.HandshakeError.unauthorizedPeer {
            fail("Handshake rejected: initiator key does not match the pinned peer key.")
        } catch {
            fail("Handshake failed: \(error)")
        }
    }

    private func handleInbound(_ data: Data) {
        if data.count == 1 { return }
        guard let header = try? PacketCodec.parseHeader(data) else { return }

        switch header.type {
        case .handshake:
            handleHandshake(data[(data.startIndex + PacketCodec.headerLength)...])
        case .reliableControl, .ack, .bestEffortBlob:
            guard state.isConnected, let keys = transportKeys else { return }
            guard replay.canAccept(header.counter) else {
                appendLog("Dropped replayed packet (counter \(header.counter)).")
                return
            }
            let receive = role.receiveKey(from: keys)
            guard let plaintext = try? PacketCodec.openParsed(
                data,
                counter: header.counter,
                key: receive.key,
                baseNonce: receive.nonce
            ) else {
                appendLog("Dropped undecryptable packet.")
                return
            }
            guard replay.accept(header.counter) else {
                appendLog("Dropped replayed packet (counter \(header.counter)).")
                return
            }
            handshakeResponseCache.reset()
            dispatch(type: header.type, plaintext: plaintext, keys: keys)
        }
    }

    private func dispatch(type: PacketCodec.PacketType, plaintext: Data, keys: TransportKeys) {
        switch type {
        case .reliableControl:
            guard let envelope = try? jsonDecoder.decode(TextEnvelope.self, from: plaintext) else {
                return
            }
            let disposition = ackTracker.disposition(for: envelope.msgID)
            guard disposition != .belowWindow else { return }
            sendAck(msgID: envelope.msgID, keys: keys)
            if disposition == .accepted {
                appendLog("← text #\(envelope.msgID): \(envelope.text)")
            } else {
                appendLog("← duplicate text #\(envelope.msgID) (re-ACK'd).")
            }
        case .ack:
            guard plaintext.count == 8 else { return }
            var id: UInt64 = 0
            for byte in plaintext { id = (id << 8) | UInt64(byte) }
            if messenger.acknowledge(id) {
                appendLog("✓ ACK #\(id)")
                scheduleRetransmit()
            }
        case .bestEffortBlob:
            appendLog("← best-effort blob (\(plaintext.count) bytes)")
        case .handshake:
            break
        }
    }

    private func transmit(type: PacketCodec.PacketType, plaintext: Data, keys: TransportKeys) {
        guard sendCounter < UInt64.max else {
            fail("Transport send counter exhausted.")
            return
        }
        let counter = sendCounter
        sendCounter += 1
        let send = role.sendKey(from: keys)
        guard let packet = try? PacketCodec.seal(
            type: type,
            counter: counter,
            plaintext: plaintext,
            key: send.key,
            baseNonce: send.nonce
        ) else { return }
        sendRaw(packet)
    }

    private func sendAck(msgID: UInt64, keys: TransportKeys) {
        var payload = Data(capacity: 8)
        var bigEndian = msgID.bigEndian
        withUnsafeBytes(of: &bigEndian) { payload.append(contentsOf: $0) }
        transmit(type: .ack, plaintext: payload, keys: keys)
    }

    private func scheduleRetransmit() {
        retransmitTask?.cancel()
        retransmitTask = nil
        guard let keys = transportKeys else { return }
        let result = messenger.drainDue(now: nowSeconds)
        for message in result.toSend {
            transmit(type: .reliableControl, plaintext: message.payload, keys: keys)
            guard state.isConnected else { return }
        }
        guard let deadline = result.nextDeadline else { return }
        let delay = max(0, deadline - nowSeconds)
        retransmitTask = Task {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            self.scheduleRetransmit()
        }
    }

    private func transition(to next: ConnectionState) {
        guard state.canTransition(to: next) else { return }
        state = next
        appendLog("State → \(next.secureChannelLabel)")
    }

    private func fail(_ reason: String) {
        guard !state.isFailed else { return }
        clearTransport()
        state = .failed(reason: reason)
        appendLog("Failed: \(reason)")
    }

    private func appendLog(_ text: String) {
        log.append(LogEntry(text: text))
        if log.count > 200 { log.removeFirst(log.count - 200) }
        revision &+= 1
        updates.yield(snapshot)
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

private extension Duration {
    var seconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}

private extension ConnectionState {
    var secureChannelLabel: String {
        switch self {
        case .signaling: "signaling"
        case .holePunching: "hole punching"
        case .handshake: "handshake"
        case .connected: "connected"
        case .failed(let reason): "failed (\(reason))"
        }
    }
}
