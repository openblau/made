import Foundation

/// Four strict outbound priority tiers (`mux.v1`) evaluated strictly ahead of
/// `DroneSecureChannel.seal` so AEAD `outboundCounter` values remain monotonic
/// in TCP wire order while interactive and control traffic bypass bulk data.
enum DroneFramePriority: Int, Comparable, CaseIterable, Sendable {
    /// Keepalives/heartbeats, `.cancel`, `.close`, `.toolCancel`, `.windowUpdate`,
    /// `.error`, and lease revocation. Always credit-exempt and never blocked by
    /// bulk backpressure or per-stream data queues.
    case criticalControl = 0
    /// Interactive PTY `.input` (without offset), PTY `.output`, `.resize`,
    /// `.attach`, `.reconnect`, `.detach`, `.fastCommand`, `.resync`.
    case interactive = 1
    /// RPC requests/replies and events: `.create`, `.ack`, `.acknowledge`,
    /// tool control/completions, `.activity`, `.workingDirectory`, `.harvestReady`,
    /// `.toolSyncChunkAck`, `.benchmarkAck`.
    case rpcEvents = 2
    /// Bulk data: pipe `.input` (with offset), pipe `.output`, `.toolSync`,
    /// `.toolReadResult`, `.toolOutput`, `.benchmarkProbe`.
    case bulkData = 3

