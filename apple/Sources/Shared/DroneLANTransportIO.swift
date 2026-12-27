import CryptoKit
import Foundation
import Network

/// Bounded O(1) LRU + TTL strike register rejecting replayed Noise IK `msg1`
/// initiator ephemerals (`e_I`) before allocating `.ready` worker slots or
/// emitting `DroneHeartbeatBody`.
///
/// Entries are recorded strictly *after* responder authentication succeeds, so
/// unauthenticated attackers cannot flush legitimate `e_I` entries by flooding
/// forged `msg1` packets.
struct DroneHandshakeStrikeRegister: Sendable {
    static let defaultCapacity = 1_024
    static let defaultTTL: TimeInterval = 3_600
    static let minimumMsg1Bytes = NoiseIK.keyLength + NoiseIK.keyLength + 2 * PacketCodec.tagLength

    private struct Node: Sendable {
        let key: Data
        var expiresAt: TimeInterval
        var prev: Int?
        var next: Int?
    }

    let capacity: Int
    let ttl: TimeInterval

    private var indexByKey: [Data: Int] = [:]
    private var nodes: [Node?] = []
    private var freeIndices: [Int] = []
    /// Oldest entry (LRU / earliest expiry).
    private var head: Int?
    /// Newest entry (MRU / latest expiry).
    private var tail: Int?

    var count: Int { indexByKey.count }

    init(
        capacity: Int = DroneHandshakeStrikeRegister.defaultCapacity,
        ttl: TimeInterval = DroneHandshakeStrikeRegister.defaultTTL
    ) {
        precondition(capacity > 0 && ttl > 0)
        self.capacity = capacity
        self.ttl = ttl
        indexByKey.reserveCapacity(min(capacity, 256))
    }

    /// Extracts the clear 32-byte `e_I` prefix from either a legacy raw Noise IK
    /// `msg1` or a `BLAUDRONEPQ1`-prefixed v2/hybrid `msg1` record.
    static func initiatorEphemeralKey(fromHandshakeRecord record: Data) -> Data? {
        guard let unwrapped = try? NoiseSuiteWire.unwrap(record) else { return nil }
        let payload = unwrapped.payload
        let extraHybridBytes = unwrapped.suite.isHybridMLKEM ? EphemeralMLKEM768.encapsulationKeyLength : 0
        guard payload.count >= minimumMsg1Bytes + extraHybridBytes else { return nil }
        let start = payload.startIndex
        return Data(payload[start ..< (start + NoiseIK.keyLength)])
    }

    /// Returns `true` if `ephemeralKey` is currently recorded and unexpired.
    mutating func contains(_ ephemeralKey: Data, now: TimeInterval) -> Bool {
        guard let index = indexByKey[ephemeralKey], let node = nodes[index] else {
            return false
        }
        if node.expiresAt <= now {
            removeNode(at: index)
            return false
        }
        return true
    }

    /// Records an authenticated `e_I` ephemeral public key in the strike
    /// register, pruning expired entries and evicting the oldest entry if full.
    mutating func record(_ ephemeralKey: Data, now: TimeInterval) {
        guard !ephemeralKey.isEmpty else { return }
        pruneExpired(now: now)
        let expiresAt = now + ttl
        if let existingIndex = indexByKey[ephemeralKey] {
            removeNode(at: existingIndex)
        }
        while indexByKey.count >= capacity, let oldest = head {
            removeNode(at: oldest)
        }
        insertAtTail(key: ephemeralKey, expiresAt: expiresAt)
    }

    mutating func reset() {
        indexByKey.removeAll(keepingCapacity: true)
        nodes.removeAll(keepingCapacity: true)
        freeIndices.removeAll(keepingCapacity: true)
        head = nil
        tail = nil
    }

    private mutating func pruneExpired(now: TimeInterval) {
        while let oldest = head, let node = nodes[oldest], node.expiresAt <= now {
            removeNode(at: oldest)
        }
    }

    private mutating func insertAtTail(key: Data, expiresAt: TimeInterval) {
        let index: Int
        let node = Node(key: key, expiresAt: expiresAt, prev: tail, next: nil)
        if let reused = freeIndices.popLast() {
            index = reused
            nodes[index] = node
        } else {
            index = nodes.count
            nodes.append(node)
        }
        if let currentTail = tail {
            nodes[currentTail]?.next = index
        } else {
            head = index
        }
        tail = index
        indexByKey[key] = index
    }

    private mutating func removeNode(at index: Int) {
        guard let node = nodes[index] else { return }
        indexByKey.removeValue(forKey: node.key)
        if let prev = node.prev {
            nodes[prev]?.next = node.next
        } else {
            head = node.next
        }
        if let next = node.next {
            nodes[next]?.prev = node.prev
        } else {
            tail = node.prev
        }
        nodes[index] = nil
        freeIndices.append(index)
    }
}

/// One-shot transfer container for handing a freshly negotiated `DroneSecureChannel`
/// from the lifecycle queue to its owning per-connection serial `ioQueue`,
/// guaranteeing unique ownership (`refcount == 1`) with zero CoW clones.
final class DroneSecureChannelTransferBox: @unchecked Sendable {
    private var channel: DroneSecureChannel?

    init(_ channel: DroneSecureChannel) {
        self.channel = channel
    }

    func take() -> DroneSecureChannel? {
        defer { channel = nil }
        return channel
    }
}

