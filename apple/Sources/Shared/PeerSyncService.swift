import CryptoKit
import Foundation
@preconcurrency import MultipeerConnectivity
import os

/// Bounded FIFO outbox with monotonic IDs and TTL eviction for queueable sync
/// actions and finalized transcripts captured during transient disconnects.
struct PeerSyncOutbox: Sendable {
    static let defaultMaxItems = 16
    static let defaultTTL: TimeInterval = 300

    struct Entry: Sendable {
        let id: UInt64
        let enqueuedAt: Date
        let message: SyncMessage
    }

    let maxItems: Int
    let ttl: TimeInterval
    private var nextID: UInt64 = 1
    private(set) var entries: [Entry] = []

    init(maxItems: Int = defaultMaxItems, ttl: TimeInterval = defaultTTL) {
        self.maxItems = max(1, maxItems)
        self.ttl = max(1, ttl)
    }

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    @discardableResult
    mutating func enqueue(_ message: SyncMessage, now: Date = Date()) -> UInt64 {
        pruneExpired(now: now)
        let id = nextID
        nextID &+= 1
        if entries.count >= maxItems {
            entries.removeFirst(entries.count - maxItems + 1)
        }
        entries.append(Entry(id: id, enqueuedAt: now, message: message))
        return id
    }

    mutating func pruneExpired(now: Date = Date()) {
        entries.removeAll { now.timeIntervalSince($0.enqueuedAt) > ttl }
    }

    mutating func peek(now: Date = Date()) -> Entry? {
        pruneExpired(now: now)
        return entries.first
    }

    @discardableResult
    mutating func removeFirst() -> Entry? {
        guard !entries.isEmpty else { return nil }
        return entries.removeFirst()
    }

    mutating func removeAll() {
        entries.removeAll(keepingCapacity: true)
    }
}

/// The MCSession operations the sync handshake drives. `MCSession` is the
/// production transport; tests inject a recorder so they run the real
/// callback, early-frame replay and authentication-deadline logic of
/// `PeerSyncService` without radios (#430). Every call happens on the
/// service's serial transport queue.
protocol PeerSyncSessionTransport: AnyObject {
    var connectedPeers: [MCPeerID] { get }
    func send(_ data: Data, toPeers peerIDs: [MCPeerID], with mode: MCSessionSendDataMode) throws
    func cancelConnectPeer(_ peerID: MCPeerID)
    func disconnect()
}

extension MCSession: PeerSyncSessionTransport {}

@Observable
final class PeerSyncService: NSObject, @unchecked Sendable {
    enum Role { case advertiser, browser }

    enum PairingDecision: Equatable {
        case trusted
        case approvalRequired(isKeyChange: Bool)
        case reject
    }

    private(set) var isConnected = false
    private(set) var statusText = "Idle"
    private(set) var pairingRequest: PeerSyncPairingRequest?

    /// Thread-safe mirror of authenticated session state updated synchronously
    /// on `transportQueue` so background WatchConnectivity handlers never race
    /// `@MainActor` UI propagation.
    var isAuthenticatedConnected: Bool {
        authenticatedConnectedLock.withLock { $0 }
    }

    @ObservationIgnored var onReceive: (@MainActor (SyncMessage) -> Void)? {
        didSet {
            guard onReceive != nil else { return }
            DispatchQueue.main.async { [weak self] in
                self?.flushPendingReceivedOnMain()
            }
        }
    }
    @ObservationIgnored var onConnectedChange: (@MainActor (Bool) -> Void)?
    @ObservationIgnored var onTransportConnectedChange: (@Sendable (Bool) -> Void)?