    static func < (lhs: DroneFramePriority, rhs: DroneFramePriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Logical stream key used to preserve strict FIFO ordering within each
/// `(sessionID)` or `(requestID)` stream while allowing higher-priority tiers
/// and sibling streams to preempt queued bulk transfers.
enum DroneStreamKey: Hashable, Sendable {
    case connection
    case session(DroneSessionID)
    case request(UUID)
}

/// Flow-control credit scope carried by `.windowUpdate` frames under `flow.v1`.
enum DroneFlowStreamScope: UInt8, Codable, Equatable, Hashable, Sendable {
    case connection = 0
    case sessionOutput = 1
    case pipeInput = 2
    case toolOutput = 3
}

/// Credit replenishment frame (`flow.v1`) granting connection-level or per-stream
/// byte credits across PTY, pipe, and `toolOutput` streams.
struct DroneWindowUpdateBody: Codable, Equatable, Sendable {
    static let maxCreditIncrement: UInt32 = 16 * 1_024 * 1_024

    let scope: DroneFlowStreamScope
    let creditBytes: UInt32
    /// Cumulative consumed-through stdin byte offset for `.pipeInput` credits,
    /// decoupling remote child stdin drain from wire delivery `.ack` RTT.
    let consumedOffset: UInt64?

    private enum CodingKeys: String, CodingKey {
        case scope
        case creditBytes = "credit_bytes"
        case consumedOffset = "consumed_offset"
    }

    init(
        scope: DroneFlowStreamScope,
        creditBytes: UInt32,
        consumedOffset: UInt64? = nil
    ) {
        self.scope = scope
        self.creditBytes = creditBytes
        self.consumedOffset = consumedOffset
    }
}

extension DroneEnvelope {
    /// Default priority tier for this envelope. Callers such as `DronePipeEngine`
    /// may explicitly override `.output` to `.bulkData` for pipe streams.
    var defaultPriority: DroneFramePriority {
        switch kind {
        case .heartbeat, .cancel, .close, .toolCancel, .windowUpdate, .error,
             .revokeLease, .leaseRevoked:
            return .criticalControl

        case .input:
            if case .input(let body) = body, body.offset != nil {
                return .bulkData
            }
            return .interactive

        case .output, .resize, .attach, .attached, .reconnect, .reconnected,
             .detach, .detached, .fastCommand, .resync, .cancelled, .closed:
            return .interactive

        case .toolSync, .toolReadResult, .toolOutput, .benchmarkProbe:
            return .bulkData

        case .create, .created, .ack, .acknowledge, .activity, .activityReport,
             .workingDirectory, .workingDirectoryReport, .harvestReady,
             .toolRead, .toolEdit, .toolEditResult, .toolRun, .toolDiff,
             .toolAccepted, .toolCompletion, .toolCancelled, .toolAttach,
             .toolAttached, .toolSyncChunkAck, .toolSyncResult, .benchmarkAck,
             .requestToolLease, .toolLeaseGranted, .eventSubscribe, .event:
            return .rpcEvents
        }
    }

    /// Logical FIFO ordering domain for Tiers 1–3.
    var streamKey: DroneStreamKey {
        if let sessionID { return .session(sessionID) }
        if let requestID { return .request(requestID) }
        return .connection
    }

    /// Tier 0 control frames are always exempt from data-lane credits.
    var isCreditExempt: Bool {
        defaultPriority == .criticalControl
    }

    func validateWindowUpdate() throws {
        guard kind == .windowUpdate,
              lease == nil,
              idempotencyKey == nil,
              case .windowUpdate(let body) = body,
              body.creditBytes > 0,
              body.creditBytes <= DroneWindowUpdateBody.maxCreditIncrement
        else { throw DroneProtocolError.malformedMessage }
        switch body.scope {
        case .connection:
            guard sessionID == nil, requestID == nil, body.consumedOffset == nil else {
                throw DroneProtocolError.malformedMessage
            }
        case .sessionOutput:
            guard sessionID != nil, requestID == nil, body.consumedOffset == nil else {
                throw DroneProtocolError.malformedMessage
            }
        case .pipeInput:
            guard sessionID != nil, requestID == nil else {
                throw DroneProtocolError.malformedMessage
            }
        case .toolOutput:
            guard requestID != nil, sessionID == nil, body.consumedOffset == nil else {
                throw DroneProtocolError.malformedMessage
            }
        }
    }

    /// Fast O(1) estimate of wire bytes for scheduling and receive ring accounting.
    var estimatedWireBytes: Int {
        let payloadBytes: Int = switch body {
        case .empty: 0
        case .input(let value): value.data.count
        case .output(let value): value.data.count
        case .toolOutput(let value): value.data.count
        case .toolReadResult(let value): value.data.count
        case .toolEdit(let value): value.oldData.count + value.newData.count + value.path.utf8.count
        case .toolSync(let value): value.bundle.count
        case .benchmarkProbe(let value): value.payload.count
        case .fastCommand(let value): value.command.utf8.count
        case .workingDirectoryReport(let value): value.path.utf8.count
        case .activityReport(let value): value.command.utf8.count
        case .error(let value): value.code.utf8.count
        case .heartbeat(let value): value.activeJobId?.utf8.count ?? 0
        case .keepalive, .windowUpdate, .attach, .resize, .benchmarkAck, .toolSyncChunkAck,
             .toolSyncResult, .toolEditResult, .toolRead, .toolRun, .toolDiff,
             .toolCompletion, .toolAttach, .toolAttached, .toolCancel,
             .create, .harvestReady, .requestToolLease, .toolLeaseGranted, .revokeLease,
             .eventSubscribe, .event:
            64
        }
        return payloadBytes + 128
    }
}

/// O(1) amortized FIFO ring queue backed by power-of-two circular storage.
struct DroneRingQueue<Element> {
    private var storage: [Element?] = []
    private var head = 0
    private var elementCount = 0

    var count: Int { elementCount }
    var isEmpty: Bool { elementCount == 0 }

    var first: Element? {
        guard !isEmpty else { return nil }
        return storage[head]
    }

    mutating func append(_ element: Element) {
        if elementCount == storage.count {
            let newCapacity = max(8, storage.count * 2)
            var grown = [Element?](repeating: nil, count: newCapacity)
            if !isEmpty {
                let mask = storage.count - 1
                for offset in 0 ..< elementCount {
                    grown[offset] = storage[(head + offset) & mask]
                }
            }
            storage = grown
            head = 0
        }
        let mask = storage.count - 1
        storage[(head + elementCount) & mask] = element
        elementCount += 1
    }

    mutating func removeFirst() -> Element? {
        guard !isEmpty else { return nil }
        let mask = storage.count - 1
        let item = storage[head]
        storage[head] = nil
        head = (head + 1) & mask
        elementCount -= 1
        if isEmpty, storage.count > 256 {
            storage.removeAll(keepingCapacity: false)
            head = 0
        }
        return item
    }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: false)
        head = 0
        elementCount = 0
    }
}

extension DroneRingQueue: Sendable where Element: Sendable {}

/// Pre-seal 4-tier priority scheduler and `.contentProcessed` wire-pacing engine
/// owned exclusively on each connection's serial `ioQueue`.
///
/// Guarantees:
/// - Strict 4-tier priority preemption (Tier 0 > Tier 1 > Tier 2 > Tier 3).
/// - Tier 0 control frames always bypass per-stream queues and bulk send pacing.
/// - Strict FIFO ordering within every logical `(sessionID/requestID)` stream
///   for Tiers 1–3 (e.g., `.toolCompletion` never overtakes queued `.toolOutput`).
/// - Fair round-robin across sibling streams within the same priority tier.
/// - Adaptive BDP send-window (`256 KiB ... 8 MiB`) and interactive-aware
///   socket pacing / bulk chunk quantum step-down (`64–128 KiB` on tailnet/remote
///   vs `512 KiB` on local whenever Tier 1 interactive I/O was active within 2s).
struct DronePrioritySendScheduler: Sendable {
    static let minSendWindowBytes = 256 * 1_024
    static let maxSendWindowBytes = 8 * 1_048_576
    static let defaultLocalSendWindowBytes = 2 * 1_048_576
    static let defaultRemoteSendWindowBytes = 512 * 1_024
    static let interactiveActivityWindowSeconds: Double = 2.0

