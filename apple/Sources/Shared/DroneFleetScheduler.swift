import Foundation
import os

/// Errors thrown by `DroneFleetScheduler` on invalid inputs or bounded-capacity exhaustion.
enum DroneFleetSchedulerError: Error, Equatable, Sendable {
    case invalidNode
    case invalidRequest
    case invalidHeartbeat
    case invalidBenchmark
    case fleetCapacityReached
    case queueFull
    case duplicateRequest
    case unknownDrone
}

/// Point-in-time Pilot-side snapshot of a paired Drone node's health, capacity, and link class (§6, §7).
struct DroneFleetNodeSnapshot: Codable, Equatable, Sendable {
    let droneId: UUID
    let hostname: String
    var status: DroneMachineStatus
    var activeJobId: String?
    var telemetry: DroneFleetTelemetry?
    var reservedWorkspaces: [String]?
    var benchmark: DroneThroughputBenchmarkResult?
    var lastHeartbeatAt: Date
    var supportedHarnesses: Set<String>
    var hasAgentGrant: Bool
    var estimatedRemainingSeconds: TimeInterval?

    private enum CodingKeys: String, CodingKey {
        case droneId = "drone_id"
        case hostname, telemetry, reservedWorkspaces
        case status
        case activeJobId = "active_job_id"
        case benchmark
        case lastHeartbeatAt = "last_heartbeat_at"
        case supportedHarnesses = "supported_harnesses"
        case hasAgentGrant = "has_agent_grant"
        case estimatedRemainingSeconds = "estimated_remaining_seconds"
    }

    init(
        droneId: UUID,
        hostname: String,
        status: DroneMachineStatus = .idle,
        activeJobId: String? = nil,
        benchmark: DroneThroughputBenchmarkResult? = nil,
        lastHeartbeatAt: Date = Date(),
        supportedHarnesses: Set<String> = [],
        hasAgentGrant: Bool = false,
        estimatedRemainingSeconds: TimeInterval? = nil
    ) {
        self.droneId = droneId
        self.hostname = hostname
        self.status = status
        self.activeJobId = activeJobId
        self.benchmark = benchmark
        self.lastHeartbeatAt = lastHeartbeatAt
        self.supportedHarnesses = supportedHarnesses
        self.hasAgentGrant = hasAgentGrant
        self.estimatedRemainingSeconds = estimatedRemainingSeconds
    }

    var availableSlots: Int {
        guard status != .draining else { return 0 }
        guard let telemetry else { return status == .idle && activeJobId == nil ? 1 : 0 }
        let minimumDisk: UInt64 = 2 * 1024 * 1024 * 1024
        guard telemetry.thermalState < 2,
              (telemetry.workspaceFreeBytes ?? .max) >= minimumDisk,
              (telemetry.stateFreeBytes ?? .max) >= minimumDisk,
              (telemetry.availableMemoryBytes ?? .max) >= 256 * 1024 * 1024,
              (telemetry.memoryFraction ?? 0) < 0.95 else { return 0 }
        return max(0, telemetry.maxAgentSlots - max(telemetry.activeJobs, telemetry.activeAgentJobs) - (reservedWorkspaces?.count ?? 0))
    }

    /// Returns `true` when the node's heartbeat is within `timeout` seconds of `now`
    /// and not implausibly far in the future.
    func isHeartbeatFresh(
        now: Date = Date(),
        timeout: TimeInterval = DroneProtocol.heartbeatTimeoutSeconds
    ) -> Bool {
        guard timeout.isFinite, timeout > 0 else { return false }
        let age = now.timeIntervalSince(lastHeartbeatAt)
        return age.isFinite && age >= -timeout && age < timeout
    }

    /// Returns the node's benchmark if present, valid, and not expired as of `now`.
    func activeBenchmark(now: Date = Date()) -> DroneThroughputBenchmarkResult? {
        guard let benchmark,
              !benchmark.isExpired(now: now),
              benchmark.latencyMs.isFinite, benchmark.latencyMs >= 0,
              benchmark.throughputMbps.isFinite, benchmark.throughputMbps >= 0
        else { return nil }
        return benchmark
    }

