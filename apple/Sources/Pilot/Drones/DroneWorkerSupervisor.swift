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
    private let onEnvelope: ((UUID, DroneEnvelope) -> Void)?
    private let onMachineHeartbeat: (UUID, DroneHeartbeatBody, Date) -> Void
    private let onHarvestReady: (UUID, DroneHarvestArtifact) -> Void
    private let onRouteUpdate: ((UUID, DroneTransportRouteSnapshot) -> Void)?
    private let onPassiveRTT: ((UUID, Double) -> Void)?

    private(set) var state: DroneConnectionState = .pairing
    private(set) var diagnostics = DroneDiagnostics()
    private(set) var machineStatus: DroneMachineStatus = .idle
    private(set) var activeJobId: String?
    private(set) var lastMachineHeartbeatAt: Date?
    private(set) var latestHarvestArtifact: DroneHarvestArtifact?
    private var generation: UInt64 = 0
    private var reconnectAttempt = 0
    private var runTask: Task<Void, Never>?
    private var upgradeTask: Task<Void, Never>?
    private var livenessProbeTask: Task<Void, Never>?
    private var livenessProbeGeneration: UInt64?
    private var upgradingEndpoint: DroneEndpoint?
    private var activeEndpoint: DroneEndpoint?
    private var discoveredBonjourFleetTag: String?
    private var lastBetterPathProbeAt: ContinuousClock.Instant?
    private var connectStartedAt: ContinuousClock.Instant?
    private var lastWakeAt: ContinuousClock.Instant?
    private var isSystemSleeping = false
    private var authCircuitBreaker = DroneAuthCircuitBreaker()
    private var resumptionToken: String?
    private var resumptionTokenIssuedAt: ContinuousClock.Instant?
    private var resumptionTokenFingerprint: String?
    private(set) var connection: (any DroneConnection)?
    private var lastActivity = ContinuousClock.now
    private var lastActivityDiagnosticsUpdate = ContinuousClock.now
    private var isRunning = false
    private var autoEnrollPending: Bool
    private let backoffSleeper = InterruptibleBackoffSleeper()
    private let pendingRequests = PendingEnvelopeRequests()
    private let activityClock = SupervisorActivityClock()
    private let directSink = DirectEnvelopeSink()

    var currentGeneration: UInt64 { generation }
    var currentReconnectAttempt: Int { reconnectAttempt }
    var measuredRTTMs: Double? { diagnostics.smoothedRTTMs ?? diagnostics.keepaliveRTTMs }
    var isAuthCircuitBreakerOpen: Bool { authCircuitBreaker.isOpen }
    var suppressedAuthRetryCount: Int { authCircuitBreaker.suppressedAttempts }
    var hasCachedResumptionToken: Bool { resumptionToken != nil }

    init(
        record: DroneRecord,
        transport: any DroneTransportFactory,
        timing: DroneSupervisorTiming = DroneSupervisorTiming(),
        autoEnroll: Bool = false,
        jitter: @escaping () -> Double = { .random(in: 0..<1) },
        date: @escaping () -> Date = Date.init,
        onUpdate: @escaping (UUID) -> Void,
        onEnvelope: ((UUID, DroneEnvelope) -> Void)? = nil,
        onMachineHeartbeat: @escaping (UUID, DroneHeartbeatBody, Date) -> Void = { _, _, _ in },
        onHarvestReady: @escaping (UUID, DroneHarvestArtifact) -> Void = { _, _ in },
        onRouteUpdate: ((UUID, DroneTransportRouteSnapshot) -> Void)? = nil,
        onPassiveRTT: ((UUID, Double) -> Void)? = nil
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
        self.onRouteUpdate = onRouteUpdate
        self.onPassiveRTT = onPassiveRTT
        diagnostics.lastEndpoint = record.endpoints.first
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        beginGeneration()
    }

    func stop() {
        isRunning = false
        clearResumptionToken()
        retireGeneration(graceful: true)
        transition(.offline(issue: .disconnected, retryAttempt: nil))
    }

    func retry(requestPairing: Bool = false, autoEnroll: Bool = false) {
        isRunning = true
        authCircuitBreaker.reset()
        reconnectAttempt = 0
        transport.resetAuthCircuitBreaker(for: droneID)
        if requestPairing {
            clearResumptionToken()
        }
        if autoEnroll { autoEnrollPending = true }
        beginGeneration(requestPairing: requestPairing)
    }

    func cancelPairing() {
        guard case .connecting = state else { return }
        isRunning = false
        clearResumptionToken()
        retireGeneration(graceful: false)
        transition(.pairing)
    }

    func handleSystemWillSleep() {
        guard isRunning else { return }
        isSystemSleeping = true
        diagnostics.record("system entering sleep", at: date())
        onUpdate(droneID)
    }

    func handleNetworkOrWakeChange(reason: DroneRecoveryTriggerReason = .networkPathChanged) {
        guard isRunning else { return }
        let now = timing.now()
        if reason == .systemWake {
            isSystemSleeping = false
            lastWakeAt = now
        }
        if authCircuitBreaker.blocksAutomaticRetry(forFingerprint: record.verifiedIdentityFingerprint) {
            authCircuitBreaker.recordSuppressedAttempt()
            return
        }
        switch state {
        case .pairing, .unauthorized, .incompatible, .forgetting:
            return
        case .offline, .busy:
            reconnectAttempt = 0
            diagnostics.record("recovery triggered (\(reason.rawValue))", at: date())
            if backoffSleeper.interrupt() {
                onUpdate(droneID)
            } else if runTask == nil {
                beginGeneration()
            }
        case .connecting:
            reconnectAttempt = 0
            let recentlyStarted = connectStartedAt.map { now - $0 < timing.reconnectCoalesceWindow } ?? false
            let startedAfterWake = lastWakeAt.flatMap { wake in
                connectStartedAt.map { $0 >= wake }
            } ?? false
            if recentlyStarted && (reason != .systemWake || startedAfterWake) {
                return
            }
            diagnostics.record("restarting connect (\(reason.rawValue))", at: date())
            beginGeneration()
        case .connected:
            probeLiveness(reason: reason)
        }
    }

    func probeLiveness(reason: DroneRecoveryTriggerReason = .systemWake) {
        guard isRunning, state.isConnected, let activeConnection = connection else { return }
        let expectedGeneration = generation
        if livenessProbeTask != nil, livenessProbeGeneration == expectedGeneration {
            return
        }
        livenessProbeTask?.cancel()
        livenessProbeGeneration = expectedGeneration
        let probeTimeout = min(timing.wakeProbeTimeout, .seconds(2))
        livenessProbeTask = Task { [weak self] in
            let alive = await activeConnection.probeLiveness(timeout: probeTimeout)
            guard let self, !Task.isCancelled else { return }
            self.finishLivenessProbe(
                alive: alive,
                expectedGeneration: expectedGeneration,
                reason: reason
            )
        }
    }

    func updateDiscoveredFleetTag(_ fleetTag: String?) {
        discoveredBonjourFleetTag = fleetTag
    }

    func notifyLANEndpointDiscovered(_ endpoint: DroneEndpoint) {
        guard !authCircuitBreaker.blocksAutomaticRetry(forFingerprint: record.verifiedIdentityFingerprint),
              state.isConnected,
              endpoint.isLANPreferred,
              record.verifiedIdentityFingerprint != nil,
              activeEndpoint?.isLANPreferred != true
        else { return }
        probeAndPromoteLAN(endpoint, bypassCooldown: true)
    }

    func updateRecord(_ record: DroneRecord) {
        let endpointsChanged = self.record.endpoints != record.endpoints
        let identityChanged = self.record.verifiedIdentityFingerprint
            != record.verifiedIdentityFingerprint
        self.record = record
        if identityChanged {
            clearResumptionToken()
            retry()
            return
        }
        guard endpointsChanged else { return }
        if authCircuitBreaker.blocksAutomaticRetry(forFingerprint: record.verifiedIdentityFingerprint) {
            authCircuitBreaker.recordSuppressedAttempt()
            return
        }
        if state.isConnected {
            if activeEndpoint?.isLANPreferred != true,
               let lanEndpoint = record.endpoints.first(where: \.isLANPreferred),
               record.verifiedIdentityFingerprint != nil {
                probeAndPromoteLAN(lanEndpoint, bypassCooldown: true)
                return
            }
            if let activeEndpoint, record.endpoints.contains(activeEndpoint) {
                return
            }
        }
        retry()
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

    /// Passive RTT ingestion hook for keepalive echoes (`DRONE-REX-07`), updating
    /// both transport BDP pacing and `DroneStore`'s route-keyed `DroneBenchmarkCache`.
    func recordPassiveRTT(_ rttMs: Double) {
        guard rttMs.isFinite, rttMs >= 0 else { return }
        connection?.recordPassiveRTT(rttMs / 1_000.0, throughputBytesPerSec: nil)
        onPassiveRTT?(droneID, rttMs)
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

    /// Submits a validated request-scoped envelope in strict caller wire order
    /// (preserving sequential chunk ordering for pipelined benchmarks) and returns
    /// a cancellation-safe async closure awaiting its correlated reply.
    func startEnvelopeRequest(
        _ envelope: DroneEnvelope,
        timeout: Duration = .seconds(DroneLimits.requestTimeout)
    ) async throws -> @Sendable () async throws -> DroneEnvelope {
        try envelope.validate()
        guard let requestID = envelope.requestID else {
            throw DroneProtocolError.malformedMessage
        }
        guard state.isConnected, let activeConnection = connection else {
            throw DroneTransportError.disconnected
        }
        let activeGeneration = generation
        let pending = pendingRequests
        let box = PendingEnvelopeReplyBox()
        switch pending.registerBox(requestID: requestID, generation: activeGeneration, box: box) {
        case .registered:
            break
        case .cancelled:
            throw CancellationError()
        case .disconnected:
            throw DroneTransportError.disconnected
        case .limitExceeded:
            throw DroneProtocolError.resourceLimit
        }

        do {
            try await activeConnection.send(envelope)
        } catch {
            pending.fail(requestID: requestID, error: error)
            throw error
        }

        let timeoutTask = Task {
            do {
                try await Task.sleep(for: timeout)
                pending.fail(requestID: requestID, error: DroneTransportError.timedOut)
            } catch {}
        }
        pending.attachTimeout(timeoutTask, for: requestID)

        return {
            try await withTaskCancellationHandler {
                try await box.awaitResult()
            } onCancel: {
                pending.fail(requestID: requestID, error: CancellationError())
            }
        }
    }

    func setDirectEnvelopeConsumer(
        forGeneration generation: UInt64,
        _ consumer: (@Sendable (DroneEnvelope) async -> Void)?
    ) {
        directSink.set(consumer, forGeneration: generation)
    }

    func clearDirectEnvelopeConsumer(forGeneration generation: UInt64) {
        directSink.clear(generation: generation)
    }

    nonisolated static func orderedEndpointsForHappyEyeballs(_ endpoints: [DroneEndpoint]) -> [DroneEndpoint] {
        let lan = endpoints.filter(\.isLANPreferred)
        let wan = endpoints.filter { !$0.isLANPreferred }
        guard !lan.isEmpty, !wan.isEmpty else { return endpoints }
        var interleaved: [DroneEndpoint] = []
        interleaved.reserveCapacity(endpoints.count)
        let maxCount = max(lan.count, wan.count)
        for index in 0 ..< maxCount {
            if index < lan.count { interleaved.append(lan[index]) }
            if index < wan.count { interleaved.append(wan[index]) }
        }
        return interleaved
    }

    nonisolated static func reconnectDelay(attempt: Int, unitJitter: Double) -> Duration {
        DroneReconnectBackoffPolicy.default.delay(forAttempt: attempt, unitJitter: unitJitter)
    }
}

private extension DroneWorkerSupervisor {
    func clearResumptionToken() {
        resumptionToken = nil
        resumptionTokenIssuedAt = nil
        resumptionTokenFingerprint = nil
    }

    func activeResumptionToken(
        expectedIdentityFingerprint: String?,
        requestPairing: Bool,
        autoEnroll: Bool,
        isUpgradeProbe: Bool
    ) -> String? {
        guard !requestPairing, !autoEnroll, !isUpgradeProbe,
              let expectedIdentityFingerprint,
              let token = resumptionToken,
              resumptionTokenFingerprint == expectedIdentityFingerprint,
              let issuedAt = resumptionTokenIssuedAt,
              timing.now() - issuedAt < timing.sessionResumeWindow
        else { return nil }
        return token
    }

    func updateResumptionState(from peer: DroneAuthenticatedPeer, at instant: ContinuousClock.Instant) {
        if peer.hello.capabilities.contains(DroneProtocol.sessionResumeCapability) {
            if let nextToken = peer.hello.resumptionToken {
                resumptionToken = nextToken
                resumptionTokenIssuedAt = instant
                resumptionTokenFingerprint = peer.identityFingerprint
            }
            if peer.hello.sessionResumed == true {
                diagnostics.sessionResumedCount += 1
                diagnostics.record("session resumed in 1 RTT", at: date())
            }
        } else {
            clearResumptionToken()
        }
    }

    func finishLivenessProbe(
        alive: Bool,
        expectedGeneration: UInt64,
        reason: DroneRecoveryTriggerReason
    ) {
        if livenessProbeGeneration == expectedGeneration {
            livenessProbeTask = nil
            livenessProbeGeneration = nil
        }
        guard isCurrent(expectedGeneration), state.isConnected else { return }
        if alive {
            let now = timing.now()
            lastActivity = now
            activityClock.markPublished(generation: expectedGeneration, at: now)
        } else {
            reconnectAttempt = 0
            diagnostics.record("liveness probe failed (\(reason.rawValue)); reconnecting", at: date())
            beginGeneration()
        }
    }

    func beginGeneration(requestPairing: Bool = false) {
        retireGeneration(graceful: false)
        generation &+= 1
        connectStartedAt = timing.now()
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

    func retireGeneration(graceful: Bool) {
        let previous = generation
        generation &+= 1
        pendingRequests.deactivate(generation: previous, error: DroneTransportError.disconnected)
        directSink.clear(generation: previous)
        activityClock.clear(generation: previous)
        backoffSleeper.cancelAll()
        livenessProbeTask?.cancel()
        livenessProbeTask = nil
        livenessProbeGeneration = nil
        upgradeTask?.cancel()
        upgradeTask = nil
        upgradingEndpoint = nil
        activeEndpoint = nil
        connectStartedAt = nil
        runTask?.cancel()
        runTask = nil
        if graceful {
            connection?.closeGracefully()
        } else {
            connection?.close()
        }
        connection = nil
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        isRunning && generation == candidate && !Task.isCancelled
    }

    func makeTransportRequest(
        endpoint: DroneEndpoint,
        expectedIdentityFingerprint: String?,
        requestPairing: Bool,
        autoEnroll: Bool,
        raceToken: UUID?,
        isUpgradeProbe: Bool
    ) -> DroneTransportRequest {
        let token = activeResumptionToken(
            expectedIdentityFingerprint: expectedIdentityFingerprint,
            requestPairing: requestPairing,
            autoEnroll: autoEnroll,
            isUpgradeProbe: isUpgradeProbe
        )
        return DroneTransportRequest(
            droneID: droneID,
            endpoint: endpoint,
            expectedIdentityFingerprint: expectedIdentityFingerprint,
            hello: DroneHello(
                capabilities: DroneProtocol.supportedCapabilities,
                resumptionToken: token
            ),
            requestPairing: requestPairing,
            autoEnroll: autoEnroll,
            raceToken: raceToken,
            isUpgradeProbe: isUpgradeProbe,
            bonjourFleetTag: endpoint.isBonjour ? discoveredBonjourFleetTag : nil
        )
    }

    func handleTerminalFailure(_ issue: DroneConnectionIssue) {
        if DroneAuthCircuitBreaker.isNonRetryable(issue) {
            authCircuitBreaker.trip(
                issue: issue,
                fingerprint: record.verifiedIdentityFingerprint,
                at: timing.now()
            )
            clearResumptionToken()
        }
        transition(Self.terminalState(for: issue))
        runTask = nil
    }

    func sleepBackoff(issue: DroneConnectionIssue) async -> Bool {
        let delay = timing.backoffPolicy.delay(forAttempt: reconnectAttempt, unitJitter: jitter())
        reconnectAttempt += 1
        if issue == .busy {
            transition(.busy(retryAttempt: reconnectAttempt))
        } else {
            transition(.offline(issue: issue, retryAttempt: reconnectAttempt))
        }
        diagnostics.record("retry scheduled in \(delay)", at: date())
        onUpdate(droneID)
        switch await backoffSleeper.sleep(delay, using: timing.sleep) {
        case .completed:
            return true
        case .interrupted:
            reconnectAttempt = 0
            return true
        case .cancelled:
            return false
        }
    }

    func run(
        generation candidate: UInt64,
        requestPairing: Bool,
        preauthenticated: (endpoint: DroneEndpoint, connection: any DroneConnection)? = nil
    ) async {
        var pairing = requestPairing

        if let promoted = preauthenticated {
            guard isCurrent(candidate) else {
                promoted.connection.close()
                return
            }
            do {
                defer {
                    pendingRequests.deactivate(generation: candidate, error: DroneTransportError.disconnected)
                    directSink.clear(generation: candidate)
                    activityClock.clear(generation: candidate)
                    promoted.connection.close()
                }
                try await supervise(promoted.connection, generation: candidate)
                throw DroneTransportError.disconnected
            } catch {
                guard isCurrent(candidate) else { return }
                connection = nil
                activeEndpoint = nil
                let issue = Self.issue(for: error)
                diagnostics.lastIssue = issue
                diagnostics.lastFailureStage = transport.lastConnectStage(for: droneID)
                diagnostics.record("connection ended: \(issue.rawValue)", at: date())
                onUpdate(droneID)
                guard !issue.isTerminal else {
                    handleTerminalFailure(issue)
                    return
                }
                guard await sleepBackoff(issue: issue) else { return }
            }
        }

        while isCurrent(candidate) {
            var lastIssue = DroneConnectionIssue.connectionFailed
            connectStartedAt = timing.now()
            if !pairing,
               record.endpoints.count > 1,
               let expectedFingerprint = record.verifiedIdentityFingerprint {
                let result = await connectRacing(
                    endpoints: record.endpoints,
                    expectedFingerprint: expectedFingerprint,
                    generation: candidate
                )
                guard isCurrent(candidate) else {
                    if case .success(let winner) = result { winner.connection.close() }
                    return
                }
                switch result {
                case .success(let winner):
                    let shouldReturn = await activateAndSupervise(
                        winner.connection,
                        endpoint: winner.endpoint,
                        generation: candidate,
                        pairing: &pairing,
                        lastIssue: &lastIssue
                    )
                    if shouldReturn { return }
                case .failure(let error):
                    let issue = Self.issue(for: error)
                    let stage = transport.lastConnectStage(for: droneID)
                    diagnostics.lastIssue = issue
                    diagnostics.lastFailureStage = stage
                    let stageSuffix = stage.map { " (\($0.rawValue))" } ?? ""
                    diagnostics.record("connection ended\(stageSuffix): \(issue.rawValue)", at: date())
                    onUpdate(droneID)
                    lastIssue = issue
                    guard !issue.isTerminal else {
                        handleTerminalFailure(issue)
                        return
                    }
                }
            } else {
                for endpoint in record.endpoints {
                    guard isCurrent(candidate) else { return }
                    diagnostics.connectAttempts += 1
                    diagnostics.lastEndpoint = endpoint
                    diagnostics.record("connecting to \(endpoint.displayText)", at: date())
                    transition(.connecting(attempt: diagnostics.connectAttempts))

                    do {
                        let connection = try await transport.connect(makeTransportRequest(
                            endpoint: endpoint,
                            expectedIdentityFingerprint: record.verifiedIdentityFingerprint,
                            requestPairing: pairing,
                            autoEnroll: autoEnrollPending && !pairing,
                            raceToken: nil,
                            isUpgradeProbe: false
                        ))
                        guard isCurrent(candidate) else {
                            connection.close()
                            return
                        }
                        let shouldReturn = await activateAndSupervise(
                            connection,
                            endpoint: endpoint,
                            generation: candidate,
                            pairing: &pairing,
                            lastIssue: &lastIssue
                        )
                        if shouldReturn { return }
                    } catch {
                        // A retired task must never clear or close its replacement connection.
                        guard isCurrent(candidate) else { return }
                        connection = nil
                        activeEndpoint = nil
                        let issue = Self.issue(for: error)
                        let stage = transport.lastConnectStage(for: droneID)
                        diagnostics.lastIssue = issue
                        diagnostics.lastFailureStage = stage
                        let stageSuffix = stage.map { " (\($0.rawValue))" } ?? ""
                        diagnostics.record("connection ended\(stageSuffix): \(issue.rawValue)", at: date())
                        onUpdate(droneID)
                        lastIssue = issue
                        guard !issue.isTerminal else {
                            handleTerminalFailure(issue)
                            return
                        }
                    }
                }
            }

            guard isCurrent(candidate) else { return }
            pairing = false
            guard await sleepBackoff(issue: lastIssue) else { return }
        }
    }

    func activateAndSupervise(
        _ connection: any DroneConnection,
        endpoint: DroneEndpoint,
        generation candidate: UInt64,
        pairing: inout Bool,
        lastIssue: inout DroneConnectionIssue
    ) async -> Bool {
        do {
            // This generation owns this connection even if validation or supervision fails.
            defer {
                pendingRequests.deactivate(generation: candidate, error: DroneTransportError.disconnected)
                directSink.clear(generation: candidate)
                activityClock.clear(generation: candidate)
                connection.close()
            }
            try connection.peer.validate()
            if let expected = record.verifiedIdentityFingerprint,
               connection.peer.identityFingerprint != expected,
               !connection.peer.verifiedKeyRotation {
                throw DroneTransportError.identityMismatch
            }
            record.verifiedIdentityFingerprint = connection.peer.identityFingerprint
            authCircuitBreaker.reset()
            reconnectAttempt = 0
            pairing = false
            autoEnrollPending = false
            self.connection = connection
            self.activeEndpoint = endpoint
            let connectedAt = timing.now()
            lastActivity = connectedAt
            lastActivityDiagnosticsUpdate = connectedAt
            activityClock.activate(generation: candidate, at: connectedAt)
            pendingRequests.activate(generation: candidate)
            machineStatus = .idle
            activeJobId = nil
            diagnostics.machineStatus = .idle
            diagnostics.activeJobId = nil
            diagnostics.lastEndpoint = endpoint
            diagnostics.lastFailureStage = nil
            diagnostics.routeSnapshot = connection.routeSnapshot
            diagnostics.isPathViable = true
            if let rtt = connection.latestRTTSample {
                diagnostics.keepaliveRTTMs = rtt.lastRTTMs
                diagnostics.smoothedRTTMs = rtt.smoothedRTTMs
            }
            if let initialRoute = connection.routeSnapshot {
                onRouteUpdate?(droneID, initialRoute)
            }
            diagnostics.successfulConnections += 1
            diagnostics.lastIssue = nil
            diagnostics.record("authenticated and negotiated via \(endpoint.displayText)", at: date())
            updateResumptionState(from: connection.peer, at: connectedAt)
            attachConnectionCallbacks(connection, generation: candidate)
            subscribeToPushEventsIfSupported(on: connection, generation: candidate)
            transition(.connected(connection.peer))
            try await supervise(connection, generation: candidate)
            throw DroneTransportError.disconnected
        } catch {
            // A retired task must never clear or close its replacement connection.
            guard isCurrent(candidate) else { return true }
            self.connection = nil
            self.activeEndpoint = nil
            let issue = Self.issue(for: error)
            let stage = transport.lastConnectStage(for: droneID)
            diagnostics.lastIssue = issue
            diagnostics.lastFailureStage = stage
            let stageSuffix = stage.map { " (\($0.rawValue))" } ?? ""
            diagnostics.record("connection ended\(stageSuffix): \(issue.rawValue)", at: date())
            onUpdate(droneID)
            lastIssue = issue
            if issue.isTerminal {
                handleTerminalFailure(issue)
                return true
            }
            return false
        }
    }

    enum RaceStepResult: Sendable {
        case connected(endpoint: DroneEndpoint, connection: any DroneConnection)
        case failed(endpoint: DroneEndpoint, error: any Error)
        case headStartElapsed
    }

    func addRaceAttempt(
        endpoint: DroneEndpoint,
        expectedFingerprint: String,
        raceToken: UUID,
        to group: inout TaskGroup<RaceStepResult>
    ) {
        diagnostics.connectAttempts += 1
        diagnostics.lastEndpoint = endpoint
        diagnostics.record("racing \(endpoint.displayText)", at: date())
        transition(.connecting(attempt: diagnostics.connectAttempts))
        let request = makeTransportRequest(
            endpoint: endpoint,
            expectedIdentityFingerprint: expectedFingerprint,
            requestPairing: false,
            autoEnroll: autoEnrollPending,
            raceToken: raceToken,
            isUpgradeProbe: false
        )
        let factory = transport
        group.addTask {
            do {
                let conn = try await factory.connect(request)
                return .connected(endpoint: endpoint, connection: conn)
            } catch {
                return .failed(endpoint: endpoint, error: error)
            }
        }
    }

    private func connectRacing(
        endpoints: [DroneEndpoint],
        expectedFingerprint: String,
        generation candidate: UInt64
    ) async -> Result<(endpoint: DroneEndpoint, connection: any DroneConnection), any Error> {
        let ordered = Self.orderedEndpointsForHappyEyeballs(endpoints)
        let raceToken = UUID()
        let maxInFlight = DroneLANTransport.maxConcurrentRaceAttemptsPerPeer
        let hasLANHeadStart = ordered.first?.isLANPreferred == true
            && ordered.dropFirst().contains(where: { !$0.isLANPreferred })

        return await withTaskGroup(of: RaceStepResult.self) { group in
            var nextIndex = 0
            var inFlightEndpoints = 0
            var waitingForHeadStart = false
            var terminalError: (any Error)?
            var lastError: (any Error) = DroneTransportError.connectionFailed

            if nextIndex < ordered.count, isCurrent(candidate) {
                let endpoint = ordered[nextIndex]
                nextIndex += 1
                inFlightEndpoints += 1
                addRaceAttempt(
                    endpoint: endpoint,
                    expectedFingerprint: expectedFingerprint,
                    raceToken: raceToken,
                    to: &group
                )
            }

            if nextIndex < ordered.count {
                if hasLANHeadStart, timing.happyEyeballsHeadStart > .zero {
                    waitingForHeadStart = true
                    let delay = timing.happyEyeballsHeadStart
                    let sleepFn = timing.sleep
                    group.addTask {
                        try? await sleepFn(delay)
                        return .headStartElapsed
                    }
                } else {
                    while inFlightEndpoints < maxInFlight, nextIndex < ordered.count, isCurrent(candidate) {
                        let endpoint = ordered[nextIndex]
                        nextIndex += 1
                        inFlightEndpoints += 1
                        addRaceAttempt(
                            endpoint: endpoint,
                            expectedFingerprint: expectedFingerprint,
                            raceToken: raceToken,
                            to: &group
                        )
                    }
                }
            }

            var winner: (endpoint: DroneEndpoint, connection: any DroneConnection)?

            while let result = await group.next() {
                switch result {
                case .headStartElapsed:
                    guard winner == nil, waitingForHeadStart else { continue }
                    waitingForHeadStart = false
                    while inFlightEndpoints < maxInFlight, nextIndex < ordered.count, isCurrent(candidate) {
                        let endpoint = ordered[nextIndex]
                        nextIndex += 1
                        inFlightEndpoints += 1
                        addRaceAttempt(
                            endpoint: endpoint,
                            expectedFingerprint: expectedFingerprint,
                            raceToken: raceToken,
                            to: &group
                        )
                    }

                case .connected(let endpoint, let conn):
                    inFlightEndpoints -= 1
                    if winner != nil || !isCurrent(candidate) {
                        conn.close()
                        continue
                    }
                    do {
                        try conn.peer.validate()
                        if conn.peer.identityFingerprint != expectedFingerprint,
                           !conn.peer.verifiedKeyRotation {
                            conn.close()
                            terminalError = DroneTransportError.identityMismatch
                            group.cancelAll()
                            continue
                        }
                        winner = (endpoint, conn)
                        group.cancelAll()
                    } catch {
                        conn.close()
                        if Self.issue(for: error).isTerminal {
                            terminalError = error
                            group.cancelAll()
                        } else {
                            lastError = error
                            if waitingForHeadStart { waitingForHeadStart = false }
                            while inFlightEndpoints < maxInFlight, nextIndex < ordered.count, isCurrent(candidate) {
                                let nextEndpoint = ordered[nextIndex]
                                nextIndex += 1
                                inFlightEndpoints += 1
                                addRaceAttempt(
                                    endpoint: nextEndpoint,
                                    expectedFingerprint: expectedFingerprint,
                                    raceToken: raceToken,
                                    to: &group
                                )
                            }
                        }
                    }

                case .failed(let endpoint, let error):
                    inFlightEndpoints -= 1
                    guard winner == nil else { continue }
                    if error is CancellationError { continue }
                    let issue = Self.issue(for: error)
                    diagnostics.record("race candidate \(endpoint.displayText) failed: \(issue.rawValue)", at: date())
                    if issue.isTerminal {
                        if terminalError == nil { terminalError = error }
                    } else {
                        lastError = error
                    }
                    if waitingForHeadStart {
                        waitingForHeadStart = false
                    }
                    while inFlightEndpoints < maxInFlight, nextIndex < ordered.count, isCurrent(candidate) {
                        let nextEndpoint = ordered[nextIndex]
                        nextIndex += 1
                        inFlightEndpoints += 1
                        addRaceAttempt(
                            endpoint: nextEndpoint,
                            expectedFingerprint: expectedFingerprint,
                            raceToken: raceToken,
                            to: &group
                        )
                    }
                }

                if winner == nil && inFlightEndpoints == 0 && !waitingForHeadStart && nextIndex >= ordered.count {
                    group.cancelAll()
                    break
                }
            }

            if let winner {
                return .success(winner)
            }
            return .failure(terminalError ?? lastError)
        }
    }

    func attachConnectionCallbacks(
        _ connection: any DroneConnection,
        generation candidate: UInt64
    ) {
        connection.setOnRouteUpdate { [weak self] snapshot in
            Task { @MainActor in
                self?.applyRouteUpdate(snapshot, generation: candidate)
            }
        }
        connection.setOnBetterPathAvailable { [weak self] in
            Task { @MainActor in
                self?.handleBetterPathAvailable(generation: candidate)
            }
        }
        connection.setOnViabilityChanged { [weak self] isViable in
            Task { @MainActor in
                self?.applyViabilityUpdate(isViable, generation: candidate)
            }
        }
        connection.setOnRTTUpdate { [weak self] sample in
            Task { @MainActor in
                self?.applyRTTUpdate(sample, generation: candidate)
            }
        }
    }

    func applyViabilityUpdate(_ isViable: Bool, generation candidate: UInt64) {
        guard isCurrent(candidate) else { return }
        if diagnostics.isPathViable != isViable {
            diagnostics.isPathViable = isViable
            diagnostics.record(isViable ? "path became viable" : "path lost viability", at: date())
            onUpdate(droneID)
        }
        if !isViable {
            probeLiveness(reason: .pathNonViable)
        }
    }

    func applyRTTUpdate(_ sample: DroneRTTSample, generation candidate: UInt64) {
        guard isCurrent(candidate) else { return }
        let roundedLast = (sample.lastRTTMs * 10).rounded() / 10
        let roundedSmoothed = (sample.smoothedRTTMs * 10).rounded() / 10
        let changed = diagnostics.keepaliveRTTMs == nil
            || diagnostics.smoothedRTTMs == nil
            || abs((diagnostics.smoothedRTTMs ?? 0) - roundedSmoothed) >= 0.5
            || abs((diagnostics.keepaliveRTTMs ?? 0) - roundedLast) >= 0.5
        diagnostics.keepaliveRTTMs = roundedLast
        diagnostics.smoothedRTTMs = roundedSmoothed
        onPassiveRTT?(droneID, sample.lastRTTMs)
        if changed {
            onUpdate(droneID)
        }
    }

    private func applyRouteUpdate(
        _ snapshot: DroneTransportRouteSnapshot,
        generation candidate: UInt64
    ) {
        guard isCurrent(candidate) else { return }
        guard diagnostics.routeSnapshot != snapshot else { return }
        diagnostics.routeSnapshot = snapshot
        if snapshot.hasLowMTUWarning, let mtu = snapshot.interfaceMTU {
            let iface = snapshot.interfaceName ?? snapshot.interfaceType.rawValue
            diagnostics.record(
                "low MTU warning: \(iface) MTU \(mtu) < \(DroneTransportRouteSnapshot.minimumRecommendedMTU)",
                at: date()
            )
        }
        onRouteUpdate?(droneID, snapshot)
        onUpdate(droneID)
    }

    private func handleBetterPathAvailable(generation candidate: UInt64) {
        guard isCurrent(candidate), state.isConnected, record.verifiedIdentityFingerprint != nil else { return }
        let preferredEndpoint: DroneEndpoint?
        if activeEndpoint?.isLANPreferred != true,
           let lanEndpoint = record.endpoints.first(where: \.isLANPreferred) {
            preferredEndpoint = lanEndpoint
        } else if diagnostics.routeSnapshot?.isExpensive == true || diagnostics.routeSnapshot?.isConstrained == true {
            preferredEndpoint = record.endpoints.first
        } else {
            preferredEndpoint = nil
        }
        guard let target = preferredEndpoint else { return }
        probeAndPromoteLAN(target, bypassCooldown: false)
    }

    private func probeAndPromoteLAN(_ endpoint: DroneEndpoint, bypassCooldown: Bool) {
        guard state.isConnected,
              let expectedFingerprint = record.verifiedIdentityFingerprint
        else { return }
        if !bypassCooldown, let last = lastBetterPathProbeAt, timing.now() - last < timing.upgradeProbeCooldown {
            return
        }
        if upgradeTask != nil, upgradingEndpoint == endpoint {
            return
        }
        upgradeTask?.cancel()
        lastBetterPathProbeAt = timing.now()
        upgradingEndpoint = endpoint
        let baseGeneration = generation
        diagnostics.record("probing LAN upgrade via \(endpoint.displayText)", at: date())
        onUpdate(droneID)
        let request = makeTransportRequest(
            endpoint: endpoint,
            expectedIdentityFingerprint: expectedFingerprint,
            requestPairing: false,
            autoEnroll: false,
            raceToken: nil,
            isUpgradeProbe: true
        )
        upgradeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let replacement = try await self.transport.connect(request)
                self.upgradeTask = nil
                self.upgradingEndpoint = nil
                guard self.isCurrent(baseGeneration), self.state.isConnected else {
                    replacement.close()
                    return
                }
                try replacement.peer.validate()
                guard replacement.peer.identityFingerprint == expectedFingerprint
                    || replacement.peer.verifiedKeyRotation
                else {
                    replacement.close()
                    self.diagnostics.record("LAN upgrade probe rejected: identityMismatch", at: self.date())
                    self.onUpdate(self.droneID)
                    return
                }
                self.promoteAuthenticatedConnection(
                    replacement,
                    endpoint: endpoint,
                    expectedGeneration: baseGeneration
                )
            } catch {
                self.upgradeTask = nil
                self.upgradingEndpoint = nil
                guard self.isCurrent(baseGeneration), !(error is CancellationError) else { return }
                let issue = Self.issue(for: error)
                self.diagnostics.record("LAN upgrade probe failed: \(issue.rawValue)", at: self.date())
                self.onUpdate(self.droneID)
            }
        }
    }

    private func promoteAuthenticatedConnection(
        _ replacement: any DroneConnection,
        endpoint: DroneEndpoint,
        expectedGeneration: UInt64
    ) {
        guard isCurrent(expectedGeneration), state.isConnected else {
            replacement.close()
            return
        }
        let previousTask = runTask
        let previousConnection = connection

        generation &+= 1
        let promotedGeneration = generation
        diagnostics.generation = promotedGeneration
        diagnostics.lastEndpoint = endpoint
        diagnostics.lastFailureStage = nil
        diagnostics.routeSnapshot = replacement.routeSnapshot
        diagnostics.isPathViable = true
        if let rtt = replacement.latestRTTSample {
            diagnostics.keepaliveRTTMs = rtt.lastRTTMs
            diagnostics.smoothedRTTMs = rtt.smoothedRTTMs
        }
        if let promotedRoute = replacement.routeSnapshot {
            onRouteUpdate?(droneID, promotedRoute)
        }
        diagnostics.successfulConnections += 1
        diagnostics.lastIssue = nil
        diagnostics.record("promoted make-before-break to \(endpoint.displayText)", at: date())

        record.verifiedIdentityFingerprint = replacement.peer.identityFingerprint
        authCircuitBreaker.reset()
        reconnectAttempt = 0
        autoEnrollPending = false
        self.connection = replacement
        self.activeEndpoint = endpoint
        let connectedAt = timing.now()
        lastActivity = connectedAt
        lastActivityDiagnosticsUpdate = connectedAt
        activityClock.activate(generation: promotedGeneration, at: connectedAt)
        pendingRequests.activate(generation: promotedGeneration)
        updateResumptionState(from: replacement.peer, at: connectedAt)
        attachConnectionCallbacks(replacement, generation: promotedGeneration)
        subscribeToPushEventsIfSupported(on: replacement, generation: promotedGeneration)

        runTask = Task { [weak self] in
            guard let self else { return }
            await self.run(
                generation: promotedGeneration,
                requestPairing: false,
                preauthenticated: (endpoint, replacement)
            )
        }
        transition(.connected(replacement.peer))

        // Retire the replaced generation strictly AFTER the replacement is live.
        previousTask?.cancel()
        previousConnection?.close()
    }

    private func supervise(
        _ connection: any DroneConnection,
        generation candidate: UInt64
    ) async throws {
        let hasMainActorEnvelopeHandler = onEnvelope != nil
        try await Self.runSupervise(
            supervisor: self,
            connection: connection,
            generation: candidate,
            timing: timing,
            pending: pendingRequests,
            clock: activityClock,
            directSink: directSink,
            hasMainActorEnvelopeHandler: hasMainActorEnvelopeHandler
        )
    }

    func receiveMainActorControl(
        _ envelope: DroneEnvelope,
        generation candidate: UInt64,
        at instant: ContinuousClock.Instant
    ) {
        guard isCurrent(candidate) else { return }
        lastActivity = instant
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
                onMachineHeartbeat(droneID, heartbeat, timestamp)
            }
            onUpdate(droneID)
        } else if envelope.kind == .harvestReady, case .harvestReady(let artifact) = envelope.body {
            let timestamp = date()
            latestHarvestArtifact = artifact
            diagnostics.record("harvest ready: \(artifact.jobId) (\(artifact.byteCount) bytes)", at: timestamp)
            onHarvestReady(droneID, artifact)
            onUpdate(droneID)
        } else if envelope.kind == .event, case .event(let wireEvent) = envelope.body {
            applyWireEvent(wireEvent, at: date())
        }
        onEnvelope?(droneID, envelope)
    }

    func notifyMachineHeartbeatFromEvent(_ heartbeat: DroneHeartbeatBody, at timestamp: Date) {
        diagnostics.lastMachineHeartbeatAt = timestamp
        lastMachineHeartbeatAt = timestamp
        onMachineHeartbeat(droneID, heartbeat, timestamp)
    }

    func notifyHarvestReadyFromEvent(_ artifact: DroneHarvestArtifact, at timestamp: Date) {
        latestHarvestArtifact = artifact
        diagnostics.record("harvest ready: \(artifact.jobId) (\(artifact.byteCount) bytes)", at: timestamp)
        onHarvestReady(droneID, artifact)
        onUpdate(droneID)
    }

    func publishThrottledActivity(
        generation candidate: UInt64,
        at instant: ContinuousClock.Instant
    ) {
        guard isCurrent(candidate) else { return }
        lastActivity = instant
        lastActivityDiagnosticsUpdate = instant
        diagnostics.lastHeartbeatAt = date()
        onUpdate(droneID)
    }

    private func deliverMainActorEnvelope(
        _ envelope: DroneEnvelope,
        generation candidate: UInt64
    ) {
        guard isCurrent(candidate) else { return }
        onEnvelope?(droneID, envelope)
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

    nonisolated static func timeoutCheckInterval(_ timing: DroneSupervisorTiming) -> Duration {
        min(timing.heartbeatInterval, timing.heartbeatTimeout)
    }
}