    struct ScheduledItem: Sendable {
        let envelope: DroneEnvelope
        let priority: DroneFramePriority
        let estimatedBytes: Int
        let enqueuedAt: Double
    }

    private enum ReadyEntry: Sendable {
        case unkeyed(ScheduledItem)
        case stream(DroneStreamKey)
    }

    var muxEnabled: Bool
    private var tier0Queue = DroneRingQueue<ScheduledItem>()
    private var tier1Ready = DroneRingQueue<ReadyEntry>()
    private var tier2Ready = DroneRingQueue<ReadyEntry>()
    private var tier3Ready = DroneRingQueue<ReadyEntry>()
    private var streamQueues: [DroneStreamKey: DroneRingQueue<ScheduledItem>] = [:]
    private var legacyFIFO = DroneRingQueue<ScheduledItem>()

    private(set) var queuedCount = 0
    private(set) var queuedBytes = 0
    private(set) var queuedBulkBytes = 0
    private(set) var inFlightWireBytes = 0
    private(set) var inFlightWireFrames = 0
    private(set) var inFlightBulkBytes = 0
    private(set) var sendWindowBytes: Int
    private(set) var lastInteractiveActivityUptime: Double = -.infinity
    private(set) var observedRTTSeconds: Double?
    private(set) var observedThroughputBytesPerSec: Double?
    private(set) var routeSnapshot: DroneTransportRouteSnapshot?

    init(
        muxEnabled: Bool = true,
        initialSendWindowBytes: Int = DronePrioritySendScheduler.defaultLocalSendWindowBytes
    ) {
        self.muxEnabled = muxEnabled
        self.sendWindowBytes = Self.clampWindow(initialSendWindowBytes)
    }

    var outstandingBulkBytes: Int {
        queuedBulkBytes + inFlightBulkBytes
    }

    var isBulkWindowSaturated: Bool {
        outstandingBulkBytes >= sendWindowBytes
    }

    /// Inferred coarse link class from observed RTT/throughput and live `NWPath` route snapshot.
    var inferredLinkClass: DroneLinkClass {
        if let rtt = observedRTTSeconds {
            let rttMs = rtt * 1_000.0
            if let bps = observedThroughputBytesPerSec {
                return DroneLinkClassifier.classify(
                    latencyMs: rttMs,
                    throughputMbps: (bps * 8.0) / 1_000_000.0
                )
            }
            if rttMs >= DroneLinkClassifier.localLatencyCeilingMs {
                return rttMs <= DroneLinkClassifier.tailnetLatencyCeilingMs ? .tailnet : .remote
            }
        }
        if let route = routeSnapshot {
            if route.tailscalePathHint?.kind == .derp || route.isConstrained || route.isExpensive {
                return .remote
            }
            if route.tailscalePathHint != nil
                || route.interfaceType == .other
                || route.interfaceName?.hasPrefix("utun") == true {
                return .tailnet
            }
            if route.interfaceType == .loopback
                || route.interfaceType == .wiredEthernet
                || (route.interfaceType == .wifi && !route.usedPeerToPeer) {
                return .local
            }
            if route.interfaceType == .cellular {
                return .remote
            }
        }
        return .local
    }

    /// Records interactive Tier 1 activity (sent or received) so bulk pacing and
    /// chunk quanta step down for the next 2 seconds on non-local links.
    mutating func noteInteractiveActivity(at now: Double) {
        if now.isFinite, now > lastInteractiveActivityUptime {
            lastInteractiveActivityUptime = now
        }
    }

    func isInteractiveActive(at now: Double) -> Bool {
        now.isFinite && lastInteractiveActivityUptime.isFinite
            && (now - lastInteractiveActivityUptime) <= Self.interactiveActivityWindowSeconds
    }

    /// Updates route snapshot and adapts initial send window bounds.
    mutating func updateRoute(_ snapshot: DroneTransportRouteSnapshot) {
        routeSnapshot = snapshot
        if observedRTTSeconds == nil || observedThroughputBytesPerSec == nil {
            switch inferredLinkClass {
            case .local:
                sendWindowBytes = Self.clampWindow(max(sendWindowBytes, Self.defaultLocalSendWindowBytes))
            case .tailnet:
                sendWindowBytes = Self.clampWindow(min(sendWindowBytes, Self.defaultRemoteSendWindowBytes))
            case .remote:
                sendWindowBytes = Self.minSendWindowBytes
            }
        } else {
            recomputeAdaptiveSendWindow()
        }
    }