    /// Bundle compression policy (§6): `.local` nodes transfer uncompressed bundles;
    /// `.tailnet`, `.remote`, and unbenchmarked/expired nodes always use `.zstd`.
    func effectiveBundleCompression(now: Date = Date()) -> DroneBundleCompression {
        activeBenchmark(now: now)?.recommendedBundleCompression ?? .zstd
    }

    func validate() throws {
        guard !hostname.isEmpty,
              hostname.utf8.count <= 253,
              !hostname.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "@" }),
              !hostname.utf8.contains(0)
        else { throw DroneFleetSchedulerError.invalidNode }

        if status == .idle, activeJobId != nil {
            throw DroneFleetSchedulerError.invalidNode
        }
        if let activeJobId {
            guard (1 ... 128).contains(activeJobId.utf8.count),
                  !activeJobId.utf8.contains(0),
                  activeJobId.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
            else { throw DroneFleetSchedulerError.invalidNode }
        }
        if let benchmark {
            do {
                try benchmark.validate()
            } catch {
                throw DroneFleetSchedulerError.invalidBenchmark
            }
        }
        guard supportedHarnesses.count <= DroneLimits.maxCapabilities else {
            throw DroneFleetSchedulerError.invalidNode
        }
        for harness in supportedHarnesses {
            do {
                try DroneToolValidation.validate(harness: harness)
            } catch {
                throw DroneFleetSchedulerError.invalidNode
            }
        }
        if let estimatedRemainingSeconds {
            guard estimatedRemainingSeconds.isFinite,
                  estimatedRemainingSeconds >= 0,
                  estimatedRemainingSeconds <= DroneLimits.maxAgentDurationSecondsCeiling
            else { throw DroneFleetSchedulerError.invalidNode }
        }
    }
}

/// A schedulable unit of work dispatched by Pilot to the Drone fleet.
struct DroneFleetWorkRequest: Codable, Equatable, Sendable {
    let id: UUID
    var preferredDroneID: UUID?
    let workspaceId: String
    let requiredHarness: String?
    let requiresAgentGrant: Bool
    let priority: Int
    let estimatedDurationSeconds: TimeInterval?
    let enqueuedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id
        case preferredDroneID = "preferred_drone_id"
        case workspaceId = "workspace_id"
        case requiredHarness = "required_harness"
        case requiresAgentGrant = "requires_agent_grant"
        case priority
        case estimatedDurationSeconds = "estimated_duration_seconds"
        case enqueuedAt = "enqueued_at"
    }

    init(
        id: UUID = UUID(),
        workspaceId: String,
        requiredHarness: String? = nil,
        requiresAgentGrant: Bool = false,
        priority: Int = 0,
        estimatedDurationSeconds: TimeInterval? = nil,
        enqueuedAt: Date = Date()
    ) {
        self.id = id
        self.workspaceId = workspaceId
        self.requiredHarness = requiredHarness
        self.requiresAgentGrant = requiresAgentGrant
        self.priority = priority
        self.estimatedDurationSeconds = estimatedDurationSeconds
        self.enqueuedAt = enqueuedAt
    }

    init(
        id: UUID = UUID(),
        from create: DroneCreateBody,
        priority: Int = 0,
        estimatedDurationSeconds: TimeInterval? = nil,
        enqueuedAt: Date = Date()
    ) {
        self.init(
            id: id,
            workspaceId: create.effectiveWorkspaceId,
            requiredHarness: create.harness,
            requiresAgentGrant: create.requiresAgentGrant,
            priority: priority,
            estimatedDurationSeconds: estimatedDurationSeconds,
            enqueuedAt: enqueuedAt
        )
    }

    func validate() throws {
        do {
            try DroneToolValidation.validate(workspaceId: workspaceId)
            if let requiredHarness {
                try DroneToolValidation.validate(harness: requiredHarness)
            }
        } catch {
            throw DroneFleetSchedulerError.invalidRequest
        }
        if let estimatedDurationSeconds {
            guard estimatedDurationSeconds.isFinite,
                  estimatedDurationSeconds > 0,
                  estimatedDurationSeconds <= DroneLimits.maxAgentDurationSecondsCeiling
            else { throw DroneFleetSchedulerError.invalidRequest }
        }
    }
}

