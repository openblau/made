import Foundation

@MainActor
final class DroneWorkerSupervisor {
    let droneID: UUID

    private var record: DroneRecord
    private let transport: any DroneTransportFactory
    private let timing: DroneSupervisorTiming
    private let jitter: () -> Double
    private let date: () -> Date
    private let onUpdate: (UUID) -> Void
    private let onEnvelope: (UUID, DroneEnvelope) -> Void
    private let onMachineHeartbeat: (UUID, DroneHeartbeatBody, Date) -> Void
    private let onHarvestReady: (UUID, DroneHarvestArtifact) -> Void

    private(set) var state: DroneConnectionState = .pairing
    private(set) var diagnostics = DroneDiagnostics()
    private(set) var machineStatus: DroneMachineStatus = .idle
    private(set) var activeJobId: String?
    private(set) var lastMachineHeartbeatAt: Date?
    private(set) var latestHarvestArtifact: DroneHarvestArtifact?
    private var generation: UInt64 = 0
    private var runTask: Task<Void, Never>?
    private(set) var connection: (any DroneConnection)?
    private var lastActivity = ContinuousClock.now
    private var lastActivityDiagnosticsUpdate = ContinuousClock.now
    private var isRunning = false
    private var autoEnrollPending: Bool
    private let pendingRequests = PendingEnvelopeRequests()
    private let activityClock = SupervisorActivityClock()

    var currentGeneration: UInt64 { generation }

    init(
        record: DroneRecord,
        transport: any DroneTransportFactory,
        timing: DroneSupervisorTiming = DroneSupervisorTiming(),
        autoEnroll: Bool = false,
        jitter: @escaping () -> Double = { .random(in: 0..<1) },
        date: @escaping () -> Date = Date.init,
        onUpdate: @escaping (UUID) -> Void,
        onEnvelope: @escaping (UUID, DroneEnvelope) -> Void = { _, _ in },
        onMachineHeartbeat: @escaping (UUID, DroneHeartbeatBody, Date) -> Void = { _, _, _ in },
        onHarvestReady: @escaping (UUID, DroneHarvestArtifact) -> Void = { _, _ in }
    ) {
        self.droneID = record.id
        self.record = record
        self.transport = transport
        self.timing = timing
        self.autoEnrollPending = autoEnroll
        self.jitter = jitter
        self.date = date
        self.onUpdate = onUpdate
        self.onEnvelope = onEnvelope
        self.onMachineHeartbeat = onMachineHeartbeat
        self.onHarvestReady = onHarvestReady
        diagnostics.lastEndpoint = record.endpoints.first
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        beginGeneration()
    }

    func stop() {
        isRunning = false
        retireGeneration()
        transition(.offline(issue: .disconnected, retryAttempt: nil))
    }

    func retry(requestPairing: Bool = false, autoEnroll: Bool = false) {
        isRunning = true
        if autoEnroll { autoEnrollPending = true }
        beginGeneration(requestPairing: requestPairing)
    }

    func cancelPairing() {
        guard case .connecting = state else { return }
        isRunning = false
        retireGeneration()
        transition(.pairing)
    }

    func updateRecord(_ record: DroneRecord) {
        let endpointsChanged = self.record.endpoints != record.endpoints
        let identityChanged = self.record.verifiedIdentityFingerprint
            != record.verifiedIdentityFingerprint
        self.record = record
        if endpointsChanged || identityChanged {
            retry()
        }
    }

    func recordDiagnostic(_ event: String) {
        diagnostics.record(event, at: date())
        onUpdate(droneID)
    }

    func updateBenchmarkDiagnostics(_ result: DroneThroughputBenchmarkResult?) {
        diagnostics.linkClass = result?.linkClass
        diagnostics.throughputMbps = result?.throughputMbps
        diagnostics.latencyMs = result?.latencyMs
        onUpdate(droneID)
    }

    func applyMachineStatus(_ status: DroneMachineStatus, activeJobId: String?) {
        machineStatus = status
        self.activeJobId = activeJobId
        diagnostics.machineStatus = status
        diagnostics.activeJobId = activeJobId
        onUpdate(droneID)
    }