extension DroneLANTransport {
    struct ListenerConfig {
        let port: UInt16
        let fallbackToEphemeralPort: Bool
        let bonjourInstanceID: String?
        let bonjourMetadata: DroneBonjourMetadata
    }

    struct ListenerLifecycleState {
        var config: ListenerConfig?
        var restartAttempt = 0
        var restartCount = 0
        var restartWorkItem: DispatchWorkItem?
    }

    struct PendingLivenessProbe {
        let pingID: UInt64
        let requireEcho: Bool
        let timeoutWork: DispatchWorkItem
        let continuation: CheckedContinuation<Bool, Never>
    }

    final class ConnectionState: @unchecked Sendable {
        let id: DroneConnectionID
        let endpoint: NWEndpoint?
        let raceToken: UUID?
        let allowsUpgradeOfReadyConnection: Bool
        /// Per-connection serial I/O & crypto queue so concurrent Drones never
        /// contend on a single transport queue while keeping `channel` uniquely
        /// owned at refcount == 1 (zero `ReplayWindow.bits` CoW clones).
        let ioQueue: DispatchQueue
        var connection: NWConnection
        /// Set while a Bonjour `.service` connection over the regular network is still being tried.
        var peerToPeerFallback: DispatchWorkItem?
        var connectDeadline: DispatchWorkItem?
        var connectStage: DroneConnectStage
        var usedPeerToPeer = false
        var phase: Phase
        /// Single-use `~Copyable` initiator handshake state, owned on control `queue`.
        var pendingInitiator: DronePendingInitiator?
        var peerID: DronePeerID?
        let offeredHello: DroneHello
        var handshakeDeadline: DispatchWorkItem?
        var requestedApproval = false
        var handledPairingAnnouncement = false
        var closed = false

        // MARK: - Exclusively owned on `ioQueue`
        var ioConnection: NWConnection?
        var streamDecoder = DroneWire.StreamDecoder(
            maxBufferedBytes: DroneLANTransport.streamDecoderMaxBufferedBytes
        )
        var channel: DroneSecureChannel?
        var readyPeerID: DronePeerID?
        var isReadyIO = false
        var peerSupportsKeepaliveEcho = false
        var awaitingPreAuthDispatch = false
        var receivedEOFOnIOQueue = false
        var receiveInFlightOnIOQueue = false
        var sendScheduler = DronePrioritySendScheduler(muxEnabled: false)
        let bulkBackpressure = DroneBulkBackpressureGate()
        var heartbeat: DispatchSourceTimer?
        var keepaliveTracker = DroneKeepaliveTracker(now: .now)
        var pendingLivenessProbes: [UUID: PendingLivenessProbe] = [:]
        var ioClosed = false

        private let closingLock = NSLock()
        private var closingFlag = false
        private let readPauseLock = NSLock()
        private var readPausedFlag = false
        private let quantumLock = NSLock()
        private var cachedRecommendedBulkChunkBytes = DroneLimits.maxPipeInputBytes

        init(
            id: DroneConnectionID,
            endpoint: NWEndpoint? = nil,
            raceToken: UUID? = nil,
            allowsUpgradeOfReadyConnection: Bool = false,
            connection: NWConnection,
            phase: Phase,
            peerID: DronePeerID?,
            connectStage: DroneConnectStage = .tcpConnect,
            offeredHello: DroneHello = DroneLANTransport.defaultHello
        ) {
            self.id = id
            self.endpoint = endpoint
            self.raceToken = raceToken
            self.allowsUpgradeOfReadyConnection = allowsUpgradeOfReadyConnection
            self.ioQueue = DispatchQueue(
                label: "app.blau.drone.transport.conn.\(id.rawValue.uuidString.prefix(8))",
                qos: .userInitiated
            )
            self.connection = connection
            self.ioConnection = connection
            self.phase = phase
            self.peerID = peerID
            self.connectStage = connectStage
            self.offeredHello = offeredHello
        }

        func markClosing() {
            closingLock.withLock { closingFlag = true }
            bulkBackpressure.close()
        }

        func isClosing() -> Bool {
            closingLock.withLock { closingFlag }
        }

        @discardableResult
        func setReadPaused(_ paused: Bool) -> Bool {
            readPauseLock.withLock {
                guard readPausedFlag != paused else { return false }
                readPausedFlag = paused
                return true
            }
        }

        func isReadPaused() -> Bool {
            readPauseLock.withLock { readPausedFlag }
        }

        func recommendedBulkChunkBytes() -> Int {
            quantumLock.withLock { cachedRecommendedBulkChunkBytes }
        }

        func setRecommendedBulkChunkBytes(_ bytes: Int) {
            quantumLock.withLock { cachedRecommendedBulkChunkBytes = bytes }
        }

        func teardownOnIOQueue() {
            ioClosed = true
            isReadyIO = false
            awaitingPreAuthDispatch = false
            receiveInFlightOnIOQueue = false
            heartbeat?.cancel()
            heartbeat = nil
            let probes = Array(pendingLivenessProbes.values)
            pendingLivenessProbes.removeAll()
            for probe in probes {
                probe.timeoutWork.cancel()
                probe.continuation.resume(returning: false)
            }
            sendScheduler.reset()
            bulkBackpressure.close()
            channel = nil
            readyPeerID = nil
            ioConnection = nil
            streamDecoder.reset()
        }
    }