/// Immediate scheduling outcome returned by `DroneFleetScheduler.schedule(_:now:)`.
/// `position` is 1-based (`1` is next in line). `estimatedWaitSeconds` is `nil` when no
/// active non-draining compatible drone exists in the fleet.
enum DroneFleetScheduleDecision: Equatable, Sendable {
    case assign(droneId: UUID, hostname: String, compression: DroneBundleCompression)
    case queued(position: Int, estimatedWaitSeconds: TimeInterval?)
}

/// Concrete assignment produced when dequeuing or rebalancing queued work onto an idle drone.
struct DroneFleetAssignment: Equatable, Sendable {
    let request: DroneFleetWorkRequest
    let droneId: UUID
    let hostname: String
    let compression: DroneBundleCompression
}

/// Snapshot of a queued request with its current 1-based queue position and wait ETA.
struct DroneFleetQueuedItem: Equatable, Sendable {
    let request: DroneFleetWorkRequest
    let position: Int
    let estimatedWaitSeconds: TimeInterval?
}

/// Result of rebalancing the fleet after a drone enters `.draining` (§7, Smoke Test #9).
struct DroneFleetRebalanceResult: Equatable, Sendable {
    let drainingDroneId: UUID
    let reassigned: [DroneFleetAssignment]
    let stillQueued: [DroneFleetQueuedItem]
}

/// Bounds and defaults governing `DroneFleetScheduler`.
struct DroneFleetSchedulerConfiguration: Equatable, Sendable {
    static let `default` = DroneFleetSchedulerConfiguration()

    var heartbeatTimeoutSeconds: TimeInterval
    var defaultJobDurationSeconds: TimeInterval
    var defaultSyncDurationSeconds: TimeInterval
    var maxNodes: Int
    var maxQueuedRequests: Int
    var maxDurationSamples: Int

    init(
        heartbeatTimeoutSeconds: TimeInterval = DroneProtocol.heartbeatTimeoutSeconds,
        defaultJobDurationSeconds: TimeInterval = 60,
        defaultSyncDurationSeconds: TimeInterval = 10,
        maxNodes: Int = DroneLimits.maxPairedWorkers,
        maxQueuedRequests: Int = 256,
        maxDurationSamples: Int = 32
    ) {
        self.heartbeatTimeoutSeconds = Self.clampedPositive(
            heartbeatTimeoutSeconds,
            fallback: DroneProtocol.heartbeatTimeoutSeconds,
            minimum: 1,
            maximum: 3_600
        )
        self.defaultJobDurationSeconds = Self.clampedPositive(
            defaultJobDurationSeconds,
            fallback: 60,
            minimum: 1,
            maximum: DroneLimits.maxAgentDurationSecondsCeiling
        )
        self.defaultSyncDurationSeconds = Self.clampedPositive(
            defaultSyncDurationSeconds,
            fallback: 10,
            minimum: 1,
            maximum: 600
        )
        self.maxNodes = min(1_024, max(1, maxNodes))
        self.maxQueuedRequests = min(4_096, max(1, maxQueuedRequests))
        self.maxDurationSamples = min(256, max(1, maxDurationSamples))
    }

    private static func clampedPositive(
        _ value: TimeInterval,
        fallback: TimeInterval,
        minimum: TimeInterval,
        maximum: TimeInterval
    ) -> TimeInterval {
        guard value.isFinite, value > 0 else { return fallback }
        return min(maximum, max(minimum, value))
    }
}

/// Thread-safe, cross-platform Pilot-side fleet scheduler (§6, §7, §10).
///
/// Filters to fresh `.idle` drones matching harness and agent-grant requirements,
/// ranks candidates by `(linkClass, throughputMbps, latencyMs, hostname, droneId)`,
/// derives bundle compression from the winning node's link class, queues with
/// multi-server ETA estimates when busy (excluding `.draining` nodes), and immediately
/// redirects queued or interrupted work on `rebalanceAfterDrain`.
final class DroneFleetScheduler: Sendable {
    private struct QueueEntry: Sendable {
        let request: DroneFleetWorkRequest
        let sequence: Int64
    }

    private struct State: Sendable {
        var nodes: [UUID: DroneFleetNodeSnapshot] = [:]
        var busyStartedAt: [UUID: Date] = [:]
        var queue: [QueueEntry] = []
        var nextEnqueueSequence: Int64 = 0
        var nextRequeueSequence: Int64 = 0
        var completedDurations: [TimeInterval] = []
    }