    private let role: Role
    private let peerID: MCPeerID
    /// Invitations and the delegate always use the real session.
    private let session: MCSession
    /// Sends, cancels and disconnects; `session` in production.
    private let transport: any PeerSyncSessionTransport
    /// False only in the test seam: the service then never advertises or
    /// browses, but still runs every state transition and status update.
    private let discoversPeers: Bool
    private let authenticationDeadline: TimeInterval
    private let reconnectDelay: TimeInterval
    private let heartbeatInterval: TimeInterval
    private let heartbeatTimeout: TimeInterval
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let transportQueue = DispatchQueue(
        label: "app.blau.peersync.transport",
        qos: .userInitiated
    )
    @ObservationIgnored private let authenticatedConnectedLock = OSAllocatedUnfairLock(initialState: false)
    @ObservationIgnored private let pendingReceiveLock = OSAllocatedUnfairLock<[SyncMessage]>(initialState: [])
    @ObservationIgnored private var advertiser: MCNearbyServiceAdvertiser?
    @ObservationIgnored private var browser: MCNearbyServiceBrowser?
    @ObservationIgnored private var reconnectWork: DispatchWorkItem?
    @ObservationIgnored private var pairingTimeoutWork: DispatchWorkItem?
    @ObservationIgnored private var authenticationTimeoutWork: DispatchWorkItem?
    @ObservationIgnored private var heartbeatTimer: DispatchSourceTimer?
    @ObservationIgnored private var heartbeatNonce: UInt64 = 0
    @ObservationIgnored private var lastPeerActivity: ContinuousClock.Instant?
    @ObservationIgnored private var earlyFrames = PeerSyncEarlyFrameBuffer<MCPeerID>()
    @ObservationIgnored private var outbox = PeerSyncOutbox()
    @ObservationIgnored private var running = false
    @ObservationIgnored private var authenticator: PeerSyncAuthenticator
    @ObservationIgnored private var pendingPairing: PendingPairing?
    /// Where identity rotations come from; `nil` for an ephemeral identity
    /// that must never adopt the device key.
    private let identityChanges: DeviceIdentity.ChangeSource?
    @ObservationIgnored private var identityObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var activePeer: MCPeerID?
    @ObservationIgnored private var activePeerList: [MCPeerID] = []

    private static let serviceType = "blau-sync"
    private static let identityDiscoveryKey = "identity"
    private static let invitationTimeout: TimeInterval = 60
    private static let pairingTimeout: TimeInterval = 45
    private static let maxPendingReceivedMessages = 32
    /// Deadline for the sync hello/ready exchange after `.connected`. Pairing
    /// approval happens before the invitation is accepted, so this covers only
    /// the automatic handshake; a stalled one is torn down and retried (#430).
    ///
    /// It also bounds the one stale-hello case the early-frame buffer cannot
    /// rule out: a hello carries no freshness binding beyond its HMAC, so a
    /// late frame from an earlier connection of the same peer could be held
    /// and replayed instead of the fresh one. The peer's `ready` then fails
    /// the session-ID check, nothing authenticates, and this deadline tears
    /// the connection down for a clean retry. Binding freshness into the
    /// hello would change the wire protocol both apps speak.
    static let authenticationTimeout: TimeInterval = 10
    static let defaultReconnectDelay: TimeInterval = 2
    static let defaultHeartbeatInterval: TimeInterval = 5
    static let defaultHeartbeatTimeout: TimeInterval = 15

    private struct InvitationContext: Codable {
        let publicKey: String
    }

    private struct PendingPairing {
        let request: PeerSyncPairingRequest
        let peerID: MCPeerID
        let publicKey: String
        let completion: (Bool) -> Void
    }

    private final class InvitationReply: @unchecked Sendable {
        private let handler: (Bool, MCSession?) -> Void

        init(_ handler: @escaping (Bool, MCSession?) -> Void) {
            self.handler = handler
        }

        func call(_ accepted: Bool, session: MCSession?) {
            handler(accepted, session)
        }
    }

    /// `identityChanges` is a test seam: when set, the rotation observer is
    /// installed on its center and reloads through its loader even with an
    /// ephemeral identity. Production leaves it `nil`, which observes
    /// `DeviceIdentity.ChangeSource.stored` unless the identity is ephemeral.
    convenience init(
        role: Role,
        displayName: String,
        usesEphemeralIdentity: Bool = false,
        identityChanges: DeviceIdentity.ChangeSource? = nil
    ) {
        let isTesting = usesEphemeralIdentity
            || ProcessInfo.processInfo.environment.keys.contains("XCTestConfigurationFilePath")
        let identity = isTesting
            ? Curve25519.KeyAgreement.PrivateKey()
            : ((try? DeviceIdentity.loadOrCreate()) ?? Curve25519.KeyAgreement.PrivateKey())
        let peerID = MCPeerID(displayName: displayName)
        let session = MCSession(peer: peerID, securityIdentity: nil, encryptionPreference: .required)
        self.init(
            role: role,
            peerID: peerID,
            session: session,
            transport: session,
            discoversPeers: true,
            authenticator: PeerSyncAuthenticator(
                localKey: identity,
                peerPublicKeyBase64: isTesting ? nil : DeviceIdentity.peerPublicKeyBase64()
            ),
            identityChanges: identityChanges ?? (isTesting ? nil : .stored),
            authenticationDeadline: PeerSyncService.authenticationTimeout,
            reconnectDelay: PeerSyncService.defaultReconnectDelay,
            heartbeatInterval: PeerSyncService.defaultHeartbeatInterval,
            heartbeatTimeout: PeerSyncService.defaultHeartbeatTimeout
        )
    }

