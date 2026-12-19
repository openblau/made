import Foundation

actor DroneWorkerService {
    private let transport: DroneLANTransport
    private let terminals: DroneTerminalEngine
    private let workspaces: DroneWorkspaceRegistry
    private let jobs: DroneJobEngine
    private let tools: DroneJobToolEngine
    private let pairingStore: DronePairingStore
    private let healthProbeDirectory: URL
    let machineGate: DroneMachineStateGate
    let secretStore: DroneKeychainSecretStore
    private let syncEngine: DroneWorkspaceSyncEngine
    private let harvestManager: DroneHarvestManager
    private let benchmarkResponder = DroneBenchmarkResponder()
    private let activeScrubbers = DroneActiveSecretScrubberRegistry()
    private let agentJobOwners = DroneAgentJobOwnerRegistry()
    private let agentSessionManager: DroneAgentSessionManager?
    private let requireSyncBeforeCreate: Bool
    private let benchmarkCacheURL: URL?

    private var listenerReady = false
    private(set) var listeningPort: UInt16?
    private var lastHealthProbe: (time: ContinuousClock.Instant, paired: Bool)?
    private var storageHealthy: Bool
    private var stopping = false
    private var revokedControllers = Set<UUID>()
    private let permissionCeiling: DroneControllerPermissions
    private let grantStore: DroneControllerGrantStore
    private var controllerGrants: [UUID: DroneControllerPermissions] = [:]
    private var approvals = DroneWorkerPairings()
    private var toolLeases: DroneToolLeaseRegistry
    private var pairings: [DroneConnectionID: UUID] = [:]
    private var outputPumps = DroneWorkerTerminalPumps()
    private struct ResizeOperation { let id: UUID; let task: Task<Void, any Error> }
    private var resizeOperations: [DroneWorkerTerminalPumps.Key: ResizeOperation] = [:]
    private var toolOperations: [UUID: DroneEnvelope] = [:]
    private var toolHistories: [UUID: [DroneEnvelope]] = [:]
    private var toolHistoryBytes: [UUID: Int] = [:]
    private var totalToolHistoryBytes = 0
    private var toolHistoryOrder: [UUID] = []
    private static let maxToolHistoryBytes = 16 * 1_024 * 1_024
    private static let maxSyncManagedWorkspaces = 256

    private var syncManagedWorkspaces = Set<String>()
    private var machineHeartbeatTask: Task<Void, Never>?
    private var latestBenchmarkSummary: DroneControlBenchmarkSummary?

    private struct AgentCreateKey: Hashable { let controllerID: UUID; let idempotencyKey: String }
    private struct AgentCreateEntry { let body: DroneCreateBody; let sessionID: DroneSessionID; let storedAt: TimeInterval }
    private struct AgentSessionEntry {
        let sessionID: DroneSessionID
        let jobId: String
        let controllerID: UUID
        let workspaceId: String
        let workingDirectory: URL
        let harvestSpec: DroneHarvestSpec?
        let scrubber: DroneSecretScrubber
        var harvestArtifact: DroneHarvestArtifact?
        var harvestNotified = false
        var finalized = false
        var finalizationTask: Task<DroneHarvestArtifact?, Never>?
        var attachedConnectionID: DroneConnectionID?
        var monitorTask: Task<Void, Never>?
    }

    private var agentSessions: [DroneSessionID: AgentSessionEntry] = [:]
    private var agentCreates: [AgentCreateKey: AgentCreateEntry] = [:]

    var onListening: (@Sendable (UInt16) -> Void)?
    var onAudit: (@Sendable (String) -> Void)?

    init(
        workspace: URL, stateDirectory: URL, transport: DroneLANTransport? = nil, workerID: UUID? = nil,
        pairingStore: DronePairingStore? = nil, permissions: DroneControllerPermissions = [],
        onAudit: (@Sendable (String) -> Void)? = nil, paths: DronePaths? = nil,
        machineGate suppliedMachineGate: DroneMachineStateGate? = nil,
        secretStore suppliedSecretStore: DroneKeychainSecretStore? = nil,
        harnessRegistry suppliedHarnessRegistry: DroneAgentHarnessRegistry? = nil,
        agentTmux suppliedAgentTmux: (any DroneAgentTmuxControlling)? = nil,
        requireSyncBeforeCreate: Bool = false
    ) throws {
        self.transport = transport ?? DroneLANTransport(role: .worker)
        self.pairingStore = pairingStore ?? DronePairingStore(role: .worker)
        healthProbeDirectory = stateDirectory
        permissionCeiling = permissions
        self.requireSyncBeforeCreate = requireSyncBeforeCreate
        toolLeases = DroneToolLeaseRegistry(
            droneID: try workerID ?? DroneIdentityStore(role: .worker).loadOrCreatePeerID().rawValue
        )
        self.onAudit = onAudit

        let machineStateURL = paths?.machineStateFile ?? stateDirectory.appendingPathComponent("machine-state.json")
        machineGate = suppliedMachineGate
            ?? (try? DroneMachineStateGate.restore(persistenceURL: machineStateURL))
            ?? DroneMachineStateGate(persistenceURL: machineStateURL)

        let effectiveSecretStore = suppliedSecretStore
            ?? paths.map { DroneKeychainSecretStore(paths: $0) }
            ?? DroneKeychainSecretStore(
                indexFileURL: stateDirectory
                    .appendingPathComponent("secrets", isDirectory: true)
                    .appendingPathComponent("secret-refs.json")
            )
        secretStore = effectiveSecretStore

        let workspacesRoot = paths?.workspacesRoot ?? stateDirectory.appendingPathComponent("workspaces", isDirectory: true)
        let harvestRoot = paths?.harvestStagingDirectory ?? stateDirectory.appendingPathComponent("harvest", isDirectory: true)
        benchmarkCacheURL = paths?.benchmarkCacheFile ?? stateDirectory.appendingPathComponent("benchmark.json")

        let workspaceID = DroneWorkspaceIDs.default
        let workspaceRegistry = try DroneWorkspaceRegistry(workspaces: [workspaceID: workspace])
        workspaces = workspaceRegistry
        let harvest = DroneHarvestManager(stagingRoot: harvestRoot)
        harvestManager = harvest
        let heartbeatNotifier = DroneSyncHeartbeatBridge()
        syncEngine = try DroneWorkspaceSyncEngine(
            workspacesRoot: workspacesRoot,
            lockGate: DroneMachineStateSyncLockAdapter(gate: machineGate, onSyncStarted: { heartbeatNotifier.notify() }),
            onBeforeLockRelease: { record in
                _ = try? await harvest.discardUnharvested(workspaceId: record.workspaceId)
            }
        )
        terminals = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: stateDirectory.appendingPathComponent("terminals", isDirectory: true)
        )
        jobs = try DroneJobEngine(
            stateURL: stateDirectory.appendingPathComponent("jobs", isDirectory: true),
            workspaces: workspaceRegistry,
            secretLookup: { try effectiveSecretStore.readSecret(name: $0) },
            harvestManager: harvest
        )
        let owners = agentJobOwners
        tools = DroneJobToolEngine(
            jobs: jobs, syncEngine: syncEngine, harvestManager: harvest,
            authorizeHarvestRead: { workspaceId, jobId, lease in
                let persisted = await harvest.authorizesController(lease.controllerID, workspaceId: workspaceId, jobId: jobId)
                guard owners.allows(jobId: jobId, controllerID: lease.controllerID) || persisted else { return false }
                return workspaceRegistry.allowsHarvestAccess(workspaceKey: workspaceId, leaseWorkspaceID: lease.workspaceID)
                    || (workspaceRegistry.contains(workspaceID: lease.workspaceID) && persisted)
            }
        )

        var harnessConfigQuarantined = 0
        let resolvedHarnessRegistry: DroneAgentHarnessRegistry
        if let suppliedHarnessRegistry {
            resolvedHarnessRegistry = suppliedHarnessRegistry
        } else {
            let configDir = paths?.configuration ?? stateDirectory.appendingPathComponent("config", isDirectory: true)
            do {
                resolvedHarnessRegistry = try DroneAgentHarnessRegistry.load(fromConfigDirectory: configDir)
            } catch {
                harnessConfigQuarantined = 1
                resolvedHarnessRegistry = try DroneAgentHarnessRegistry()
            }
        }
        let agentQuotaGate = try DroneAgentQuotaGate(caps: resolvedHarnessRegistry.defaultCaps)
        if let tmuxController = suppliedAgentTmux ?? (try? DroneAgentTmuxRunner()) {
            let scrubbers = activeScrubbers
            agentSessionManager = try DroneAgentSessionManager(
                registry: resolvedHarnessRegistry, quotaGate: agentQuotaGate,
                tmux: tmuxController, outputScrubber: { scrubbers.scrub($0) }
            )
        } else {
            agentSessionManager = nil
        }
        var advertised = DroneProtocol.supportedCapabilities
        if permissions.contains(.agent), agentSessionManager != nil {
            advertised.append(DroneProtocol.agentCapability)
            for item in resolvedHarnessRegistry.inspectAllHarnesses() where item.isAvailable {
                let capability = "\(DroneProtocol.harnessCapabilityPrefix)\(item.name)"
                if advertised.count < DroneLimits.maxCapabilities, !advertised.contains(capability) {
                    advertised.append(capability)
                }
            }
        }
        let identity = DroneMachineIdentity.current(configuredName: paths?.displayName)
        self.transport.updateAdvertisedHello(DroneHello(
            capabilities: advertised, displayName: identity.displayName,
            hostName: identity.hostName.isEmpty ? nil : identity.hostName,
            hardwareModel: identity.hardwareModel.isEmpty ? nil : identity.hardwareModel,
            processor: identity.processor.isEmpty ? nil : identity.processor
        ))

        if let cacheURL = benchmarkCacheURL { latestBenchmarkSummary = Self.loadBenchmarkSummary(from: cacheURL) }
        grantStore = DroneControllerGrantStore(directory: stateDirectory.appendingPathComponent("grants", isDirectory: true))
        let loadedGrants = grantStore.load(pairingStore: self.pairingStore, ceiling: permissionCeiling)
        controllerGrants = loadedGrants.grants
        // Recovery sets undecodable or newer-version records aside instead of
        // failing startup; report that as unhealthy storage while serving.
        let quarantined = terminals.quarantinedCatalogCount + jobs.quarantinedRecordCount
            + loadedGrants.quarantinedCount + harnessConfigQuarantined
        storageHealthy = quarantined == 0
        if quarantined > 0 { onAudit?("storage.quarantined") }
        heartbeatNotifier.bind { [weak self] in Task { await self?.broadcastMachineHeartbeat() } }
    }

    func grantController(_ controllerID: UUID, permissions requested: DroneControllerPermissions) async throws {
        guard !stopping, !revokedControllers.contains(controllerID), pairings.values.contains(controllerID),
              !requested.isEmpty, requested.isSubset(of: permissionCeiling) else { throw DroneProtocolError.unauthorized }
        let previous = controllerGrants[controllerID]
        controllerGrants[controllerID] = requested
        do {
            try grantStore.save(controllerGrants)
        } catch {
            controllerGrants[controllerID] = previous
            storageHealthy = false
            onAudit?("grants.storageFailed")
            throw error
        }
        if let removed = previous?.subtracting(requested), !removed.isEmpty {
            await disconnectRevokedPermissions(controllerID: controllerID, removed: removed)
        }
        onAudit?("controller.granted")
    }

    func revokeControllerGrants(_ controllerID: UUID, permissions revoked: DroneControllerPermissions = .allWithAgent) async {
        guard !revoked.isEmpty else { return }
        approvals.revoke(controllerID: controllerID)
        controllerGrants[controllerID]?.subtract(revoked)
        if controllerGrants[controllerID]?.isEmpty == true { controllerGrants.removeValue(forKey: controllerID) }
        do { try grantStore.save(controllerGrants) } catch { storageHealthy = false; onAudit?("grants.storageFailed") }
        onAudit?("controller.grants.revoked")
        await disconnectRevokedPermissions(controllerID: controllerID, removed: revoked)
    }

    /// Trusted local control API, never invoked by a remote tool request.
    func issueToolLease(
        controllerID: UUID, workspaceID: UUID = DroneWorkspaceIDs.default,
        permissions requested: DroneControllerPermissions, lifetime: TimeInterval = 300
    ) throws -> DroneToolLease {
        guard !stopping, !revokedControllers.contains(controllerID), pairings.values.contains(controllerID),
              workspaces.contains(workspaceID: workspaceID), requested.isSubset(of: permissionCeiling)
        else { throw DroneProtocolError.unauthorized }
        let lease = try toolLeases.issue(
            controllerID: controllerID, workspaceID: workspaceID,
            permissions: requested, lifetime: lifetime, now: Date().timeIntervalSince1970
        )
        onAudit?("toolLease.issued")
        return lease
    }

    func ownerControl(_ request: DroneControlRequest) async throws -> DroneControlToolLease? {
        try request.validate()
        switch request.command {
        case "grant", "revoke-grants":
            guard let controller = request.controllerID, let names = request.permissions else {
                throw DroneWorkerError.invalidArguments
            }
            let requested = Self.permissions(from: names)
            if request.command == "grant" { try await grantController(controller, permissions: requested) } else {
                await revokeControllerGrants(controller, permissions: requested)
            }
            return nil
        case "grant-tools":
            guard let controller = request.controllerID, let workspace = request.workspaceID,
                  let names = request.permissions, let lifetime = request.lifetimeSeconds else {
                throw DroneWorkerError.invalidArguments
            }
            let allowed = Self.permissions(from: names).intersection([.files, .jobs, .git, .agent])
            let lease = try issueToolLease(
                controllerID: controller, workspaceID: workspace, permissions: allowed, lifetime: TimeInterval(lifetime)
            )
            return DroneControlToolLease(
                id: lease.id, controllerID: lease.controllerID, droneID: lease.droneID,
                jobID: .init(rawValue: lease.jobID.rawValue), workspaceID: lease.workspaceID, expiresAt: lease.expiresAt
            )
        case "revoke":
            guard let controller = request.controllerID else { throw DroneWorkerError.invalidArguments }
            try await revokeController(controller)
            return nil
        case "drain": _ = drain(); return nil
        case "resume": _ = resume(); return nil
        default: throw DroneWorkerError.invalidArguments
        }
    }

    func connectedControllerIDs() -> [UUID] { Array(Set(pairings.values)).sorted { $0.uuidString < $1.uuidString } }
    func pairingProgress() -> [UUID: DronePairingProgress] { approvals.approved.mapValues(\.progress) }
    func machineStateSnapshot() -> DroneMachineStateSnapshot { machineGate.snapshot() }
    func benchmarkSummary() -> DroneControlBenchmarkSummary? { latestBenchmarkSummary }

    @discardableResult
    func drain() -> DroneMachineStateSnapshot {
        let snapshot = machineGate.drain(); onAudit?("machine.draining"); broadcastMachineHeartbeat(); return snapshot
    }

    @discardableResult
    func resume() -> DroneMachineStateSnapshot {
        let snapshot = machineGate.resume(); onAudit?("machine.resumed"); broadcastMachineHeartbeat(); return snapshot
    }

    func syncedWorkspaceSummaries() async -> [DroneControlSyncedWorkspace] {
        await syncEngine.syncedWorkspaces.values.sorted { $0.workspaceId < $1.workspaceId }.prefix(64)
            .map { DroneControlSyncedWorkspace(workspaceId: $0.workspaceId, tip: $0.tip, syncedAt: $0.syncedAt) }
    }

    func runLocalBenchmark(bytes: Int? = nil) async throws -> DroneControlBenchmarkSummary {
        let probeBytes = bytes ?? (4 * 1_024 * 1_024)
        let responder = benchmarkResponder
        let result = try await DroneThroughputBenchmarker(probeByteCount: probeBytes).run(probeBytes: probeBytes) {
            try await responder.handle($0)
        }
        let summary = DroneControlBenchmarkSummary(
            latencyMs: result.latencyMs, throughputMbps: result.throughputMbps,
            linkClass: result.linkClass.rawValue, measuredAt: result.measuredAt,
            expiresAt: result.expiresAt, probeBytes: probeBytes
        )
        latestBenchmarkSummary = summary
        if let cacheURL = benchmarkCacheURL { Self.saveBenchmarkSummary(summary, to: cacheURL) }
        return summary
    }

    func activitySummary() async -> DroneActivitySummary {
        let counts = await terminals.activityCounts()
        let activeAgents = agentSessions.values.count { !$0.finalized }
        return DroneActivitySummary(
            runningJobs: jobs.runningJobCount + activeAgents, liveTerminals: counts.live,
            attachedTerminals: counts.attached, recentOutput: counts.recentOutput
        )
    }

    func healthSnapshot(allowCachedProbe: Bool = false) async -> DroneWorkerHealthSnapshot {
        // Avoid writing a probe file and scanning Keychain every time the menu polls.
        if allowCachedProbe, let lastHealthProbe, lastHealthProbe.time.duration(to: .now) < .seconds(30) {
            return DroneWorkerHealthSnapshot(
                listenerReady: listenerReady && !stopping, paired: lastHealthProbe.paired, storageHealthy: storageHealthy
            )
        }
        var paired = false
        do {
            for id in try pairingStore.pairedPeerIDs() where try pairingStore.pinnedKey(for: id) != nil {
                paired = true; break
            }
            let probe = healthProbeDirectory.appendingPathComponent(".health-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: probe) }
            try Data([0]).write(to: probe, options: .atomic)
        } catch { storageHealthy = false }
        // A job recorded finished while its process group could not be confirmed gone keeps
        // storage unhealthy until recovery confirms it or the owner acts (#441).
        if storageHealthy, jobs.unverifiedProcessGroupCount > 0 {
            storageHealthy = false
            onAudit?("job.processGroupUnverified")
        }
        lastHealthProbe = (.now, paired)
        return DroneWorkerHealthSnapshot(listenerReady: listenerReady && !stopping, paired: paired, storageHealthy: storageHealthy)
    }

    /// Revoke locally before any suspension; accepted edits retain their durable outcome.
    /// Running tool processes and agent jobs are cancelled; Keychain secret references are cleaned up.
    func revokeController(_ controllerID: UUID) async throws {
        defer { lastHealthProbe = nil }
        revokedControllers.insert(controllerID)
        approvals.revoke(controllerID: controllerID)
        controllerGrants.removeValue(forKey: controllerID)
        toolLeases.revoke(controllerID: controllerID)
        let connections = pairings.filter { $0.value == controllerID }.map(\.key)
        for connection in connections {
            pairings.removeValue(forKey: connection); outputPumps.cancel(connectionID: connection)
        }
        let operations = toolOperations.values.filter { $0.lease?.controllerID == controllerID }
        for historyID in toolHistories.compactMap({ $0.value.first?.lease?.controllerID == controllerID ? $0.key : nil }) {
            toolHistories.removeValue(forKey: historyID)
            if let bytes = toolHistoryBytes.removeValue(forKey: historyID) { totalToolHistoryBytes -= bytes }
        }
        toolHistoryOrder.removeAll { toolHistories[$0] == nil }
        onAudit?("controller.revoked")
        var grantSaveError: (any Error)?
        do { try grantStore.save(controllerGrants) } catch { grantSaveError = error }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                transport.revoke(DronePeerID(rawValue: controllerID)) {
                    continuation.resume(with: $0.mapError { $0 as any Error })
                }
            }
            if let grantSaveError { throw grantSaveError }
        } catch {
            storageHealthy = false
            onAudit?("revocation.storageFailed")
            await cleanupRevokedController(controllerID, operations: operations, connections: connections)
            throw error
        }
        await cleanupRevokedController(controllerID, operations: operations, connections: connections)
        do {
            let deleted = try secretStore.revokeAllSecrets()
            if !deleted.isEmpty { onAudit?("secrets.revoked") }
        } catch {
            onAudit?("secrets.revokeFailed")
            throw error
        }
    }

    func setOnListening(_ handler: @escaping @Sendable (UInt16) -> Void) { onListening = handler }

    func start(port: UInt16 = 0, bonjourInstanceID: String, bonjourMetadata: DroneBonjourMetadata = .empty) {
        guard !stopping else { return }
        listenerReady = false; listeningPort = nil
        transport.onEvent = { [weak self] event in Task { await self?.handle(event) } }
        transport.startListening(port: port, bonjourInstanceID: bonjourInstanceID, bonjourMetadata: bonjourMetadata)
        startMachineHeartbeatLoop()
    }

    func stop() async {
        stopping = true
        listenerReady = false
        machineHeartbeatTask?.cancel()
        machineHeartbeatTask = nil
        for controller in Set(pairings.values) { toolLeases.revoke(controllerID: controller) }
        approvals = DroneWorkerPairings(); controllerGrants.removeAll(); pairings.removeAll()
        for sessionID in Array(agentSessions.keys) {
            agentSessions[sessionID]?.monitorTask?.cancel(); agentSessions[sessionID]?.monitorTask = nil
            agentSessions[sessionID]?.finalizationTask?.cancel(); agentSessions[sessionID]?.finalizationTask = nil
            agentSessions[sessionID]?.attachedConnectionID = nil
            if let jobId = agentSessions[sessionID]?.jobId { _ = machineGate.finishJob(jobId: jobId) }
        }
        agentJobOwners.removeAll(); activeScrubbers.removeAll()
        if !(await jobs.shutdown()) { storageHealthy = false; onAudit?("shutdown.incomplete") }
        outputPumps.cancelAll()
        transport.stop()
        await terminals.shutdown()
    }

    func approvalSummaries() async -> [DroneApprovalSummary] {
        // Only examine prompts present before suspension so newer prompts survive.
        let candidates = Set(approvals.pending.keys)
        let pending = await transport.pendingPairingRequestIDs()
        for id in candidates.subtracting(pending) { approvals.pending.removeValue(forKey: id) }
        return approvals.summaries
    }

    func approvePairing(requestID: UUID, initialGrants: DroneControllerPermissions) throws {
        guard !stopping, !initialGrants.isEmpty, initialGrants.isSubset(of: permissionCeiling) else {
            throw DroneProtocolError.unauthorized
        }
        resolvePairing(requestID: requestID, approved: true, grants: initialGrants)
    }

    func resolvePairing(requestID: UUID, approved: Bool) {
        resolvePairing(requestID: requestID, approved: approved, grants: nil)
    }

    private func resolvePairing(requestID: UUID, approved: Bool, grants: DroneControllerPermissions?) {
        guard let controller = approvals.resolve(id: requestID, accepting: approved, grants: grants) else { return }
        if approved { revokedControllers.remove(controller) }
        onAudit?(approved ? "pairing.approved" : "pairing.rejected")
        transport.resolvePairing(requestID: requestID, approved: approved)
    }
}