    let configuration: DroneFleetSchedulerConfiguration
    private let storage: OSAllocatedUnfairLock<State>

    init(configuration: DroneFleetSchedulerConfiguration = .default) {
        self.configuration = configuration
        self.storage = OSAllocatedUnfairLock(initialState: State())
    }

    init(
        configuration: DroneFleetSchedulerConfiguration = .default,
        initialNodes: [DroneFleetNodeSnapshot]
    ) throws {
        guard initialNodes.count <= configuration.maxNodes else {
            throw DroneFleetSchedulerError.fleetCapacityReached
        }
        var state = State()
        for node in initialNodes {
            try node.validate()
            state.nodes[node.droneId] = node
            if node.status == .busy {
                state.busyStartedAt[node.droneId] = node.lastHeartbeatAt
            }
        }
        self.configuration = configuration
        self.storage = OSAllocatedUnfairLock(initialState: state)
    }

    // MARK: - Node management

    func upsertNode(_ snapshot: DroneFleetNodeSnapshot) throws {
        try snapshot.validate()
        try storage.withLock { state in
            if state.nodes[snapshot.droneId] == nil,
               state.nodes.count >= configuration.maxNodes {
                throw DroneFleetSchedulerError.fleetCapacityReached
            }
            if let previous = state.nodes[snapshot.droneId] {
                recordTransitionLocked(
                    &state,
                    droneId: snapshot.droneId,
                    from: previous,
                    toStatus: snapshot.status,
                    toActiveJobId: snapshot.activeJobId,
                    at: snapshot.lastHeartbeatAt
                )
            } else if snapshot.status == .busy {
                state.busyStartedAt[snapshot.droneId] = snapshot.lastHeartbeatAt
            }
            state.nodes[snapshot.droneId] = snapshot
        }
    }

    func removeNode(droneId: UUID) {
        storage.withLock { state in
            state.nodes.removeValue(forKey: droneId)
            state.busyStartedAt.removeValue(forKey: droneId)
        }
    }

    func node(for droneId: UUID) -> DroneFleetNodeSnapshot? {
        storage.withLock { $0.nodes[droneId] }
    }

    func allNodes() -> [DroneFleetNodeSnapshot] {
        storage.withLock { state in
            state.nodes.values.sorted { lhs, rhs in
                if lhs.hostname != rhs.hostname { return lhs.hostname < rhs.hostname }
                return lhs.droneId.uuidString < rhs.droneId.uuidString
            }
        }
    }

    func updateHeartbeat(
        droneId: UUID,
        heartbeat: DroneHeartbeatBody,
        at now: Date = Date(),
        estimatedRemainingSeconds: TimeInterval? = nil
    ) throws {
        do {
            try heartbeat.validate()
        } catch {
            throw DroneFleetSchedulerError.invalidHeartbeat
        }
        if let estimatedRemainingSeconds {
            guard estimatedRemainingSeconds.isFinite,
                  estimatedRemainingSeconds >= 0,
                  estimatedRemainingSeconds <= DroneLimits.maxAgentDurationSecondsCeiling
            else { throw DroneFleetSchedulerError.invalidHeartbeat }
        }
        try storage.withLock { state in
            guard var current = state.nodes[droneId] else {
                throw DroneFleetSchedulerError.unknownDrone
            }
            recordTransitionLocked(
                &state,
                droneId: droneId,
                from: current,
                toStatus: heartbeat.status,
                toActiveJobId: heartbeat.activeJobId,
                at: now
            )
            if let sample = heartbeat.telemetry {
                let admitted = max(0, sample.activeJobs - (current.telemetry?.activeJobs ?? 0))
                if admitted > 0, let reserved = current.reservedWorkspaces {
                    current.reservedWorkspaces = Array(reserved.dropFirst(min(admitted, reserved.count)))
                }
                current.telemetry = sample
            }
            current.status = heartbeat.status
            current.activeJobId = heartbeat.activeJobId
            current.lastHeartbeatAt = now
            switch heartbeat.status {
            case .idle, .draining:
                current.estimatedRemainingSeconds = nil
            case .busy, .syncing:
                if let estimatedRemainingSeconds {
                    current.estimatedRemainingSeconds = estimatedRemainingSeconds
                }
            }
            state.nodes[droneId] = current
        }
    }