    /// Test seam (#430): runs the real handshake, early-frame replay,
    /// authentication deadline and reconnect logic over `transport`, with
    /// `authenticator` carrying the pinned peer and no advertiser or browser.
    /// Short timings let a test observe the deadline without sleeping 10 s.
    /// `identityChanges` drives identity rotation through a started service
    /// (#429); `nil` never rotates.
    convenience init(
        role: Role,
        displayName: String,
        authenticator: PeerSyncAuthenticator,
        transport: any PeerSyncSessionTransport,
        authenticationTimeout: TimeInterval,
        reconnectDelay: TimeInterval,
        heartbeatInterval: TimeInterval = PeerSyncService.defaultHeartbeatInterval,
        heartbeatTimeout: TimeInterval = PeerSyncService.defaultHeartbeatTimeout,
        identityChanges: DeviceIdentity.ChangeSource? = nil
    ) {
        let peerID = MCPeerID(displayName: displayName)
        self.init(
            role: role,
            peerID: peerID,
            session: MCSession(peer: peerID, securityIdentity: nil, encryptionPreference: .required),
            transport: transport,
            discoversPeers: false,
            authenticator: authenticator,
            identityChanges: identityChanges,
            authenticationDeadline: authenticationTimeout,
            reconnectDelay: reconnectDelay,
            heartbeatInterval: heartbeatInterval,
            heartbeatTimeout: heartbeatTimeout
        )
    }

    private init(
        role: Role,
        peerID: MCPeerID,
        session: MCSession,
        transport: any PeerSyncSessionTransport,
        discoversPeers: Bool,
        authenticator: PeerSyncAuthenticator,
        identityChanges: DeviceIdentity.ChangeSource?,
        authenticationDeadline: TimeInterval,
        reconnectDelay: TimeInterval,
        heartbeatInterval: TimeInterval,
        heartbeatTimeout: TimeInterval
    ) {
        self.role = role
        self.identityChanges = identityChanges
        self.peerID = peerID
        self.session = session
        self.transport = transport
        self.discoversPeers = discoversPeers
        self.authenticator = authenticator
        self.authenticationDeadline = authenticationDeadline
        self.reconnectDelay = reconnectDelay
        self.heartbeatInterval = heartbeatInterval
        self.heartbeatTimeout = heartbeatTimeout
        super.init()
        session.delegate = self
        if let center = self.identityChanges?.center {
            identityObserver = DeviceIdentity.observeChanges(center: center) { [weak self] in
                self?.reloadLocalIdentity()
            }
            // The key above was loaded before this observer existed; reload
            // once so a rotation in between is not missed (issue #429).
            reloadLocalIdentity()
        }
    }

    deinit {
        heartbeatTimer?.setEventHandler(handler: nil)
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        if let identityObserver, let center = identityChanges?.center {
            center.removeObserver(identityObserver)
        }
    }

    func start() {
        transportQueue.async { [weak self] in
            self?.startTransport()
        }
    }

    /// Starts discovery if not already running, preserving any connection
    /// pre-warmed at launch without tearing it down.
    func startIfNeeded() {
        transportQueue.async { [weak self] in
            guard let self, !self.running else { return }
            self.startTransport()
        }
    }

    func stop() {
        transportQueue.async { [weak self] in
            self?.stopTransport()
        }
    }

    func send(_ message: SyncMessage, reliable: Bool = true) {
        transportQueue.async { [weak self] in
            guard let self, let data = try? message.encodeWire(using: self.encoder) else { return }
            self.sendAuthenticated(data, mode: reliable ? .reliable : .unreliable)
        }
    }

    /// Sends immediately when authenticated and connected; otherwise retains the
    /// message in the bounded outbox (max 16 items, 5-minute TTL) to deliver in
    /// monotonic order as soon as the session re-authenticates.
    func sendOrQueue(_ message: SyncMessage) {
        transportQueue.async { [weak self] in
            guard let self else { return }
            if self.outbox.isEmpty,
               let data = try? message.encodeWire(using: self.encoder),
               self.sendAuthenticated(data, mode: .reliable) {
                return
            }
            self.outbox.enqueue(message)
            self.flushOutboxOnQueue()
        }
    }