    /// Sends a validated request-scoped envelope (such as `.benchmarkProbe` or fleet `.create`)
    /// over the currently authenticated Noise connection and awaits its correlated reply.
    func performEnvelopeRequest(
        _ envelope: DroneEnvelope,
        timeout: Duration = .seconds(DroneLimits.requestTimeout)
    ) async throws -> DroneEnvelope {
        try envelope.validate()
        guard let requestID = envelope.requestID else {
            throw DroneProtocolError.malformedMessage
        }
        guard state.isConnected, let activeConnection = connection else {
            throw DroneTransportError.disconnected
        }
        let activeGeneration = generation
        let pending = pendingRequests

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                switch pending.register(
                    requestID: requestID,
                    generation: activeGeneration,
                    continuation: continuation
                ) {
                case .registered:
                    break
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                    return
                case .disconnected:
                    continuation.resume(throwing: DroneTransportError.disconnected)
                    return
                case .limitExceeded:
                    continuation.resume(throwing: DroneProtocolError.resourceLimit)
                    return
                }
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(for: timeout)
                        pending.fail(requestID: requestID, error: DroneTransportError.timedOut)
                    } catch {
                        // Cancelled when the response resolves first.
                    }
                }
                pending.attachTimeout(timeoutTask, for: requestID)
                Task {
                    do {
                        try await activeConnection.send(envelope)
                    } catch {
                        pending.fail(requestID: requestID, error: error)
                    }
                }
            }
        } onCancel: {
            pending.fail(requestID: requestID, error: CancellationError())
        }
    }

    private func beginGeneration(requestPairing: Bool = false) {
        retireGeneration()
        generation &+= 1
        diagnostics.generation = generation
        diagnostics.lastIssue = nil
        diagnostics.record("generation \(generation) started", at: date())
        transition(.connecting(attempt: diagnostics.connectAttempts + 1))
        let candidate = generation
        runTask = Task { [weak self] in
            guard let self else { return }
            await self.run(generation: candidate, requestPairing: requestPairing)
        }
    }

    private func retireGeneration() {
        let previous = generation
        generation &+= 1
        pendingRequests.deactivate(generation: previous, error: DroneTransportError.disconnected)
        activityClock.clear(generation: previous)
        runTask?.cancel()
        runTask = nil
        connection?.close()
        connection = nil
    }

    private func isCurrent(_ candidate: UInt64) -> Bool {
        isRunning && generation == candidate && !Task.isCancelled
    }

    private func run(generation candidate: UInt64, requestPairing: Bool) async {
        var pairing = requestPairing
        var reconnectAttempt = 0
        while isCurrent(candidate) {
            var lastIssue = DroneConnectionIssue.connectionFailed
            for endpoint in record.endpoints {
                guard isCurrent(candidate) else { return }
                diagnostics.connectAttempts += 1
                diagnostics.lastEndpoint = endpoint
                diagnostics.record("connecting to \(endpoint.displayText)", at: date())
                transition(.connecting(attempt: diagnostics.connectAttempts))

                do {
                    let connection = try await transport.connect(DroneTransportRequest(
                        droneID: droneID,
                        endpoint: endpoint,
                        expectedIdentityFingerprint: record.verifiedIdentityFingerprint,
                        hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
                        requestPairing: pairing,
                        autoEnroll: autoEnrollPending && !pairing
                    ))
                    guard isCurrent(candidate) else {
                        connection.close()
                        return
                    }
                    // This generation owns this connection even if validation or supervision fails.
                    defer {
                        pendingRequests.deactivate(generation: candidate, error: DroneTransportError.disconnected)
                        activityClock.clear(generation: candidate)
                        connection.close()
                    }
                    try connection.peer.validate()
                    if let expected = record.verifiedIdentityFingerprint,
                       connection.peer.identityFingerprint != expected,
                       !connection.peer.authenticatedViaFleetEnrollment {
                        throw DroneTransportError.identityMismatch
                    }
                    record.verifiedIdentityFingerprint = connection.peer.identityFingerprint
                    pairing = false
                    autoEnrollPending = false
                    self.connection = connection
                    let connectedAt = timing.now()
                    lastActivity = connectedAt
                    lastActivityDiagnosticsUpdate = connectedAt
                    activityClock.activate(generation: candidate, at: connectedAt)
                    pendingRequests.activate(generation: candidate)
                    machineStatus = .idle
                    activeJobId = nil
                    diagnostics.machineStatus = .idle
                    diagnostics.activeJobId = nil
                    diagnostics.successfulConnections += 1
                    diagnostics.lastIssue = nil
                    diagnostics.record("authenticated and negotiated", at: date())
                    transition(.connected(connection.peer))
                    try await supervise(connection, generation: candidate)
                    throw DroneTransportError.disconnected
                } catch {
                    // A retired task must never clear or close its replacement connection.
                    guard isCurrent(candidate) else { return }
                    connection = nil
                    let issue = Self.issue(for: error)
                    diagnostics.lastIssue = issue
                    diagnostics.record("connection ended: \(issue.rawValue)", at: date())
                    onUpdate(droneID)
                    lastIssue = issue
                    guard !issue.isTerminal else {
                        transition(Self.terminalState(for: issue))
                        runTask = nil
                        return
                    }
                }
            }

            guard isCurrent(candidate) else { return }
            pairing = false
            let delay = Self.reconnectDelay(
                attempt: reconnectAttempt,
                unitJitter: jitter()
            )
            reconnectAttempt += 1
            if lastIssue == .busy {
                transition(.busy(retryAttempt: reconnectAttempt))
            } else {
                transition(.offline(issue: lastIssue, retryAttempt: reconnectAttempt))
            }
            diagnostics.record("retry scheduled in \(delay)", at: date())
            onUpdate(droneID)
            do {
                try await timing.sleep(delay)
            } catch {
                return
            }
        }
    }

    private func supervise(
        _ connection: any DroneConnection,
        generation candidate: UInt64
    ) async throws {
        let pending = pendingRequests
        let clock = activityClock
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [timing] in
                while !Task.isCancelled {
                    try await timing.sleep(timing.heartbeatInterval)
                    try Task.checkCancellation()
                    try await connection.send(DroneEnvelope(kind: .heartbeat))
                }
            }
            group.addTask { [weak self, timing, pending, clock] in
                while !Task.isCancelled {
                    let envelope = try await connection.receive()
                    try Self.validateIncoming(envelope)
                    let now = timing.now()
                    clock.touch(generation: candidate, at: now)
                    if let requestID = envelope.requestID,
                       pending.resolve(requestID: requestID, generation: candidate, envelope: envelope) {
                        continue
                    }
                    await self?.receiveIncoming(envelope, generation: candidate, at: now)
                }
            }
            group.addTask { [weak self, timing, clock] in
                while !Task.isCancelled {
                    let checkInterval = Self.timeoutCheckInterval(timing)
                    try await timing.sleep(checkInterval)
                    let now = timing.now()
                    let elapsed: Duration?
                    if let tracked = clock.elapsed(generation: candidate, now: now) {
                        elapsed = tracked
                    } else {
                        elapsed = await self?.timeSinceLastActivity(generation: candidate, now: now)
                    }
                    guard let elapsed else { return }
                    if elapsed >= timing.heartbeatTimeout {
                        throw DroneTransportError.heartbeatTimedOut
                    }
                }
            }
            _ = try await group.next()
            group.cancelAll()
            throw DroneTransportError.disconnected
        }
    }

    private func receiveIncoming(
        _ envelope: DroneEnvelope,
        generation candidate: UInt64,
        at instant: ContinuousClock.Instant
    ) {
        guard isCurrent(candidate) else { return }
        lastActivity = instant
        let publishInterval = min(timing.heartbeatInterval, .seconds(5))
        if envelope.kind == .heartbeat {
            lastActivityDiagnosticsUpdate = instant
            let timestamp = date()
            diagnostics.lastHeartbeatAt = timestamp
            if case .heartbeat(let heartbeat) = envelope.body {
                diagnostics.lastMachineHeartbeatAt = timestamp
                lastMachineHeartbeatAt = timestamp
                machineStatus = heartbeat.status
                activeJobId = heartbeat.activeJobId
                diagnostics.machineStatus = heartbeat.status
                diagnostics.activeJobId = heartbeat.activeJobId
                diagnostics.record("heartbeat: \(heartbeat.status.rawValue)", at: timestamp)
                onMachineHeartbeat(droneID, heartbeat, timestamp)
            } else {
                diagnostics.record("valid record received", at: timestamp)
            }
            onUpdate(droneID)
        } else if envelope.kind == .harvestReady, case .harvestReady(let artifact) = envelope.body {
            let timestamp = date()
            latestHarvestArtifact = artifact
            diagnostics.record("harvest ready: \(artifact.jobId) (\(artifact.byteCount) bytes)", at: timestamp)
            onHarvestReady(droneID, artifact)
            onUpdate(droneID)
        } else if instant - lastActivityDiagnosticsUpdate >= publishInterval {
            lastActivityDiagnosticsUpdate = instant
            let timestamp = date()
            diagnostics.lastHeartbeatAt = timestamp
            diagnostics.record("valid record received", at: timestamp)
            onUpdate(droneID)
        }
        onEnvelope(droneID, envelope)
    }

    private func timeSinceLastActivity(
        generation candidate: UInt64,
        now: ContinuousClock.Instant
    ) -> Duration? {
        guard isCurrent(candidate) else { return nil }
        return now - lastActivity
    }

    private func transition(_ newState: DroneConnectionState) {
        state = newState
        onUpdate(droneID)
    }

    nonisolated private static func validateIncoming(_ envelope: DroneEnvelope) throws {
        if envelope.kind == .heartbeat, case .heartbeat(let heartbeat) = envelope.body {
            try heartbeat.validate()
            return
        }
        if envelope.kind == .harvestReady, case .harvestReady(let artifact) = envelope.body {
            try DroneToolValidation.validate(harvestArtifact: artifact)
            return
        }
        guard envelope.requestID == nil, envelope.kind == .error, case .error(let body) = envelope.body else { return }
        switch body.code {
        case "unauthorized": throw DroneTransportError.unauthorized
        case "revoked": throw DroneTransportError.revoked
        case "resourceLimit", "busy": throw DroneTransportError.busy
        case "unsupportedVersion", "negotiationFailed": throw DroneTransportError.incompatible
        default: throw DroneTransportError.remoteRejected
        }
    }

    nonisolated private static func issue(for error: any Error) -> DroneConnectionIssue {
        if let error = error as? DroneTransportError { return error.issue }
        if let error = error as? DroneProtocolError {
            switch error {
            case .unauthorized: return .unauthorized
            case .unsupportedVersion, .negotiationFailed: return .incompatible
            case .resourceLimit: return .busy
            case .disconnected, .rejectedRecord: return .disconnected
            default: return .remoteRejected
            }
        }
        return .connectionFailed
    }

    nonisolated private static func terminalState(for issue: DroneConnectionIssue) -> DroneConnectionState {
        switch issue {
        case .pairingRequired:
            .pairing
        case .unauthorized, .revoked, .identityMismatch:
            .unauthorized(issue)
        case .incompatible:
            .incompatible
        default:
            .offline(issue: issue, retryAttempt: nil)
        }
    }

    nonisolated static func reconnectDelay(attempt: Int, unitJitter: Double) -> Duration {
        let cappedAttempt = min(max(attempt, 0), 16)
        let base = min(pow(2.0, Double(cappedAttempt)), 30.0)
        let jitter = min(max(unitJitter, 0), 1)
        return .seconds(base / 2 + base / 2 * jitter)
    }

    nonisolated private static func timeoutCheckInterval(_ timing: DroneSupervisorTiming) -> Duration {
        min(timing.heartbeatInterval, timing.heartbeatTimeout)
    }
}