    func updateBenchmark(droneId: UUID, result: DroneThroughputBenchmarkResult?) throws {
        if let result {
            do {
                try result.validate()
            } catch {
                throw DroneFleetSchedulerError.invalidBenchmark
            }
        }
        try storage.withLock { state in
            guard var current = state.nodes[droneId] else {
                throw DroneFleetSchedulerError.unknownDrone
            }
            current.benchmark = result
            state.nodes[droneId] = current
        }
    }

    /// Clears cached throughput benchmark on reconnect (§6).
    func invalidateBenchmark(droneId: UUID) {
        storage.withLock { state in
            state.nodes[droneId]?.benchmark = nil
        }
    }

    /// Marks a node as draining without running queue rebalance.
    func markDraining(droneId: UUID) {
        storage.withLock { state in
            guard var current = state.nodes[droneId] else { return }
            current.status = .draining
            current.estimatedRemainingSeconds = nil
            state.nodes[droneId] = current
        }
    }

    /// Releases an optimistic reservation when a dispatch is aborted or retried elsewhere.
    func releaseReservation(
        droneId: UUID,
        workspaceID: String? = nil,
        status: DroneMachineStatus = .idle,
        now: Date = Date()
    ) {
        storage.withLock { state in
            guard var current = state.nodes[droneId] else { return }
            if let workspaceID { current.reservedWorkspaces?.removeAll { $0 == workspaceID } }
            current.status = status
            if status == .idle || status == .draining {
                current.activeJobId = nil
                current.estimatedRemainingSeconds = nil
            }
            current.lastHeartbeatAt = max(current.lastHeartbeatAt, now)
            state.nodes[droneId] = current
        }
    }

    /// Records a completed job duration (in seconds) to refine queue ETA estimates.
    func recordJobCompletion(durationSeconds: TimeInterval) {
        guard durationSeconds.isFinite,
              durationSeconds > 0,
              durationSeconds <= DroneLimits.maxAgentDurationSecondsCeiling
        else { return }
        storage.withLock { state in
            appendDurationSampleLocked(&state, duration: durationSeconds)
        }
    }

    // MARK: - Queries

    var queueCount: Int {
        storage.withLock { $0.queue.count }
    }

    var averageJobDurationSeconds: TimeInterval {
        storage.withLock { averageJobDurationLocked($0) }
    }

    /// Returns all nodes ranked by scheduler preference (highest link class, throughput, lowest latency).
    func rankedNodes(now: Date = Date()) -> [DroneFleetNodeSnapshot] {
        storage.withLock { state in
            state.nodes.values.sorted { Self.isPreferred($0, over: $1, now: now) }
        }
    }

    /// Returns eligible `.idle` nodes matching `request` (if provided), ranked best-first.
    func eligibleIdleNodes(
        for request: DroneFleetWorkRequest? = nil,
        now: Date = Date()
    ) -> [DroneFleetNodeSnapshot] {
        storage.withLock { state in
            eligibleIdleNodesLocked(state, for: request, now: now)
        }
    }

    /// Returns a snapshot of the current wait queue with 1-based positions and recomputed ETAs.
    func queuedItems(now: Date = Date()) -> [DroneFleetQueuedItem] {
        storage.withLock { state in
            buildQueuedItemsLocked(state, now: now)
        }
    }

    // MARK: - Scheduling & Queueing

    /// Schedules `request` onto the highest-ranked eligible `.idle` drone, or enqueues it
    /// in the priority/FIFO queue with a multi-server ETA if no eligible idle drone is free.
    func schedule(
        _ request: DroneFleetWorkRequest,
        now: Date = Date()
    ) throws -> DroneFleetScheduleDecision {
        try request.validate()
        return try storage.withLock { state in
            guard !state.queue.contains(where: { $0.request.id == request.id }) else {
                throw DroneFleetSchedulerError.duplicateRequest
            }
            if let winner = eligibleIdleNodesLocked(state, for: request, now: now).first {
                reserveNodeLocked(&state, droneId: winner.droneId, request: request)
                return .assign(
                    droneId: winner.droneId,
                    hostname: winner.hostname,
                    compression: winner.effectiveBundleCompression(now: now)
                )
            }
            guard state.queue.count < configuration.maxQueuedRequests else {
                throw DroneFleetSchedulerError.queueFull
            }
            state.nextEnqueueSequence += 1
            let entry = QueueEntry(request: request, sequence: state.nextEnqueueSequence)
            insertQueueEntryLocked(&state, entry: entry)
            let queuedSnapshot = buildQueuedItemsLocked(state, now: now)
            guard let item = queuedSnapshot.first(where: { $0.request.id == request.id }) else {
                return .queued(position: state.queue.count, estimatedWaitSeconds: nil)
            }
            return .queued(position: item.position, estimatedWaitSeconds: item.estimatedWaitSeconds)
        }
    }

