import Darwin
import Foundation

@MainActor
final class DroneWorkerSupervisor {
    static let defaultPostWakeTailscaleHedgeDelay: Duration = .seconds(2)
    static let defaultPostWakeHedgeWindow: Duration = .seconds(30)

    let droneID: UUID

    private var record: DroneRecord
    private let transport: any DroneTransportFactory
    private let timing: DroneSupervisorTiming
    private let jitter: () -> Double
    private let date: () -> Date
    private let onUpdate: (UUID) -> Void
    typealias EnvelopeConsumer = @Sendable (DroneEnvelope) async -> Void
    private let envelopeConsumer: (UUID) -> EnvelopeConsumer?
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
    private var livenessTask: Task<Void, Never>?
    private var upgradeTask: Task<Void, Never>?
    private var upgradingEndpoint: DroneEndpoint?
    private var activeEndpoint: DroneEndpoint?
    private var discoveredBonjourFleetTag: String?
    private var lastBetterPathProbeAt: ContinuousClock.Instant?
    private(set) var connection: (any DroneConnection)?
    private var restartDeadline: ContinuousClock.Instant?
    private var lastActivity = ContinuousClock.now
    private var lastActivityDiagnosticsUpdate = ContinuousClock.now
    private var isRunning = false
    private var autoEnrollPending: Bool
    private var postWakeHedgeDeadline: ContinuousClock.Instant?
    var postWakeTailscaleHedgeDelay: Duration = DroneWorkerSupervisor.defaultPostWakeTailscaleHedgeDelay
    var postWakeHedgeWindow: Duration = DroneWorkerSupervisor.defaultPostWakeHedgeWindow
    private let pendingRequests = PendingEnvelopeRequests()
    private let activityClock = SupervisorActivityClock()

    var currentGeneration: UInt64 { generation }
    var currentEndpoints: [DroneEndpoint] { record.endpoints }

    init(
        record: DroneRecord,
        transport: any DroneTransportFactory,
        timing: DroneSupervisorTiming = DroneSupervisorTiming(),
        autoEnroll: Bool = false,
        jitter: @escaping () -> Double = { .random(in: 0..<1) },
        date: @escaping () -> Date = Date.init,
        onUpdate: @escaping (UUID) -> Void,
        envelopeConsumer: @escaping (UUID) -> EnvelopeConsumer? = { _ in nil },
        onEnvelope: @escaping (UUID, DroneEnvelope) -> Void = { _, _ in },
        onMachineHeartbeat: @escaping (UUID, DroneHeartbeatBody, Date) -> Void = { _, _, _ in },
        onHarvestReady: @escaping (UUID, DroneHarvestArtifact) -> Void = { _, _ in }
    ) {
        self.droneID = record.id
        self.record = record
        if record.isPaused { state = .paused }
        self.transport = transport
        self.timing = timing
        self.autoEnrollPending = autoEnroll
        self.jitter = jitter
        self.date = date
        self.onUpdate = onUpdate
        self.envelopeConsumer = envelopeConsumer
        self.onEnvelope = onEnvelope
        self.onMachineHeartbeat = onMachineHeartbeat
        self.onHarvestReady = onHarvestReady
        diagnostics.lastEndpoint = record.endpoints.first
    }

    func start() {
        guard !record.isPaused, !isRunning else { return }
        isRunning = true
        beginGeneration()
    }

    func stop() {
        isRunning = false
        retireGeneration()
        transition(record.isPaused ? .paused : .offline(issue: .disconnected, retryAttempt: nil))
    }

    func retry(requestPairing: Bool = false, autoEnroll: Bool = false) {
        guard !record.isPaused else { return }
        isRunning = true
        if autoEnroll { autoEnrollPending = true }
        beginGeneration(requestPairing: requestPairing)
    }

    func networkDidRecover(afterWake: Bool = true) {
        if afterWake {
            postWakeHedgeDeadline = timing.now() + postWakeHedgeWindow
            DroneTailscalePathProbe.warmCacheAsync()
        }
        guard isRunning else { return }
        switch state {
        case .offline(_, .some), .busy:
            beginGeneration()
        case .connected where livenessTask == nil:
            let candidate = generation
            let started = timing.now()
            livenessTask = Task { [weak self] in
                guard let self, self.isCurrent(candidate) else { return }
                defer { if self.generation == candidate { self.livenessTask = nil } }
                let probe = DroneBenchmarkProbeRequest(payload: Data([0]))
                do {
                    // Any correlated authenticated response, including a v1 error, proves liveness.
                    _ = try await self.performEnvelopeRequest(
                        DroneEnvelope(kind: .benchmarkProbe, requestID: UUID(), body: .benchmarkProbe(probe)),
                        timeout: .milliseconds(1_800)
                    )
                } catch {
                    let now = self.timing.now()
                    guard self.isCurrent(candidate), self.state.isConnected,
                          let elapsed = self.activityClock.elapsed(generation: candidate, now: now),
                          elapsed >= now - started else { return }
                    self.beginGeneration()
                }
            }
        default:
            break
        }
    }