// MARK: - Transport, Terminal & Benchmark Dispatch

private extension DroneWorkerService {
    func cleanupRevokedController(
        _ controllerID: UUID, operations: [DroneEnvelope], connections: [DroneConnectionID]
    ) async {
        await cancelRevokedOperations(operations)
        await revokeAgentSessions(for: controllerID)
        removeRevokedJobRecords(controllerID)
        for connection in connections { await terminals.disconnect(pairingID: controllerID, connectionID: connection.rawValue) }
    }

    func disconnectRevokedPermissions(controllerID: UUID, removed: DroneControllerPermissions) async {
        if removed.contains(.terminal) {
            for connection in pairings.filter({ $0.value == controllerID }).map(\.key) {
                outputPumps.cancel(connectionID: connection)
                await terminals.disconnect(pairingID: controllerID, connectionID: connection.rawValue)
            }
        }
        if removed.contains(.agent) { await revokeAgentSessions(for: controllerID) }
    }

    func removeRevokedJobRecords(_ controllerID: UUID) {
        do { try jobs.removeFinishedJobs(controllerID: controllerID) } catch {
            storageHealthy = false; onAudit?("revocation.jobPurgeFailed")
        }
    }

    func cancelRevokedOperations(_ operations: [DroneEnvelope]) async {
        for operation in operations {
            guard let lease = operation.lease, let id = operation.requestID else { continue }
            do { try await tools.cancelOwnedOperation(lease: lease, operationRequestID: id) } catch {
                onAudit?("revocation.cancelIncomplete")
            }
            releaseMachineJobGate(jobId: id.uuidString)
        }
    }