    /// Removes and returns a queued request by `requestId`, or `nil` if not queued.
    @discardableResult
    func cancelQueued(requestId: UUID) -> DroneFleetWorkRequest? {
        storage.withLock { state in
            guard let index = state.queue.firstIndex(where: { $0.request.id == requestId }) else {
                return nil
            }
            return state.queue.remove(at: index).request
        }
    }

    /// Dequeues the highest-priority compatible request that can run on a currently idle drone,
    /// reserves that drone, and returns the assignment (or `nil` if no match is ready).
    func nextAssignableWork(now: Date = Date()) -> DroneFleetAssignment? {
        storage.withLock { state in
            popNextAssignableWorkLocked(&state, now: now)
        }
    }

    /// Drains as many queued requests onto currently idle drones as possible.
    func drainAssignableWork(now: Date = Date()) -> [DroneFleetAssignment] {
        storage.withLock { state in
            drainAssignableWorkLocked(&state, now: now)
        }
    }

    /// Marks `drainingDroneId` as `.draining`, optionally re-queues any interrupted requests
    /// at the front of their priority band, immediately assigns queued work to remaining
    /// eligible idle nodes, and recomputes ETAs excluding the draining node (Smoke Test #9).
    func rebalanceAfterDrain(
        drainingDroneId: UUID,
        interruptedRequests: [DroneFleetWorkRequest] = [],
        now: Date = Date()
    ) throws -> DroneFleetRebalanceResult {
        var seenInterrupted = Set<UUID>()
        for request in interruptedRequests {
            try request.validate()
            guard seenInterrupted.insert(request.id).inserted else {
                throw DroneFleetSchedulerError.duplicateRequest
            }
        }
        return try storage.withLock { state in
            let existingIDs = Set(state.queue.map(\.request.id))
            guard interruptedRequests.allSatisfy({ !existingIDs.contains($0.id) }) else {
                throw DroneFleetSchedulerError.duplicateRequest
            }
            guard state.queue.count + interruptedRequests.count <= configuration.maxQueuedRequests else {
                throw DroneFleetSchedulerError.queueFull
            }

            if var draining = state.nodes[drainingDroneId] {
                draining.status = .draining
                draining.estimatedRemainingSeconds = nil
                state.nodes[drainingDroneId] = draining
            }

            for request in interruptedRequests.reversed() {
                state.nextRequeueSequence -= 1
                let entry = QueueEntry(request: request, sequence: state.nextRequeueSequence)
                insertQueueEntryLocked(&state, entry: entry)
            }

            let reassigned = drainAssignableWorkLocked(&state, now: now)
            let stillQueued = buildQueuedItemsLocked(state, now: now)
            return DroneFleetRebalanceResult(
                drainingDroneId: drainingDroneId,
                reassigned: reassigned,
                stillQueued: stillQueued
            )
        }
    }

    // MARK: - Ranking & Matching Helpers