    /// Reports whether the authenticated transport accepted the message. The
    /// caller can retain dictation when the connection disappears during stop.
    /// Cancellation prevents submission while the command is still queued.
    /// This is a transport result, not an acknowledgement from the remote UI.
    func sendReliably(_ message: SyncMessage) async -> Bool {
        await PeerSyncReliableSend.perform(on: transportQueue) { [weak self] in
            guard let self, let data = try? message.encodeWire(using: self.encoder) else { return false }
            return self.sendAuthenticated(data, mode: .reliable)
        }
    }

    @MainActor
    func resolvePairingRequest(approved: Bool) {
        guard let request = pairingRequest else { return }
        pairingRequest = nil
        transportQueue.async { [weak self] in
            self?.resolvePairingRequest(id: request.id, approved: approved)
        }
    }

    static func pairingDecision(candidate: String?, trusted: String?) -> PairingDecision {
        guard let candidate,
              DeviceIdentity.parsePeerPublicKey(candidate) != nil else { return .reject }
        // An empty or malformed pin is "unpaired": first-pairing approval, not
        // a key change. It can never equal a valid candidate, so this only
        // changes the prompt wording, never whether approval is required.
        guard let trusted, DeviceIdentity.parsePeerPublicKey(trusted) != nil else {
            return .approvalRequired(isKeyChange: false)
        }
        return candidate == trusted ? .trusted : .approvalRequired(isKeyChange: true)
    }

    /// The identity key the transport currently advertises and proves.
    func localIdentityPublicKeyBase64() async -> String {
        await withCheckedContinuation { continuation in
            transportQueue.async { [weak self] in
                continuation.resume(returning: self?.authenticator.localPublicKeyBase64 ?? "")
            }
        }
    }

    private func reloadLocalIdentity() {
        transportQueue.async { [weak self] in
            guard let self, let load = self.identityChanges?.load,
                  let key = try? load() else { return }
            self.adoptLocalIdentityOnQueue(key)
        }
    }

    /// Rebuild the authenticator around `key`, keeping the pinned peer, and
    /// restart the transport so every advertisement, invitation, pending
    /// approval and live session proves the current identity (issue #429).
    /// The peer still pins the old key, so it sees the key-change approval.
    private func adoptLocalIdentityOnQueue(_ key: Curve25519.KeyAgreement.PrivateKey) {
        guard key.publicKey.rawRepresentation.base64EncodedString()
            != authenticator.localPublicKeyBase64 else { return }
        authenticator = authenticator.replacingLocalKey(key)
        // `startTransport()` first tears down the session, any pending
        // approval and the advertisement that carried the old key.
        if running { startTransport() }
    }

    private func startTransport() {
        stopTransport()
        running = true
        startDiscovery(restarting: false)
    }

    /// (Re)creates the advertiser or browser for this role. In the test seam
    /// only the status changes, so reconnects stay observable without radios.
    private func startDiscovery(restarting: Bool) {
        switch role {
        case .advertiser:
            updateStatus(restarting ? "Restarting sync advertisement" : "Advertising sync service")
            advertiser?.stopAdvertisingPeer()
            advertiser = nil
            guard discoversPeers else { return }
            let adv = MCNearbyServiceAdvertiser(
                peer: peerID,
                discoveryInfo: [Self.identityDiscoveryKey: authenticator.localPublicKeyBase64],
                serviceType: Self.serviceType
            )
            adv.delegate = self
            advertiser = adv
            adv.startAdvertisingPeer()

        case .browser:
            updateStatus(restarting ? "Restarting Pilot discovery" : "Browsing for Pilot sync service")
            browser?.stopBrowsingForPeers()
            browser = nil
            guard discoversPeers else { return }
            let br = MCNearbyServiceBrowser(peer: peerID, serviceType: Self.serviceType)
            br.delegate = self
            browser = br
            br.startBrowsingForPeers()
        }
    }

    private func stopTransport() {
        running = false
        reconnectWork?.cancel()
        reconnectWork = nil
        pairingTimeoutWork?.cancel()
        pairingTimeoutWork = nil
        authenticationTimeoutWork?.cancel()
        authenticationTimeoutWork = nil
        stopHeartbeat()
        earlyFrames.removeAll()
        pendingReceiveLock.withLock { $0.removeAll(keepingCapacity: true) }
        advertiser?.stopAdvertisingPeer()
        advertiser = nil
        browser?.stopBrowsingForPeers()
        browser = nil
        transport.disconnect()
        pendingPairing?.completion(false)
        pendingPairing = nil
        activePeer = nil
        activePeerList.removeAll(keepingCapacity: true)
        authenticator.resetSession()
        publishConnectionState(false, status: "Stopped", clearPairing: true)
    }