    /// Updates passive RTT (seconds) and/or measured throughput (bytes/sec) to
    /// adapt the BDP send window inside `[256 KiB, 8 MiB]`.
    mutating func updateLinkMetrics(rttSeconds: Double? = nil, throughputBytesPerSec: Double? = nil) {
        if let rttSeconds, rttSeconds.isFinite, rttSeconds > 0 {
            if let existing = observedRTTSeconds {
                observedRTTSeconds = 0.25 * rttSeconds + 0.75 * existing
            } else {
                observedRTTSeconds = rttSeconds
            }
        }
        if let throughputBytesPerSec, throughputBytesPerSec.isFinite, throughputBytesPerSec > 0 {
            if let existing = observedThroughputBytesPerSec {
                observedThroughputBytesPerSec = 0.25 * throughputBytesPerSec + 0.75 * existing
            } else {
                observedThroughputBytesPerSec = throughputBytesPerSec
            }
        }
        recomputeAdaptiveSendWindow()
    }

    /// Recommended bulk chunk quantum for pipes and bulk transfers.
    /// Steps down to 64–128 KiB on `.tailnet`/`.remote` whenever Tier 1 interactive
    /// I/O was active within the last 2s, while staying 512 KiB on `.local`.
    func recommendedBulkChunkBytes(at now: Double) -> Int {
        let linkClass = inferredLinkClass
        let interactive = isInteractiveActive(at: now)
        let constrained = routeSnapshot?.isConstrained == true
            || routeSnapshot?.isExpensive == true
            || routeSnapshot?.tailscalePathHint?.kind == .derp
        switch linkClass {
        case .local:
            return constrained ? 128 * 1_024 : DroneLimits.maxPipeInputBytes
        case .tailnet:
            if interactive {
                return constrained ? 64 * 1_024 : 128 * 1_024
            }
            return constrained ? 128 * 1_024 : 256 * 1_024
        case .remote:
            return interactive || constrained ? 64 * 1_024 : 128 * 1_024
        }
    }

    /// Socket-level Tier 3 bulk in-flight pacing ceiling so kernel TCP buffers
    /// never accumulate megabytes of bulk frames ahead of interactive keystrokes.
    func maxSocketInFlightBulkBytes(at now: Double) -> Int {
        let linkClass = inferredLinkClass
        let interactive = isInteractiveActive(at: now)
        let constrained = routeSnapshot?.isConstrained == true
            || routeSnapshot?.isExpensive == true
            || routeSnapshot?.tailscalePathHint?.kind == .derp
        if interactive {
            switch linkClass {
            case .local:
                return constrained ? 128 * 1_024 : 512 * 1_024
            case .tailnet, .remote:
                return 64 * 1_024
            }
        }
        switch linkClass {
        case .local:
            return min(sendWindowBytes, 2 * 1_048_576)
        case .tailnet:
            return constrained ? 128 * 1_024 : min(sendWindowBytes, 256 * 1_024)
        case .remote:
            return 128 * 1_024
        }
    }

    mutating func enqueue(
        _ envelope: DroneEnvelope,
        priority explicitPriority: DroneFramePriority? = nil,
        now: Double
    ) {
        let priority = explicitPriority ?? envelope.defaultPriority
        let estimated = envelope.estimatedWireBytes
        if priority == .interactive {
            noteInteractiveActivity(at: now)
        }
        let item = ScheduledItem(
            envelope: envelope,
            priority: priority,
            estimatedBytes: estimated,
            enqueuedAt: now
        )
        queuedCount += 1
        queuedBytes += estimated
        if priority == .bulkData {
            queuedBulkBytes += estimated
        }
        guard muxEnabled else {
            legacyFIFO.append(item)
            return
        }
        if priority == .criticalControl {
            tier0Queue.append(item)
            return
        }
        let key = envelope.streamKey
        if key == .connection {
            appendReady(.unkeyed(item), to: priority)
            return
        }
        var streamQueue = streamQueues[key] ?? DroneRingQueue<ScheduledItem>()
        let wasEmpty = streamQueue.isEmpty
        streamQueue.append(item)
        streamQueues[key] = streamQueue
        if wasEmpty {
            appendReady(.stream(key), to: priority)
        }
    }