    /// Deterministic strict weak ordering (§7):
    /// 1. Highest `linkClass` (`.local` > `.tailnet` > `.remote` > unbenchmarked/expired)
    /// 2. Highest `throughputMbps`
    /// 3. Lowest `latencyMs`
    /// 4. Lexicographical `hostname`, then `droneId.uuidString`
    static func isPreferred(
        _ lhs: DroneFleetNodeSnapshot,
        over rhs: DroneFleetNodeSnapshot,
        now: Date = Date()
    ) -> Bool {
        if let left = lhs.telemetry, let right = rhs.telemetry {
            if lhs.availableSlots != rhs.availableSlots { return lhs.availableSlots > rhs.availableSlots }
            if left.thermalState != right.thermalState { return left.thermalState < right.thermalState }
            if let a = left.memoryFraction, let b = right.memoryFraction, abs(a - b) >= 0.15 { return a < b }
        }
        let lhsBench = lhs.activeBenchmark(now: now)
        let rhsBench = rhs.activeBenchmark(now: now)
        let lhsRank = linkRank(for: lhsBench?.linkClass)
        let rhsRank = linkRank(for: rhsBench?.linkClass)
        if lhsRank != rhsRank { return lhsRank > rhsRank }
        if let lhsBench, let rhsBench {
            if lhsBench.throughputMbps != rhsBench.throughputMbps {
                return lhsBench.throughputMbps > rhsBench.throughputMbps
            }
            if lhsBench.latencyMs != rhsBench.latencyMs {
                return lhsBench.latencyMs < rhsBench.latencyMs
            }
        }
        if lhs.hostname != rhs.hostname { return lhs.hostname < rhs.hostname }
        return lhs.droneId.uuidString < rhs.droneId.uuidString
    }

    private static func linkRank(for linkClass: DroneLinkClass?) -> Int {
        switch linkClass {
        case .local: 3
        case .tailnet: 2
        case .remote: 1
        case nil: 0
        }
    }

    private func isCompatible(_ node: DroneFleetNodeSnapshot, with request: DroneFleetWorkRequest?) -> Bool {
        guard let request else { return true }
        if let preferred = request.preferredDroneID, node.droneId != preferred { return false }
        if request.requiresAgentGrant, !node.hasAgentGrant {
            return false
        }
        if let requiredHarness = request.requiredHarness,
           !node.supportedHarnesses.contains(requiredHarness) {
            return false
        }
        return true
    }

    private func eligibleIdleNodesLocked(
        _ state: State,
        for request: DroneFleetWorkRequest?,
        now: Date
    ) -> [DroneFleetNodeSnapshot] {
        state.nodes.values
            .filter { node in
                node.availableSlots > 0
                    && (request.map { node.reservedWorkspaces?.contains($0.workspaceId) != true } ?? true)
                    && node.isHeartbeatFresh(now: now, timeout: configuration.heartbeatTimeoutSeconds)
                    && isCompatible(node, with: request)
            }
            .sorted { Self.isPreferred($0, over: $1, now: now) }
    }

    private func reserveNodeLocked(
        _ state: inout State,
        droneId: UUID,
        request: DroneFleetWorkRequest
    ) {
        guard var node = state.nodes[droneId] else { return }
        if node.telemetry != nil {
            node.reservedWorkspaces = (node.reservedWorkspaces ?? []) + [request.workspaceId]
            if node.status == .idle { node.status = .syncing }
        } else {
            node.status = .syncing
            node.activeJobId = nil
        }
        node.estimatedRemainingSeconds = request.estimatedDurationSeconds ?? averageJobDurationLocked(state)
        state.nodes[droneId] = node
    }

    private func insertQueueEntryLocked(_ state: inout State, entry: QueueEntry) {
        let insertionIndex = state.queue.firstIndex { existing in
            if entry.request.priority != existing.request.priority {
                return entry.request.priority > existing.request.priority
            }
            return entry.sequence < existing.sequence
        } ?? state.queue.endIndex
        state.queue.insert(entry, at: insertionIndex)
    }

    private func popNextAssignableWorkLocked(
        _ state: inout State,
        now: Date
    ) -> DroneFleetAssignment? {
        for index in state.queue.indices {
            let request = state.queue[index].request
            if let winner = eligibleIdleNodesLocked(state, for: request, now: now).first {
                state.queue.remove(at: index)
                reserveNodeLocked(&state, droneId: winner.droneId, request: request)
                return DroneFleetAssignment(
                    request: request,
                    droneId: winner.droneId,
                    hostname: winner.hostname,
                    compression: winner.effectiveBundleCompression(now: now)
                )
            }
        }
        return nil
    }

    private func drainAssignableWorkLocked(
        _ state: inout State,
        now: Date
    ) -> [DroneFleetAssignment] {
        var assignments: [DroneFleetAssignment] = []
        while let assignment = popNextAssignableWorkLocked(&state, now: now) {
            assignments.append(assignment)
        }
        return assignments
    }