    /// Debounced reconnection — cancels any pending restart before scheduling a new one.
    /// Both roles restart their respective transport so either side can recover.
    private func scheduleReconnect() {
        guard running else { return }
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWork = nil
            guard self.running else { return }
            // Don't reconnect if we already have peers
            guard self.transport.connectedPeers.isEmpty else { return }
            self.startDiscovery(restarting: true)
        }
        reconnectWork = work
        transportQueue.asyncAfter(deadline: .now() + reconnectDelay, execute: work)
    }

    @discardableResult
    private func sendAuthenticated(_ data: Data, mode: MCSessionSendDataMode) -> Bool {
        guard let activePeer, !activePeerList.isEmpty,
              transport.connectedPeers.contains(activePeer),
              let envelope = authenticator.sealMessage(data) else { return false }
        do {
            try transport.send(envelope, toPeers: activePeerList, with: mode)
            return true
        } catch {
            updateStatus("Could not send to Pilot: \(error.localizedDescription)")
            return false
        }
    }

    private func flushOutboxOnQueue() {
        guard authenticator.isAuthenticated,
              let activePeer, !activePeerList.isEmpty,
              transport.connectedPeers.contains(activePeer) else { return }
        let now = Date()
        while let next = outbox.peek(now: now) {
            guard let data = try? next.message.encodeWire(using: encoder) else {
                _ = outbox.removeFirst()
                continue
            }
            guard sendAuthenticated(data, mode: .reliable) else { break }
            _ = outbox.removeFirst()
        }
    }

    private func startHeartbeat(for peerID: MCPeerID) {
        stopHeartbeat()
        guard running,
              authenticator.supportsHeartbeat,
              heartbeatInterval > 0,
              heartbeatTimeout > 0 else { return }
        lastPeerActivity = .now
        let timer = DispatchSource.makeTimerSource(queue: transportQueue)
        let interval = DispatchTimeInterval.milliseconds(max(1, Int((heartbeatInterval * 1_000).rounded())))
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            self?.handleHeartbeatTick(for: peerID)
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func stopHeartbeat() {
        heartbeatTimer?.setEventHandler(handler: nil)
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        lastPeerActivity = nil
    }

    private func handleHeartbeatTick(for peerID: MCPeerID) {
        guard running,
              activePeer == peerID,
              authenticator.isAuthenticated else {
            stopHeartbeat()
            return
        }
        guard transport.connectedPeers.contains(peerID) else {
            tearDownDeadConnection(with: peerID)
            return
        }
        if let lastActivity = lastPeerActivity,
           lastActivity.duration(to: .now) >= .milliseconds(Int64((heartbeatTimeout * 1_000).rounded())) {
            tearDownDeadConnection(with: peerID)
            return
        }
        heartbeatNonce &+= 1
        guard let ping = authenticator.sealPing(heartbeatNonce) else { return }
        do {
            try transport.send(ping, toPeers: activePeerList, with: .reliable)
        } catch {
            if !transport.connectedPeers.contains(peerID) {
                tearDownDeadConnection(with: peerID)
            }
        }
    }

    private func tearDownDeadConnection(with peerID: MCPeerID) {
        stopHeartbeat()
        authenticationTimeoutWork?.cancel()
        authenticationTimeoutWork = nil
        activePeer = nil
        activePeerList.removeAll(keepingCapacity: true)
        authenticator.resetSession()
        earlyFrames.removeAll()
        pendingReceiveLock.withLock { $0.removeAll(keepingCapacity: true) }
        transport.cancelConnectPeer(peerID)
        transport.disconnect()
        publishConnectionState(false, status: "Sync connection timed out; reconnecting")
        scheduleReconnect()
    }

    private func publishConnectionState(_ connected: Bool, status: String, clearPairing: Bool = false) {
        let previous = authenticatedConnectedLock.withLock { state -> Bool in
            let prior = state
            state = connected
            return prior
        }
        if previous != connected {
            onTransportConnectedChange?(connected)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let changed = self.isConnected != connected
            self.isConnected = connected
            self.statusText = status
            if clearPairing {
                self.pairingRequest = nil
            }
            if changed {
                self.onConnectedChange?(connected)
            }
        }
    }

    private func deliverReceivedMessage(_ message: SyncMessage) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let handler = self.onReceive {
                self.flushPendingReceivedOnMain()
                handler(message)
            } else {
                self.pendingReceiveLock.withLock { pending in
                    if pending.count >= Self.maxPendingReceivedMessages {
                        pending.removeFirst(pending.count - Self.maxPendingReceivedMessages + 1)
                    }
                    pending.append(message)
                }
            }
        }
    }

    @MainActor
    private func flushPendingReceivedOnMain() {
        guard let handler = onReceive else { return }
        let queued = pendingReceiveLock.withLock { pending -> [SyncMessage] in
            guard !pending.isEmpty else { return [] }
            let copy = pending
            pending.removeAll(keepingCapacity: true)
            return copy
        }
        for message in queued {
            handler(message)
        }
    }

    private func sendRaw(_ data: Data, to peer: MCPeerID) {
        let targets = (peer == activePeer && !activePeerList.isEmpty) ? activePeerList : [peer]
        try? transport.send(data, toPeers: targets, with: .reliable)
    }

    private func updateStatus(_ status: String) {
        DispatchQueue.main.async { [weak self] in
            self?.statusText = status
        }
    }

    private func invitationContext() -> Data? {
        try? encoder.encode(InvitationContext(publicKey: authenticator.localPublicKeyBase64))
    }

    private func publicKey(from context: Data?) -> String? {
        guard let context,
              context.count <= 1_024 else { return nil }
        return try? decoder.decode(InvitationContext.self, from: context).publicKey
    }

    private func requestPairing(
        peerID: MCPeerID,
        displayName: String,
        publicKey: String,
        isKeyChange: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        guard pendingPairing == nil,
              activePeer == nil,
              let fingerprint = PeerSyncAuthenticator.pairingCode(
                  local: authenticator.localPublicKeyBase64,
                  peer: publicKey
              ) else {
            completion(false)
            return
        }
        let request = PeerSyncPairingRequest(
            id: UUID(),
            displayName: displayName,
            fingerprint: fingerprint,
            isKeyChange: isKeyChange
        )
        pendingPairing = PendingPairing(
            request: request,
            peerID: peerID,
            publicKey: publicKey,
            completion: completion
        )
        schedulePairingTimeout(for: request.id)
        DispatchQueue.main.async { [weak self] in
            self?.statusText = isKeyChange
                ? "Approval required for sync identity change"
                : "Approval required to pair \(displayName)"
            self?.pairingRequest = request
        }
    }

    private func resolvePairingRequest(id: UUID, approved: Bool) {
        guard let pending = pendingPairing,
              pending.request.id == id else { return }
        pendingPairing = nil
        pairingTimeoutWork?.cancel()
        pairingTimeoutWork = nil
        guard approved, authenticator.trust(peerPublicKeyBase64: pending.publicKey) else {
            pending.completion(false)
            updateStatus("Sync pairing rejected")
            return
        }
        if !ProcessInfo.processInfo.environment.keys.contains("XCTestConfigurationFilePath") {
            DeviceIdentity.storePeerPublicKey(pending.publicKey)
        }
        pending.completion(true)
        updateStatus("Sync device approved")
    }

    private func schedulePairingTimeout(for requestID: UUID) {
        pairingTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.running,
                  let pending = self.pendingPairing,
                  pending.request.id == requestID else { return }
            self.pairingTimeoutWork = nil
            self.pendingPairing = nil
            pending.completion(false)
            DispatchQueue.main.async { [weak self] in
                guard self?.pairingRequest?.id == requestID else { return }
                self?.pairingRequest = nil
                self?.statusText = "Sync pairing timed out; searching again"
            }
            self.scheduleReconnect()
        }
        pairingTimeoutWork = work
        transportQueue.asyncAfter(deadline: .now() + Self.pairingTimeout, execute: work)
    }

    /// Every `.connected` handshake either authenticates or is torn down by
    /// this deadline, so a lost or rejected hello cannot leave both apps at
    /// "Authenticating" with `scheduleReconnect` blocked by a connected peer.
    private func scheduleAuthenticationDeadline(for peerID: MCPeerID) {
        authenticationTimeoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.authenticationTimeoutWork = nil
            guard self.running,
                  self.activePeer == peerID,
                  !self.authenticator.isAuthenticated else { return }
            self.tearDownStalledHandshake(with: peerID)
        }
        authenticationTimeoutWork = work
        transportQueue.asyncAfter(deadline: .now() + authenticationDeadline, execute: work)
    }

    private func tearDownStalledHandshake(with peerID: MCPeerID) {
        stopHeartbeat()
        authenticationTimeoutWork?.cancel()
        authenticationTimeoutWork = nil
        activePeer = nil
        activePeerList.removeAll(keepingCapacity: true)
        authenticator.resetSession()
        earlyFrames.removeAll()
        pendingReceiveLock.withLock { $0.removeAll(keepingCapacity: true) }
        // `cancelConnectPeer` alone may not drop an already-connected peer.
        // The session carries only the active peer, so disconnect it all.
        transport.cancelConnectPeer(peerID)
        transport.disconnect()
        publishConnectionState(false, status: "Sync authentication timed out; reconnecting")
        scheduleReconnect()
    }

    private func clearPendingPairing(for peerID: MCPeerID, status: String) {
        guard let pending = pendingPairing,
              pending.peerID == peerID else { return }
        pendingPairing = nil
        pairingTimeoutWork?.cancel()
        pairingTimeoutWork = nil
        pending.completion(false)
        DispatchQueue.main.async { [weak self] in
            guard self?.pairingRequest?.id == pending.request.id else { return }
            self?.pairingRequest = nil
            self?.statusText = status
        }
    }
}