/// Lock-protected table correlating request-scoped fleet control envelopes
/// (such as `.benchmarkProbe` / `.benchmarkAck` and agent `.create` / `.created`)
/// off `@MainActor` with strict generation isolation and bounded concurrency.
private final class PendingEnvelopeRequests: @unchecked Sendable {
    enum RegistrationResult {
        case registered
        case cancelled
        case disconnected
        case limitExceeded
    }

    private struct Entry {
        let generation: UInt64
        let continuation: CheckedContinuation<DroneEnvelope, any Error>
        var timeoutTask: Task<Void, Never>?
    }

    private static let maxPendingRequests = 64
    private let lock = NSLock()
    private var activeGeneration: UInt64?
    private var entries: [UUID: Entry] = [:]

    func activate(generation: UInt64) {
        let stale: [Entry] = lock.withLock {
            activeGeneration = generation
            let expired = entries.values.filter { $0.generation != generation }
            entries = entries.filter { $0.value.generation == generation }
            return expired
        }
        for entry in stale {
            entry.timeoutTask?.cancel()
            entry.continuation.resume(throwing: DroneTransportError.disconnected)
        }
    }

    func deactivate(generation: UInt64, error: any Error) {
        let dropped: [Entry] = lock.withLock {
            if activeGeneration == generation {
                activeGeneration = nil
            }
            let matching = entries.values.filter { $0.generation == generation }
            entries = entries.filter { $0.value.generation != generation }
            return matching
        }
        for entry in dropped {
            entry.timeoutTask?.cancel()
            entry.continuation.resume(throwing: error)
        }
    }