    // MARK: - ETA Simulation

    private struct SimulatedWorker {
        let node: DroneFleetNodeSnapshot
        var nextFreeSeconds: TimeInterval
    }

    private func buildQueuedItemsLocked(
        _ state: State,
        now: Date
    ) -> [DroneFleetQueuedItem] {
        guard !state.queue.isEmpty else { return [] }
        let averageDuration = averageJobDurationLocked(state)

        // Include ONLY fresh active (.busy / .syncing / .idle) non-draining nodes as future capacity.
        var workers: [SimulatedWorker] = state.nodes.values
            .compactMap { node -> SimulatedWorker? in
                guard node.status != .draining,
                      node.isHeartbeatFresh(now: now, timeout: configuration.heartbeatTimeoutSeconds)
                else { return nil }
                let remaining: TimeInterval
                switch node.status {
                case .idle:
                    remaining = 0
                case .syncing:
                    remaining = node.estimatedRemainingSeconds ?? configuration.defaultSyncDurationSeconds
                case .busy:
                    remaining = node.estimatedRemainingSeconds ?? averageDuration
                case .draining:
                    return nil
                }
                return SimulatedWorker(node: node, nextFreeSeconds: max(0, remaining))
            }
            .sorted { lhs, rhs in
                if lhs.nextFreeSeconds != rhs.nextFreeSeconds {
                    return lhs.nextFreeSeconds < rhs.nextFreeSeconds
                }
                return Self.isPreferred(lhs.node, over: rhs.node, now: now)
            }

        var items: [DroneFleetQueuedItem] = []
        items.reserveCapacity(state.queue.count)

        for (index, entry) in state.queue.enumerated() {
            let request = entry.request
            let bestWorkerIndex = workers.indices
                .filter { isCompatible(workers[$0].node, with: request) }
                .min { lhs, rhs in
                    if workers[lhs].nextFreeSeconds != workers[rhs].nextFreeSeconds {
                        return workers[lhs].nextFreeSeconds < workers[rhs].nextFreeSeconds
                    }
                    return Self.isPreferred(workers[lhs].node, over: workers[rhs].node, now: now)
                }

            let waitSeconds: TimeInterval?
            if let workerIndex = bestWorkerIndex {
                let startAt = workers[workerIndex].nextFreeSeconds
                let jobDuration = request.estimatedDurationSeconds ?? averageDuration
                workers[workerIndex].nextFreeSeconds = startAt + jobDuration
                waitSeconds = startAt
            } else {
                waitSeconds = nil
            }

            items.append(DroneFleetQueuedItem(
                request: request,
                position: index + 1,
                estimatedWaitSeconds: waitSeconds
            ))
        }
        return items
    }

    private func averageJobDurationLocked(_ state: State) -> TimeInterval {
        guard !state.completedDurations.isEmpty else {
            return configuration.defaultJobDurationSeconds
        }
        let sum = state.completedDurations.reduce(0, +)
        return sum / Double(state.completedDurations.count)
    }

    private func recordTransitionLocked(
        _ state: inout State,
        droneId: UUID,
        from previous: DroneFleetNodeSnapshot,
        toStatus: DroneMachineStatus,
        toActiveJobId: String?,
        at timestamp: Date
    ) {
        if previous.status == .busy {
            let finishedJob = toStatus != .busy || previous.activeJobId != toActiveJobId
            if finishedJob, let startedAt = state.busyStartedAt.removeValue(forKey: droneId) {
                let elapsed = timestamp.timeIntervalSince(startedAt)
                if elapsed.isFinite, elapsed > 0, elapsed <= DroneLimits.maxAgentDurationSecondsCeiling {
                    appendDurationSampleLocked(&state, duration: elapsed)
                }
            }
        }
        if toStatus == .busy, previous.status != .busy || previous.activeJobId != toActiveJobId {
            state.busyStartedAt[droneId] = timestamp
        }
    }

    private func appendDurationSampleLocked(_ state: inout State, duration: TimeInterval) {
        state.completedDurations.append(duration)
        if state.completedDurations.count > configuration.maxDurationSamples {
            state.completedDurations.removeFirst(state.completedDurations.count - configuration.maxDurationSamples)
        }
    }
}