// MARK: - MCSessionDelegate

extension PeerSyncService: MCSessionDelegate {
    nonisolated func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        transportQueue.async { [weak self] in
            self?.handlePeerState(state, peerID: peerID)
        }
    }

    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        transportQueue.async { [weak self] in
            self?.handleReceived(data, from: peerID)
        }
    }

    nonisolated func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    nonisolated func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    nonisolated func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

private extension PeerSyncService {
    func handlePeerState(_ state: MCSessionState, peerID: MCPeerID) {
        switch state {
        case .connecting:
            updateStatus("Connecting to \(peerID.displayName)")

        case .connected:
            // A repeated `.connected` must not restart the session: a new
            // nonce would replace the hello the peer already accepted, and
            // the peer rejects a second hello (#430).
            guard activePeer != peerID else { return }
            guard activePeer == nil else {
                transport.cancelConnectPeer(peerID)
                return
            }
            activePeer = peerID
            activePeerList = [peerID]
            guard let hello = authenticator.beginSession() else {
                updateStatus("Rejected unpaired sync peer")
                transport.cancelConnectPeer(peerID)
                activePeer = nil
                activePeerList.removeAll(keepingCapacity: true)
                earlyFrames.discard(peerID)
                return
            }
            updateStatus("Authenticating \(peerID.displayName)")
            sendRaw(hello, to: peerID)
            scheduleAuthenticationDeadline(for: peerID)
            // Replay the peer's hello if it arrived before this callback.
            let early = earlyFrames.take(for: peerID)
            earlyFrames.removeAll()
            if let early {
                handleReceived(early, from: peerID)
            }

        case .notConnected:
            earlyFrames.discard(peerID)
            if activePeer == peerID {
                stopHeartbeat()
                authenticationTimeoutWork?.cancel()
                authenticationTimeoutWork = nil
                activePeer = nil
                activePeerList.removeAll(keepingCapacity: true)
                authenticator.resetSession()
                pendingReceiveLock.withLock { $0.removeAll(keepingCapacity: true) }
                publishConnectionState(false, status: "Disconnected from \(peerID.displayName)")
            }
            scheduleReconnect()

        @unknown default:
            updateStatus("Unknown sync state")
        }
    }

