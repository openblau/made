import Foundation

actor DroneWorkerService {
    let transport: DroneLANTransport
    let terminals: DroneTerminalEngine
    let pipes: DronePipeEngine
    let workspaces: DroneWorkspaceRegistry
    let jobs: DroneJobEngine
    let tools: DroneJobToolEngine
    let pairingStore: DronePairingStore
    private let healthProbeDirectory: URL
    let machineGate: DroneMachineStateGate
    let secretStore: DroneKeychainSecretStore
    let syncEngine: DroneWorkspaceSyncEngine
    let harvestManager: DroneHarvestManager
    let eventBus: DroneEventBus
    let localHostName: String
    let localBinDirectory: String?
    private let benchmarkResponder = DroneBenchmarkResponder()
    let activeScrubbers = DroneActiveSecretScrubberRegistry()
    let agentJobOwners = DroneAgentJobOwnerRegistry()
    let agentSessionManager: DroneAgentSessionManager?
    let sessionResumeAuthority: DroneSessionResumeAuthority
    private let requireSyncBeforeCreate: Bool
    private let benchmarkCacheURL: URL?

    private var listenerReady = false
    private(set) var listeningPort: UInt16?
    private var lastHealthProbe: (time: ContinuousClock.Instant, paired: Bool)?
    var storageHealthy: Bool
    var stopping = false
    var revokedControllers = Set<UUID>()
    let permissionCeiling: DroneControllerPermissions
    private let grantStore: DroneControllerGrantStore
    private let trustedControllerStore: DroneTrustedControllerStore?
    var controllerGrants: [UUID: DroneControllerPermissions] = [:]
    /// Controllers granted everything the Drone allows, whatever that becomes.
    private var ceilingFollowers: Set<UUID> = []
    private var trustedControllerGrants: [UUID: DroneControllerPermissions] = [:]
    var approvals = DroneWorkerPairings()
    var toolLeases: DroneToolLeaseRegistry
    var pairings: [DroneConnectionID: UUID] = [:]
    var negotiatedCapabilities: [DroneConnectionID: Set<String>] = [:]
    var flowControlBooks: [DroneConnectionID: DroneFlowControlBook] = [:]
    var wireEventTasks: [DroneConnectionID: Task<Void, Never>] = [:]
    var localTargetLabels: [String: String] = [:]
    var outputPumps = DroneWorkerTerminalPumps()
    private struct ResizeOperation { let id: UUID; let task: Task<Void, any Error> }
    private var resizeOperations: [DroneWorkerTerminalPumps.Key: ResizeOperation] = [:]
    var toolOperations: [UUID: DroneEnvelope] = [:]
    private static let maxSyncManagedWorkspaces = 256

    private var syncManagedWorkspaces = Set<String>()
    private var latestBenchmarkSummary: DroneControlBenchmarkSummary?
    private var inboundDispatcher: DroneWorkerInboundDispatcher?
    var detachedToolStreamTasks: [UUID: Task<Void, Never>] = [:]
    var gracefulCloseConnections: Set<DroneConnectionID> = []
    var lostGraceTimers: [UUID: Task<Void, Never>] = [:]

    struct AgentCreateKey: Hashable { let controllerID: UUID; let idempotencyKey: String }
    struct AgentCreateEntry { let body: DroneCreateBody; let sessionID: DroneSessionID; let storedAt: TimeInterval }
    struct AgentSessionEntry {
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

    var agentSessions: [DroneSessionID: AgentSessionEntry] = [:]
    var agentCreates: [AgentCreateKey: AgentCreateEntry] = [:]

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
        requireSyncBeforeCreate: Bool = false,
        trustedControllerStore suppliedTrustedControllerStore: DroneTrustedControllerStore? = nil,
        sessionResumeGraceWindow: Duration = DroneSessionResumeConstants.defaultGraceWindow,
        eventBus suppliedEventBus: DroneEventBus? = nil
    ) throws {
        var resolvedIdentityStore: DroneIdentityStore?
        let resolvedPairingStore: DronePairingStore
        let resolvedTransport: DroneLANTransport
        let machineStateURL = paths?.machineStateFile ?? stateDirectory.appendingPathComponent("machine-state.json")
        let resolvedMachineGate = suppliedMachineGate
            ?? (try? DroneMachineStateGate.restore(persistenceURL: machineStateURL))
            ?? DroneMachineStateGate(persistenceURL: machineStateURL)
        let keepaliveInterval = Duration.seconds(resolvedMachineGate.heartbeatIntervalSeconds)
        let keepaliveTimeout = Duration.seconds(
            max(DroneProtocol.heartbeatTimeoutSeconds, resolvedMachineGate.heartbeatIntervalSeconds * 3)
        )
        if let paths, transport == nil, pairingStore == nil {
            let fileStorage = DroneFilePairingStorage(
                identityDirectory: paths.identity,
                pairingsDirectory: paths.pairings,
                legacyFallback: paths.usesTestOverrides ? nil : KeychainPairingSecretStorage()
            )
            _ = fileStorage.migrateLegacyAccountsIfNeeded(role: .worker)
            let identityStore = DroneIdentityStore(role: .worker, storage: fileStorage)
            let store = DronePairingStore(role: .worker, storage: fileStorage)
            resolvedIdentityStore = identityStore
            resolvedPairingStore = store
            resolvedTransport = DroneLANTransport(
                role: .worker,
                identityStore: identityStore,
                pairingStore: store,
                keepaliveInterval: keepaliveInterval,
                keepaliveTimeout: keepaliveTimeout
            )
        } else {
            resolvedPairingStore = pairingStore ?? DronePairingStore(role: .worker)
            resolvedTransport = transport ?? DroneLANTransport(
                role: .worker,
                keepaliveInterval: keepaliveInterval,
                keepaliveTimeout: keepaliveTimeout
            )
        }
        self.transport = resolvedTransport
        self.pairingStore = resolvedPairingStore
        healthProbeDirectory = stateDirectory
        permissionCeiling = permissions
        self.requireSyncBeforeCreate = requireSyncBeforeCreate
        trustedControllerStore = suppliedTrustedControllerStore ?? paths.map { DroneTrustedControllerStore(paths: $0) }
        let resolvedDroneID = try workerID ?? (resolvedIdentityStore ?? DroneIdentityStore(role: .worker)).loadOrCreatePeerID().rawValue
        toolLeases = DroneToolLeaseRegistry(droneID: resolvedDroneID)
        sessionResumeAuthority = DroneSessionResumeAuthority(
            droneID: resolvedDroneID,
            graceWindow: sessionResumeGraceWindow
        )
        self.onAudit = onAudit
        let resolvedEventBus = suppliedEventBus ?? DroneEventBus()
        self.eventBus = resolvedEventBus
        let identity = DroneMachineIdentity.current(configuredName: paths?.displayName)
        self.localHostName = identity.displayName
        self.localBinDirectory = paths?.current.path

        machineGate = resolvedMachineGate
        resolvedTransport.setSessionResumeAuthority(sessionResumeAuthority)
        resolvedTransport.setMachineStatusProvider { [weak resolvedMachineGate] in
            guard let resolvedMachineGate else { return nil }
            let snapshot = resolvedMachineGate.heartbeatSnapshot()
            let wireStatus: DroneMachineStatus = switch snapshot.status {
            case .idle: .idle
            case .busy: .busy
            case .syncing: .syncing
            case .draining: .draining
            }
            return DroneHeartbeatBody(status: wireStatus, activeJobId: snapshot.activeJobId)
        }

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
        pipes = DronePipeEngine(directory: workspace)
        let scrubbers = activeScrubbers
        let eventBridge = DroneWorkerLifecycleEventBridge()
        terminals = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: stateDirectory.appendingPathComponent("terminals", isDirectory: true),
            backendMode: DroneTerminalBackendMode.fromEnvironment(),
            outputTransformFactory: { _ in DroneTerminalSecretScrubberTransform(registry: scrubbers) },
            turn0Host: identity.displayName,
            turn0BinDirectory: paths?.current.path,
            onLifecycleEvent: { eventBridge.emitTerminal(event: $0) }
        )
        jobs = try DroneJobEngine(
            stateURL: stateDirectory.appendingPathComponent("jobs", isDirectory: true),
            workspaces: workspaceRegistry,
            secretLookup: { try effectiveSecretStore.readSecret(name: $0) },
            harvestManager: harvest,
            onJobLifecycle: { eventBridge.emitJob(snapshot: $0) }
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
        let resolvedAgentTmux: (any DroneAgentTmuxControlling)? = suppliedAgentTmux
            ?? (DroneTerminalBackendMode.fromEnvironment() == .legacyTmux ? (try? DroneAgentTmuxRunner()) : nil)
        agentSessionManager = try DroneAgentSessionManager(
            registry: resolvedHarnessRegistry, quotaGate: agentQuotaGate,
            tmux: resolvedAgentTmux, scrubberRegistry: activeScrubbers
        )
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
        ceilingFollowers = loadedGrants.followers
        var trustedLoadFailed = false
        if let trustedControllerStore {
            do {
                let records = try trustedControllerStore.load()
                let result = Self.applyTrustedControllers(
                    records,
                    revoked: [],
                    pairingStore: self.pairingStore,
                    ceiling: permissionCeiling,
                    controllerGrants: &controllerGrants,
                    followers: &ceilingFollowers,
                    grantStore: grantStore,
                    transport: self.transport
                )
                trustedControllerGrants = result.trustedGrants
                if result.storageFailed { trustedLoadFailed = true }
            } catch {
                trustedLoadFailed = true
                onAudit?("trustedControllers.loadFailed")
            }
        }
        // Recovery sets undecodable or newer-version records aside instead of
        // failing startup; report that as unhealthy storage while serving.
        let quarantined = terminals.quarantinedCatalogCount + jobs.quarantinedRecordCount
            + loadedGrants.quarantinedCount + harnessConfigQuarantined
        storageHealthy = quarantined == 0 && !loadedGrants.storageError && !trustedLoadFailed
        if quarantined > 0 { onAudit?("storage.quarantined") }
        if loadedGrants.storageError { onAudit?("grants.pairingStorageUnavailable") }
        heartbeatNotifier.bind { [weak self] in
            Task {
                await self?.broadcastMachineHeartbeat()
                await self?.publishMachineStatusEvent()
            }
        }
        eventBridge.bind(
            terminal: { [weak self] event in Task { await self?.publishTerminalLifecycleEvent(event) } },
            job: { [weak self] snapshot in Task { await self?.publishJobLifecycleEvent(snapshot) } }
        )
    }

    func grantController(_ controllerID: UUID, permissions requested: DroneControllerPermissions) async throws {
        guard !stopping, !revokedControllers.contains(controllerID), isPinnedController(controllerID),
              !requested.isEmpty, requested.isSubset(of: permissionCeiling) else { throw DroneProtocolError.unauthorized }
        let previous = controllerGrants[controllerID]
        let previousFollowers = ceilingFollowers
        let followableCeiling = permissionCeiling.subtracting(.agent)
        controllerGrants[controllerID] = requested
        if !followableCeiling.isEmpty, requested.subtracting(.agent) == followableCeiling {
            ceilingFollowers.insert(controllerID)
        } else {
            ceilingFollowers.remove(controllerID)
        }
        do {
            try grantStore.save(controllerGrants, followers: ceilingFollowers)
        } catch {
            controllerGrants[controllerID] = previous
            ceilingFollowers = previousFollowers
            storageHealthy = false
            onAudit?("grants.storageFailed")
            throw error
        }
        if let removed = previous?.subtracting(requested), !removed.isEmpty {
            purgeResumedAttachments(for: controllerID, removing: removed)
            let affected = revokeLocalPermissionsSynchronously(controllerID: controllerID, removed: removed)
            await disconnectRevokedPermissions(controllerID: controllerID, removed: removed, operations: affected)
        }
        onAudit?("controller.granted")
        publishControllerEvent(topic: "controller.granted", controllerID: controllerID, localOnly: true)
    }

    func revokeControllerGrants(_ controllerID: UUID, permissions revoked: DroneControllerPermissions = .allWithAgent) async {
        guard !revoked.isEmpty else { return }
        approvals.revoke(controllerID: controllerID)
        ceilingFollowers.remove(controllerID)
        controllerGrants[controllerID]?.subtract(revoked)
        if controllerGrants[controllerID]?.isEmpty == true { controllerGrants.removeValue(forKey: controllerID) }
        purgeResumedAttachments(for: controllerID, removing: revoked)
        let affected = revokeLocalPermissionsSynchronously(controllerID: controllerID, removed: revoked)
        do {
            try grantStore.save(controllerGrants, followers: ceilingFollowers)
        } catch { storageHealthy = false; onAudit?("grants.storageFailed") }
        onAudit?("controller.grants.revoked")
        await disconnectRevokedPermissions(controllerID: controllerID, removed: revoked, operations: affected)
    }

    /// Trusted local control API, never invoked by a remote tool request.
    func issueToolLease(
        controllerID: UUID, workspaceID: UUID = DroneWorkspaceIDs.default,
        permissions requested: DroneControllerPermissions, lifetime: TimeInterval = 300
    ) throws -> DroneToolLease {
        guard !stopping, !revokedControllers.contains(controllerID), isPinnedController(controllerID),
              workspaces.contains(workspaceID: workspaceID), requested.isSubset(of: permissionCeiling)
        else { throw DroneProtocolError.unauthorized }
        let lease = try toolLeases.issue(
            controllerID: controllerID, workspaceID: workspaceID,
            permissions: requested, lifetime: lifetime, now: Date().timeIntervalSince1970
        )
        onAudit?("toolLease.issued")
        publishToolLeaseIssuedEvent(lease)
        return lease
    }

    struct OwnerControlResult: Sendable { var toolLease: DroneControlToolLease?; var revokedSecretCount: Int? }

    func ownerControl(_ request: DroneControlRequest) async throws -> OwnerControlResult {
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
            return OwnerControlResult()
        case "grant-tools":
            guard let controller = request.controllerID, let workspace = request.workspaceID,
                  let names = request.permissions, let lifetime = request.lifetimeSeconds else {
                throw DroneWorkerError.invalidArguments
            }
            let allowed = Self.permissions(from: names).intersection([.files, .jobs, .git, .agent])
            let lease = try issueToolLease(
                controllerID: controller, workspaceID: workspace, permissions: allowed, lifetime: TimeInterval(lifetime)
            )
            return OwnerControlResult(toolLease: DroneControlToolLease(
                id: lease.id, controllerID: lease.controllerID, droneID: lease.droneID,
                jobID: .init(rawValue: lease.jobID.rawValue), workspaceID: lease.workspaceID, expiresAt: lease.expiresAt
            ))
        case "revoke":
            guard let controller = request.controllerID else { throw DroneWorkerError.invalidArguments }
            let revokedCount = try await revokeController(controller, revokeSecrets: request.revokeSecrets ?? false)
            return OwnerControlResult(revokedSecretCount: revokedCount)
        case "drain": _ = drain(); return OwnerControlResult()
        case "resume": _ = resume(); return OwnerControlResult()
        default: throw DroneWorkerError.invalidArguments
        }
    }

    func connectedControllerIDs() -> [UUID] { Array(Set(pairings.values)).sorted { $0.uuidString < $1.uuidString } }
    func pairingProgress() -> [UUID: DronePairingProgress] { approvals.approved.mapValues(\.progress) }
    func machineStateSnapshot() -> DroneMachineStateSnapshot { machineGate.snapshot() }
    func benchmarkSummary() -> DroneControlBenchmarkSummary? { latestBenchmarkSummary }

    @discardableResult
    func drain() -> DroneMachineStateSnapshot {
        let snapshot = machineGate.drain()
        onAudit?("machine.draining")
        broadcastMachineHeartbeat()
        publishMachineStatusEvent(topic: snapshot.status == .draining ? "machine.draining" : "machine.status")
        return snapshot
    }

    @discardableResult
    func resume() -> DroneMachineStateSnapshot {
        let snapshot = machineGate.resume()
        onAudit?("machine.resumed")
        broadcastMachineHeartbeat()
        publishMachineStatusEvent(topic: "machine.resumed")
        return snapshot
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

    func reloadTrustedControllers(
        displayName: String? = nil,
        hostName: String? = nil,
        hardwareModel: String? = nil,
        processor: String? = nil
    ) async throws {
        guard !stopping, let trustedControllerStore else { return }
        let records = try trustedControllerStore.load()
        for record in records {
            revokedControllers.remove(record.controllerID)
            sessionResumeAuthority.unrevoke(controllerID: record.controllerID)
        }
        let result = Self.applyTrustedControllers(
            records,
            revoked: revokedControllers,
            pairingStore: pairingStore,
            ceiling: permissionCeiling,
            controllerGrants: &controllerGrants,
            followers: &ceilingFollowers,
            grantStore: grantStore,
            transport: transport
        )
        trustedControllerGrants = result.trustedGrants
        if result.storageFailed {
            storageHealthy = false
            onAudit?("trustedControllers.storageFailed")
        }
        lastHealthProbe = nil
        if displayName != nil || hostName != nil || hardwareModel != nil || processor != nil {
            transport.updateBonjourMetadata(DroneBonjourMetadata(
                displayName: displayName,
                hostName: hostName,
                hardwareModel: hardwareModel,
                processor: processor,
                fleetTag: records.compactMap(\.fleetTag).first
            ))
        }
        onAudit?("trustedControllers.reloaded")
        publishConfigReloadedEvent(trustedCount: records.count)
    }

    /// Revoke locally before any suspension; accepted edits retain their durable outcome.
    /// Running tool processes and agent jobs are cancelled. Keychain secrets are preserved
    /// while other paired controllers remain unless `revokeSecrets` is explicitly requested
    /// or this was the final paired controller.
    @discardableResult
    func revokeController(_ controllerID: UUID, revokeSecrets: Bool = false) async throws -> Int {
        defer { lastHealthProbe = nil }
        revokedControllers.insert(controllerID)
        lostGraceTimers.removeValue(forKey: controllerID)?.cancel()
        _ = sessionResumeAuthority.revoke(controllerID: controllerID)
        trustedControllerGrants.removeValue(forKey: controllerID)
        if let trustedControllerStore {
            do {
                _ = try trustedControllerStore.remove(controllerID: controllerID)
                let remaining = try trustedControllerStore.load()
                transport.updateTrustedControllers(Self.trustedPeerPolicies(from: remaining, excluding: revokedControllers))
            } catch {
                storageHealthy = false
                onAudit?("trustedControllers.revokeFailed")
            }
        }
        approvals.revoke(controllerID: controllerID)
        controllerGrants.removeValue(forKey: controllerID)
        ceilingFollowers.remove(controllerID)
        toolLeases.revoke(controllerID: controllerID)
        let connections = pairings.filter { $0.value == controllerID }.map(\.key)
        inboundDispatcher?.close(connectionIDs: connections)
        for connection in connections {
            pairings.removeValue(forKey: connection); negotiatedCapabilities.removeValue(forKey: connection)
            closeFlowControl(for: connection)
            cancelWireEventStream(for: connection)
            outputPumps.cancel(connectionID: connection)
        }
        clearLocalAgentSessionsSynchronously(for: controllerID)
        let operations = toolOperations.values.filter { $0.lease?.controllerID == controllerID }
        purgeToolOperationState(operations)
        onAudit?("controller.revoked")
        publishControllerEvent(topic: "controller.revoked", controllerID: controllerID, localOnly: true)
        var grantSaveError: (any Error)?
        do { try grantStore.save(controllerGrants, followers: ceilingFollowers) } catch { grantSaveError = error }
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
        let shouldRevokeSecrets = try revokeSecrets || !hasOtherPairedControllers(excluding: controllerID)
        guard shouldRevokeSecrets else {
            onAudit?("secrets.preserved")
            return 0
        }
        do {
            let deleted = try await secretStore.revokeAllSecretsAsync()
            if !deleted.isEmpty { onAudit?("secrets.revoked") }
            return deleted.count
        } catch {
            onAudit?("secrets.revokeFailed")
            throw error
        }
    }

    private func hasOtherPairedControllers(excluding controllerID: UUID) throws -> Bool {
        if pairings.values.contains(where: { $0 != controllerID && !revokedControllers.contains($0) }) {
            return true
        }
        for peerID in try pairingStore.pairedPeerIDs() {
            guard peerID.rawValue != controllerID, !revokedControllers.contains(peerID.rawValue) else { continue }
            if try pairingStore.pinnedKey(for: peerID) != nil { return true }
        }
        if let trustedControllerStore,
           let trusted = try? trustedControllerStore.load(),
           trusted.contains(where: { $0.controllerID != controllerID && !revokedControllers.contains($0.controllerID) }) {
            return true
        }
        return false
    }

    func setOnListening(_ handler: @escaping @Sendable (UInt16) -> Void) { onListening = handler }

    func start(port: UInt16 = 0, bonjourInstanceID: String, bonjourMetadata: DroneBonjourMetadata = .empty) {
        guard !stopping else { return }
        listenerReady = false; listeningPort = nil
        inboundDispatcher?.closeAll()
        let activeTransport = transport
        let dispatcher = DroneWorkerInboundDispatcher(
            onOverflow: { connectionID in activeTransport.disconnect(connectionID) },
            handler: { [weak self] event in await self?.handle(event) }
        )
        inboundDispatcher = dispatcher
        transport.onEvent = { event in dispatcher.enqueue(event) }
        transport.startListening(port: port, bonjourInstanceID: bonjourInstanceID, bonjourMetadata: bonjourMetadata)
    }

    func stop() async {
        stopping = true
        listenerReady = false
        inboundDispatcher?.closeAll()
        inboundDispatcher = nil
        for task in detachedToolStreamTasks.values { task.cancel() }
        detachedToolStreamTasks.removeAll()
        for task in wireEventTasks.values { task.cancel() }
        wireEventTasks.removeAll()
        await eventBus.stopAll()
        for task in lostGraceTimers.values { task.cancel() }
        lostGraceTimers.removeAll()
        gracefulCloseConnections.removeAll()
        sessionResumeAuthority.resetAll()
        for controller in Set(pairings.values) { toolLeases.revoke(controllerID: controller) }
        approvals = DroneWorkerPairings(); controllerGrants.removeAll(); ceilingFollowers.removeAll()
        pairings.removeAll(); negotiatedCapabilities.removeAll()
        closeAllFlowControl()
        for sessionID in Array(agentSessions.keys) {
            agentSessions[sessionID]?.monitorTask?.cancel(); agentSessions[sessionID]?.monitorTask = nil
            agentSessions[sessionID]?.finalizationTask?.cancel(); agentSessions[sessionID]?.finalizationTask = nil
            agentSessions[sessionID]?.attachedConnectionID = nil
            if let jobId = agentSessions[sessionID]?.jobId { _ = machineGate.finishJob(jobId: jobId) }
        }
        agentJobOwners.removeAll(); activeScrubbers.removeAll()
        outputPumps.cancelAll(); transport.stop()
        // Persist terminals.json BEFORE tearing down active jobs.
        await terminals.shutdown(); await agentSessionManager?.shutdownNativeSessions(); await pipes.closeAll()
        if !(await jobs.shutdown()) { storageHealthy = false; onAudit?("shutdown.incomplete") }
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
        if approved {
            revokedControllers.remove(controller)
            sessionResumeAuthority.unrevoke(controllerID: controller)
        }
        onAudit?(approved ? "pairing.approved" : "pairing.rejected")
        publishPairingEvent(
            topic: approved ? "pairing.approved" : "pairing.rejected",
            requestID: requestID,
            progress: approved ? .waitingForPilot : nil,
            controllerID: controller
        )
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
        await pipes.closeAll(controllerID: controllerID)
        removeRevokedJobRecords(controllerID)
        for connection in connections { await terminals.disconnect(pairingID: controllerID, connectionID: connection.rawValue) }
    }

    func disconnectRevokedPermissions(
        controllerID: UUID,
        removed: DroneControllerPermissions,
        operations: [DroneEnvelope] = []
    ) async {
        if !operations.isEmpty { await cancelRevokedOperations(operations) }
        if removed.contains(.terminal) {
            await pipes.closeAll(controllerID: controllerID)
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

    func handle(_ event: DroneTransportEvent) async {
        switch event {
        case .listening(let port):
            guard !stopping else { return }
            listenerReady = true; listeningPort = port; onListening?(port)
            publishMachineStatusEvent()
        case .connecting: break
        case .connected(let id, let peerID, let hello):
            guard !stopping, !revokedControllers.contains(peerID.rawValue) else { transport.disconnect(id); return }
            pairings[id] = peerID.rawValue; lastHealthProbe = nil
            let negotiated = Set(hello.capabilities).intersection(DroneProtocol.supportedCapabilities)
            negotiatedCapabilities[id] = negotiated
            configureFlowControl(for: id, negotiated: negotiated)
            if let pairing = approvals.approved[id.rawValue], pairing.controllerID == peerID.rawValue {
                do {
                    if let grants = pairing.grants { try await grantController(peerID.rawValue, permissions: grants) }
                    approvals.finish(id: id.rawValue, progress: .connected)
                    publishPairingEvent(topic: "pairing.progress", requestID: id.rawValue, progress: .connected, controllerID: peerID.rawValue)
                } catch {
                    approvals.finish(id: id.rawValue, progress: .grantFailed)
                    publishPairingEvent(topic: "pairing.progress", requestID: id.rawValue, progress: .grantFailed, controllerID: peerID.rawValue)
                }
            } else if let trusted = trustedControllerGrants[peerID.rawValue], !trusted.isEmpty {
                let merged = (controllerGrants[peerID.rawValue] ?? []).union(trusted).intersection(permissionCeiling)
                if !merged.isEmpty, controllerGrants[peerID.rawValue] != merged {
                    try? await grantController(peerID.rawValue, permissions: merged)
                }
            }
            sendMachineHeartbeat(on: id)
            publishControllerEvent(topic: "controller.connected", controllerID: peerID.rawValue, localOnly: false)
            publishMachineStatusEvent()
            await applySessionResumeOnConnect(connectionID: id, pairingID: peerID.rawValue)
        case .viabilityChanged, .betterPathAvailable:
            break
        case .pairingRequired(let request):
            approvals.pending[request.id] = request
            publishPairingEvent(
                topic: "pairing.requested",
                requestID: request.id,
                verificationCode: request.verificationCode,
                isKeyChange: request.isKeyChange,
                controllerID: request.peerID.rawValue
            )
            publishMachineStatusEvent()
        case .envelope(let id, _, let envelope): await handle(envelope, connectionID: id)
        case .disconnected(let id, _):
            let hadApproval = approvals.pending[id.rawValue] != nil || approvals.approved[id.rawValue] != nil
            approvals.remove(id: id.rawValue)
            if hadApproval {
                publishPairingEvent(topic: "pairing.progress", requestID: id.rawValue)
            }
            let caps = negotiatedCapabilities.removeValue(forKey: id) ?? []
            closeFlowControl(for: id)
            cancelWireEventStream(for: id)
            if let pairingID = pairings.removeValue(forKey: id) {
                publishControllerEvent(topic: "controller.disconnected", controllerID: pairingID, localOnly: false)
                publishMachineStatusEvent()
                handleConnectionTeardown(
                    connectionID: id,
                    pairingID: pairingID,
                    hadSessionResumeCapability: caps.contains(DroneProtocol.sessionResumeCapability)
                )
            }
        case .failed(let id, let failure):
            let caps = id.flatMap { negotiatedCapabilities.removeValue(forKey: $0) } ?? []
            if let id {
                let hadApproval = approvals.pending[id.rawValue] != nil || approvals.approved[id.rawValue] != nil
                approvals.remove(id: id.rawValue)
                if hadApproval { publishPairingEvent(topic: "pairing.progress", requestID: id.rawValue) }
                closeFlowControl(for: id)
                cancelWireEventStream(for: id)
            }
            if id == nil && [.disconnected, .invalidRole, .invalidBonjourInstance].contains(failure) { listenerReady = false }
            if failure == .storage { storageHealthy = false }
            if let id, let pairingID = pairings.removeValue(forKey: id) {
                publishControllerEvent(topic: "controller.disconnected", controllerID: pairingID, localOnly: false)
                publishMachineStatusEvent()
                handleConnectionTeardown(
                    connectionID: id,
                    pairingID: pairingID,
                    hadSessionResumeCapability: caps.contains(DroneProtocol.sessionResumeCapability)
                )
            }
        }
    }

    func handle(_ envelope: DroneEnvelope, connectionID: DroneConnectionID) async {
        guard !stopping, let pairingID = pairings[connectionID], !revokedControllers.contains(pairingID) else { return }
        do {
            if envelope.kind == .heartbeat {
                if case .keepalive(let keepalive) = envelope.body, keepalive.closing == true {
                    gracefulCloseConnections.insert(connectionID)
                }
                return
            }
            if envelope.kind == .windowUpdate {
                try handleWindowUpdate(envelope, connectionID: connectionID); return
            }
            if envelope.kind == .eventSubscribe {
                try await handleEventSubscribe(envelope, connectionID: connectionID, pairingID: pairingID); return
            }
            if envelope.kind == .benchmarkProbe {
                try await send(try await benchmarkResponder.handleEnvelope(envelope), on: connectionID); return
            }
            if envelope.kind == .requestToolLease {
                try await handleRequestToolLease(envelope, connectionID: connectionID, pairingID: pairingID); return
            }
            if envelope.kind == .revokeLease {
                try await handleRevokeLease(envelope, connectionID: connectionID, pairingID: pairingID); return
            }
            if envelope.kind.isTool {
                try await handleTool(envelope, connectionID: connectionID, pairingID: pairingID); return
            }
            if envelope.kind == .create {
                guard case .create(let body) = envelope.body, let key = envelope.idempotencyKey else {
                    throw DroneProtocolError.malformedMessage
                }
                if body.pipe != nil {
                    try await handlePipe(envelope, connectionID: connectionID, pairingID: pairingID)
                    return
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
            if await pipes.owns(envelope) {
                try await handlePipe(envelope, connectionID: connectionID, pairingID: pairingID)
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

    /// A pipe runs any command, as a terminal does, so it needs the same permission.
    func handlePipe(_ envelope: DroneEnvelope, connectionID: DroneConnectionID, pairingID: UUID) async throws {
        try require(.terminal, controllerID: pairingID)
        if envelope.kind == .create {
            if machineGate.isDrainRequested || machineGate.status == .draining { throw DroneMachineGateError.draining }
            onAudit?("pipe.accepted")
        }
        if envelope.kind == .input {
            detachPipeInput(envelope, connectionID: connectionID, pairingID: pairingID)
            return
        }
        let decouple = hasFlowControl(on: connectionID)
        try await pipes.handle(
            envelope,
            controllerID: pairingID,
            connectionID: connectionID.rawValue,
            decoupleStdinCredits: decouple
        ) { [weak self] in
            try await self?.sendPipeEnvelope($0, on: connectionID)
        }
        if envelope.kind == .attach, let sessionID = envelope.sessionID, case .attach(let body) = envelope.body {
            sessionResumeAuthority.registerAttachment(
                DroneSessionResumeAttachment(
                    sessionID: sessionID,
                    kind: .pipe,
                    sequence: body.afterSequence,
                    byteOffset: body.afterOffset
                ),
                controllerID: pairingID,
                connectionID: connectionID.rawValue
            )
        } else if envelope.kind == .close, let sessionID = envelope.sessionID {
            sessionResumeAuthority.unregisterAttachment(sessionID: sessionID, controllerID: pairingID)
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
            sessionResumeAuthority.registerAttachment(
                DroneSessionResumeAttachment(
                    sessionID: sessionID,
                    kind: .terminal,
                    sequence: body.afterSequence,
                    byteOffset: body.afterOffset
                ),
                controllerID: pairingID,
                connectionID: connectionID.rawValue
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
            sessionResumeAuthority.unregisterAttachment(sessionID: sessionID, controllerID: pairingID)
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            try await send(DroneEnvelope(kind: .detached, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .close:
            guard let sessionID = envelope.sessionID else { throw DroneProtocolError.malformedMessage }
            try await terminals.close(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
            sessionResumeAuthority.unregisterAttachment(sessionID: sessionID, controllerID: pairingID)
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
            let wsId = request.workspaceKey ?? lease.workspaceID.uuidString
            if syncManagedWorkspaces.contains(wsId) { _ = try await syncEngine.requireSynced(workspaceId: wsId) }
            try acquireMachineJobGate(jobId: requestID.uuidString, workspaceId: wsId)
            do {
                try registerToolOperation(envelope)
                let protoVersion = toolProtocolVersion(for: connectionID)
                let stream = try await tools.run(request, context: context, protocolVersion: protoVersion)
                onAudit?("job.accepted")
                try await deliverTool(
                    DroneEnvelope(kind: .toolAccepted, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey),
                    on: connectionID
                )
                // Detach long-running stream draining strictly after ordered
                // registration and `.toolAccepted` so `.toolCancel` / `.input`
                // frames on the same connection never block behind job output.
                detachToolStream(
                    stream,
                    envelope: envelope,
                    connectionID: connectionID,
                    releaseJobGateID: requestID.uuidString
                )
            } catch {
                toolOperations.removeValue(forKey: requestID)
                releaseMachineJobGate(jobId: requestID.uuidString)
                throw error
            }
        case .toolDiff:
            guard case .toolDiff(let request) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try requireNotSyncing()
            try registerToolOperation(envelope)
            let protoVersion = toolProtocolVersion(for: connectionID)
            let stream: AsyncThrowingStream<DroneToolEvent, Error>
            do { stream = try await tools.diff(request, context: context, protocolVersion: protoVersion) } catch {
                toolOperations.removeValue(forKey: requestID); throw error
            }
            onAudit?("job.accepted")
            try await deliverTool(
                DroneEnvelope(kind: .toolAccepted, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey),
                on: connectionID
            )
            detachToolStream(stream, envelope: envelope, connectionID: connectionID, releaseJobGateID: nil)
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

    func toolProtocolVersion(for connectionID: DroneConnectionID) -> DroneToolProtocolVersion {
        negotiatedCapabilities[connectionID]?.contains(DroneProtocol.toolsV2Capability) == true ? .v2 : .v1
    }

    func handleToolAttach(_ attach: DroneToolAttachBody, context: DroneToolRequestContext, connectionID: DroneConnectionID) async throws {
        let lease = context.lease
        let protoVersion = toolProtocolVersion(for: connectionID)
        let replay = try await tools.attach(attach, context: context, protocolVersion: protoVersion)
        let storedScopeLease = DroneToolLease(
            id: lease.id, controllerID: replay.storedControllerID, droneID: replay.storedDroneID,
            jobID: lease.jobID, workspaceID: replay.storedWorkspaceID, expiresAt: lease.expiresAt
        )
        try DroneToolWorkerAuthorization.authorizeReplay(storedLease: storedScopeLease, requestingLease: lease)
        try toolLeases.authorizeReplay(permission: replay.permission, lease: lease, now: Date().timeIntervalSince1970)
        let attachedBody: DroneEnvelope.Body = if protoVersion == .v2, let attached = replay.attached {
            .toolAttached(attached)
        } else {
            .empty
        }
        try await send(DroneEnvelope(
            kind: .toolAttached, requestID: context.requestID, lease: lease,
            idempotencyKey: context.idempotencyKey, body: attachedBody
        ), on: connectionID)
        detachAttachedToolReplay(replay, lease: lease, connectionID: connectionID)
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
        guard toolOperations.count < 128 else { throw DroneProtocolError.resourceLimit }
        toolOperations[id] = envelope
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
            let spawnEnv = try await resolveAgentSecrets(baseEnvironment: baseEnvironment, envReferences: body.envReferences)
            var resolvedSecrets: [String: String] = [:]
            for envName in spawnEnv.injectedVariableNames {
                if let value = spawnEnv.environment[envName] { resolvedSecrets[envName] = value }
            }
            if spawnEnv.scrubber.hasPatterns {
                activeScrubbers.register(spawnEnv.scrubber, for: jobId)
                registeredScrubber = true
                await terminals.refreshOutputTransforms()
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
            if registeredScrubber {
                activeScrubbers.remove(for: jobId)
                await terminals.refreshOutputTransforms()
            }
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
            sessionResumeAuthority.registerAttachment(
                DroneSessionResumeAttachment(
                    sessionID: sessionID,
                    kind: .agent,
                    sequence: body.afterSequence,
                    byteOffset: body.afterOffset
                ),
                controllerID: pairingID,
                connectionID: connectionID.rawValue
            )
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
            sessionResumeAuthority.unregisterAttachment(sessionID: sessionID, controllerID: pairingID)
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
            sessionResumeAuthority.unregisterAttachment(sessionID: sessionID, controllerID: pairingID)
            activeScrubbers.remove(for: session.jobId)
            await terminals.refreshOutputTransforms()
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
            if case .resize(let body) = envelope.body {
                try? await agentManager.resize(
                    columns: body.columns, rows: body.rows, jobId: session.jobId, controllerID: pairingID, grant: grant
                )
            }
            try await send(DroneEnvelope(kind: .ack, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .acknowledge: break
        default: throw DroneProtocolError.malformedMessage
        }
    }

    func startAgentMonitor(sessionID: DroneSessionID, grant: DroneAgentGrantContext) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            if let agentManager = self.agentSessionManager, !agentManager.usesPollingBackend {
                guard let session = await self.agentSessions[sessionID] else { return }
                if let terminalState = await agentManager.waitForExit(jobId: session.jobId, controllerID: session.controllerID) {
                    _ = await self.finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: terminalState)
                }
                return
            }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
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

    func revokeAgentSessions(for controllerID: UUID) async {
        clearLocalAgentSessionsSynchronously(for: controllerID)
        await terminals.refreshOutputTransforms()
        if let agentManager = agentSessionManager { _ = await agentManager.revokeController(controllerID) }
    }

    func resolveAgentWorkingDirectory(for body: DroneCreateBody) async throws -> URL {
        if requiresSync(for: body) { return try await syncEngine.requireSynced(for: body).worktreeURL }
        if await syncEngine.isSynced(workspaceId: body.effectiveWorkspaceId),
           let record = await syncEngine.syncedRecord(for: body.effectiveWorkspaceId) { return record.worktreeURL }
        return try workspaces.root(for: body.workspaceID, workspaceKey: body.workspaceKey)
    }

    func resolveAgentSecrets(baseEnvironment: [String: String], envReferences: [String: String]?) async throws -> DroneSpawnEnvironment {
        guard let envReferences, !envReferences.isEmpty else {
            return DroneSpawnEnvironment(environment: baseEnvironment, scrubber: .empty, injectedVariableNames: [])
        }
        do {
            let store = secretStore
            return try await DroneSpawnEnvironmentBuilder().build(
                baseEnvironment: baseEnvironment, environmentReferences: envReferences,
                secretLookup: { try await store.readSecretAsync(name: $0) }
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

extension DroneWorkerService {
    func acquireMachineJobGate(jobId: String, workspaceId: String) throws {
        switch machineGate.tryBeginJob(jobId: jobId, workspaceId: workspaceId) {
        case .success:
            broadcastMachineHeartbeat()
            publishMachineStatusEvent()
        case .failure(let error): throw error
        }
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
            defer {
                outputPumps.finish(key, generation: generation)
                releaseFlowStream(on: connectionID, target: .sessionOutput(sessionID, isPipe: false))
            }
            while !Task.isCancelled {
                do {
                    let page = try await terminals.readOutput(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue, maximumChunks: 32)
                    guard !Task.isCancelled else { return }
                    // Secret scrubbing executes pre-buffer in DroneTerminalEngine before (sequence, offset) assignment.
                    for output in page.chunks {
                        guard !Task.isCancelled else { return }
                        if !output.data.isEmpty {
                            try await acquireFlowCredit(
                                on: connectionID,
                                target: .sessionOutput(sessionID, isPipe: false),
                                bytes: output.data.count
                            )
                        }
                        try await send(DroneEnvelope(kind: .output, sessionID: sessionID, body: .output(output)), on: connectionID)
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

    static func permissions(from names: [String]) -> DroneControllerPermissions {
        var permissions: DroneControllerPermissions = []
        if names.contains("terminal") { permissions.insert(.terminal) }
        if names.contains("jobs") { permissions.insert(.jobs) }
        if names.contains("files") { permissions.insert(.files) }
        if names.contains("git") { permissions.insert(.git) }
        if names.contains("agent") { permissions.insert(.agent) }
        return permissions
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
}