    /// Dequeues the highest-priority frame eligible for immediate `sealFramed` +
    /// `NWConnection.send`, respecting kernel socket bulk pacing for Tier 3 while
    /// keeping Tiers 0–2 immediately dispatchable.
    mutating func dequeueNextReadyToSend(now: Double) -> ScheduledItem? {
        guard queuedCount > 0 else { return nil }
        let bulkLimit = maxSocketInFlightBulkBytes(at: now)
        let bulkAllowed = inFlightWireBytes == 0 || inFlightBulkBytes < bulkLimit

        guard muxEnabled else {
            guard let head = legacyFIFO.first else { return nil }
            if head.priority == .bulkData, !bulkAllowed { return nil }
            guard let popped = legacyFIFO.removeFirst() else { return nil }
            accountDequeue(popped)
            return popped
        }

        if let control = tier0Queue.removeFirst() {
            accountDequeue(control)
            return control
        }
        if let item = dequeueFromReadyQueue(for: .interactive) {
            accountDequeue(item)
            return item
        }
        if let item = dequeueFromReadyQueue(for: .rpcEvents) {
            accountDequeue(item)
            return item
        }
        if bulkAllowed, let item = dequeueFromReadyQueue(for: .bulkData) {
            accountDequeue(item)
            return item
        }
        return nil
    }

    mutating func didSubmitToWire(framedBytes: Int, priority: DroneFramePriority) {
        let clamped = max(0, framedBytes)
        inFlightWireBytes += clamped
        inFlightWireFrames += 1
        if priority == .bulkData {
            inFlightBulkBytes += clamped
        }
    }

    mutating func didCompleteWireSend(framedBytes: Int, priority: DroneFramePriority) {
        let clamped = max(0, framedBytes)
        inFlightWireBytes = max(0, inFlightWireBytes - clamped)
        inFlightWireFrames = max(0, inFlightWireFrames - 1)
        if priority == .bulkData {
            inFlightBulkBytes = max(0, inFlightBulkBytes - clamped)
        }
    }

    mutating func reset() {
        tier0Queue.removeAll()
        tier1Ready.removeAll()
        tier2Ready.removeAll()
        tier3Ready.removeAll()
        streamQueues.removeAll()
        legacyFIFO.removeAll()
        queuedCount = 0
        queuedBytes = 0
        queuedBulkBytes = 0
        inFlightWireBytes = 0
        inFlightWireFrames = 0
        inFlightBulkBytes = 0
    }

    private mutating func appendReady(_ entry: ReadyEntry, to priority: DroneFramePriority) {
        switch priority {
        case .criticalControl:
            if case .unkeyed(let item) = entry { tier0Queue.append(item) }
        case .interactive:
            tier1Ready.append(entry)
        case .rpcEvents:
            tier2Ready.append(entry)
        case .bulkData:
            tier3Ready.append(entry)
        }
    }

    private mutating func popReadyEntry(for priority: DroneFramePriority) -> ReadyEntry? {
        switch priority {
        case .criticalControl: nil
        case .interactive: tier1Ready.removeFirst()
        case .rpcEvents: tier2Ready.removeFirst()
        case .bulkData: tier3Ready.removeFirst()
        }
    }

    private mutating func dequeueFromReadyQueue(
        for priority: DroneFramePriority
    ) -> ScheduledItem? {
        while let entry = popReadyEntry(for: priority) {
            switch entry {
            case .unkeyed(let item):
                return item
            case .stream(let key):
                guard var streamQueue = streamQueues[key],
                      let item = streamQueue.removeFirst()
                else {
                    streamQueues.removeValue(forKey: key)
                    continue
                }
                if let next = streamQueue.first {
                    streamQueues[key] = streamQueue
                    appendReady(.stream(key), to: next.priority)
                } else {
                    streamQueues.removeValue(forKey: key)
                }
                return item
            }
        }
        return nil
    }

    private mutating func accountDequeue(_ item: ScheduledItem) {
        queuedCount = max(0, queuedCount - 1)
        queuedBytes = max(0, queuedBytes - item.estimatedBytes)
        if item.priority == .bulkData {
            queuedBulkBytes = max(0, queuedBulkBytes - item.estimatedBytes)
        }
    }

    private mutating func recomputeAdaptiveSendWindow() {
        guard let rtt = observedRTTSeconds, let bps = observedThroughputBytesPerSec else { return }
        let bdp = bps * max(rtt, 0.002) * 1.5
        if bdp.isFinite, bdp > 0 {
            sendWindowBytes = Self.clampWindow(Int(min(bdp, Double(Self.maxSendWindowBytes))))
        }
    }

    private static func clampWindow(_ value: Int) -> Int {
        min(maxSendWindowBytes, max(minSendWindowBytes, value))
    }
}