private extension DroneWorkerSupervisor {
    /// Runs the connection receive loop strictly off `@MainActor`.
    /// When `connection.managesTransportKeepalive` is `true` (real `DroneLANTransport`),
    /// keepalive pings, echo RTT, and busy-aware liveness run in the single unified
    /// monotonic timer on `ioQueue` with zero duplicate supervisor heartbeat tasks.
    /// For mock/scripted connections, a single busy-aware monotonic keepalive loop runs here.
    nonisolated static func runSupervise(
        supervisor: DroneWorkerSupervisor,
        connection: any DroneConnection,
        generation candidate: UInt64,
        timing: DroneSupervisorTiming,
        pending: PendingEnvelopeRequests,
        clock: SupervisorActivityClock,
        directSink: DirectEnvelopeSink,
        hasMainActorEnvelopeHandler: Bool
    ) async throws {
        let publishInterval = min(timing.heartbeatInterval, .seconds(5))
        let keepaliveBox = SupervisorKeepaliveTrackerBox(
            now: timing.now(),
            interval: timing.heartbeatInterval,
            timeout: timing.heartbeatTimeout
        )
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak supervisor] in
                while !Task.isCancelled {
                    let envelope = try await connection.receive()
                    try Self.validateIncoming(envelope)
                    let now = timing.now()
                    keepaliveBox.markInboundFrame(at: now)
                    if envelope.kind == .heartbeat, case .keepalive(let keepalive) = envelope.body {
                        if let pingID = keepalive.pingID {
                            let pong = DroneEnvelope(
                                kind: .heartbeat,
                                body: .keepalive(.pong(echoID: pingID, echoSentAtMicros: keepalive.sentAtMicros))
                            )
                            try await connection.send(pong)
                        }
                        if let echoID = keepalive.echoID,
                           let sample = keepaliveBox.recordEchoReceived(echoID: echoID, at: now) {
                            Task { @MainActor [weak supervisor] in
                                supervisor?.applyRTTUpdate(sample, generation: candidate)
                            }
                        }
                        continue
                    }
                    let shouldPublishActivity = clock.touch(
                        generation: candidate,
                        at: now,
                        publishInterval: publishInterval
                    )
                    if let requestID = envelope.requestID,
                       pending.resolve(requestID: requestID, generation: candidate, envelope: envelope) {
                        if shouldPublishActivity {
                            Task { @MainActor [weak supervisor] in
                                supervisor?.publishThrottledActivity(generation: candidate, at: now)
                            }
                        }
                        continue
                    }
                    if envelope.kind == .heartbeat || envelope.kind == .harvestReady || envelope.kind == .event {
                        clock.markPublished(generation: candidate, at: now)
                        await supervisor?.receiveMainActorControl(envelope, generation: candidate, at: now)
                        if envelope.kind == .event {
                            _ = await directSink.deliver(envelope, generation: candidate)
                        }
                        continue
                    }
                    if shouldPublishActivity {
                        Task { @MainActor [weak supervisor] in
                            supervisor?.publishThrottledActivity(generation: candidate, at: now)
                        }
                    }
                    let deliveredDirectly = await directSink.deliver(envelope, generation: candidate)
                    if !deliveredDirectly, hasMainActorEnvelopeHandler {
                        await supervisor?.deliverMainActorEnvelope(envelope, generation: candidate)
                    }
                }
            }
            if !connection.managesTransportKeepalive {
                group.addTask {
                    while !Task.isCancelled {
                        let checkInterval = Self.timeoutCheckInterval(timing)
                        try await timing.sleep(checkInterval)
                        try Task.checkCancellation()
                        let action = keepaliveBox.evaluateTick(now: timing.now())
                        switch action {
                        case .none, .sendMachineStatus:
                            break
                        case .sendPing(let pingID, let sentAtMicros):
                            let ping = DroneEnvelope(
                                kind: .heartbeat,
                                body: .keepalive(.ping(id: pingID, sentAtMicros: sentAtMicros))
                            )
                            try await connection.send(ping)
                        case .timedOut:
                            throw DroneTransportError.heartbeatTimedOut
                        }
                    }
                }
            }
            _ = try await group.next()
            group.cancelAll()
            throw DroneTransportError.disconnected
        }
    }
}