    func handle(_ event: DroneTransportEvent) async {
        switch event {
        case .listening(let port):
            guard !stopping else { return }
            listenerReady = true; listeningPort = port; onListening?(port)
        case .connecting: break
        case .connected(let id, let peerID, _):
            guard !stopping, !revokedControllers.contains(peerID.rawValue) else { transport.disconnect(id); return }
            pairings[id] = peerID.rawValue; lastHealthProbe = nil
            if let pairing = approvals.approved[id.rawValue], pairing.controllerID == peerID.rawValue {
                do {
                    if let grants = pairing.grants { try await grantController(peerID.rawValue, permissions: grants) }
                    approvals.finish(id: id.rawValue, progress: .connected)
                } catch {
                    approvals.finish(id: id.rawValue, progress: .grantFailed)
                }
            }
            sendMachineHeartbeat(on: id)
        case .pairingRequired(let request): approvals.pending[request.id] = request
        case .envelope(let id, _, let envelope): Task { await self.handle(envelope, connectionID: id) }
        case .disconnected(let id, _):
            approvals.remove(id: id.rawValue)
            if let pairingID = pairings.removeValue(forKey: id) {
                outputPumps.cancel(connectionID: id); detachAgentSessions(for: id)
                Task { await terminals.disconnect(pairingID: pairingID, connectionID: id.rawValue) }
            }
        case .failed(let id, let failure):
            if let id { approvals.remove(id: id.rawValue) }
            if id == nil && [.disconnected, .invalidRole, .invalidBonjourInstance].contains(failure) { listenerReady = false }
            if failure == .storage { storageHealthy = false }
            if let id, let pairingID = pairings.removeValue(forKey: id) {
                outputPumps.cancel(connectionID: id); detachAgentSessions(for: id)
                Task { await terminals.disconnect(pairingID: pairingID, connectionID: id.rawValue) }
            }
        }
    }

    func handle(_ envelope: DroneEnvelope, connectionID: DroneConnectionID) async {
        guard !stopping, let pairingID = pairings[connectionID], !revokedControllers.contains(pairingID) else { return }
        do {
            if envelope.kind == .heartbeat { return }
            if envelope.kind == .benchmarkProbe {
                try await send(try await benchmarkResponder.handleEnvelope(envelope), on: connectionID); return
            }
            if envelope.kind.isTool {
                try await handleTool(envelope, connectionID: connectionID, pairingID: pairingID); return
            }
            if envelope.kind == .create {
                guard case .create(let body) = envelope.body, let key = envelope.idempotencyKey else {
                    throw DroneProtocolError.malformedMessage
                }
                if body.harness != nil {
                    try await handleAgentCreate(body, requestID: envelope.requestID, idempotencyKey: key, connectionID: connectionID, pairingID: pairingID)
                    return
                }
                if body.requiresAgentGrant { try require(.agent, controllerID: pairingID); throw DroneProtocolError.malformedMessage }
                try require(.terminal, controllerID: pairingID)
                try await handleTerminalCreate(body, requestID: envelope.requestID, idempotencyKey: key, connectionID: connectionID, pairingID: pairingID)
                return
            }
            if let sessionID = envelope.sessionID, agentSessions[sessionID] != nil {
                try require(.agent, controllerID: pairingID)
                try await handleAgentSessionEnvelope(envelope, sessionID: sessionID, connectionID: connectionID, pairingID: pairingID)
                return
            }
            try require(.terminal, controllerID: pairingID)
            try await handleTerminalSessionEnvelope(envelope, connectionID: connectionID, pairingID: pairingID)
        } catch {
            if (error as? DroneProtocolError) == .unauthorized || (error as? DroneJobError) == .unauthorized
                || (error as? DroneAgentHarnessError) == .agentGrantRequired { onAudit?("authorization.failed") }
            if (error as? DroneJobError) == .storeCorrupted { storageHealthy = false }
            try? await send(DroneEnvelope(
                kind: .error, requestID: envelope.requestID, sessionID: envelope.sessionID,
                idempotencyKey: envelope.idempotencyKey, body: .error(Self.makeErrorBody(error))
            ), on: connectionID)
        }
    }