    func handleReceived(_ data: Data, from peerID: MCPeerID) {
        // MultipeerConnectivity can deliver a peer's hello before its
        // `.connected` callback; hold one bounded frame for replay (#430).
        if running, activePeer == nil, earlyFrames.hold(data, from: peerID) {
            return
        }
        guard activePeer == peerID,
              let opened = authenticator.open(data) else {
            updateStatus("Rejected unauthenticated sync data")
            return
        }
        switch opened {
        case .helloResponse(let response):
            sendRaw(response, to: peerID)

        case .authenticated:
            authenticationTimeoutWork?.cancel()
            authenticationTimeoutWork = nil
            startHeartbeat(for: peerID)
            publishConnectionState(true, status: "Connected securely to \(peerID.displayName)")
            flushOutboxOnQueue()

        case .pingResponse(let pong):
            lastPeerActivity = .now
            sendRaw(pong, to: peerID)

        case .pong:
            lastPeerActivity = .now

        case .message(let payload):
            lastPeerActivity = .now
            guard authenticator.isAuthenticated,
                  let message = try? SyncMessage.decodeWire(payload, using: decoder) else {
                updateStatus("Rejected invalid sync message")
                return
            }
            // MCSession's reliable messages arrive on our serial transport
            // queue. Preserve that order all the way to the UI command handler.
            deliverReceivedMessage(message)
        }
    }
}