    func register(
        requestID: UUID,
        generation: UInt64,
        continuation: CheckedContinuation<DroneEnvelope, any Error>
    ) -> RegistrationResult {
        lock.withLock {
            if Task.isCancelled { return .cancelled }
            guard activeGeneration == generation else { return .disconnected }
            guard entries.count < Self.maxPendingRequests, entries[requestID] == nil else {
                return .limitExceeded
            }
            entries[requestID] = Entry(generation: generation, continuation: continuation)
            return .registered
        }
    }

    func attachTimeout(_ task: Task<Void, Never>, for requestID: UUID) {
        let shouldCancel: Bool = lock.withLock {
            guard var entry = entries[requestID] else { return true }
            entry.timeoutTask = task
            entries[requestID] = entry
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func resolve(requestID: UUID, generation: UInt64, envelope: DroneEnvelope) -> Bool {
        let matched: Entry? = lock.withLock {
            guard let entry = entries[requestID], entry.generation == generation else { return nil }
            entries.removeValue(forKey: requestID)
            return entry
        }
        guard let matched else { return false }
        matched.timeoutTask?.cancel()
        matched.continuation.resume(returning: envelope)
        return true
    }

    func fail(requestID: UUID, error: any Error) {
        let matched: Entry? = lock.withLock {
            entries.removeValue(forKey: requestID)
        }
        guard let matched else { return }
        matched.timeoutTask?.cancel()
        matched.continuation.resume(throwing: error)
    }
}

private final class SupervisorActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var activeGeneration: UInt64?
    private var lastActivity: ContinuousClock.Instant?

    func activate(generation: UInt64, at instant: ContinuousClock.Instant) {
        lock.withLock {
            activeGeneration = generation
            lastActivity = instant
        }
    }

    func touch(generation: UInt64, at instant: ContinuousClock.Instant) {
        lock.withLock {
            guard activeGeneration == generation else { return }
            lastActivity = instant
        }
    }

    func clear(generation: UInt64) {
        lock.withLock {
            guard activeGeneration == generation else { return }
            activeGeneration = nil
            lastActivity = nil
        }
    }

    func elapsed(generation: UInt64, now: ContinuousClock.Instant) -> Duration? {
        lock.withLock {
            guard activeGeneration == generation, let lastActivity else { return nil }
            return now - lastActivity
        }
    }
}
