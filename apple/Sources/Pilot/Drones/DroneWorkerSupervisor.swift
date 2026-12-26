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

    private(set) var state: DroneConnectionState = .pairing
    private(set) var diagnostics = DroneDiagnostics()
    private(set) var machineStatus: DroneMachineStatus = .idle
    private(set) var activeJobId: String?
    private(set) var lastMachineHeartbeatAt: Date?
    private(set) var latestHarvestArtifact: DroneHarvestArtifact?
    private var generation: UInt64 = 0
    private var runTask: Task<Void, Never>?
    private var upgradeTask: Task<Void, Never>?
    private var upgradingEndpoint: DroneEndpoint?
    private var activeEndpoint: DroneEndpoint?
    private var discoveredBonjourFleetTag: String?
    private var lastBetterPathProbeAt: ContinuousClock.Instant?
    private(set) var connection: (any DroneConnection)?
    private var lastActivity = ContinuousClock.now
    private var lastActivityDiagnosticsUpdate = ContinuousClock.now
    private var isRunning = false
    private var autoEnrollPending: Bool
    private let pendingRequests = PendingEnvelopeRequests()
    private let activityClock = SupervisorActivityClock()
    private let directSink = DirectEnvelopeSink()

    var currentGeneration: UInt64 { generation }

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

    func setDirectEnvelopeConsumer(
        forGeneration generation: UInt64,
        _ consumer: (@Sendable (DroneEnvelope) async -> Void)?
    ) {
        directSink.set(consumer, forGeneration: generation)
    }

    func clearDirectEnvelopeConsumer(forGeneration generation: UInt64) {
        directSink.clear(generation: generation)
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
        directSink.clear(generation: previous)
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
                    transition(Self.terminalState(for: issue))
                    runTask = nil
                    return
                }
                let delay = Self.reconnectDelay(attempt: reconnectAttempt, unitJitter: jitter())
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
                            transition(Self.terminalState(for: issue))
                            runTask = nil
                            return
                        }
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
            diagnostics.successfulConnections += 1
            diagnostics.lastIssue = nil
            diagnostics.record("authenticated and negotiated via \(endpoint.displayText)", at: date())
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
        diagnostics.successfulConnections += 1
        diagnostics.lastIssue = nil
        diagnostics.record("promoted make-before-break to \(endpoint.displayText)", at: date())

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

    private func receiveMainActorControl(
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
        }
        onEnvelope?(droneID, envelope)
    }

    private func publishThrottledActivity(
        generation candidate: UInt64,
        at instant: ContinuousClock.Instant
    ) {
        guard isCurrent(candidate) else { return }
        lastActivity = instant
        lastActivityDiagnosticsUpdate = instant
        let timestamp = date()
        diagnostics.lastHeartbeatAt = timestamp
        diagnostics.record("valid record received", at: timestamp)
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

private extension DroneWorkerSupervisor {
    /// Runs the connection receive, heartbeat send, and liveness watch loops
    /// strictly off `@MainActor`. Hot-path envelopes (`.output`, `.toolOutput`,
    /// `.ack`, `.toolSyncChunkAck`, tool replies, and session replies) flow
    /// directly into the off-`@MainActor` bounded FIFO consumer on
    /// `DroneRemoteTerminalClient`; `@MainActor` is hopped only for `.heartbeat`,
    /// `.harvestReady`, and throttled diagnostic timestamp refreshes.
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
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    try await timing.sleep(timing.heartbeatInterval)
                    try Task.checkCancellation()
                    try await connection.send(DroneEnvelope(kind: .heartbeat))
                }
            }
            group.addTask { [weak supervisor] in
                while !Task.isCancelled {
                    let envelope = try await connection.receive()
                    try Self.validateIncoming(envelope)
                    let now = timing.now()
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
                    if envelope.kind == .heartbeat || envelope.kind == .harvestReady {
                        clock.markPublished(generation: candidate, at: now)
                        await supervisor?.receiveMainActorControl(envelope, generation: candidate, at: now)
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
            group.addTask { [weak supervisor] in
                while !Task.isCancelled {
                    let checkInterval = Self.timeoutCheckInterval(timing)
                    try await timing.sleep(checkInterval)
                    let now = timing.now()
                    let elapsed: Duration?
                    if let tracked = clock.elapsed(generation: candidate, now: now) {
                        elapsed = tracked
                    } else {
                        elapsed = await supervisor?.timeSinceLastActivity(generation: candidate, now: now)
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

private final class DirectEnvelopeSink: @unchecked Sendable {
    private let lock = NSLock()
    private var activeGeneration: UInt64?
    private var consumer: (@Sendable (DroneEnvelope) async -> Void)?

    func set(_ consumer: (@Sendable (DroneEnvelope) async -> Void)?, forGeneration generation: UInt64) {
        lock.withLock {
            if let consumer {
                activeGeneration = generation
                self.consumer = consumer
            } else if activeGeneration == generation {
                activeGeneration = nil
                self.consumer = nil
            }
        }
    }

    func clear(generation: UInt64) {
        lock.withLock {
            guard activeGeneration == generation else { return }
            activeGeneration = nil
            consumer = nil
        }
    }

    func deliver(_ envelope: DroneEnvelope, generation: UInt64) async -> Bool {
        let handler: (@Sendable (DroneEnvelope) async -> Void)? = lock.withLock {
            guard activeGeneration == generation else { return nil }
            return consumer
        }
        guard let handler else { return false }
        await handler(envelope)
        return true
    }
}

private final class SupervisorActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var activeGeneration: UInt64?
    private var lastActivity: ContinuousClock.Instant?
    private var lastDiagnosticPublish: ContinuousClock.Instant?

    func activate(generation: UInt64, at instant: ContinuousClock.Instant) {
        lock.withLock {
            activeGeneration = generation
            lastActivity = instant
            lastDiagnosticPublish = instant
        }
    }

    func touch(
        generation: UInt64,
        at instant: ContinuousClock.Instant,
        publishInterval: Duration
    ) -> Bool {
        lock.withLock {
            guard activeGeneration == generation else { return false }
            lastActivity = instant
            if let lastPublish = lastDiagnosticPublish, instant - lastPublish >= publishInterval {
                lastDiagnosticPublish = instant
                return true
            }
            return false
        }
    }

    func markPublished(generation: UInt64, at instant: ContinuousClock.Instant) {
        lock.withLock {
            guard activeGeneration == generation else { return }
            lastDiagnosticPublish = instant
        }
    }

    func clear(generation: UInt64) {
        lock.withLock {
            guard activeGeneration == generation else { return }
            activeGeneration = nil
            lastActivity = nil
            lastDiagnosticPublish = nil
        }
    }

    func elapsed(generation: UInt64, now: ContinuousClock.Instant) -> Duration? {
        lock.withLock {
            guard activeGeneration == generation, let lastActivity else { return nil }
            return now - lastActivity
        }
    }
}