    func handleTerminalCreate(
        _ body: DroneCreateBody, requestID: UUID?, idempotencyKey: String,
        connectionID: DroneConnectionID, pairingID: UUID
    ) async throws {
        if machineGate.isDrainRequested || machineGate.status == .draining { throw DroneMachineGateError.draining }
        try requireNotSyncing()
        if requiresSync(for: body) { _ = try await syncEngine.requireSynced(for: body) }
        let created = try await terminals.create(body, pairingID: pairingID, idempotencyKey: idempotencyKey)
        onAudit?("terminal.accepted")
        try await send(DroneEnvelope(kind: .created, requestID: requestID, sessionID: created.sessionID, idempotencyKey: idempotencyKey), on: connectionID)
    }

    func handleTerminalSessionEnvelope(_ envelope: DroneEnvelope, connectionID: DroneConnectionID, pairingID: UUID) async throws {
        switch envelope.kind {
        case .attach, .reconnect:
            guard let sessionID = envelope.sessionID, case .attach(let body) = envelope.body else { throw DroneProtocolError.malformedMessage }
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            _ = try await terminals.attach(
                sessionID, pairingID: pairingID, connectionID: connectionID.rawValue,
                after: DroneTerminalCursor(sequence: body.afterSequence, offset: body.afterOffset)
            )
            try await send(DroneEnvelope(kind: envelope.kind == .attach ? .attached : .reconnected, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
            startOutputPump(connectionID: connectionID, sessionID: sessionID, pairingID: pairingID)
        case .input:
            guard let sessionID = envelope.sessionID, case .input(let body) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try await terminals.input(body.data, sessionID: sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
        case .resize:
            guard let sessionID = envelope.sessionID, case .resize(let body) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try await resizeInOrder(body, requestID: envelope.requestID, sessionID: sessionID, connectionID: connectionID, pairingID: pairingID)
        case .resync:
            guard let sessionID = envelope.sessionID else { throw DroneProtocolError.malformedMessage }
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            _ = try await terminals.resynchronize(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
            try await send(DroneEnvelope(kind: .ack, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
            startOutputPump(connectionID: connectionID, sessionID: sessionID, pairingID: pairingID)
        case .detach:
            guard let sessionID = envelope.sessionID else { throw DroneProtocolError.malformedMessage }
            try await terminals.detach(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            try await send(DroneEnvelope(kind: .detached, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .close:
            guard let sessionID = envelope.sessionID else { throw DroneProtocolError.malformedMessage }
            try await terminals.close(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            try await send(DroneEnvelope(kind: .closed, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .cancel:
            guard let sessionID = envelope.sessionID else { throw DroneProtocolError.malformedMessage }
            try await terminals.interrupt(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
            try await send(DroneEnvelope(kind: .cancelled, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .activity:
            guard let sessionID = envelope.sessionID else { throw DroneProtocolError.malformedMessage }
            let activity = try await terminals.activity(sessionID, pairingID: pairingID)
            try await send(DroneEnvelope(kind: .activityReport, requestID: envelope.requestID, sessionID: sessionID, body: .activityReport(activity)), on: connectionID)
        case .workingDirectory:
            guard let sessionID = envelope.sessionID else { throw DroneProtocolError.malformedMessage }
            let directory = try await terminals.workingDirectory(sessionID, pairingID: pairingID)
            try await send(DroneEnvelope(kind: .workingDirectoryReport, requestID: envelope.requestID, sessionID: sessionID, body: .workingDirectoryReport(directory)), on: connectionID)
        case .fastCommand:
            guard let sessionID = envelope.sessionID, case .fastCommand(let body) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try await terminals.runFastCommand(body.command, sessionID: sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
            try await send(DroneEnvelope(kind: .ack, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .acknowledge:
            guard let sessionID = envelope.sessionID, case .attach(let cursor) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try await terminals.acknowledge(
                DroneTerminalCursor(sequence: cursor.afterSequence, offset: cursor.afterOffset),
                sessionID: sessionID, pairingID: pairingID, connectionID: connectionID.rawValue
            )
        default: throw DroneProtocolError.malformedMessage
        }
    }
}

// MARK: - Tool & Sync Execution

private extension DroneWorkerService {
    func handleTool(_ envelope: DroneEnvelope, connectionID: DroneConnectionID, pairingID: UUID) async throws {
        guard let lease = envelope.lease, let requestID = envelope.requestID, let idempotencyKey = envelope.idempotencyKey
        else { throw DroneProtocolError.malformedMessage }
        try toolLeases.authorize(envelope, controllerID: pairingID, now: Date().timeIntervalSince1970)
        let context = DroneToolRequestContext(lease: lease, requestID: requestID, idempotencyKey: idempotencyKey)
        switch envelope.kind {
        case .toolRead:
            guard case .toolRead(let request) = envelope.body else { throw DroneProtocolError.malformedMessage }
            let result = try await tools.read(request, context: context)
            try await send(DroneEnvelope(kind: .toolReadResult, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey, body: .toolReadResult(result)), on: connectionID)
        case .toolEdit:
            guard case .toolEdit(let request) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try requireNotSyncing()
            let result = try await tools.edit(request, context: context)
            try await send(DroneEnvelope(kind: .toolEditResult, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey, body: .toolEditResult(result)), on: connectionID)
        case .toolSync:
            guard case .toolSync(let request) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(workspaceId: request.workspaceId)
            if syncManagedWorkspaces.count < Self.maxSyncManagedWorkspaces || syncManagedWorkspaces.contains(request.workspaceId) {
                syncManagedWorkspaces.insert(request.workspaceId)
            }
            switch try await tools.syncChunk(request, context: context) {
            case .chunkAck(let ack):
                try await send(DroneEnvelope(kind: .toolSyncChunkAck, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey, body: .toolSyncChunkAck(ack)), on: connectionID)
            case .completed(let result):
                onAudit?("workspace.synced"); broadcastMachineHeartbeat()
                try await send(DroneEnvelope(kind: .toolSyncResult, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey, body: .toolSyncResult(result)), on: connectionID)
            }
        case .toolRun:
            guard case .toolRun(let request) = envelope.body else { throw DroneProtocolError.malformedMessage }
            let wsId = lease.workspaceID.uuidString
            if syncManagedWorkspaces.contains(wsId) { _ = try await syncEngine.requireSynced(workspaceId: wsId) }
            try acquireMachineJobGate(jobId: requestID.uuidString, workspaceId: wsId)
            defer { releaseMachineJobGate(jobId: requestID.uuidString) }
            try registerToolOperation(envelope)
            let stream: AsyncThrowingStream<DroneToolEvent, Error>
            do { stream = try await tools.run(request, context: context) } catch {
                toolOperations.removeValue(forKey: requestID); throw error
            }
            // Execution ownership outlives delivery to this connection.
            try await streamTool(stream, envelope: envelope, connectionID: connectionID)
        case .toolDiff:
            guard case .toolDiff(let request) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try requireNotSyncing()
            try registerToolOperation(envelope)
            let stream: AsyncThrowingStream<DroneToolEvent, Error>
            do { stream = try await tools.diff(request, context: context) } catch {
                toolOperations.removeValue(forKey: requestID); throw error
            }
            try await streamTool(stream, envelope: envelope, connectionID: connectionID)
        case .toolAttach:
            guard case .toolAttach(let attach) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try await handleToolAttach(attach, context: context, connectionID: connectionID)
        case .toolCancel:
            guard case .toolCancel(let cancel) = envelope.body else { throw DroneProtocolError.malformedMessage }
            let permission = try await tools.operationPermission(context: context, operationRequestID: cancel.operationRequestID)
            try toolLeases.authorizeReplay(permission: permission, lease: lease, now: Date().timeIntervalSince1970)
            try await tools.cancel(context: context, operationRequestID: cancel.operationRequestID)
            onAudit?("job.cancelled")
            try await send(DroneEnvelope(kind: .toolCancelled, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey), on: connectionID)
        default: throw DroneProtocolError.malformedMessage
        }
    }

    func handleToolAttach(_ attach: DroneToolAttachBody, context: DroneToolRequestContext, connectionID: DroneConnectionID) async throws {
        let lease = context.lease
        if let history = toolHistories[attach.originalRequestID] {
            guard attach.nextSequence <= UInt64(history.count) else { throw DroneProtocolError.invalidIdentifier }
            try DroneToolWorkerAuthorization.authorizeReplay(storedLease: history.first?.lease, requestingLease: lease)
            guard let original = toolOperations[attach.originalRequestID],
                  let permission = Self.toolPermission(for: original) else { throw DroneProtocolError.unauthorized }
            try toolLeases.authorizeReplay(permission: permission, lease: lease, now: Date().timeIntervalSince1970)
            var offsets = DroneToolStreamOffsets()
            for event in history.prefix(Int(attach.nextSequence)) {
                guard case .toolOutput(let output) = event.body else { throw DroneProtocolError.malformedMessage }
                offsets[output.stream] += UInt64(output.data.count)
            }
            guard offsets == attach.offsets else { throw DroneProtocolError.invalidState }
            try await send(DroneEnvelope(kind: .toolAttached, requestID: context.requestID, lease: lease, idempotencyKey: context.idempotencyKey), on: connectionID)
            for event in history.dropFirst(Int(attach.nextSequence)) {
                try await send(DroneEnvelope(
                    kind: event.kind, requestID: event.requestID, sessionID: event.sessionID,
                    lease: lease, idempotencyKey: event.idempotencyKey, body: event.body
                ), on: connectionID)
            }
        } else {
            let replay = try await tools.attach(attach, context: context)
            try toolLeases.authorizeReplay(permission: replay.permission, lease: lease, now: Date().timeIntervalSince1970)
            try await send(DroneEnvelope(kind: .toolAttached, requestID: context.requestID, lease: lease, idempotencyKey: context.idempotencyKey), on: connectionID)
            for try await event in replay.events {
                let response: DroneEnvelope = switch event {
                case .output(let output):
                    DroneEnvelope(kind: .toolOutput, requestID: replay.originalRequestID, lease: lease, idempotencyKey: replay.idempotencyKey, body: .toolOutput(output))
                case .completed(let completion):
                    DroneEnvelope(kind: .toolCompletion, requestID: replay.originalRequestID, lease: lease, idempotencyKey: replay.idempotencyKey, body: .toolCompletion(completion))
                }
                try await deliverTool(response, on: connectionID)
            }
        }
    }

    func registerToolOperation(_ envelope: DroneEnvelope) throws {
        guard let id = envelope.requestID else { throw DroneProtocolError.malformedMessage }
        if let existing = toolOperations[id] {
            guard existing.version == envelope.version, existing.kind == envelope.kind,
                  existing.sessionID == envelope.sessionID, existing.idempotencyKey == envelope.idempotencyKey,
                  existing.body == envelope.body, existing.lease?.controllerID == envelope.lease?.controllerID,
                  existing.lease?.droneID == envelope.lease?.droneID,
                  existing.lease?.workspaceID == envelope.lease?.workspaceID
            else { throw DroneProtocolError.idempotencyConflict }
            return
        }
        if toolOperations.count >= 128, !toolHistoryOrder.isEmpty { evictOldestToolHistory() }
        guard toolOperations.count < 128 else { throw DroneProtocolError.resourceLimit }
        toolOperations[id] = envelope
    }

    func streamTool(_ stream: AsyncThrowingStream<DroneToolEvent, Error>, envelope: DroneEnvelope, connectionID: DroneConnectionID) async throws {
        guard let requestID = envelope.requestID, let lease = envelope.lease, let key = envelope.idempotencyKey
        else { throw DroneProtocolError.malformedMessage }
        onAudit?("job.accepted")
        try await deliverTool(DroneEnvelope(kind: .toolAccepted, requestID: requestID, lease: lease, idempotencyKey: key), on: connectionID)
        var history: [DroneEnvelope] = []
        var historyByteCount = 0
        for try await event in stream {
            guard !revokedControllers.contains(lease.controllerID) else { continue }
            let response: DroneEnvelope
            switch event {
            case .output(let output):
                historyByteCount += output.data.count
                response = DroneEnvelope(kind: .toolOutput, requestID: requestID, lease: lease, idempotencyKey: key, body: .toolOutput(output))
            case .completed(let completion):
                response = DroneEnvelope(kind: .toolCompletion, requestID: requestID, lease: lease, idempotencyKey: key, body: .toolCompletion(completion))
            }
            history.append(response)
            try await deliverTool(response, on: connectionID)
        }
        guard !revokedControllers.contains(lease.controllerID) else { toolOperations.removeValue(forKey: requestID); return }
        if let existingBytes = toolHistoryBytes[requestID] { totalToolHistoryBytes -= existingBytes }
        toolHistories[requestID] = history; toolHistoryBytes[requestID] = historyByteCount
        totalToolHistoryBytes += historyByteCount; toolHistoryOrder.append(requestID)
        while toolHistoryOrder.count > 128 || (totalToolHistoryBytes > Self.maxToolHistoryBytes && toolHistoryOrder.count > 1) {
            evictOldestToolHistory()
        }
    }

    func evictOldestToolHistory() {
        guard !toolHistoryOrder.isEmpty else { return }
        let expired = toolHistoryOrder.removeFirst()
        toolHistories.removeValue(forKey: expired)
        if let bytes = toolHistoryBytes.removeValue(forKey: expired) { totalToolHistoryBytes -= bytes }
        toolOperations.removeValue(forKey: expired)
    }

    func deliverTool(_ envelope: DroneEnvelope, on connectionID: DroneConnectionID) async throws {
        do { try await send(envelope, on: connectionID) } catch DroneProtocolError.disconnected {
            // Keep draining the bounded observer to terminal state even if the subscriber disconnects.
        }
    }
}

// MARK: - Detached Agent Harness Jobs & Harvest

private extension DroneWorkerService {
    func handleAgentCreate(
        _ body: DroneCreateBody, requestID: UUID?, idempotencyKey: String,
        connectionID: DroneConnectionID, pairingID: UUID
    ) async throws {
        try require(.agent, controllerID: pairingID)
        guard let agentManager = agentSessionManager else { throw DroneAgentHarnessError.tmuxUnavailable }
        let now = Date().timeIntervalSince1970
        pruneExpiredAgentCreates(now: now)
        let createKey = AgentCreateKey(controllerID: pairingID, idempotencyKey: idempotencyKey)
        if let existing = agentCreates[createKey] {
            guard existing.body == body else { throw DroneProtocolError.idempotencyConflict }
            try await send(DroneEnvelope(kind: .created, requestID: requestID, sessionID: existing.sessionID, idempotencyKey: idempotencyKey), on: connectionID)
            return
        }
        guard agentCreates.count < DroneLimits.maxIdempotencyEntries else { throw DroneProtocolError.resourceLimit }
        try requireIdleForAgentCreate()
        let workingDirectory = try await resolveAgentWorkingDirectory(for: body)
        let sessionID = DroneSessionID()
        let jobId = sessionID.rawValue.uuidString
        try acquireMachineJobGate(jobId: jobId, workspaceId: body.effectiveWorkspaceId)

        var registeredScrubber = false
        do {
            let baseEnvironment = try DroneJobEnvironment.make(requested: body.environment)
            let spawnEnv = try resolveAgentSecrets(baseEnvironment: baseEnvironment, envReferences: body.envReferences)
            var resolvedSecrets: [String: String] = [:]
            for envName in spawnEnv.injectedVariableNames {
                if let value = spawnEnv.environment[envName] { resolvedSecrets[envName] = value }
            }
            if spawnEnv.scrubber.hasPatterns {
                activeScrubbers.register(spawnEnv.scrubber, for: jobId); registeredScrubber = true
            }
            let grant = DroneAgentGrantContext(controllerID: pairingID, grantedPermissions: controllerGrants[pairingID] ?? [], expiresAt: nil)
            let launchRequest = try DroneAgentLaunchRequest(from: body, workingDirectory: workingDirectory, jobId: jobId)
            _ = try await agentManager.launch(launchRequest, grant: grant, resolvedSecrets: resolvedSecrets)
            agentJobOwners.register(jobId: jobId, controllerID: pairingID)
            var entry = AgentSessionEntry(
                sessionID: sessionID, jobId: jobId, controllerID: pairingID, workspaceId: body.effectiveWorkspaceId,
                workingDirectory: workingDirectory, harvestSpec: body.harvest, scrubber: spawnEnv.scrubber
            )
            entry.monitorTask = startAgentMonitor(sessionID: sessionID, grant: grant)
            agentSessions[sessionID] = entry
            agentCreates[createKey] = AgentCreateEntry(body: body, sessionID: sessionID, storedAt: now)
            onAudit?("agent.accepted")
            try await send(DroneEnvelope(kind: .created, requestID: requestID, sessionID: sessionID, idempotencyKey: idempotencyKey), on: connectionID)
        } catch {
            if registeredScrubber { activeScrubbers.remove(for: jobId) }
            agentJobOwners.remove(jobId: jobId)
            releaseMachineJobGate(jobId: jobId)
            throw error
        }
    }

    func handleAgentSessionEnvelope(
        _ envelope: DroneEnvelope, sessionID: DroneSessionID, connectionID: DroneConnectionID, pairingID: UUID
    ) async throws {
        guard let agentManager = agentSessionManager, let session = agentSessions[sessionID],
              session.controllerID == pairingID else { throw DroneProtocolError.unauthorized }
        let grant = DroneAgentGrantContext(controllerID: pairingID, grantedPermissions: controllerGrants[pairingID] ?? [], expiresAt: nil)
        switch envelope.kind {
        case .attach, .reconnect:
            guard case .attach(let body) = envelope.body else { throw DroneProtocolError.malformedMessage }
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            let probe = try await agentManager.refreshAndReadScrollback(
                jobId: session.jobId, controllerID: pairingID, grant: grant, afterByteOffset: body.afterOffset, maxBytes: 1
            )
            if probe.snapshot.state != .running {
                _ = await finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: probe.snapshot.state)
            }
            agentSessions[sessionID]?.attachedConnectionID = connectionID
            try await send(DroneEnvelope(kind: envelope.kind == .attach ? .attached : .reconnected, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
            startAgentOutputPump(
                connectionID: connectionID, sessionID: sessionID, pairingID: pairingID,
                startSequence: body.afterSequence, startByteOffset: body.afterOffset
            )
        case .input:
            guard case .input(let body) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try await agentManager.sendInput(body.data, jobId: session.jobId, controllerID: pairingID, grant: grant)
        case .detach:
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            if agentSessions[sessionID]?.attachedConnectionID == connectionID { agentSessions[sessionID]?.attachedConnectionID = nil }
            try await send(DroneEnvelope(kind: .detached, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .cancel:
            let snapshot = try await agentManager.cancel(jobId: session.jobId, controllerID: pairingID)
            _ = await finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: snapshot.state)
            try await send(DroneEnvelope(kind: .cancelled, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .close:
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            agentSessions[sessionID]?.monitorTask?.cancel()
            try await agentManager.close(jobId: session.jobId, controllerID: pairingID)
            _ = await finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: .exited)
            agentSessions.removeValue(forKey: sessionID)
            activeScrubbers.remove(for: session.jobId)
            try await send(DroneEnvelope(kind: .closed, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .resync:
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            let snapshot = try await agentManager.snapshot(jobId: session.jobId, controllerID: pairingID)
            agentSessions[sessionID]?.attachedConnectionID = connectionID
            try await send(DroneEnvelope(kind: .ack, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
            startAgentOutputPump(
                connectionID: connectionID, sessionID: sessionID, pairingID: pairingID,
                startSequence: 0, startByteOffset: snapshot.earliestCursor.byteOffset
            )
        case .resize:
            try await send(DroneEnvelope(kind: .ack, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .acknowledge: break
        default: throw DroneProtocolError.malformedMessage
        }
    }

    func startAgentMonitor(sessionID: DroneSessionID, grant: DroneAgentGrantContext) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled else { return }
                if await self.pollAgentMonitorOnce(sessionID: sessionID, grant: grant) { return }
            }
        }
    }

    func pollAgentMonitorOnce(sessionID: DroneSessionID, grant: DroneAgentGrantContext) async -> Bool {
        guard !stopping, let agentManager = agentSessionManager, let session = agentSessions[sessionID], !session.finalized
        else { return true }
        _ = await agentManager.enforceDeadlines()
        do {
            let currentGrant = DroneAgentGrantContext(
                controllerID: session.controllerID,
                grantedPermissions: controllerGrants[session.controllerID] ?? grant.grantedPermissions, expiresAt: nil
            )
            let snap = try await agentManager.snapshot(jobId: session.jobId, controllerID: session.controllerID)
            if snap.state == .running {
                let result = try await agentManager.refreshAndReadScrollback(
                    jobId: session.jobId, controllerID: session.controllerID, grant: currentGrant,
                    afterByteOffset: snap.cursor.byteOffset, maxBytes: 1
                )
                if result.snapshot.state != .running {
                    _ = await finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: result.snapshot.state)
                    return true
                }
                return false
            }
            _ = await finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: snap.state)
            return true
        } catch { return true }
    }

    func startAgentOutputPump(
        connectionID: DroneConnectionID, sessionID: DroneSessionID, pairingID: UUID,
        startSequence: UInt64, startByteOffset: UInt64
    ) {
        let key = DroneWorkerTerminalPumps.Key(connectionID: connectionID, sessionID: sessionID)
        guard !outputPumps.contains(key) else { return }
        let generation = UUID()
        let task = Task {
            defer { outputPumps.finish(key, generation: generation) }
            var sequence = startSequence
            var byteOffset = startByteOffset
            var streamScrubber: DroneStreamingSecretScrubber? = agentSessions[sessionID].flatMap {
                $0.scrubber.hasPatterns ? $0.scrubber.makeStreamingScrubber() : nil
            }
            while !Task.isCancelled {
                guard let agentManager = agentSessionManager, let session = agentSessions[sessionID],
                      session.controllerID == pairingID, session.attachedConnectionID == connectionID else { return }
                let grant = DroneAgentGrantContext(controllerID: pairingID, grantedPermissions: controllerGrants[pairingID] ?? [], expiresAt: nil)
                do {
                    let readResult = try await agentManager.refreshAndReadScrollback(
                        jobId: session.jobId, controllerID: pairingID, grant: grant,
                        afterByteOffset: byteOffset, maxBytes: DroneLimits.maxOutputChunkBytes
                    )
                    guard !Task.isCancelled else { return }
                    let chunk = readResult.chunk
                    // Always advance past the consumed slice even if scrubbing removes all bytes.
                    byteOffset = chunk.nextByteOffset
                    var payload = chunk.data
                    if var active = streamScrubber {
                        payload = payload.isEmpty ? Data() : active.scrub(payload)
                        if chunk.isFinal {
                            let tail = active.finish()
                            if !tail.isEmpty { payload.append(tail) }
                        }
                        streamScrubber = active
                    }
                    if !payload.isEmpty || chunk.isFinal {
                        try await send(DroneEnvelope(
                            kind: .output, sessionID: sessionID,
                            body: .output(DroneOutputBody(sequence: sequence, offset: chunk.startByteOffset, data: payload, isFinal: chunk.isFinal))
                        ), on: connectionID)
                        sequence += 1
                    }
                    if chunk.isFinal {
                        if let artifact = await finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: readResult.snapshot.state),
                           agentSessions[sessionID]?.harvestNotified != true {
                            agentSessions[sessionID]?.harvestNotified = true
                            try? await send(DroneEnvelope(kind: .harvestReady, sessionID: sessionID, body: .harvestReady(artifact)), on: connectionID)
                        }
                        if let jobId = agentSessions[sessionID]?.jobId { activeScrubbers.remove(for: jobId) }
                        return
                    }
                    if chunk.hasMore { continue }
                    try await Task.sleep(for: .milliseconds(100))
                } catch { return }
            }
        }
        outputPumps.insert(task, key: key, generation: generation)
    }

    @discardableResult
    func finalizeAgentSessionIfNeeded(
        sessionID: DroneSessionID, terminalState: DroneAgentSessionState
    ) async -> DroneHarvestArtifact? {
        guard var session = agentSessions[sessionID] else { return nil }
        if let existingTask = session.finalizationTask { return await existingTask.value }
        if session.finalized { return session.harvestArtifact }
        session.finalized = true
        session.monitorTask?.cancel(); session.monitorTask = nil
        let (harvestMgr, harvestSpec, workingDir, wsId, jobId, controllerID, audit) = (
            harvestManager, session.harvestSpec, session.workingDirectory, session.workspaceId, session.jobId, session.controllerID, onAudit
        )
        let task = Task<DroneHarvestArtifact?, Never> {
            guard let harvestSpec, terminalState == .exited else { return nil }
            do {
                return try await harvestMgr.harvest(
                    workspaceRoot: workingDir, workspaceId: wsId, jobId: jobId,
                    spec: harvestSpec, ownerControllerId: controllerID
                )
            } catch {
                audit?("harvest.failed")
                return nil
            }
        }
        session.finalizationTask = task
        agentSessions[sessionID] = session
        let artifact = await task.value
        agentSessions[sessionID]?.harvestArtifact = artifact
        releaseMachineJobGate(jobId: jobId)
        if agentSessions[sessionID]?.attachedConnectionID == nil { activeScrubbers.remove(for: jobId) }
        if let artifact, agentSessions[sessionID]?.harvestNotified != true {
            let targetConn = agentSessions[sessionID]?.attachedConnectionID
                ?? pairings.first(where: { $0.value == controllerID && !revokedControllers.contains($0.value) })?.key
            if let targetConn {
                agentSessions[sessionID]?.harvestNotified = true
                try? await send(DroneEnvelope(kind: .harvestReady, sessionID: sessionID, body: .harvestReady(artifact)), on: targetConn)
            }
        }
        onAudit?("agent.\(terminalState.rawValue)")
        return artifact
    }

    func detachAgentSessions(for connectionID: DroneConnectionID) {
        for sessionID in Array(agentSessions.keys) where agentSessions[sessionID]?.attachedConnectionID == connectionID {
            agentSessions[sessionID]?.attachedConnectionID = nil
        }
    }

    func revokeAgentSessions(for controllerID: UUID) async {
        for session in agentSessions.values.filter({ $0.controllerID == controllerID }) {
            if let attached = session.attachedConnectionID { outputPumps.cancel(connectionID: attached, sessionID: session.sessionID) }
            agentSessions[session.sessionID]?.monitorTask?.cancel(); agentSessions[session.sessionID]?.monitorTask = nil
            agentSessions[session.sessionID]?.finalizationTask?.cancel(); agentSessions[session.sessionID]?.finalizationTask = nil
            agentSessions[session.sessionID]?.attachedConnectionID = nil
            releaseMachineJobGate(jobId: session.jobId)
            activeScrubbers.remove(for: session.jobId)
            agentJobOwners.remove(jobId: session.jobId)
            agentSessions.removeValue(forKey: session.sessionID)
        }
        agentCreates = agentCreates.filter { $0.key.controllerID != controllerID }
        if let agentManager = agentSessionManager { _ = await agentManager.revokeController(controllerID) }
    }

    func resolveAgentWorkingDirectory(for body: DroneCreateBody) async throws -> URL {
        if requiresSync(for: body) { return try await syncEngine.requireSynced(for: body).worktreeURL }
        if await syncEngine.isSynced(workspaceId: body.effectiveWorkspaceId),
           let record = await syncEngine.syncedRecord(for: body.effectiveWorkspaceId) { return record.worktreeURL }
        return try workspaces.root(for: body.workspaceID, workspaceKey: body.workspaceKey)
    }

    func resolveAgentSecrets(baseEnvironment: [String: String], envReferences: [String: String]?) throws -> DroneSpawnEnvironment {
        guard let envReferences, !envReferences.isEmpty else {
            return DroneSpawnEnvironment(environment: baseEnvironment, scrubber: .empty, injectedVariableNames: [])
        }
        do {
            return try DroneSpawnEnvironmentBuilder().build(
                baseEnvironment: baseEnvironment, environmentReferences: envReferences,
                secretLookup: { try secretStore.readSecret(name: $0) }
            )
        } catch { throw DroneJobError.secretResolutionFailed }
    }

    func requiresSync(for body: DroneCreateBody) -> Bool {
        requireSyncBeforeCreate || body.workspaceKey != nil
            || syncManagedWorkspaces.contains(body.effectiveWorkspaceId)
            || !workspaces.contains(workspaceID: body.workspaceID)
    }

    func pruneExpiredAgentCreates(now: TimeInterval) {
        agentCreates = agentCreates.filter { now - $0.value.storedAt < DroneLimits.idempotencyLifetime }
    }
}

// MARK: - Machine Heartbeat, Terminal Pumps & Helpers

private extension DroneWorkerService {
    func acquireMachineJobGate(jobId: String, workspaceId: String) throws {
        switch machineGate.tryBeginJob(jobId: jobId, workspaceId: workspaceId) {
        case .success: broadcastMachineHeartbeat()
        case .failure(let error): throw error
        }
    }

    func releaseMachineJobGate(jobId: String) {
        if machineGate.finishJob(jobId: jobId) { broadcastMachineHeartbeat() }
    }

    func requireNotSyncing() throws {
        if machineGate.status == .syncing {
            throw DroneMachineGateError.workspaceLocked(activeJobId: nil, retryAfterMs: DroneMachineStateGate.defaultSyncRetryAfterMs)
        }
    }

    func requireIdleForAgentCreate() throws {
        if machineGate.isDrainRequested || machineGate.status == .draining { throw DroneMachineGateError.draining }
        if machineGate.status != .idle {
            let retryMs = machineGate.status == .syncing
                ? DroneMachineStateGate.defaultSyncRetryAfterMs
                : DroneMachineStateGate.defaultJobRetryAfterMs
            throw DroneMachineGateError.workspaceLocked(activeJobId: machineGate.activeJobId, retryAfterMs: retryMs)
        }
    }

    func startMachineHeartbeatLoop() {
        machineHeartbeatTask?.cancel()
        let interval = machineGate.heartbeatIntervalSeconds
        machineHeartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled else { return }
                await self.broadcastMachineHeartbeat()
            }
        }
    }

    func broadcastMachineHeartbeat() {
        guard !stopping, !pairings.isEmpty else { return }
        let envelope = currentMachineHeartbeatEnvelope()
        for (connectionID, controllerID) in pairings where !revokedControllers.contains(controllerID) {
            transport.send(envelope, on: connectionID)
        }
    }

    func sendMachineHeartbeat(on connectionID: DroneConnectionID) {
        guard !stopping, let controllerID = pairings[connectionID], !revokedControllers.contains(controllerID) else { return }
        transport.send(currentMachineHeartbeatEnvelope(), on: connectionID)
    }

    func currentMachineHeartbeatEnvelope() -> DroneEnvelope {
        let snapshot = machineGate.heartbeatSnapshot()
        let wireStatus: DroneMachineStatus = switch snapshot.status {
        case .idle: .idle; case .busy: .busy; case .syncing: .syncing; case .draining: .draining
        }
        return DroneEnvelope(kind: .heartbeat, body: .heartbeat(DroneHeartbeatBody(status: wireStatus, activeJobId: snapshot.activeJobId)))
    }

    func resizeInOrder(
        _ body: DroneResizeBody, requestID: UUID?, sessionID: DroneSessionID,
        connectionID: DroneConnectionID, pairingID: UUID
    ) async throws {
        let key = DroneWorkerTerminalPumps.Key(connectionID: connectionID, sessionID: sessionID)
        let id = UUID()
        let previous = resizeOperations[key]?.task
        let task = Task { [self] in
            try? await previous?.value
            try Task.checkCancellation()
            try await terminals.resize(
                columns: body.columns, rows: body.rows,
                sessionID: sessionID, pairingID: pairingID, connectionID: connectionID.rawValue
            )
            try Task.checkCancellation()
            try await send(DroneEnvelope(kind: .ack, requestID: requestID, sessionID: sessionID), on: connectionID)
        }
        resizeOperations[key] = ResizeOperation(id: id, task: task)
        defer { if resizeOperations[key]?.id == id { resizeOperations.removeValue(forKey: key) } }
        try await task.value
    }

    func startOutputPump(connectionID: DroneConnectionID, sessionID: DroneSessionID, pairingID: UUID) {
        let key = DroneWorkerTerminalPumps.Key(connectionID: connectionID, sessionID: sessionID)
        guard !outputPumps.contains(key) else { return }
        let generation = UUID()
        let task = Task {
            defer { outputPumps.finish(key, generation: generation) }
            var scrubberGeneration: UInt64 = 0
            var streamScrubbers: [DroneStreamingSecretScrubber] = []
            while !Task.isCancelled {
                do {
                    let page = try await terminals.readOutput(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue, maximumChunks: 32)
                    guard !Task.isCancelled else { return }
                    if let activeSnapshot = activeScrubbers.snapshotIfChanged(since: scrubberGeneration) {
                        scrubberGeneration = activeSnapshot.generation
                        streamScrubbers = activeSnapshot.scrubbers.map { $0.makeStreamingScrubber() }
                    }
                    for output in page.chunks {
                        guard !Task.isCancelled else { return }
                        var sanitizedData = output.data
                        if !streamScrubbers.isEmpty {
                            for index in streamScrubbers.indices where !sanitizedData.isEmpty {
                                sanitizedData = streamScrubbers[index].scrub(sanitizedData)
                            }
                            if output.isFinal {
                                for index in streamScrubbers.indices {
                                    let flushed = streamScrubbers[index].finish()
                                    if !flushed.isEmpty { sanitizedData.append(flushed) }
                                }
                            }
                        }
                        let outgoing = sanitizedData == output.data ? output : DroneOutputBody(
                            sequence: output.sequence, offset: output.offset, data: sanitizedData, isFinal: output.isFinal
                        )
                        guard !outgoing.data.isEmpty || outgoing.isFinal else { continue }
                        try await send(DroneEnvelope(kind: .output, sessionID: sessionID, body: .output(outgoing)), on: connectionID)
                    }
                    if page.isFinal { return }
                    if !page.chunks.isEmpty { continue }
                    try await terminals.waitForOutput(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
                } catch { return }
            }
        }
        outputPumps.insert(task, key: key, generation: generation)
    }

    func require(_ permission: DroneControllerPermissions, controllerID: UUID) throws {
        guard controllerGrants[controllerID]?.contains(permission) == true else {
            onAudit?("authorization.failed"); throw DroneProtocolError.unauthorized
        }
    }

    func send(_ envelope: DroneEnvelope, on connectionID: DroneConnectionID) async throws {
        guard !stopping, let controller = pairings[connectionID], !revokedControllers.contains(controller) else {
            throw DroneProtocolError.disconnected
        }
        if !envelope.kind.isTool && envelope.kind != .error && envelope.kind != .heartbeat && envelope.kind != .benchmarkAck {
            let isAgent = envelope.sessionID.map { agentSessions[$0] != nil } ?? false
            let required: DroneControllerPermissions = (isAgent || envelope.kind == .harvestReady) ? .agent : .terminal
            guard controllerGrants[controller]?.contains(required) == true else { throw DroneProtocolError.disconnected }
        }
        try envelope.validate()
        transport.send(envelope, on: connectionID)
    }

    static func permissions(from names: [String]) -> DroneControllerPermissions {
        var permissions: DroneControllerPermissions = []
        if names.contains("terminal") { permissions.insert(.terminal) }
        if names.contains("jobs") { permissions.insert(.jobs) }
        if names.contains("files") { permissions.insert(.files) }
        if names.contains("git") { permissions.insert(.git) }
        if names.contains("agent") { permissions.insert(.agent) }
        return permissions
    }

    static func toolPermission(for envelope: DroneEnvelope) -> DroneControllerPermissions? {
        switch envelope.kind {
        case .toolRun:
            if case .toolRun(let request) = envelope.body, request.envReferences?.isEmpty == false { return [.jobs, .agent] }
            return .jobs
        case .toolDiff, .toolSync: return .git
        default: return nil
        }
    }

    static func makeErrorBody(_ error: any Error) -> DroneErrorBody {
        if let syncError = error as? DroneWorkspaceSyncError { return syncError.errorBody }
        if let gateError = error as? DroneMachineGateError {
            return DroneErrorBody(code: gateError.wireErrorCode, retryable: gateError.isRetryable, retryAfterMs: gateError.retryAfterMs)
        }
        if let agentError = error as? DroneAgentHarnessError {
            return DroneErrorBody(code: agentError.wireErrorCode, retryable: agentError.isRetryable)
        }
        if error is DroneSpawnEnvironmentError || error is DroneKeychainSecretError {
            return DroneErrorBody(code: DroneWireErrorCode.secretResolutionFailed, retryable: false)
        }
        if let jobError = error as? DroneJobError { return jobError.wireErrorBody }
        if let harvestError = error as? DroneHarvestError { return harvestErrorBody(harvestError) }
        if let benchError = error as? DroneThroughputBenchmarkError {
            return DroneErrorBody(code: benchError == .tooManyActiveProbes ? DroneWireErrorCode.resourceLimit : "malformedMessage", retryable: false)
        }
        if let code = error as? DroneProtocolError { return DroneErrorBody(code: String(describing: code), retryable: false) }
        if let code = error as? DroneTerminalError { return DroneErrorBody(code: String(describing: code), retryable: false) }
        return DroneErrorBody(code: "remoteRejected", retryable: false)
    }

    static func harvestErrorBody(_ error: DroneHarvestError) -> DroneErrorBody {
        switch error {
        case .symlinkEscape: DroneErrorBody(code: "unauthorized", retryable: false)
        case .tooManyPatterns, .tooManyMatchedFiles, .archiveTooLarge, .scanLimitExceeded:
            DroneErrorBody(code: DroneWireErrorCode.resourceLimit, retryable: false)
        case .invalidWorkspaceId, .invalidJobId, .invalidArchivePath, .archiveNotFound:
            DroneErrorBody(code: "invalidIdentifier", retryable: false)
        default: DroneErrorBody(code: "invalidState", retryable: false)
        }
    }

    static func loadBenchmarkSummary(from url: URL) -> DroneControlBenchmarkSummary? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_size > 0, info.st_size <= 16 * 1_024, let data = try? Data(contentsOf: url),
              let summary = try? JSONDecoder().decode(DroneControlBenchmarkSummary.self, from: data)
        else { return nil }
        return summary
    }

    static func saveBenchmarkSummary(_ summary: DroneControlBenchmarkSummary, to url: URL) {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(summary), data.count <= 16 * 1_024 else { return }
        try? DroneFileSystem.ensurePrivateDirectory(url.deletingLastPathComponent())
        try? DroneFileSystem.writeAtomically(data, to: url, mode: 0o600)
    }
}

private final class DroneSyncHeartbeatBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    func bind(_ handler: @escaping @Sendable () -> Void) { lock.withLock { self.handler = handler } }
    func notify() { let fn = lock.withLock { handler }; fn?() }
}

private struct DroneMachineStateSyncLockAdapter: DroneWorkspaceLockGate {
    let gate: DroneMachineStateGate
    let onSyncStarted: @Sendable () -> Void
    func acquireSyncLock(for workspaceId: String) async -> DroneWorkspaceLockDecision {
        switch gate.tryBeginSync(workspaceId: workspaceId) {
        case .success: onSyncStarted(); return .acquired
        case .failure(.draining): return .draining
        case .failure(.workspaceLocked(let activeJobId, let retryAfterMs)):
            return .locked(retryAfterMs: retryAfterMs, activeJobId: activeJobId)
        case .failure(.invalidIdentifier):
            return .locked(retryAfterMs: DroneWorkspaceLockRetryPolicy.defaultRetryAfterMs, activeJobId: gate.activeJobId)
        }
    }
    func releaseSyncLock(for workspaceId: String) async { _ = gate.finishSync(workspaceId: workspaceId) }
}

private final class DroneActiveSecretScrubberRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var scrubbers: [String: DroneSecretScrubber] = [:]
    private var generation: UInt64 = 0

    func register(_ scrubber: DroneSecretScrubber, for jobId: String) {
        guard scrubber.hasPatterns else { return }
        lock.withLock { scrubbers[jobId] = scrubber; generation &+= 1 }
    }
    func remove(for jobId: String) { lock.withLock { if scrubbers.removeValue(forKey: jobId) != nil { generation &+= 1 } } }
    func removeAll() { lock.withLock { if !scrubbers.isEmpty { scrubbers.removeAll(); generation &+= 1 } } }
    func snapshotIfChanged(since seen: UInt64) -> (generation: UInt64, scrubbers: [DroneSecretScrubber])? {
        lock.withLock { guard generation != seen else { return nil }; return (generation, Array(scrubbers.values)) }
    }
    func scrub(_ data: Data) -> Data {
        let current = lock.withLock { Array(scrubbers.values) }
        guard !current.isEmpty, !data.isEmpty else { return data }
        return current.reduce(data) { partial, scrubber in partial.isEmpty ? partial : scrubber.scrubData(partial) }
    }
}

private final class DroneAgentJobOwnerRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var owners: [String: UUID] = [:]
    private static let maxEntries = 256

    func register(jobId: String, controllerID: UUID) {
        lock.withLock {
            if owners.count >= Self.maxEntries, owners[jobId] == nil, let first = owners.keys.first { owners.removeValue(forKey: first) }
            owners[jobId] = controllerID
        }
    }
    func remove(jobId: String) { lock.withLock { _ = owners.removeValue(forKey: jobId) } }
    func removeAll() { lock.withLock { owners.removeAll() } }
    func allows(jobId: String, controllerID: UUID) -> Bool { lock.withLock { owners[jobId] == controllerID } }
}

/// Actor-owned pump bookkeeping; a connection may attach several independent sessions.
struct DroneWorkerTerminalPumps {
    struct Key: Hashable { let connectionID: DroneConnectionID; let sessionID: DroneSessionID }
    private struct Entry { let generation: UUID; let task: Task<Void, Never> }
    private var entries: [Key: Entry] = [:]

    func contains(_ key: Key) -> Bool { entries[key] != nil }
    mutating func insert(_ task: Task<Void, Never>, key: Key, generation: UUID) {
        entries.removeValue(forKey: key)?.task.cancel(); entries[key] = Entry(generation: generation, task: task)
    }
    mutating func finish(_ key: Key, generation: UUID) {
        guard entries[key]?.generation == generation else { return }; entries.removeValue(forKey: key)
    }
    mutating func cancel(connectionID: DroneConnectionID, sessionID: DroneSessionID) {
        entries.removeValue(forKey: Key(connectionID: connectionID, sessionID: sessionID))?.task.cancel()
    }
    mutating func cancel(connectionID: DroneConnectionID) {
        for key in entries.keys.filter({ $0.connectionID == connectionID }) { entries.removeValue(forKey: key)?.task.cancel() }
    }
    mutating func cancelAll() { for entry in entries.values { entry.task.cancel() }; entries.removeAll() }
}

/// Durable, fail-closed storage for owner-approved per-controller grants.
/// Short-lived tool leases are intentionally never stored here.
struct DroneControllerGrantStore: Sendable {
    private static let schemaVersion = 1
    private static let maximumBytes = 64 * 1_024
    private static let fileName = "controller-grants.json"
    private struct Record: Codable { let schemaVersion: Int; let grants: [String: [String]] }
    struct LoadResult: Sendable { let grants: [UUID: DroneControllerPermissions]; let quarantinedCount: Int }

    let directory: URL
    private var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    private var quarantineDirectory: URL { directory.appendingPathComponent("quarantine", isDirectory: true) }

    func load(pairingStore: DronePairingStore, ceiling: DroneControllerPermissions) -> LoadResult {
        var dirInfo = stat()
        if lstat(directory.path, &dirInfo) == 0 {
            guard (dirInfo.st_mode & S_IFMT) == S_IFDIR, dirInfo.st_uid == getuid(),
                  dirInfo.st_mode & 0o077 == 0 else { return LoadResult(grants: [:], quarantinedCount: 1) }
        } else if errno != ENOENT { return LoadResult(grants: [:], quarantinedCount: 1) }
        var quarantined = existingQuarantineCount()
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            if errno != ENOENT { quarantined += 1 }
            return LoadResult(grants: [:], quarantinedCount: quarantined)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_size >= 0, info.st_size <= Self.maximumBytes,
              let data = try? Data(contentsOf: fileURL), data.count <= Self.maximumBytes,
              let record = try? JSONDecoder().decode(Record.self, from: data), record.schemaVersion == Self.schemaVersion,
              let decoded = decodeGrants(record.grants, pairingStore: pairingStore, ceiling: ceiling)
        else {
            quarantineFile()
            return LoadResult(grants: [:], quarantinedCount: max(quarantined + 1, existingQuarantineCount()))
        }
        return LoadResult(grants: decoded, quarantinedCount: quarantined)
    }

    func save(_ grants: [UUID: DroneControllerPermissions]) throws {
        try DroneFileSystem.ensurePrivateDirectory(directory)
        var encodedGrants: [String: [String]] = [:]
        encodedGrants.reserveCapacity(grants.count)
        for (controllerID, permissions) in grants where !permissions.isEmpty {
            encodedGrants[controllerID.uuidString] = Self.permissionNames(for: permissions)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Record(schemaVersion: Self.schemaVersion, grants: encodedGrants))
        guard data.count <= Self.maximumBytes else { throw DroneWorkerError.operationFailed }
        try DroneFileSystem.writeAtomically(data, to: fileURL, mode: 0o600)
    }

    private func decodeGrants(
        _ raw: [String: [String]], pairingStore: DronePairingStore, ceiling: DroneControllerPermissions
    ) -> [UUID: DroneControllerPermissions]? {
        var result: [UUID: DroneControllerPermissions] = [:]
        for (key, names) in raw {
            guard let controllerID = UUID(uuidString: key), !names.isEmpty,
                  names.count <= DronePermissionsPolicy.validNames.count, Set(names).count == names.count
            else { return nil }
            var permissions: DroneControllerPermissions = []
            for name in names {
                switch name {
                case "terminal": permissions.insert(.terminal); case "jobs": permissions.insert(.jobs)
                case "files": permissions.insert(.files); case "git": permissions.insert(.git)
                case "agent": permissions.insert(.agent); default: return nil
                }
            }
            guard (try? pairingStore.pinnedKey(for: DronePeerID(rawValue: controllerID))) != nil else { continue }
            let clamped = permissions.intersection(ceiling)
            if !clamped.isEmpty { result[controllerID] = clamped }
        }
        return result
    }

    private static func permissionNames(for permissions: DroneControllerPermissions) -> [String] {
        let pairs: [(DroneControllerPermissions, String)] = [(.agent, "agent"), (.files, "files"), (.git, "git"), (.jobs, "jobs"), (.terminal, "terminal")]
        return pairs.compactMap { permissions.contains($0.0) ? $0.1 : nil }
    }

    private func existingQuarantineCount() -> Int {
        ((try? FileManager.default.contentsOfDirectory(
            at: quarantineDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []).count
    }

    private func quarantineFile() {
        let slot = quarantineDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try DroneFileSystem.ensurePrivateDirectory(directory); try DroneFileSystem.ensurePrivateDirectory(quarantineDirectory)
            try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: false)
            try DroneFileSystem.setMode(0o700, for: slot)
            try FileManager.default.moveItem(at: fileURL, to: slot.appendingPathComponent(Self.fileName))
        } catch {}
    }
}