    func cancelPairing() {
        guard case .connecting = state else { return }
        isRunning = false
        retireGeneration()
        transition(.pairing)
    }

    func updateDiscoveredFleetTag(_ fleetTag: String?) {
        discoveredBonjourFleetTag = fleetTag
    }

    func notifyLANEndpointDiscovered(_ endpoint: DroneEndpoint) {
        guard state.isConnected,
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
        if record.isPaused {
            if state != .paused { stop() }
            return
        }
        if identityChanged {
            retry()
            return
        }
        guard endpointsChanged else { return }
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

    func recordDiagnostic(_ event: String, category: DroneDiagnosticEntry.Category = .connection) {
        diagnostics.record(event, at: date(), category: category)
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

    func refreshToolLease(_ lease: DroneToolLease, scope: DroneControllerPermissions) async throws -> DroneToolLeaseGrantedBody {
        let generation = currentGeneration
        let requestID = UUID()
        let renewal = DroneToolLeaseRequestBody(workspaceID: lease.workspaceID, permissions: scope.canonicalToolNames)
        let reply: DroneEnvelope
        do {
            reply = try await performEnvelopeRequest(
                DroneEnvelope(kind: .requestToolLease, requestID: requestID, body: .requestToolLease(renewal))
            )
        } catch DroneTransportError.disconnected {
            throw DroneProtocolError.disconnected
        }
        guard currentGeneration == generation else { throw DroneProtocolError.disconnected }
        try reply.validate()
        guard reply.requestID == requestID, reply.kind == .toolLeaseGranted,
              case .toolLeaseGranted(let grant) = reply.body,
              grant.lease.workspaceID == lease.workspaceID,
              Set(grant.permissions) == Set(scope.canonicalToolNames)
        else { throw DroneProtocolError.unauthorized }
        return grant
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
        livenessTask?.cancel()
        livenessTask = nil
        generation &+= 1
        pendingRequests.deactivate(generation: previous, error: DroneTransportError.disconnected)
        activityClock.clear(generation: previous)
        upgradeTask?.cancel()
        upgradeTask = nil
        upgradingEndpoint = nil
        activeEndpoint = nil
        runTask?.cancel()
        runTask = nil
        connection?.close()
        connection = nil
    }

    private func isCurrent(_ candidate: UInt64) -> Bool {
        isRunning && generation == candidate && !Task.isCancelled
    }

    private func makeTransportRequest(
        endpoint: DroneEndpoint,
        expectedIdentityFingerprint: String?,
        requestPairing: Bool,
        autoEnroll: Bool,
        raceToken: UUID?,
        isUpgradeProbe: Bool
    ) -> DroneTransportRequest {
        DroneTransportRequest(
            droneID: droneID,
            endpoint: endpoint,
            expectedIdentityFingerprint: expectedIdentityFingerprint,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
            requestPairing: requestPairing,
            autoEnroll: autoEnroll,
            raceToken: raceToken,
            isUpgradeProbe: isUpgradeProbe,
            bonjourFleetTag: endpoint.isBonjour ? discoveredBonjourFleetTag : nil
        )
    }

    private func run(
        generation candidate: UInt64,
        requestPairing: Bool,
        preauthenticated: (endpoint: DroneEndpoint, connection: any DroneConnection)? = nil
    ) async {
        var pairing = requestPairing
        var reconnectAttempt = 0

        if let promoted = preauthenticated {
            guard isCurrent(candidate) else {
                promoted.connection.close()
                return
            }
            do {
                defer {
                    pendingRequests.deactivate(generation: candidate, error: DroneTransportError.disconnected)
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
                    transition(Self.terminalState(for: issue))
                    runTask = nil
                    return
                }
                let delay = nextReconnectDelay(attempt: reconnectAttempt)
                reconnectAttempt += 1
                if issue == .busy {
                    transition(.busy(retryAttempt: reconnectAttempt))
                } else {
                    transition(.offline(issue: issue, retryAttempt: reconnectAttempt))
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

        while isCurrent(candidate) {
            var lastIssue = DroneConnectionIssue.connectionFailed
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
                        transition(Self.terminalState(for: issue))
                        runTask = nil
                        return
                    }
                }
            } else {
                for endpoint in record.endpoints {
                    guard isCurrent(candidate) else { return }
                    diagnostics.connectAttempts += 1
                    diagnostics.lastEndpoint = endpoint
                    diagnostics.record("connecting to \(endpoint.displayText)", at: date(), category: .route)
                    transition(.connecting(attempt: diagnostics.connectAttempts))

                    do {
                        let connection: any DroneConnection
                        if !pairing,
                           Self.isTailscaleEndpoint(endpoint),
                           shouldHedgeTailscalePostWake {
                            connection = try await connectWithPostWakeTailscaleHedge(
                                endpoint: endpoint,
                                expectedFingerprint: record.verifiedIdentityFingerprint,
                                generation: candidate
                            )
                        } else {
                            connection = try await transport.connect(makeTransportRequest(
                                endpoint: endpoint,
                                expectedIdentityFingerprint: record.verifiedIdentityFingerprint,
                                requestPairing: pairing,
                                autoEnroll: autoEnrollPending && !pairing,
                                raceToken: nil,
                                isUpgradeProbe: false
                            ))
                        }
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
                            transition(Self.terminalState(for: issue))
                            runTask = nil
                            return
                        }
                    }
                }
            }

            guard isCurrent(candidate) else { return }
            pairing = false
            let delay = nextReconnectDelay(attempt: reconnectAttempt)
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

    private func activateAndSupervise(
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
            pairing = false
            autoEnrollPending = false
            postWakeHedgeDeadline = nil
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
            diagnostics.successfulConnections += 1
            diagnostics.lastIssue = nil
            diagnostics.record("authenticated and negotiated via \(endpoint.displayText)", at: date(), category: .route)
            attachConnectionCallbacks(connection, generation: candidate)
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
                transition(Self.terminalState(for: issue))
                runTask = nil
                return true
            }
            return false
        }
    }

    private enum RaceStepResult: Sendable {
        case connected(endpoint: DroneEndpoint, connection: any DroneConnection)
        case failed(endpoint: DroneEndpoint, error: any Error)
        case headStartElapsed
        case hedgeTailscale(endpoint: DroneEndpoint)
        case timerCancelled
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

    private func addRaceAttempt(
        endpoint: DroneEndpoint,
        expectedFingerprint: String,
        raceToken: UUID,
        to group: inout TaskGroup<RaceStepResult>
    ) {
        diagnostics.connectAttempts += 1
        diagnostics.lastEndpoint = endpoint
        diagnostics.record("racing \(endpoint.displayText)", at: date(), category: .route)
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
        let hedgeEnabled = shouldHedgeTailscalePostWake
        let hedgeDelay = postWakeTailscaleHedgeDelay

        return await withTaskGroup(of: RaceStepResult.self) { group in
            var nextIndex = 0
            var inFlightEndpoints = 0
            var inFlightByEndpoint: [DroneEndpoint: Int] = [:]
            var hedgedEndpoints: Set<DroneEndpoint> = []
            var waitingForHeadStart = false
            var terminalError: (any Error)?
            var lastError: (any Error) = DroneTransportError.connectionFailed

            @MainActor func launchEndpoint(_ endpoint: DroneEndpoint) {
                inFlightEndpoints += 1
                inFlightByEndpoint[endpoint, default: 0] += 1
                addRaceAttempt(
                    endpoint: endpoint,
                    expectedFingerprint: expectedFingerprint,
                    raceToken: raceToken,
                    to: &group
                )
                if hedgeEnabled, Self.isTailscaleEndpoint(endpoint), !hedgedEndpoints.contains(endpoint) {
                    let sleepFn = timing.sleep
                    group.addTask {
                        do {
                            try await sleepFn(hedgeDelay)
                            return .hedgeTailscale(endpoint: endpoint)
                        } catch {
                            return .timerCancelled
                        }
                    }
                }
            }

            if nextIndex < ordered.count, isCurrent(candidate) {
                let endpoint = ordered[nextIndex]
                nextIndex += 1
                launchEndpoint(endpoint)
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
                        launchEndpoint(endpoint)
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
                        launchEndpoint(endpoint)
                    }

                case .timerCancelled:
                    continue

                case .hedgeTailscale(let endpoint):
                    guard winner == nil, isCurrent(candidate),
                          (inFlightByEndpoint[endpoint] ?? 0) > 0,
                          !hedgedEndpoints.contains(endpoint)
                    else { continue }
                    hedgedEndpoints.insert(endpoint)
                    diagnostics.record(
                        "hedging post-wake Tailscale connection to \(endpoint.displayText)",
                        at: date(),
                        category: .route
                    )
                    inFlightEndpoints += 1
                    inFlightByEndpoint[endpoint, default: 0] += 1
                    addRaceAttempt(
                        endpoint: endpoint,
                        expectedFingerprint: expectedFingerprint,
                        raceToken: raceToken,
                        to: &group
                    )

                case .connected(let endpoint, let conn):
                    inFlightEndpoints -= 1
                    inFlightByEndpoint[endpoint] = max(0, (inFlightByEndpoint[endpoint] ?? 1) - 1)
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
                                launchEndpoint(nextEndpoint)
                            }
                        }
                    }

                case .failed(let endpoint, let error):
                    inFlightEndpoints -= 1
                    inFlightByEndpoint[endpoint] = max(0, (inFlightByEndpoint[endpoint] ?? 1) - 1)
                    guard winner == nil else { continue }
                    if error is CancellationError { continue }
                    let issue = Self.issue(for: error)
                    diagnostics.record("race candidate \(endpoint.displayText) failed: \(issue.rawValue)", at: date(), category: .route)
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
                        launchEndpoint(nextEndpoint)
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

    private func attachConnectionCallbacks(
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
        diagnostics.record("probing LAN upgrade via \(endpoint.displayText)", at: date(), category: .route)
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
                    self.diagnostics.record("LAN upgrade probe rejected: identityMismatch", at: self.date(), category: .auth)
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
                self.diagnostics.record("LAN upgrade probe failed: \(issue.rawValue)", at: self.date(), category: .route)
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
        diagnostics.successfulConnections += 1
        diagnostics.lastIssue = nil
        diagnostics.record("promoted make-before-break to \(endpoint.displayText)", at: date(), category: .route)

        record.verifiedIdentityFingerprint = replacement.peer.identityFingerprint
        autoEnrollPending = false
        self.connection = replacement
        self.activeEndpoint = endpoint
        let connectedAt = timing.now()
        lastActivity = connectedAt
        lastActivityDiagnosticsUpdate = connectedAt
        activityClock.activate(generation: promotedGeneration, at: connectedAt)
        pendingRequests.activate(generation: promotedGeneration)
        attachConnectionCallbacks(replacement, generation: promotedGeneration)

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
        let pending = pendingRequests
        let clock = activityClock
        let consume = envelopeConsumer(droneID)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self, timing, pending, clock] in
                let publishInterval = min(timing.heartbeatInterval, .seconds(5))
                var nextPublish = timing.now() + publishInterval
                while !Task.isCancelled {
                    let envelope = try await connection.receive()
                    try Self.validateIncoming(envelope)
                    let now = timing.now()
                    guard clock.touch(generation: candidate, at: now) else { return }
                    if let requestID = envelope.requestID,
                       pending.resolve(requestID: requestID, generation: candidate, envelope: envelope) {
                        continue
                    }
                    if let consume {
                        await consume(envelope)
                    }
                    if consume == nil || envelope.kind == .heartbeat || envelope.kind == .harvestReady || now >= nextPublish {
                        await self?.receiveIncoming(envelope, generation: candidate, at: now)
                        nextPublish = now + publishInterval
                    }
                }
            }
            if !connection.managesKeepalive {
                group.addTask { [timing] in
                    while !Task.isCancelled {
                        try await timing.sleep(timing.heartbeatInterval)
                        try Task.checkCancellation()
                        try await connection.send(DroneEnvelope(kind: .heartbeat))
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
                if heartbeat.restarting == true { restartDeadline = .now + .seconds(30) }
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
            diagnostics.record("harvest ready: \(artifact.jobId) (\(artifact.byteCount) bytes)", at: timestamp, category: .transfer)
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

}

private extension DroneWorkerSupervisor {
    nonisolated static func validateIncoming(_ envelope: DroneEnvelope) throws {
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

    nonisolated static func issue(for error: any Error) -> DroneConnectionIssue {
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

    nonisolated static func terminalState(for issue: DroneConnectionIssue) -> DroneConnectionState {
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

}

extension DroneWorkerSupervisor {
    private func nextReconnectDelay(attempt: Int) -> Duration {
        if let restartDeadline, .now < restartDeadline { return .milliseconds(250) }
        restartDeadline = nil
        return Self.reconnectDelay(attempt: attempt, unitJitter: jitter())
    }

    nonisolated static func reconnectDelay(attempt: Int, unitJitter: Double) -> Duration {
        let steps: [Double] = [1, 2, 4, 8, 30, 120]
        let base = steps[min(max(attempt, 0), steps.count - 1)]
        let jitter = min(max(unitJitter, 0), 1)
        return .seconds(base / 2 + base / 2 * jitter)
    }

    nonisolated private static func timeoutCheckInterval(_ timing: DroneSupervisorTiming) -> Duration {
        min(timing.heartbeatInterval, timing.heartbeatTimeout)
    }
}

extension DroneWorkerSupervisor {
    private var shouldHedgeTailscalePostWake: Bool {
        guard let deadline = postWakeHedgeDeadline, postWakeTailscaleHedgeDelay > .zero else { return false }
        return timing.now() < deadline
    }

    nonisolated static func isTailscaleEndpoint(_ endpoint: DroneEndpoint) -> Bool {
        guard case .hostPort(let rawHost, _) = endpoint else { return false }
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return false }
        if DroneTailscalePathProbe.isOverlayCandidateIP(host) {
            return true
        }
        return host.hasSuffix(".ts.net") || host.hasSuffix(".beta.tailscale.net")
    }

    /// Ingests validated learned direct endpoints (e.g. from peer discovery or `DroneHello`
    /// hints) after verifying they belong to the pinned identity fingerprint. Merges them
    /// into the bounded endpoint list and, when currently connected over a non-LAN/Tailscale
    /// route, schedules make-before-break LAN promotion automatically.
    @discardableResult
    func learnDirectEndpoints(
        _ endpoints: [DroneEndpoint],
        for expectedIdentityFingerprint: String,
        allowLoopback: Bool = false
    ) -> [DroneEndpoint] {
        guard let pinned = record.verifiedIdentityFingerprint,
              !pinned.isEmpty,
              expectedIdentityFingerprint == pinned
        else { return [] }
        if state.isConnected, let activePeer = connection?.peer, activePeer.identityFingerprint != pinned {
            return []
        }

        var accepted: [DroneEndpoint] = []
        var seen = Set<DroneEndpoint>()
        for endpoint in endpoints.prefix(32) {
            guard Self.isValidLearnedEndpoint(endpoint, allowLoopback: allowLoopback) else { continue }
            guard seen.insert(endpoint).inserted else { continue }
            accepted.append(endpoint)
            if accepted.count >= DroneRecord.maxEndpoints { break }
        }
        guard !accepted.isEmpty else { return [] }

        let learnedLAN = accepted.filter(\.isLANPreferred)
        let learnedOther = accepted.filter { !$0.isLANPreferred }
        var merged: [DroneEndpoint] = []
        var mergedSet = Set<DroneEndpoint>()
        func appendBounded(_ candidate: DroneEndpoint) {
            guard merged.count < DroneRecord.maxEndpoints, mergedSet.insert(candidate).inserted else { return }
            merged.append(candidate)
        }
        for endpoint in learnedLAN { appendBounded(endpoint) }
        for endpoint in record.endpoints where endpoint.isLANPreferred { appendBounded(endpoint) }
        if let activeEndpoint { appendBounded(activeEndpoint) }
        for endpoint in record.endpoints { appendBounded(endpoint) }
        for endpoint in learnedOther { appendBounded(endpoint) }

        if record.endpoints != merged {
            record.endpoints = merged
            diagnostics.record("learned \(accepted.count) direct endpoint(s)", at: date(), category: .route)
            onUpdate(droneID)
        }

        if state.isConnected,
           activeEndpoint?.isLANPreferred != true,
           let lanCandidate = learnedLAN.first ?? record.endpoints.first(where: \.isLANPreferred) {
            probeAndPromoteLAN(lanCandidate, bypassCooldown: true)
        }
        return accepted
    }

    private nonisolated static func isValidLearnedEndpoint(_ endpoint: DroneEndpoint, allowLoopback: Bool) -> Bool {
        guard (try? endpoint.validate()) != nil else { return false }
        guard case .hostPort(let rawHost, let port) = endpoint else { return true }
        guard port > 0 else { return false }
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        guard !host.isEmpty, !host.contains("%"), !host.utf8.contains(where: { $0 < 0x21 || $0 > 0x7E }) else { return false }
        if host == "localhost" { return allowLoopback }
        var v4 = in_addr()
        if host.withCString({ Darwin.inet_pton(AF_INET, $0, &v4) }) == 1 {
            let value = UInt32(bigEndian: v4.s_addr)
            if value == 0 || value == 0xFFFF_FFFF || (value & 0xF000_0000) == 0xE000_0000
                || (value & 0xFFFF_0000) == 0xA9FE_0000 { return false }
            return allowLoopback || (value & 0xFF00_0000) != 0x7F00_0000
        }
        var v6 = in6_addr()
        if host.withCString({ Darwin.inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
            if bytes.allSatisfy({ $0 == 0 }) || bytes[0] == 0xFF || isLinkLocal { return false }
            let isLoopback = bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            let isMapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF && bytes[12] == 127
            return allowLoopback || !(isLoopback || isMapped)
        }
        return true
    }

    private enum HedgeStepResult: Sendable {
        case connected(any DroneConnection)
        case failed(any Error)
        case hedgeTimerElapsed
        case timerCancelled
    }

    private func connectWithPostWakeTailscaleHedge(
        endpoint: DroneEndpoint,
        expectedFingerprint: String?,
        generation candidate: UInt64
    ) async throws -> any DroneConnection {
        let raceToken = UUID()
        let hedgeDelay = postWakeTailscaleHedgeDelay
        let factory = transport
        let primaryRequest = makeTransportRequest(
            endpoint: endpoint,
            expectedIdentityFingerprint: expectedFingerprint,
            requestPairing: false,
            autoEnroll: autoEnrollPending,
            raceToken: raceToken,
            isUpgradeProbe: false
        )
        let sleepFn = timing.sleep

        let outcome: Result<any DroneConnection, any Error> = await withTaskGroup(of: HedgeStepResult.self) { group in
            var inFlight = 1
            var launchedHedge = false
            var terminalError: (any Error)?
            var lastError: any Error = DroneTransportError.connectionFailed

            group.addTask {
                do { return .connected(try await factory.connect(primaryRequest)) } catch { return .failed(error) }
            }
            group.addTask {
                do { try await sleepFn(hedgeDelay); return .hedgeTimerElapsed } catch { return .timerCancelled }
            }

            @MainActor func launchHedgedAttempt() {
                guard !launchedHedge, terminalError == nil, isCurrent(candidate) else { return }
                launchedHedge = true
                inFlight += 1
                diagnostics.connectAttempts += 1
                diagnostics.record("hedging post-wake Tailscale connection to \(endpoint.displayText)", at: date(), category: .route)
                let hedgedRequest = makeTransportRequest(
                    endpoint: endpoint, expectedIdentityFingerprint: expectedFingerprint,
                    requestPairing: false, autoEnroll: autoEnrollPending, raceToken: raceToken, isUpgradeProbe: false
                )
                group.addTask {
                    do { return .connected(try await factory.connect(hedgedRequest)) } catch { return .failed(error) }
                }
            }

            var winner: (any DroneConnection)?
            while let step = await group.next() {
                switch step {
                case .timerCancelled: continue
                case .hedgeTimerElapsed:
                    if winner == nil && terminalError == nil && inFlight > 0 { launchHedgedAttempt() }
                case .connected(let conn):
                    inFlight -= 1
                    if winner != nil || !isCurrent(candidate) { conn.close(); continue }
                    winner = conn
                    group.cancelAll()
                case .failed(let error):
                    inFlight -= 1
                    guard winner == nil, !(error is CancellationError) else { continue }
                    lastError = error
                    if Self.issue(for: error).isTerminal { terminalError = error; group.cancelAll() } else if inFlight == 0 && !launchedHedge { launchHedgedAttempt() }
                }
                if winner == nil && inFlight == 0 && (launchedHedge || terminalError != nil) { group.cancelAll(); break }
            }

            if let winner { return .success(winner) }
            return .failure(terminalError ?? lastError)
        }
        return try outcome.get()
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

    func touch(generation: UInt64, at instant: ContinuousClock.Instant) -> Bool {
        lock.withLock {
            guard activeGeneration == generation else { return false }
            lastActivity = instant
            return true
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