/// Lock-protected cancellation-safe async backpressure gate for Tier 3 bulk senders.
/// All locks are strictly released before resuming any `CheckedContinuation`.
final class DroneBulkBackpressureGate: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let estimatedBytes: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var schedulerOutstandingBulkBytes = 0
    private var admittedNotYetQueuedBulkBytes = 0
    private var sendWindowBytes: Int
    private var closed = false
    private var waiters: [Waiter] = []

    init(initialSendWindowBytes: Int = DronePrioritySendScheduler.defaultLocalSendWindowBytes) {
        self.sendWindowBytes = initialSendWindowBytes
    }

    var currentWaiterCount: Int {
        lock.withLock { waiters.count }
    }

    private var effectiveOutstandingBulkBytesLocked: Int {
        schedulerOutstandingBulkBytes + admittedNotYetQueuedBulkBytes
    }

    private func canAdmitLocked(estimatedBytes: Int) -> Bool {
        let current = effectiveOutstandingBulkBytesLocked
        return current == 0 || current + estimatedBytes <= sendWindowBytes
    }

    func waitForCapacity(priority: DroneFramePriority, estimatedBytes: Int) async throws {
        // Tier 0, Tier 1, and Tier 2 frames NEVER block behind Tier 3 bulk traffic.
        guard priority == .bulkData else {
            let isClosed = lock.withLock { closed }
            if isClosed { throw DroneProtocolError.disconnected }
            return
        }
        try Task.checkCancellation()
        let charge = max(1, estimatedBytes)
        let immediateError: (any Error)? = lock.withLock {
            if closed { return DroneProtocolError.disconnected }
            if canAdmitLocked(estimatedBytes: charge) {
                admittedNotYetQueuedBulkBytes += charge
                return nil
            }
            return WaitSentinel.mustWait
        }
        if immediateError == nil { return }
        if let failure = immediateError as? DroneProtocolError { throw failure }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resolution: Result<Void, any Error>? = lock.withLock {
                    if closed { return .failure(DroneProtocolError.disconnected) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if canAdmitLocked(estimatedBytes: charge) {
                        admittedNotYetQueuedBulkBytes += charge
                        return .success(())
                    }
                    waiters.append(Waiter(id: waiterID, estimatedBytes: charge, continuation: continuation))
                    return nil
                }
                if let resolution {
                    continuation.resume(with: resolution)
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func releaseAdmittedWithoutEnqueue(_ bytes: Int) {
        guard bytes > 0 else { return }
        let toWake: [CheckedContinuation<Void, any Error>] = lock.withLock {
            admittedNotYetQueuedBulkBytes = max(0, admittedNotYetQueuedBulkBytes - bytes)
            return admitWaitersLocked()
        }
        for continuation in toWake {
            continuation.resume()
        }
    }

    func update(
        outstandingBulkBytes: Int,
        sendWindowBytes: Int,
        releaseAdmittedBulkBytes: Int = 0
    ) {
        let toWake: [CheckedContinuation<Void, any Error>] = lock.withLock {
            self.schedulerOutstandingBulkBytes = max(0, outstandingBulkBytes)
            if releaseAdmittedBulkBytes > 0 {
                self.admittedNotYetQueuedBulkBytes = max(
                    0,
                    self.admittedNotYetQueuedBulkBytes - releaseAdmittedBulkBytes
                )
            }
            self.sendWindowBytes = max(DronePrioritySendScheduler.minSendWindowBytes, sendWindowBytes)
            return admitWaitersLocked()
        }
        for continuation in toWake {
            continuation.resume()
        }
    }

    func close() {
        let dropped: [CheckedContinuation<Void, any Error>] = lock.withLock {
            guard !closed else { return [] }
            closed = true
            admittedNotYetQueuedBulkBytes = 0
            let all = waiters.map(\.continuation)
            waiters.removeAll(keepingCapacity: false)
            return all
        }
        for continuation in dropped {
            continuation.resume(throwing: DroneProtocolError.disconnected)
        }
    }

    private func admitWaitersLocked() -> [CheckedContinuation<Void, any Error>] {
        guard !closed, !waiters.isEmpty else { return [] }
        var woken: [CheckedContinuation<Void, any Error>] = []
        while let first = waiters.first, canAdmitLocked(estimatedBytes: first.estimatedBytes) {
            waiters.removeFirst()
            admittedNotYetQueuedBulkBytes += first.estimatedBytes
            woken.append(first.continuation)
        }
        return woken
    }

    private enum WaitSentinel: Error {
        case mustWait
    }
}

/// Credit-based connection + per-stream flow control ledger (`flow.v1`).
///
/// Enforces:
/// - Connection-level byte credit window (`defaultConnectionWindowBytes = 8 MiB`).
/// - Per-stream byte credit window (`1 MiB` for PTY/toolOutput, `2 MiB` for pipe output),
///   strictly smaller than the connection window so one stalled slow reader can
///   never starve sibling streams!
/// - Tier 0 control frames remain completely credit-exempt.
/// - Lock-safe, cancellation-safe async credit waiting.
final class DroneFlowControlBook: @unchecked Sendable {
    static let defaultConnectionWindowBytes = 8 * 1_048_576
    static let maxConnectionWindowBytes = 16 * 1_048_576
    static let defaultSessionOutputWindowBytes = 1 * 1_048_576
    static let defaultPipeOutputWindowBytes = 2 * 1_048_576
    static let defaultToolOutputWindowBytes = 1 * 1_048_576
    static let maxStreamWindowBytes = 8 * 1_048_576

    enum StreamTarget: Hashable, Sendable {
        case sessionOutput(DroneSessionID, isPipe: Bool)
        case toolOutput(UUID)
        case pipeInput(DroneSessionID)

        var defaultInitialWindow: Int {
            switch self {
            case .sessionOutput(_, let isPipe):
                return isPipe
                    ? DroneFlowControlBook.defaultPipeOutputWindowBytes
                    : DroneFlowControlBook.defaultSessionOutputWindowBytes
            case .toolOutput:
                return DroneFlowControlBook.defaultToolOutputWindowBytes
            case .pipeInput:
                return DroneLimits.maxPipeWindowBytes
            }
        }

        var scope: DroneFlowStreamScope {
            switch self {
            case .sessionOutput: .sessionOutput
            case .toolOutput: .toolOutput
            case .pipeInput: .pipeInput
            }
        }
    }

    private enum StreamKey: Hashable {
        case sessionOutput(DroneSessionID)
        case toolOutput(UUID)
        case pipeInput(DroneSessionID)
    }

    private struct Waiter {
        let id: UUID
        let key: StreamKey
        let charge: Int
        let consumesConnectionCredit: Bool
        let continuation: CheckedContinuation<Void, any Error>
    }

    let enabled: Bool
    private let initialConnectionWindow: Int
    private let sessionOutputWindowOverride: Int?
    private let toolOutputWindowOverride: Int?
    private let lock = NSLock()
    private var connectionCredits: Int
    private var streamCredits: [StreamKey: Int] = [:]
    private var waiters: [Waiter] = []
    private var closed = false

    init(
        enabled: Bool,
        connectionWindowBytes: Int = DroneFlowControlBook.defaultConnectionWindowBytes,
        sessionOutputWindowBytes: Int? = nil,
        toolOutputWindowBytes: Int? = nil
    ) {
        self.enabled = enabled
        let clampedConn = max(1, min(connectionWindowBytes, Self.maxConnectionWindowBytes))
        self.initialConnectionWindow = clampedConn
        self.connectionCredits = clampedConn
        self.sessionOutputWindowOverride = sessionOutputWindowBytes.map { max(1, min($0, Self.maxStreamWindowBytes)) }
        self.toolOutputWindowOverride = toolOutputWindowBytes.map { max(1, min($0, Self.maxStreamWindowBytes)) }
    }

    var availableConnectionCredits: Int {
        lock.withLock { connectionCredits }
    }

    func availableCredits(for target: StreamTarget) -> Int {
        lock.withLock {
            streamCredits[key(for: target)] ?? initialWindow(for: target)
        }
    }

    func waiterCount(for target: StreamTarget? = nil) -> Int {
        lock.withLock {
            guard let target else { return waiters.count }
            let targetKey = key(for: target)
            return waiters.count { $0.key == targetKey }
        }
    }

    /// Acquires `bytes` of send credit for `target` (and connection-level credit
    /// for outbound output streams). Suspends cancellation-safely when either the
    /// stream window or connection window is exhausted.
    func acquire(for target: StreamTarget, bytes: Int) async throws {
        guard enabled else { return }
        try Task.checkCancellation()
        let streamKey = key(for: target)
        let initialStream = initialWindow(for: target)
        let usesConnection = target.scope != .pipeInput
        let effectiveCharge = max(1, min(bytes, min(initialStream, initialConnectionWindow)))

        let immediate: Result<Void, any Error>? = lock.withLock {
            if closed { return .failure(DroneProtocolError.disconnected) }
            let currentStream = streamCredits[streamKey] ?? initialStream
            if currentStream >= effectiveCharge && (!usesConnection || connectionCredits >= effectiveCharge) {
                streamCredits[streamKey] = currentStream - effectiveCharge
                if usesConnection {
                    connectionCredits -= effectiveCharge
                }
                return .success(())
            }
            if streamCredits[streamKey] == nil {
                streamCredits[streamKey] = initialStream
            }
            return nil
        }
        if let immediate {
            try immediate.get()
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let resolution: Result<Void, any Error>? = lock.withLock {
                    if closed { return .failure(DroneProtocolError.disconnected) }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    let currentStream = streamCredits[streamKey] ?? initialStream
                    if currentStream >= effectiveCharge && (!usesConnection || connectionCredits >= effectiveCharge) {
                        streamCredits[streamKey] = currentStream - effectiveCharge
                        if usesConnection {
                            connectionCredits -= effectiveCharge
                        }
                        return .success(())
                    }
                    waiters.append(Waiter(
                        id: waiterID,
                        key: streamKey,
                        charge: effectiveCharge,
                        consumesConnectionCredit: usesConnection,
                        continuation: continuation
                    ))
                    return nil
                }
                if let resolution {
                    continuation.resume(with: resolution)
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return waiters.remove(at: index).continuation
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    /// Applies an inbound `.windowUpdate` replenishment frame and wakes all
    /// newly-satisfiable waiters in FIFO order after releasing the lock.
    func applyWindowUpdate(
        _ update: DroneWindowUpdateBody,
        sessionID: DroneSessionID?,
        requestID: UUID?
    ) {
        guard enabled, update.creditBytes > 0 else { return }
        let increment = Int(min(update.creditBytes, DroneWindowUpdateBody.maxCreditIncrement))
        let toResume: [CheckedContinuation<Void, any Error>] = lock.withLock {
            guard !closed else { return [] }
            switch update.scope {
            case .connection:
                connectionCredits = min(Self.maxConnectionWindowBytes, connectionCredits + increment)
            case .sessionOutput:
                guard let sessionID else { return [] }
                let key = StreamKey.sessionOutput(sessionID)
                let current = streamCredits[key] ?? (sessionOutputWindowOverride ?? Self.defaultSessionOutputWindowBytes)
                streamCredits[key] = min(Self.maxStreamWindowBytes, current + increment)
            case .toolOutput:
                guard let requestID else { return [] }
                let key = StreamKey.toolOutput(requestID)
                let current = streamCredits[key] ?? (toolOutputWindowOverride ?? Self.defaultToolOutputWindowBytes)
                streamCredits[key] = min(Self.maxStreamWindowBytes, current + increment)
            case .pipeInput:
                guard let sessionID else { return [] }
                let key = StreamKey.pipeInput(sessionID)
                let current = streamCredits[key] ?? DroneLimits.maxPipeWindowBytes
                streamCredits[key] = min(DroneLimits.maxPipeWindowBytes * 2, current + increment)
            }
            return popSatisfiedWaitersLocked()
        }
        for continuation in toResume {
            continuation.resume()
        }
    }

    func removeStream(_ target: StreamTarget) {
        let targetKey = key(for: target)
        let dropped: [CheckedContinuation<Void, any Error>] = lock.withLock {
            streamCredits.removeValue(forKey: targetKey)
            var matching: [CheckedContinuation<Void, any Error>] = []
            waiters.removeAll { waiter in
                if waiter.key == targetKey {
                    matching.append(waiter.continuation)
                    return true
                }
                return false
            }
            return matching
        }
        for continuation in dropped {
            continuation.resume(throwing: DroneProtocolError.disconnected)
        }
    }

    func close() {
        let dropped: [CheckedContinuation<Void, any Error>] = lock.withLock {
            guard !closed else { return [] }
            closed = true
            let all = waiters.map(\.continuation)
            waiters.removeAll(keepingCapacity: false)
            streamCredits.removeAll(keepingCapacity: false)
            return all
        }
        for continuation in dropped {
            continuation.resume(throwing: DroneProtocolError.disconnected)
        }
    }

    private func popSatisfiedWaitersLocked() -> [CheckedContinuation<Void, any Error>] {
        var woken: [CheckedContinuation<Void, any Error>] = []
        var remaining: [Waiter] = []
        remaining.reserveCapacity(waiters.count)
        for waiter in waiters {
            let currentStream = streamCredits[waiter.key] ?? 0
            let canSatisfy = currentStream >= waiter.charge
                && (!waiter.consumesConnectionCredit || connectionCredits >= waiter.charge)
            if canSatisfy {
                streamCredits[waiter.key] = currentStream - waiter.charge
                if waiter.consumesConnectionCredit {
                    connectionCredits -= waiter.charge
                }
                woken.append(waiter.continuation)
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
        return woken
    }

    private func key(for target: StreamTarget) -> StreamKey {
        switch target {
        case .sessionOutput(let sid, _): .sessionOutput(sid)
        case .toolOutput(let rid): .toolOutput(rid)
        case .pipeInput(let sid): .pipeInput(sid)
        }
    }

    private func initialWindow(for target: StreamTarget) -> Int {
        switch target {
        case .sessionOutput(_, let isPipe):
            return sessionOutputWindowOverride ?? (isPipe ? Self.defaultPipeOutputWindowBytes : Self.defaultSessionOutputWindowBytes)
        case .toolOutput:
            return toolOutputWindowOverride ?? Self.defaultToolOutputWindowBytes
        case .pipeInput:
            return DroneLimits.maxPipeWindowBytes
        }
    }
}