// MARK: - MCNearbyServiceAdvertiserDelegate

extension PeerSyncService: MCNearbyServiceAdvertiserDelegate {
    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        let reply = InvitationReply(invitationHandler)
        transportQueue.async { [weak self] in
            guard let self, self.advertiser === advertiser else {
                reply.call(false, session: nil)
                return
            }
            self.handleInvitation(
                from: peerID,
                context: context,
                reply: reply
            )
        }
    }

    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        transportQueue.async { [weak self] in
            guard let self, self.advertiser === advertiser else { return }
            self.updateStatus("Sync advertise failed: \(error.localizedDescription)")
            self.advertiser?.stopAdvertisingPeer()
            self.advertiser = nil
            self.scheduleReconnect()
        }
    }
}

// MARK: - MCNearbyServiceBrowserDelegate

extension PeerSyncService: MCNearbyServiceBrowserDelegate {
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        transportQueue.async { [weak self] in
            guard let self, self.browser === browser else { return }
            self.handleFoundPeer(
                peerID,
                publicKey: info?[Self.identityDiscoveryKey],
                browser: browser
            )
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {
        transportQueue.async { [weak self] in
            guard let self, self.browser === browser else { return }
            self.clearPendingPairing(
                for: peerID,
                status: "Lost Pilot sync peer \(peerID.displayName)"
            )
            // Keep the active browser running instead of tearing it down on
            // unrelated Bonjour expirations; `MCNearbyServiceBrowser` keeps
            // scanning automatically, and dead active sessions are caught by
            // `notConnected` and the v2 heartbeat.
        }
    }

    nonisolated func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        transportQueue.async { [weak self] in
            guard let self, self.browser === browser else { return }
            self.updateStatus("Sync browse failed: \(error.localizedDescription)")
            self.browser?.stopBrowsingForPeers()
            self.browser = nil
            self.scheduleReconnect()
        }
    }
}

private extension PeerSyncService {
    private func handleInvitation(
        from peerID: MCPeerID,
        context: Data?,
        reply: InvitationReply
    ) {
        guard activePeer == nil,
              pendingPairing == nil,
              transport.connectedPeers.isEmpty else {
            reply.call(false, session: nil)
            return
        }
        let candidate = publicKey(from: context)
        switch Self.pairingDecision(
            candidate: candidate,
            trusted: authenticator.peerPublicKeyBase64
        ) {
        case .trusted:
            updateStatus("Accepting trusted sync peer \(peerID.displayName)")
            reply.call(true, session: session)

        case .approvalRequired(let isKeyChange):
            guard let candidate else {
                reply.call(false, session: nil)
                return
            }
            requestPairing(
                peerID: peerID,
                displayName: peerID.displayName,
                publicKey: candidate,
                isKeyChange: isKeyChange
            ) { [weak self] approved in
                guard let self, approved else {
                    reply.call(false, session: nil)
                    return
                }
                reply.call(true, session: self.session)
            }

        case .reject:
            updateStatus("Rejected sync invite without a valid identity")
            reply.call(false, session: nil)
        }
    }

    func handleFoundPeer(
        _ peerID: MCPeerID,
        publicKey candidate: String?,
        browser: MCNearbyServiceBrowser
    ) {
        guard activePeer == nil,
              pendingPairing == nil,
              transport.connectedPeers.isEmpty else { return }
        switch Self.pairingDecision(
            candidate: candidate,
            trusted: authenticator.peerPublicKeyBase64
        ) {
        case .trusted:
            updateStatus("Inviting trusted Pilot sync peer \(peerID.displayName)")
            browser.invitePeer(
                peerID,
                to: session,
                withContext: invitationContext(),
                timeout: Self.invitationTimeout
            )

        case .approvalRequired(let isKeyChange):
            guard let candidate else { return }
            requestPairing(
                peerID: peerID,
                displayName: peerID.displayName,
                publicKey: candidate,
                isKeyChange: isKeyChange
            ) { [weak self, weak browser] approved in
                guard let self, let browser, approved else { return }
                browser.invitePeer(
                    peerID,
                    to: self.session,
                    withContext: self.invitationContext(),
                    timeout: Self.invitationTimeout
                )
            }

        case .reject:
            updateStatus("Ignored Pilot sync service without a valid identity")
        }
    }
}