    func setSessionResumeAuthority(_ authority: DroneSessionResumeAuthority?) {
        runtimeConfigLock.withLock { sessionResumeAuthorityStorage = authority }
    }

    func currentSessionResumeAuthority() -> DroneSessionResumeAuthority? {
        runtimeConfigLock.withLock { sessionResumeAuthorityStorage }
    }

    func setMachineStatusProvider(_ provider: (@Sendable () -> DroneHeartbeatBody?)?) {
        runtimeConfigLock.withLock { machineStatusProviderStorage = provider }
    }

    func currentMachineStatusProvider() -> (@Sendable () -> DroneHeartbeatBody?)? {
        runtimeConfigLock.withLock { machineStatusProviderStorage }
    }

    /// Sends a graceful-close keepalive signal so `sessionResume.v1` workers purge
    /// resumption tokens immediately instead of holding a 60s `lost` grace window.
    func disconnectGracefully(_ id: DroneConnectionID) {
        guard let state = ioStatesLock.withLock({ readyStatesByID[id] }) else {
            disconnect(id)
            return
        }
        state.ioQueue.async { [weak self, weak state] in
            guard let self, let state, !state.ioClosed, !state.isClosing(),
                  state.isReadyIO, let connection = state.ioConnection
            else {
                self?.disconnect(id)
                return
            }
            let closeEnvelope = DroneEnvelope(kind: .heartbeat, body: .keepalive(.gracefulClose))
            guard let framed = try? state.channel?.sealFramed(closeEnvelope) else {
                self.disconnect(id)
                return
            }
            let once = GracefulDisconnectOnce()
            let fallback = DispatchWorkItem { [weak self] in
                guard once.claim() else { return }
                self?.disconnect(id)
            }
            once.attachFallback(fallback)
            state.ioQueue.asyncAfter(deadline: .now() + .milliseconds(100), execute: fallback)
            connection.send(content: framed, completion: .contentProcessed { [weak self] _ in
                guard once.claim() else { return }
                self?.disconnect(id)
            })
        }
    }

    /// Sends an active echo-timestamped keepalive ping on `id` and awaits a verified
    /// peer echo (or verified inbound frame for legacy v1 peers) within `timeout` (capped <= 2s).
    func probeLiveness(on id: DroneConnectionID, timeout: Duration = .seconds(2)) async -> Bool {
        guard let state = ioStatesLock.withLock({ readyStatesByID[id] }) else { return false }
        let boundedTimeout = min(max(timeout, .milliseconds(10)), .seconds(2))
        let probeID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                state.ioQueue.async { [weak self, weak state] in
                    guard let self, let state, !state.ioClosed, !state.isClosing(), state.isReadyIO else {
                        continuation.resume(returning: false)
                        return
                    }
                    let (pingID, sentAtMicros) = state.keepaliveTracker.makeProbePing(at: .now)
                    let timeoutWork = DispatchWorkItem { [weak state] in
                        guard let state, let expired = state.pendingLivenessProbes.removeValue(forKey: probeID) else {
                            return
                        }
                        expired.continuation.resume(returning: false)
                    }
                    state.pendingLivenessProbes[probeID] = PendingLivenessProbe(
                        pingID: pingID,
                        requireEcho: state.peerSupportsKeepaliveEcho,
                        timeoutWork: timeoutWork,
                        continuation: continuation
                    )
                    let delayInterval = DroneRTTTracker.durationMilliseconds(boundedTimeout) / 1_000.0
                    state.ioQueue.asyncAfter(deadline: .now() + delayInterval, execute: timeoutWork)
                    let ping = DroneEnvelope(
                        kind: .heartbeat,
                        body: .keepalive(.ping(id: pingID, sentAtMicros: sentAtMicros))
                    )
                    self.sendEnvelopeOnIOQueue(ping, state: state)
                }
            }
        } onCancel: {
            state.ioQueue.async { [weak state] in
                guard let state, let cancelled = state.pendingLivenessProbes.removeValue(forKey: probeID) else {
                    return
                }
                cancelled.timeoutWork.cancel()
                cancelled.continuation.resume(returning: false)
            }
        }
    }

    func handleFailedListenerLocked(_ failedListener: NWListener) {
        failedListener.stateUpdateHandler = nil
        failedListener.newConnectionHandler = nil
        failedListener.cancel()
        if listener === failedListener {
            listener = nil
        }
        emit(.failed(id: nil, failure: .disconnected))
        scheduleListenerRestartLocked()
    }

    func scheduleListenerRestartLocked() {
        guard running, listener == nil, let config = listenerLifecycle.config else { return }
        listenerLifecycle.restartWorkItem?.cancel()
        let delay = listenerBackoff.delay(forAttempt: listenerLifecycle.restartAttempt)
        listenerLifecycle.restartAttempt += 1
        listenerLifecycle.restartCount += 1
        let delaySeconds = DroneRTTTracker.durationMilliseconds(delay) / 1_000.0
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.listener == nil else { return }
            self.listenerLifecycle.restartWorkItem = nil
            self.startListenerLocked(
                port: config.port,
                fallbackToEphemeralPort: config.fallbackToEphemeralPort,
                bonjourInstanceID: config.bonjourInstanceID,
                bonjourMetadata: config.bonjourMetadata
            )
        }
        listenerLifecycle.restartWorkItem = work
        queue.asyncAfter(deadline: .now() + delaySeconds, execute: work)
    }

    func cancelListenerRestartLocked() {
        listenerLifecycle.restartWorkItem?.cancel()
        listenerLifecycle.restartWorkItem = nil
        listenerLifecycle.config = nil
        listenerLifecycle.restartAttempt = 0
    }

    func simulateListenerFailureForTesting() {
        queue.async { [weak self] in
            guard let self, let current = self.listener else { return }
            self.handleFailedListenerLocked(current)
        }
    }

    func listenerRestartCountForTesting() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: listenerLifecycle.restartCount)
            }
        }
    }

    /// Coalesced socket read chunk size (256 KiB), replacing dual-syscall
    /// per-frame `receivePrefix` / `receivePayload` reads.
    static let readChunkBytes = 262_144

    func send(_ envelope: DroneEnvelope, on id: DroneConnectionID, priority: DroneFramePriority? = nil) {
        guard let state = ioStatesLock.withLock({ readyStatesByID[id] }) else { return }
        state.ioQueue.async { [weak self, weak state] in
            guard let self, let state, !state.ioClosed, !state.isClosing() else { return }
            self.sendEnvelopeOnIOQueue(envelope, priority: priority, state: state)
        }
    }

    /// Cancellation-safe async send applying `.contentProcessed` backpressure to
    /// Tier 3 bulk senders above the adaptive BDP send window while keeping Tier 0/1
    /// control and interactive traffic immediately dispatchable.
    func sendAsync(
        _ envelope: DroneEnvelope,
        on id: DroneConnectionID,
        priority: DroneFramePriority? = nil
    ) async throws {
        guard let state = ioStatesLock.withLock({ readyStatesByID[id] }) else {
            throw DroneTransportFailure.disconnected
        }
        let effectivePriority = priority ?? envelope.defaultPriority
        let estimatedBytes = max(1, envelope.estimatedWireBytes)
        try await state.bulkBackpressure.waitForCapacity(
            priority: effectivePriority,
            estimatedBytes: estimatedBytes
        )
        let admittedBulk = effectivePriority == .bulkData ? estimatedBytes : 0
        guard !state.isClosing() else {
            if admittedBulk > 0 { state.bulkBackpressure.releaseAdmittedWithoutEnqueue(admittedBulk) }
            throw DroneTransportFailure.disconnected
        }
        state.ioQueue.async { [weak self, weak state] in
            guard let self, let state else { return }
            self.sendEnvelopeOnIOQueue(
                envelope,
                priority: effectivePriority,
                admittedBulkBytes: admittedBulk,
                state: state
            )
        }
    }

    func setReadPaused(_ paused: Bool, for id: DroneConnectionID) {
        guard let state = ioStatesLock.withLock({ readyStatesByID[id] }) else { return }
        let changed = state.setReadPaused(paused)
        if !paused && changed {
            state.ioQueue.async { [weak self, weak state] in
                guard let self, let state else { return }
                self.resumeReadingAfterBackpressureOnIOQueue(state)
            }
        }
    }

    func recommendedBulkChunkBytes(for id: DroneConnectionID) -> Int {
        guard let state = ioStatesLock.withLock({ readyStatesByID[id] }) else {
            return DroneLimits.maxPipeInputBytes
        }
        return state.recommendedBulkChunkBytes()
    }

    func recordPassiveRTT(
        _ rttSeconds: Double,
        throughputBytesPerSec: Double? = nil,
        for id: DroneConnectionID
    ) {
        guard let state = ioStatesLock.withLock({ readyStatesByID[id] }) else { return }
        state.ioQueue.async { [weak state] in
            guard let state, !state.ioClosed, !state.isClosing() else { return }
            let now = ProcessInfo.processInfo.systemUptime
            state.sendScheduler.updateLinkMetrics(
                rttSeconds: rttSeconds,
                throughputBytesPerSec: throughputBytesPerSec
            )
            state.setRecommendedBulkChunkBytes(state.sendScheduler.recommendedBulkChunkBytes(at: now))
            state.bulkBackpressure.update(
                outstandingBulkBytes: state.sendScheduler.outstandingBulkBytes,
                sendWindowBytes: state.sendScheduler.sendWindowBytes
            )
        }
    }

    /// `StreamDecoder` buffer ceiling allowing an in-flight max-size frame plus
    /// one full 256 KiB coalesced read chunk and its 4-byte wire header.
    static let streamDecoderMaxBufferedBytes =
        DroneLimits.maxFrameBytes + readChunkBytes + DroneWire.headerSize

    /// Starts coalesced 256 KiB streaming reads on `state.ioQueue`.
    func startCoalescedReceiveOnIOQueue(_ state: ConnectionState, connection: NWConnection) {
        guard !state.ioClosed, !state.isClosing(), state.ioConnection === connection else { return }
        receiveChunkOnIOQueue(state, connection: connection)
    }

    func receiveChunkOnIOQueue(_ state: ConnectionState, connection: NWConnection) {
        guard !state.ioClosed,
              !state.isClosing(),
              state.ioConnection === connection,
              !state.awaitingPreAuthDispatch,
              !state.isReadPaused(),
              !state.receiveInFlightOnIOQueue
        else { return }

        state.receiveInFlightOnIOQueue = true
        connection.receive(
            minimumIncompleteLength: 1,
            maximumLength: Self.readChunkBytes
        ) { [weak self, weak state, weak connection] content, _, isComplete, error in
            guard let self, let state, let connection,
                  !state.ioClosed, !state.isClosing(), state.ioConnection === connection
            else { return }
            state.receiveInFlightOnIOQueue = false

            if let content, !content.isEmpty {
                switch state.streamDecoder.enqueue(content) {
                case .success:
                    break
                case .failure:
                    self.abortFromIOQueue(state, failure: .protocolViolation)
                    return
                }
            }

            if error != nil {
                state.receivedEOFOnIOQueue = true
                self.drainDecoderOnIOQueue(state, connection: connection, closeOnError: true)
                return
            }

            if isComplete || content == nil || content?.isEmpty == true {
                state.receivedEOFOnIOQueue = true
            }

            self.drainDecoderOnIOQueue(state, connection: connection, closeOnError: false)
        }
    }

    func resumeReadingOnIOQueue(_ state: ConnectionState) {
        guard !state.ioClosed, !state.isClosing(), let connection = state.ioConnection else { return }
        state.awaitingPreAuthDispatch = false
        drainDecoderOnIOQueue(state, connection: connection, closeOnError: false)
    }

    func resumeReadingAfterBackpressureOnIOQueue(_ state: ConnectionState) {
        guard !state.ioClosed, !state.isClosing(), !state.isReadPaused(),
              let connection = state.ioConnection
        else { return }
        drainDecoderOnIOQueue(state, connection: connection, closeOnError: false)
    }

    func drainDecoderOnIOQueue(
        _ state: ConnectionState,
        connection: NWConnection,
        closeOnError: Bool
    ) {
        while !state.ioClosed,
              !state.isClosing(),
              state.ioConnection === connection,
              !state.isReadPaused() {
            if state.isReadyIO {
                switch state.streamDecoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes) {
                case .success(let record?):
                    let envelope: DroneEnvelope
                    switch openInboundRecordOnIOQueue(record, state: state, connection: connection) {
                    case .success(let decoded?):
                        envelope = decoded
                    case .success(nil):
                        continue
                    case .failure(let failure):
                        abortFromIOQueue(state, failure: failure)
                        return
                    }
                    guard let peerID = state.readyPeerID else {
                        abortFromIOQueue(state, failure: .authentication)
                        return
                    }
                    let now = ContinuousClock.now
                    state.keepaliveTracker.markInboundFrame(at: now)
                    if envelope.defaultPriority == .interactive {
                        let uptime = ProcessInfo.processInfo.systemUptime
                        state.sendScheduler.noteInteractiveActivity(at: uptime)
                        state.setRecommendedBulkChunkBytes(
                            state.sendScheduler.recommendedBulkChunkBytes(at: uptime)
                        )
                    }
                    if envelope.kind == .heartbeat, case .keepalive(let keepalive) = envelope.body {
                        if let pingID = keepalive.pingID {
                            let pong = DroneEnvelope(
                                kind: .heartbeat,
                                body: .keepalive(.pong(echoID: pingID, echoSentAtMicros: keepalive.sentAtMicros))
                            )
                            sendEnvelopeOnIOQueue(pong, priority: .criticalControl, state: state)
                        }
                        if let echoID = keepalive.echoID {
                            if let sample = state.keepaliveTracker.rttTracker.recordEchoReceived(echoID: echoID, at: now) {
                                let uptime = ProcessInfo.processInfo.systemUptime
                                state.sendScheduler.updateLinkMetrics(
                                    rttSeconds: sample.lastRTTMs / 1_000.0,
                                    throughputBytesPerSec: nil
                                )
                                state.setRecommendedBulkChunkBytes(
                                    state.sendScheduler.recommendedBulkChunkBytes(at: uptime)
                                )
                                state.bulkBackpressure.update(
                                    outstandingBulkBytes: state.sendScheduler.outstandingBulkBytes,
                                    sendWindowBytes: state.sendScheduler.sendWindowBytes
                                )
                                onRTTUpdate?(state.id, peerID, sample)
                            }
                            resolveLivenessProbesOnIOQueue(state, matchedEchoID: echoID)
                        } else {
                            resolveLivenessProbesOnIOQueue(state, matchedEchoID: nil)
                        }
                        if keepalive.closing == true, !state.isClosing() {
                            emit(.envelope(id: state.id, peerID: peerID, envelope: envelope))
                        }
                    } else {
                        resolveLivenessProbesOnIOQueue(state, matchedEchoID: nil)
                        if !state.isClosing() {
                            emit(.envelope(id: state.id, peerID: peerID, envelope: envelope))
                        }
                    }
                case .success(nil):
                    if closeOnError || state.receivedEOFOnIOQueue {
                        abortFromIOQueue(state, failure: .disconnected)
                    } else {
                        receiveChunkOnIOQueue(state, connection: connection)
                    }
                    return
                case .failure:
                    abortFromIOQueue(state, failure: .protocolViolation)
                    return
                }
            } else {
                switch state.streamDecoder.nextRecord(maxFrameLength: DroneLimits.maxHandshakeBytes) {
                case .success(let record?):
                    state.awaitingPreAuthDispatch = true
                    dispatchPreAuthRecordToControlQueue(record, state: state)
                    return
                case .success(nil):
                    if closeOnError || state.receivedEOFOnIOQueue {
                        abortFromIOQueue(state, failure: .disconnected)
                    } else {
                        receiveChunkOnIOQueue(state, connection: connection)
                    }
                    return
                case .failure:
                    abortFromIOQueue(state, failure: .protocolViolation)
                    return
                }
            }
        }
    }

    func resolveLivenessProbesOnIOQueue(_ state: ConnectionState, matchedEchoID: UInt64?) {
        guard !state.pendingLivenessProbes.isEmpty else { return }
        let satisfiedIDs = state.pendingLivenessProbes.compactMap { probeID, probe -> UUID? in
            if let matchedEchoID, probe.pingID == matchedEchoID { return probeID }
            return probe.requireEcho ? nil : probeID
        }
        for probeID in satisfiedIDs {
            if let resolved = state.pendingLivenessProbes.removeValue(forKey: probeID) {
                resolved.timeoutWork.cancel()
                resolved.continuation.resume(returning: true)
            }
        }
    }

    /// Enqueues an envelope into the pre-seal 4-tier priority scheduler and pumps
    /// ready frames through `DroneSecureChannel.sealFramed` (assigning monotonic
    /// AEAD `outboundCounter` strictly at wire-dequeue time) and `NWConnection.send`
    /// with `.contentProcessed` in-flight byte pacing.
    func sendEnvelopeOnIOQueue(
        _ envelope: DroneEnvelope,
        priority: DroneFramePriority? = nil,
        admittedBulkBytes: Int = 0,
        state: ConnectionState
    ) {
        guard !state.ioClosed, !state.isClosing(), state.isReadyIO else {
            if admittedBulkBytes > 0 {
                state.bulkBackpressure.releaseAdmittedWithoutEnqueue(admittedBulkBytes)
            }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        state.sendScheduler.enqueue(envelope, priority: priority, now: now)
        pumpSendQueueOnIOQueue(state, now: now, releaseAdmittedBulkBytes: admittedBulkBytes)
    }

    func pumpSendQueueOnIOQueue(
        _ state: ConnectionState,
        now: Double = ProcessInfo.processInfo.systemUptime,
        releaseAdmittedBulkBytes: Int = 0
    ) {
        guard !state.ioClosed, !state.isClosing(), state.isReadyIO,
              let connection = state.ioConnection
        else {
            if releaseAdmittedBulkBytes > 0 {
                state.bulkBackpressure.releaseAdmittedWithoutEnqueue(releaseAdmittedBulkBytes)
            }
            return
        }
        while !state.ioClosed,
              !state.isClosing(),
              state.isReadyIO,
              state.ioConnection === connection,
              let item = state.sendScheduler.dequeueNextReadyToSend(now: now) {
            guard sendKeyUpdateIfNeededOnIOQueue(state, connection: connection, now: now) else {
                return
            }
            do {
                guard let framed = try state.channel?.sealFramed(item.envelope, now: now) else {
                    throw DroneProtocolError.unauthorized
                }
                let framedBytes = framed.count
                let itemPriority = item.priority
                let sendNow = ContinuousClock.now
                if item.envelope.kind == .heartbeat, case .heartbeat = item.envelope.body {
                    state.keepaliveTracker.markMachineStatusSent(at: sendNow)
                }
                state.keepaliveTracker.markOutboundEnqueued(at: sendNow)
                state.sendScheduler.didSubmitToWire(framedBytes: framedBytes, priority: itemPriority)
                connection.send(content: framed, completion: .contentProcessed {
                    [weak self, weak state, weak connection] error in
                    guard let self, let state, let connection,
                          !state.ioClosed, !state.isClosing(),
                          state.ioConnection === connection
                    else { return }
                    if error != nil {
                        self.abortFromIOQueue(state, failure: .disconnected)
                        return
                    }
                    state.keepaliveTracker.markOutboundProcessed(at: .now)
                    state.sendScheduler.didCompleteWireSend(
                        framedBytes: framedBytes,
                        priority: itemPriority
                    )
                    self.pumpSendQueueOnIOQueue(state, now: ProcessInfo.processInfo.systemUptime)
                })
            } catch {
                abortFromIOQueue(state, failure: .protocolViolation)
                return
            }
        }
        state.setRecommendedBulkChunkBytes(state.sendScheduler.recommendedBulkChunkBytes(at: now))
        state.bulkBackpressure.update(
            outstandingBulkBytes: state.sendScheduler.outstandingBulkBytes,
            sendWindowBytes: state.sendScheduler.sendWindowBytes,
            releaseAdmittedBulkBytes: releaseAdmittedBulkBytes
        )
    }

    /// Sends a pre-auth pairing/handshake record via `NWConnection.batch`
    /// scatter-gather without copying `record` for the 4-byte length prefix.
    func writePreAuthRecordOnIOQueue(_ record: Data, state: ConnectionState) {
        guard !state.ioClosed, !state.isClosing(), let connection = state.ioConnection else { return }
        guard !record.isEmpty, record.count <= DroneLimits.maxFrameBytes,
              let length = UInt32(exactly: record.count)
        else {
            abortFromIOQueue(state, failure: .protocolViolation)
            return
        }
        var prefixBE = length.bigEndian
        let header = withUnsafeBytes(of: &prefixBE) { Data($0) }
        connection.batch {
            connection.send(content: header, completion: .contentProcessed { _ in })
            connection.send(content: record, completion: .contentProcessed {
                [weak self, weak state, weak connection] error in
                guard let self, let state, let connection,
                      error != nil, !state.ioClosed, !state.isClosing(),
                      state.ioConnection === connection
                else { return }
                self.abortFromIOQueue(state, failure: .disconnected)
            })
        }
    }

    func startHeartbeatOnIOQueue(_ state: ConnectionState) {
        state.heartbeat?.cancel()
        let tickSeconds = min(
            max(DroneRTTTracker.durationMilliseconds(keepaliveInterval) / 2_000.0, 0.02),
            1.0
        )
        let timer = DispatchSource.makeTimerSource(queue: state.ioQueue)
        timer.schedule(
            deadline: .now() + tickSeconds,
            repeating: tickSeconds
        )
        timer.setEventHandler { [weak self, weak state] in
            guard let self, let state, !state.ioClosed, !state.isClosing() else { return }
            if let connection = state.ioConnection {
                guard self.sendKeyUpdateIfNeededOnIOQueue(state, connection: connection) else {
                    return
                }
            }
            let statusProvider = self.currentMachineStatusProvider()
            let action = state.keepaliveTracker.evaluateTick(
                now: .now,
                hasMachineStatusProvider: statusProvider != nil
            )
            switch action {
            case .none:
                break
            case .sendPing(let pingID, let sentAtMicros):
                let ping = DroneEnvelope(
                    kind: .heartbeat,
                    body: .keepalive(.ping(id: pingID, sentAtMicros: sentAtMicros))
                )
                self.sendEnvelopeOnIOQueue(ping, state: state)
            case .sendMachineStatus:
                if let body = statusProvider?() {
                    self.sendEnvelopeOnIOQueue(
                        DroneEnvelope(kind: .heartbeat, body: .heartbeat(body)),
                        state: state
                    )
                }
            case .timedOut:
                self.abortFromIOQueue(state, failure: .disconnected)
            }
        }
        state.heartbeat = timer
        timer.resume()
    }

    static func allowsPeerToPeerFallback(for endpoint: NWEndpoint) -> Bool {
        DroneTransportPolicy.allowsPeerToPeerFallback(for: endpoint)
    }

    static func shouldSkipPeerToPeerFallback(for error: NWError) -> Bool {
        DroneTransportPolicy.shouldSkipPeerToPeerFallback(for: error)
    }

    static func isUnreachableWaitingError(_ error: NWError) -> Bool {
        DroneTransportPolicy.isUnreachableWaitingError(error)
    }

    static func isTimeoutError(_ error: NWError) -> Bool {
        DroneTransportPolicy.isTimeoutError(error)
    }

    static func isPortConflictError(_ error: NWError) -> Bool {
        DroneTransportPolicy.isPortConflictError(error)
    }

    static func initialConnectStage(for endpoint: NWEndpoint) -> DroneConnectStage {
        DroneTransportPolicy.initialConnectStage(for: endpoint)
    }

    static func connectStage(for error: NWError, current: DroneConnectStage) -> DroneConnectStage {
        DroneTransportPolicy.connectStage(for: error, current: current)
    }

    static func makeTCPParameters(
        peerToPeer: Bool = true,
        connectTimeout: TimeInterval = DroneLANTransport.defaultConnectTimeout,
        allowLocalEndpointReuse: Bool = false
    ) -> NWParameters {
        DroneTransportPolicy.makeTCPParameters(
            peerToPeer: peerToPeer,
            connectTimeout: connectTimeout,
            allowLocalEndpointReuse: allowLocalEndpointReuse
        )
    }

    func startListenerLocked(
        port: UInt16,
        fallbackToEphemeralPort: Bool,
        bonjourInstanceID: String?,
        bonjourMetadata: DroneBonjourMetadata
    ) {
        do {
            let params = Self.makeTCPParameters(
                peerToPeer: true,
                connectTimeout: connectTimeout,
                allowLocalEndpointReuse: true
            )
            let listener = try NWListener(using: params, on: .init(integerLiteral: port))
            activeBonjourMetadata = bonjourMetadata
            if let bonjourInstanceID {
                activeBonjourInstanceID = bonjourInstanceID
                let initialMetadata = bonjourMetadata.withBoundPort(port > 0 ? port : bonjourMetadata.boundPort)
                listener.service = NWListener.Service(
                    name: bonjourInstanceID,
                    type: Self.serviceType,
                    txtRecord: NWTXTRecord(initialMetadata.txtDictionary())
                )
            } else {
                activeBonjourInstanceID = nil
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, self.listener === listener else { return }
                switch state {
                case .ready:
                    self.listenerLifecycle.restartAttempt = 0
                    self.listenerLifecycle.restartWorkItem?.cancel()
                    self.listenerLifecycle.restartWorkItem = nil
                    if let boundPort = listener.port?.rawValue {
                        self.activeListeningPort = boundPort
                        if let instanceID = self.activeBonjourInstanceID {
                            let metadataWithPort = self.activeBonjourMetadata.withBoundPort(boundPort)
                            listener.service = NWListener.Service(
                                name: instanceID,
                                type: Self.serviceType,
                                txtRecord: NWTXTRecord(metadataWithPort.txtDictionary())
                            )
                        }
                        self.emit(.listening(port: boundPort))
                    }
                case .failed(let error):
                    if fallbackToEphemeralPort, port != 0, Self.isPortConflictError(error) {
                        listener.stateUpdateHandler = nil
                        listener.newConnectionHandler = nil
                        listener.cancel()
                        self.listener = nil
                        self.listenerLifecycle.config = ListenerConfig(
                            port: 0,
                            fallbackToEphemeralPort: false,
                            bonjourInstanceID: bonjourInstanceID,
                            bonjourMetadata: bonjourMetadata
                        )
                        self.startListenerLocked(
                            port: 0,
                            fallbackToEphemeralPort: false,
                            bonjourInstanceID: bonjourInstanceID,
                            bonjourMetadata: bonjourMetadata
                        )
                        return
                    }
                    self.handleFailedListenerLocked(listener)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.adopt(connection) }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            if fallbackToEphemeralPort, port != 0 {
                listenerLifecycle.config = ListenerConfig(
                    port: 0,
                    fallbackToEphemeralPort: false,
                    bonjourInstanceID: bonjourInstanceID,
                    bonjourMetadata: bonjourMetadata
                )
                startListenerLocked(
                    port: 0, fallbackToEphemeralPort: false,
                    bonjourInstanceID: bonjourInstanceID, bonjourMetadata: bonjourMetadata
                )
                return
            }
            emit(.failed(id: nil, failure: .disconnected))
            scheduleListenerRestartLocked()
        }
    }

    func installPathHandlersLocked(for state: ConnectionState) {
        let activeConnection = state.connection
        activeConnection.pathUpdateHandler = { [weak self, weak state, weak activeConnection] path in
            self?.queue.async { [weak self, weak state, weak activeConnection] in
                guard let self, let state, let activeConnection,
                      !state.closed, state.connection === activeConnection
                else { return }
                self.captureRouteSnapshotLocked(from: path, for: state)
            }
        }
        activeConnection.viabilityUpdateHandler = { [weak self, weak state, weak activeConnection] isViable in
            self?.queue.async { [weak self, weak state, weak activeConnection] in
                guard let self, let state, let activeConnection,
                      !state.closed, state.connection === activeConnection,
                      case .ready = state.phase
                else { return }
                self.onViabilityChanged?(state.id, state.peerID, isViable)
                self.emit(.viabilityChanged(id: state.id, peerID: state.peerID, isViable: isViable))
            }
        }
        activeConnection.betterPathUpdateHandler = { [weak self, weak state, weak activeConnection] hasBetterPath in
            self?.queue.async { [weak self, weak state, weak activeConnection] in
                guard let self, let state, let activeConnection,
                      !state.closed, state.connection === activeConnection,
                      hasBetterPath, case .ready = state.phase
                else { return }
                self.onBetterPathAvailable?(state.id, state.peerID)
                self.emit(.betterPathAvailable(id: state.id, peerID: state.peerID))
            }
        }
        if let currentPath = activeConnection.currentPath {
            captureRouteSnapshotLocked(from: currentPath, for: state)
        }
    }

    func captureRouteSnapshotLocked(from path: NWPath, for state: ConnectionState) {
        let (snapshot, remoteIP) = DroneTransportRouteSnapshot.from(
            path: path, fallbackEndpoint: state.endpoint, usedPeerToPeer: state.usedPeerToPeer
        )
        publishRouteSnapshotLocked(snapshot, for: state)
        guard let remoteIP, let provider = tailscaleHintProvider,
              DroneTailscalePathProbe.isOverlayCandidateIP(remoteIP),
              snapshot.interfaceType == .other || snapshot.interfaceName?.hasPrefix("utun") == true
        else { return }
        let connectionID = state.id
        Self.tailscaleProbeQueue.async { [weak self, weak state] in
            guard let hint = provider(remoteIP) else { return }
            self?.queue.async { [weak self, weak state] in
                guard let self, let state, !state.closed, state.id == connectionID else { return }
                let latest = self.diagnosticsLock.withLock { self.routeSnapshotsByID[connectionID] } ?? snapshot
                self.publishRouteSnapshotLocked(latest.withTailscalePathHint(hint), for: state)
            }
        }
    }

    func publishRouteSnapshotLocked(_ snapshot: DroneTransportRouteSnapshot, for state: ConnectionState) {
        diagnosticsLock.withLock { routeSnapshotsByID[state.id] = snapshot }
        state.ioQueue.async { [weak state] in
            guard let state, !state.ioClosed, !state.isClosing() else { return }
            state.sendScheduler.updateRoute(snapshot)
            state.setRecommendedBulkChunkBytes(
                state.sendScheduler.recommendedBulkChunkBytes(at: ProcessInfo.processInfo.systemUptime)
            )
            state.bulkBackpressure.update(
                outstandingBulkBytes: state.sendScheduler.outstandingBulkBytes,
                sendWindowBytes: state.sendScheduler.sendWindowBytes
            )
        }
        onRouteUpdate?(state.id, state.peerID, snapshot)
    }

    static func isValidBonjourInstance(_ value: String) -> Bool {
        (16 ... 64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0)
                || (97 ... 122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}

private final class GracefulDisconnectOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    private var fallback: DispatchWorkItem?

    func attachFallback(_ item: DispatchWorkItem) {
        let shouldCancel: Bool = lock.withLock {
            if claimed { return true }
            fallback = item
            return false
        }
        if shouldCancel {
            item.cancel()
        }
    }

    func claim() -> Bool {
        let (won, item): (Bool, DispatchWorkItem?) = lock.withLock {
            guard !claimed else { return (false, nil) }
            claimed = true
            defer { fallback = nil }
            return (true, fallback)
        }
        item?.cancel()
        return won
    }
}
