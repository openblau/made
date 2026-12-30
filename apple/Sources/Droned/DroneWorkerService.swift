import Foundation

actor DroneWorkerService {
    let transport: DroneLANTransport
    let uploads: DroneFileTransferEngine
    let terminals: DroneTerminalEngine
    private let telemetrySampler: DroneHostTelemetrySampler
    private(set) var telemetry: DroneFleetTelemetry?
    private let maxAgentSlots: Int
    let pipes: DronePipeEngine
    let warmExec: DroneWarmExecEngine
    let workspaces: DroneWorkspaceRegistry
    let localReleaseDirectory: URL?
    let localTargetsURL: URL
    var localTargets: [DroneTarget]
    let jobs: DroneJobEngine
    let tools: DroneJobToolEngine
    let pairingStore: DronePairingStore
    private let healthProbeDirectory: URL
    let resumeStore: DroneResumeRecordStore?
    let machineGate: DroneMachineStateGate
    let secretStore: DroneKeychainSecretStore
    let syncEngine: DroneWorkspaceSyncEngine
    private let harvestManager: DroneHarvestManager
    let benchmarkResponder = DroneBenchmarkResponder()
    let displayController: DroneDisplayController
    let activeScrubbers = DroneActiveSecretScrubberRegistry()
    let agentJobOwners = DroneAgentJobOwnerRegistry()
    let recoveryCatalog: DroneAgentRecoveryCatalog?
    let agentSessionManager: DroneAgentSessionManager?
    private let requireSyncBeforeCreate: Bool
    let benchmarkCacheURL: URL?

    private var eventQueue: DroneWorkerEventQueue?
    let eventBus = DroneEventBus()
    var eventStreams: [DroneConnectionID: (id: UUID, task: Task<Void, Never>)] = [:]
    var listenerReady = false
    var listeningPort: UInt16?
    private var lastHealthProbe: (time: ContinuousClock.Instant, paired: Bool)?
    var storageHealthy: Bool
    var stopping = false
    private(set) var drainingForStop = false
    var revokedControllers = Set<UUID>()
    private(set) var permissionCeiling: DroneControllerPermissions
    private let grantStore: DroneControllerGrantStore
    private let trustedControllerStore: DroneTrustedControllerStore?
    var controllerGrants: [UUID: DroneControllerPermissions] = [:]
    /// Controllers granted everything the Drone allows, whatever that becomes.
    private var ceilingFollowers: Set<UUID> = []
    private var trustedControllerGrants: [UUID: DroneControllerPermissions] = [:]
    private(set) var approvals = DroneWorkerPairings()
    var toolLeases: DroneToolLeaseRegistry
    var connectingForwards: [UUID: Int] = [:]
    var portWatches: [PortWatch: Task<Void, Never>] = [:]
    var pairings: [DroneConnectionID: UUID] = [:]
    var controllerTransports: [DroneConnectionID: DroneControllerTransport] = [:]
    var negotiatedCapabilities: [DroneConnectionID: Set<String>] = [:]
    var outputPumps = DroneWorkerTerminalPumps()
    struct ResizeOperation { let id: UUID; let task: Task<Void, any Error> }
    var resizeOperations: [DroneWorkerTerminalPumps.Key: ResizeOperation] = [:]
    var replayTasks: [DroneConnectionID: [UUID: Task<Void, Never>]] = [:]
    var toolOperations: [UUID: DroneEnvelope] = [:]
    var toolHistoryOrder: [UUID] = []
    private static let maxSyncManagedWorkspaces = 256

    private var syncManagedWorkspaces = Set<String>()
    var machineHeartbeatTask: Task<Void, Never>?
    var latestBenchmarkSummary: DroneControlBenchmarkSummary?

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
        var acknowledgedCursor = DroneTerminalCursor.zero
        var sentCursor = DroneTerminalCursor.zero
        var lostAttachment: (connection: DroneConnectionID, expires: ContinuousClock.Instant)?
        var attachedConnectionID: DroneConnectionID?
        var monitorTask: Task<Void, Never>?
    }

    var agentSessions: [DroneSessionID: AgentSessionEntry] = [:]
    var agentCreates: [AgentCreateKey: AgentCreateEntry] = [:]

    var onListening: (@Sendable (UInt16) -> Void)?
    var onAudit: (@Sendable (String) -> Void)?

    init(
        workspace: URL, stateDirectory: URL, recoveryDirectory: URL? = nil, transport: DroneLANTransport? = nil, workerID: UUID? = nil,
        pairingStore: DronePairingStore? = nil, permissions: DroneControllerPermissions = [],
        onAudit: (@Sendable (String) -> Void)? = nil, paths: DronePaths? = nil,
        machineGate suppliedMachineGate: DroneMachineStateGate? = nil,
        secretStore suppliedSecretStore: DroneKeychainSecretStore? = nil,
        harnessRegistry suppliedHarnessRegistry: DroneAgentHarnessRegistry? = nil,
        agentTmux suppliedAgentTmux: (any DroneAgentTmuxControlling)? = nil,
        requireSyncBeforeCreate: Bool = false,
        trustedControllerStore suppliedTrustedControllerStore: DroneTrustedControllerStore? = nil,
        displayController suppliedDisplayController: DroneDisplayController? = nil
    ) throws {
        displayController = suppliedDisplayController ?? DroneDisplayController()
        uploads = DroneFileTransferEngine(journalDirectory: paths?.state.appendingPathComponent("upload-receipts", isDirectory: true))
        var resolvedIdentityStore: DroneIdentityStore?
        let resolvedPairingStore: DronePairingStore
        let resolvedTransport: DroneLANTransport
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
            resolvedTransport = DroneLANTransport(role: .worker, identityStore: identityStore, pairingStore: store)
        } else {
            resolvedPairingStore = pairingStore ?? DronePairingStore(role: .worker)
            resolvedTransport = transport ?? DroneLANTransport(role: .worker)
        }
        resolvedTransport.permitsControllerKey = { DevicePolicy.load(.drone).allows($0.base64EncodedString(), in: "allowed_controller_keys") }
        resolvedTransport.requiresTailnet = { DevicePolicy.load(.drone).requirements.contains("require_tailnet_only") }
        resolvedTransport.permitsEnrollment = { DevicePolicy.load(.drone).allows("allow_auto_enroll") }
        self.transport = resolvedTransport
        self.pairingStore = resolvedPairingStore
        telemetrySampler = DroneHostTelemetrySampler(workspace: workspace, state: stateDirectory)
        healthProbeDirectory = stateDirectory
        localReleaseDirectory = paths?.current
        let sessionState = recoveryDirectory ?? stateDirectory
        recoveryCatalog = try paths.map { _ in try DroneAgentRecoveryCatalog(directory: sessionState) }
        localTargetsURL = sessionState.appendingPathComponent("control-targets.json")
        localTargets = try DroneTargetResolution.load(from: localTargetsURL)
        permissionCeiling = permissions
        self.requireSyncBeforeCreate = requireSyncBeforeCreate
        trustedControllerStore = suppliedTrustedControllerStore ?? paths.map { DroneTrustedControllerStore(paths: $0) }
        let leaseIssuer = try workerID ?? (resolvedIdentityStore ?? DroneIdentityStore(role: .worker)).loadOrCreatePeerID().rawValue
        toolLeases = DroneToolLeaseRegistry(droneID: leaseIssuer)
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
        let gate = machineGate
        pipes = DronePipeEngine(directory: workspace, releaseDirectory: paths?.current, admit: { id, workspace in
            let key = "pipe-" + id.rawValue.uuidString.lowercased()
            _ = try gate.tryBeginJob(jobId: key, workspaceId: workspace ?? key).get()
        }, release: { id in
            _ = gate.finishJob(jobId: "pipe-" + id.rawValue.uuidString.lowercased())
        })
        warmExec = DroneWarmExecEngine(workspaceRoot: workspace, admit: { id, _ in
            let key = "exec-" + id.rawValue.uuidString.lowercased()
            _ = try gate.tryBeginJob(jobId: key, workspaceId: key).get()
        }, release: { id in
            _ = gate.finishJob(jobId: "exec-" + id.rawValue.uuidString.lowercased())
        })
        let scrubbers = activeScrubbers
        resumeStore = try? DroneResumeRecordStore(directory: sessionState, configuration: paths?.configuration ?? stateDirectory.appendingPathComponent("config"))
        if resumeStore == nil { onAudit?("config_incomplete.program_resume") }
        terminals = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: sessionState.appendingPathComponent("terminals", isDirectory: true),
            backendMode: DroneTerminalBackendMode.fromEnvironment(),
            resumeHooks: resumeStore?.hooks(scrubbers: scrubbers, audit: onAudit),
            scrubStatusText: { scrubbers.snapshot().scrubber.scrubText($0) },
            releaseDirectory: paths?.current
        )
        jobs = try DroneJobEngine(
            stateURL: sessionState.appendingPathComponent("jobs", isDirectory: true),
            workspaces: workspaceRegistry,
            secretLookup: { try effectiveSecretStore.readSecret(name: $0) },
            harvestManager: harvest, resumeHints: resumeStore?.recoveryHints() ?? [:]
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
        maxAgentSlots = resolvedHarnessRegistry.defaultCaps.maxConcurrentAgentJobs
        let agentQuotaGate = try DroneAgentQuotaGate(caps: resolvedHarnessRegistry.defaultCaps)
        let resolvedAgentTmux: (any DroneAgentTmuxControlling)? = suppliedAgentTmux
            ?? (DroneTerminalBackendMode.fromEnvironment() == .legacyTmux ? (try? DroneAgentTmuxRunner()) : nil)
        agentSessionManager = try DroneAgentSessionManager(
            registry: resolvedHarnessRegistry, quotaGate: agentQuotaGate,
            tmux: resolvedAgentTmux, scrubberRegistry: activeScrubbers, resumeHooks: resumeStore?.hooks(scrubbers: scrubbers, audit: onAudit)
        )
        var advertised = DroneProtocol.supportedCapabilities
        if terminals.backendMode == .legacyTmux { advertised.removeAll { $0 == DroneProtocol.terminalV2Capability } }
        if resumeStore == nil { advertised.removeAll { $0 == "programResume.v1" } }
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
            processor: identity.processor.isEmpty ? nil : identity.processor,
            workerProfile: DroneWorkerProfile(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                                              cpuCoreCount: ProcessInfo.processInfo.processorCount,
                                              harnesses: advertised.filter { $0.hasPrefix(DroneProtocol.harnessCapabilityPrefix) }.map { String($0.dropFirst(DroneProtocol.harnessCapabilityPrefix.count)) },
                                              acpAdapters: DroneACPAdapters.available(), maxAgentSlots: maxAgentSlots, maxJobSlots: DroneLimits.maxConcurrentJobs, identityID: leaseIssuer)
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
        let quarantined = terminals.quarantinedCatalogCount + jobs.quarantinedRecordCount + (recoveryCatalog?.quarantined == true ? 1 : 0)
            + loadedGrants.quarantinedCount + harnessConfigQuarantined
        storageHealthy = quarantined == 0 && !loadedGrants.storageError && !trustedLoadFailed
        if quarantined > 0 { onAudit?("storage.quarantined") }
        if loadedGrants.storageError { onAudit?("grants.pairingStorageUnavailable") }
        heartbeatNotifier.bind { [weak self] in Task { await self?.broadcastMachineHeartbeat() } }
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
            let affected = revokeLocalPermissionsSynchronously(controllerID: controllerID, removed: removed)
            await disconnectRevokedPermissions(controllerID: controllerID, removed: removed, operations: affected)
        }
        onAudit?("controller.granted")
    }

    func revokeControllerGrants(_ controllerID: UUID, permissions revoked: DroneControllerPermissions = .allWithAgent) async {
        guard !revoked.isEmpty else { return }
        approvals.revoke(controllerID: controllerID)
        ceilingFollowers.remove(controllerID)
        controllerGrants[controllerID]?.subtract(revoked)
        if controllerGrants[controllerID]?.isEmpty == true { controllerGrants.removeValue(forKey: controllerID) }
        let affected = revokeLocalPermissionsSynchronously(controllerID: controllerID, removed: revoked)
        do {
            try grantStore.save(controllerGrants, followers: ceilingFollowers)
        } catch { storageHealthy = false; onAudit?("grants.storageFailed") }
        onAudit?("controller.grants.revoked")
        if revoked.contains(.terminal) { await reapParkedTerminals(controllerID) }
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
        let policy = DevicePolicy.load(.drone)
        guard permittedController(controllerID, policy: policy), requested.isSubset(of: Self.managedPermissions(policy)) else { throw DroneProtocolError.unauthorized }
        let lifetime = min(lifetime, policy.maxToolLeaseSeconds.map(Double.init) ?? lifetime)
        let lease = try toolLeases.issue(
            controllerID: controllerID, workspaceID: workspaceID,
            permissions: requested, lifetime: lifetime, now: Date().timeIntervalSince1970
        )
        onAudit?("toolLease.issued")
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
        case "drain", "drain-stop": _ = drain(forStop: request.command == "drain-stop"); return OwnerControlResult()
        case "resume": _ = resume(); return OwnerControlResult()
        default: throw DroneWorkerError.invalidArguments
        }
    }

    func benchmarkSummary() -> DroneControlBenchmarkSummary? { latestBenchmarkSummary }

    @discardableResult
    func drain(forStop: Bool = false) -> DroneMachineStateSnapshot {
        drainingForStop = forStop
        let snapshot = machineGate.drain(); onAudit?("machine.draining"); broadcastMachineHeartbeat(); return snapshot
    }

    func announceRestart() async throws {
        guard machineGate.isDrainRequested else { throw DroneWorkerError.invalidArguments }
        let hint = currentMachineHeartbeatEnvelope(restarting: true)
        for connection in Array(pairings.keys) { try? await send(hint, on: connection) }
    }

    @discardableResult
    func resume() -> DroneMachineStateSnapshot {
        drainingForStop = false
        let snapshot = machineGate.resume(); onAudit?("machine.resumed"); broadcastMachineHeartbeat(); return snapshot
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

    func applyConfiguration(ceiling: DroneControllerPermissions, name: String, harnesses: DroneAgentHarnessRegistry) async throws {
        try await agentSessionManager?.replaceRegistry(harnesses)
        permissionCeiling = ceiling
        trustedControllerGrants = trustedControllerGrants.mapValues { $0.intersection(ceiling) }
        var revoked: [(UUID, DroneControllerPermissions, [DroneEnvelope])] = []
        for (id, grants) in controllerGrants {
            let removed = grants.subtracting(ceiling)
            guard !removed.isEmpty else { continue }
            controllerGrants[id] = grants.intersection(ceiling)
            approvals.revoke(controllerID: id)
            revoked.append((id, removed, revokeLocalPermissionsSynchronously(controllerID: id, removed: removed)))
        }
        if !revoked.isEmpty {
            do { try grantStore.save(controllerGrants, followers: ceilingFollowers) } catch {
                storageHealthy = false
                onAudit?("grants.storageFailed")
            }
        }
        transport.updateWorkerDisplayName(name)
        for (id, removed, operations) in revoked {
            for connection in pairings.filter({ $0.value == id }).keys { eventQueue?.cancelConnection(connection); transport.disconnect(connection) }
            await disconnectRevokedPermissions(controllerID: id, removed: removed, operations: operations)
        }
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
    }

    /// Revoke locally before any suspension; accepted edits retain their durable outcome.
    /// Running tool processes and agent jobs are cancelled. Keychain secrets are preserved
    /// while other paired controllers remain unless `revokeSecrets` is explicitly requested
    /// or this was the final paired controller.
    @discardableResult
    func revokeController(_ controllerID: UUID, revokeSecrets: Bool = false) async throws -> Int {
        defer { lastHealthProbe = nil }
        revokedControllers.insert(controllerID)
        await reapParkedTerminals(controllerID)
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
        for connection in connections {
            eventQueue?.cancelConnection(connection)
            cancelReplayTasks(on: connection)
            pairings.removeValue(forKey: connection); negotiatedCapabilities.removeValue(forKey: connection)
            controllerTransports.removeValue(forKey: connection)
            eventStreams.removeValue(forKey: connection)?.task.cancel()
            outputPumps.cancel(connectionID: connection)
        }
        clearLocalAgentSessionsSynchronously(for: controllerID)
        let operations = toolOperations.values.filter { $0.lease?.controllerID == controllerID }
        purgeToolOperationState(operations)
        onAudit?("controller.revoked")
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

    private var policySweep: Task<Void, Never>?
    var appliedListenerPolicy: [Bool]?
    var effectiveDevicePolicy = DevicePolicy()
    var lastPolicyDigest: String?

    func start(port: UInt16 = 0, bonjourInstanceID: String, bonjourMetadata: DroneBonjourMetadata = .empty) async {
        do { try await uploads.recoverInterruptedWrites() } catch { onAudit?("uploads.stagingRecoveryFailed") }
        configureStatusSinks(terminals, agentSessionManager)
        await terminals.recoverParkedSessions()
        await adoptDetachedAgents()
        guard !stopping else { return }
        listenerReady = false; listeningPort = nil
        if eventQueue == nil {
            let queue = DroneWorkerEventQueue(
                handle: { [weak self] event in await self?.handle(event) },
                onBackpressureChanged: { [weak transport] id, accepting in if accepting { transport?.resumeReads(id) } }
            )
            eventQueue = queue
            transport.consumerReturnsCredit = true
            transport.acceptInbound = { id, envelope in queue.acceptEnvelope(envelope, on: id) }
            transport.onEvent = { event in queue.receive(event) }
        }
        applyDevicePolicy(port: port, instance: bonjourInstanceID, metadata: bonjourMetadata)
        policySweep?.cancel()
        policySweep = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                await self?.applyDevicePolicy(port: port, instance: bonjourInstanceID, metadata: bonjourMetadata)
            }
        }
        startMachineHeartbeatLoop()
    }

    func stop() async {
        eventStreams.values.forEach { $0.task.cancel() }
        eventStreams.removeAll()
        stopping = true
        await resumeStore?.beginShutdown()
        eventQueue?.stop()
        policySweep?.cancel()
        policySweep = nil
        listenerReady = false
        machineHeartbeatTask?.cancel()
        machineHeartbeatTask = nil
        for controller in Set(pairings.values) { toolLeases.revoke(controllerID: controller) }
        approvals = DroneWorkerPairings(); controllerGrants.removeAll(); ceilingFollowers.removeAll()
        for connection in Array(replayTasks.keys) { cancelReplayTasks(on: connection) }
        stopWatchingPorts()
        pairings.removeAll(); negotiatedCapabilities.removeAll(); controllerTransports.removeAll()
        for sessionID in Array(agentSessions.keys) {
            agentSessions[sessionID]?.monitorTask?.cancel(); agentSessions[sessionID]?.monitorTask = nil
            agentSessions[sessionID]?.finalizationTask?.cancel(); agentSessions[sessionID]?.finalizationTask = nil
            agentSessions[sessionID]?.attachedConnectionID = nil
            if let jobId = agentSessions[sessionID]?.jobId { _ = machineGate.finishJob(jobId: jobId) }
        }
        agentJobOwners.removeAll(); activeScrubbers.removeAll()
        outputPumps.cancelAll(); transport.stop()
        // Persist terminals.json BEFORE tearing down active jobs.
        await displayController.restoreAll()
        await terminals.shutdown(); await agentSessionManager?.shutdownNativeSessions(); await pipes.closeAll(); await warmExec.closeAll()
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
        let approved = approved && DevicePolicy.load(.drone).allows("allow_pairing")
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
        for connection in connections { stopWatchingPorts(connection: connection) }
        stopWatchingPorts(controller: controllerID)
        await cancelRevokedOperations(operations)
        await revokeAgentSessions(for: controllerID)
        await pipes.closeAll(controllerID: controllerID); await warmExec.closeAll(controllerID: controllerID)
        await uploads.retire(pairing: controllerID); _ = await displayController.releaseController(controllerID)
        removeRevokedJobRecords(controllerID)
        for connection in connections { await terminals.disconnect(pairingID: controllerID, connectionID: connection.rawValue) }
    }

    internal func applyManagedRevocation(controller: UUID, removed: DroneControllerPermissions, operations: [DroneEnvelope], closePipes: Bool) async {
        await disconnectRevokedPermissions(controllerID: controller, removed: removed, operations: operations)
        if closePipes { await pipes.closeAll(controllerID: controller) }
    }

    func disconnectRevokedPermissions(
        controllerID: UUID,
        removed: DroneControllerPermissions,
        operations: [DroneEnvelope] = []
    ) async {
        if !operations.isEmpty { await cancelRevokedOperations(operations) }
        if !removed.intersection([.terminal, .files]).isEmpty { await uploads.retire(pairing: controllerID) }
        if removed.contains(.terminal) {
            stopWatchingPorts(controller: controllerID)
            await pipes.closeAll(controllerID: controllerID)
            await warmExec.closeAll(controllerID: controllerID)
            for connection in pairings.filter({ $0.value == controllerID }).map(\.key) {
                outputPumps.cancel(connectionID: connection)
                await terminals.disconnect(pairingID: controllerID, connectionID: connection.rawValue)
            }
        }
        if removed.contains(.agent) { await revokeAgentSessions(for: controllerID) }
    }

    func handle(_ event: DroneTransportEvent) async {
        switch event {
        case .listening(let port):
            guard !stopping else { return }
            listenerReady = true; listeningPort = port; onListening?(port)
            await eventBus.publish("machine.changed", target: nil, owner: nil, payload: .object([:]))
        case .connecting: break
        case .connected(let id, let peerID, let hello):
            guard peerID.rawValue != Self.localJobOwner else { transport.disconnect(id); return }
            let policy = DevicePolicy.load(.drone)
            guard !stopping, !revokedControllers.contains(peerID.rawValue), permittedController(peerID.rawValue, policy: policy),
                  !policy.requirements.contains("require_post_quantum") || hello.pqc == true else { transport.disconnect(id); return }
            pairings[id] = peerID.rawValue; lastHealthProbe = nil
            negotiatedCapabilities[id] = Set(hello.capabilities).intersection(DroneProtocol.supportedCapabilities)
            controllerTransports[id] = DroneControllerTransport(controllerID: peerID.rawValue, connectionID: id.rawValue,
                                                                keyExchange: hello.keyExchange ?? NoiseIK.protocolLabel, pqc: hello.pqc == true)
            if let pairing = approvals.approved[id.rawValue], pairing.controllerID == peerID.rawValue {
                do {
                    if let grants = pairing.grants { try await grantController(peerID.rawValue, permissions: grants) }
                    approvals.finish(id: id.rawValue, progress: .connected)
                } catch {
                    approvals.finish(id: id.rawValue, progress: .grantFailed)
                }
            } else if let trusted = trustedControllerGrants[peerID.rawValue], !trusted.isEmpty {
                let merged = (controllerGrants[peerID.rawValue] ?? []).union(trusted).intersection(permissionCeiling)
                if !merged.isEmpty, controllerGrants[peerID.rawValue] != merged {
                    try? await grantController(peerID.rawValue, permissions: merged)
                }
            }
            if let previous = transport.consumeResumedGeneration(on: id) {
                await resumeAttachments(previous: previous, replacement: id, controllerID: peerID.rawValue)
            }
            sendMachineHeartbeat(on: id)
            await eventBus.publish("controller.changed", target: id.rawValue.uuidString, owner: peerID.rawValue, payload: .object([:]))
        case .pairingRequired(let request):
            approvals.pending[request.id] = request
            await eventBus.publish("pairing.changed", target: request.id.uuidString, owner: request.peerID.rawValue, payload: .object([:]))
        case .envelope(let id, _, let envelope):
            defer { transport.consumed(envelope, on: id) }
            await handle(envelope, connectionID: id)
        case .disconnected(let id, _):
            cancelReplayTasks(on: id)
            approvals.remove(id: id.rawValue)
            await eventBus.publish("pairing.changed", target: id.rawValue.uuidString, owner: nil, payload: .object([:]))
            stopWatchingPorts(connection: id)
            controllerTransports.removeValue(forKey: id)
            negotiatedCapabilities.removeValue(forKey: id)
            eventStreams.removeValue(forKey: id)?.task.cancel()
            if let pairingID = pairings.removeValue(forKey: id) {
                let retain = transport.shouldRetainAttachments(for: id)
                outputPumps.cancel(connectionID: id)
                detachAgentSessions(for: id, retainForResume: retain)
                if !retain { _ = await displayController.releaseController(pairingID) }
                await pipes.disconnect(id.rawValue, retainForResume: retain); await warmExec.disconnect(id.rawValue, retainForResume: retain)
                await terminals.disconnect(pairingID: pairingID, connectionID: id.rawValue, retainForResume: retain)
            }
        case .failed(let id, let failure):
            if let id {
                cancelReplayTasks(on: id); approvals.remove(id: id.rawValue)
                await eventBus.publish("pairing.changed", target: id.rawValue.uuidString, owner: nil, payload: .object([:]))
                stopWatchingPorts(connection: id); controllerTransports.removeValue(forKey: id)
                negotiatedCapabilities.removeValue(forKey: id); eventStreams.removeValue(forKey: id)?.task.cancel()
            }
            if id == nil && [.disconnected, .invalidRole, .invalidBonjourInstance].contains(failure) { listenerReady = false }
            if failure == .storage { storageHealthy = false }
            if let id, let pairingID = pairings.removeValue(forKey: id) {
                let retain = transport.shouldRetainAttachments(for: id)
                outputPumps.cancel(connectionID: id)
                detachAgentSessions(for: id, retainForResume: retain)
                if !retain { _ = await displayController.releaseController(pairingID) }
                await pipes.disconnect(id.rawValue, retainForResume: retain); await warmExec.disconnect(id.rawValue, retainForResume: retain)
                await terminals.disconnect(pairingID: pairingID, connectionID: id.rawValue, retainForResume: retain)
            }
        }
    }

    func handle(_ envelope: DroneEnvelope, connectionID: DroneConnectionID) async {
        guard !stopping, let pairingID = pairings[connectionID], !revokedControllers.contains(pairingID) else { return }
        do {
            if envelope.kind == .heartbeat { return }
            try enforceControlPolicy(envelope, controller: pairingID, connection: connectionID)
            if envelope.kind == .resumeRecords { return try await sendResumeRecords(envelope, pairing: pairingID, connection: connectionID) }
            if case .transfer = envelope.body { return try await handleFileTransfer(envelope, pairing: pairingID, connection: connectionID) }
            if envelope.kind.isExec {
                try await handleWarmExec(envelope, connectionID: connectionID, pairingID: pairingID); return
            }
            if envelope.kind == .portForwardOpen { return try await openSessionForward(envelope, connection: connectionID, owner: pairingID) }
            if envelope.kind == .ports { return try await sendSessionPorts(envelope, connection: connectionID, owner: pairingID) }
            if envelope.kind == .eventSubscribe {
                try await subscribeToEvents(envelope, on: connectionID, owner: pairingID)
                return
            }
            if envelope.kind == .benchmarkProbe {
                try await send(try await benchmarkResponder.handleEnvelope(envelope), on: connectionID); return
            }
            if envelope.kind == .displayResize {
                try await handleDisplayResize(envelope, connectionID: connectionID, pairingID: pairingID); return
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
                guard !drainingForStop else { throw DroneJobError.droneDraining }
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
                guard effectiveDevicePolicy.allows("allow_pipes") else { throw DroneProtocolError.unauthorized }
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
        if case .input(let input) = envelope.body, input.isFinal == true,
           negotiatedCapabilities[connectionID]?.contains(DroneProtocol.pipeHalfCloseCapability) != true {
            throw DroneProtocolError.negotiationFailed
        }
        try await pipes.handle(envelope, controllerID: pairingID, connectionID: connectionID.rawValue, deferInputAck: true) { [weak self] reply in
            if reply.kind == .created, let id = reply.sessionID { try await self?.registerTarget(DroneTarget(kind: .pipe, uuid: id.rawValue)) }
            try await self?.send(reply, on: connectionID)
        }
    }

    func handleTerminalCreate(
        _ body: DroneCreateBody, requestID: UUID?, idempotencyKey: String,
        connectionID: DroneConnectionID, pairingID: UUID
    ) async throws {
        if machineGate.isDrainRequested || machineGate.status == .draining { throw DroneMachineGateError.draining }
        let access = UUID()
        try beginWorkspaceAccess(access, body.effectiveWorkspaceId)
        defer { releaseMachineJobGate(jobId: access.uuidString) }
        if requiresSync(for: body) { _ = try await syncEngine.requireSynced(for: body) }
        let created = try await terminals.create(body, pairingID: pairingID, idempotencyKey: idempotencyKey)
        onAudit?("terminal.accepted")
        try registerTarget(DroneTarget.workspace(body.effectiveWorkspaceId))
        try registerTarget(DroneTarget(kind: .term, uuid: created.sessionID.rawValue))
        try await send(DroneEnvelope(kind: .created, requestID: requestID, sessionID: created.sessionID, idempotencyKey: idempotencyKey), on: connectionID)
    }

    func handleTerminalSessionEnvelope(_ envelope: DroneEnvelope, connectionID: DroneConnectionID, pairingID: UUID) async throws {
        switch envelope.kind {
        case .attach, .reconnect:
            try await attachTerminal(envelope, connectionID: connectionID, pairingID: pairingID)
        case .input:
            guard let sessionID = envelope.sessionID, case .input(let body) = envelope.body, body.isFinal != true else { throw DroneProtocolError.malformedMessage }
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
        case .close, .undoClose:
            try await closeOrRestoreTerminal(envelope, pairing: pairingID, connection: connectionID)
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
            try beginWorkspaceAccess(requestID, lease.workspaceID.uuidString)
            defer { releaseMachineJobGate(jobId: requestID.uuidString) }
            let result = try await tools.edit(request, context: context)
            try await send(DroneEnvelope(kind: .toolEditResult, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey, body: .toolEditResult(result)), on: connectionID)
        case .toolSync:
            guard case .toolSync(let request) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try DroneToolValidation.validate(workspaceId: request.workspaceId)
            if syncManagedWorkspaces.count < Self.maxSyncManagedWorkspaces || syncManagedWorkspaces.contains(request.workspaceId) {
                syncManagedWorkspaces.insert(request.workspaceId)
            }
            guard request.cleanPolicy != .cleanAll || negotiatedCapabilities[connectionID]?.contains(DroneProtocol.syncCleanCapability) == true else {
                throw DroneProtocolError.negotiationFailed
            }
            guard request.compression != .lzfse || negotiatedCapabilities[connectionID]?.contains(DroneProtocol.syncLZFSECapability) == true else {
                throw DroneProtocolError.negotiationFailed
            }
            let windowed = request.windowed == true
            guard !windowed || negotiatedCapabilities[connectionID]?.contains(DroneProtocol.syncWindowCapability) == true else { throw DroneProtocolError.negotiationFailed }
            switch try await tools.syncChunk(request, context: context, windowed: windowed) {
            case .chunkAck(let ack):
                try await send(DroneEnvelope(kind: .toolSyncChunkAck, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey, body: .toolSyncChunkAck(ack)), on: connectionID)
            case .completed(let result):
                onAudit?("workspace.synced"); broadcastMachineHeartbeat()
                try await send(DroneEnvelope(kind: .toolSyncResult, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey, body: .toolSyncResult(result)), on: connectionID)
            }
        case .toolRun:
            guard case .toolRun(let request) = envelope.body else { throw DroneProtocolError.malformedMessage }
            let wsId = request.workspaceKey ?? lease.workspaceID.uuidString
            guard workspaces.allowsHarvestAccess(workspaceKey: wsId, leaseWorkspaceID: lease.workspaceID) else { throw DroneProtocolError.unauthorized }
            if syncManagedWorkspaces.contains(wsId) { _ = try await syncEngine.requireSynced(workspaceId: wsId) }
            try acquireMachineJobGate(jobId: requestID.uuidString, workspaceId: wsId)
            do {
                try registerToolOperation(envelope)
                let stream: AsyncThrowingStream<DroneToolEvent, Error>
                do { stream = try await tools.run(request, context: context, protocolVersion: toolProtocolVersion(for: connectionID)) } catch {
                    toolOperations.removeValue(forKey: requestID); throw error
                }
                Task {
                    defer { releaseMachineJobGate(jobId: requestID.uuidString) }
                    await deliverToolStream(stream, envelope: envelope, connectionID: connectionID)
                }
            } catch {
                releaseMachineJobGate(jobId: requestID.uuidString)
                throw error
            }
        case .toolDiff:
            guard case .toolDiff(let request) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try beginWorkspaceAccess(requestID, lease.workspaceID.uuidString)
            do {
                try registerToolOperation(envelope)
                let stream: AsyncThrowingStream<DroneToolEvent, Error>
                do { stream = try await tools.diff(request, context: context, protocolVersion: toolProtocolVersion(for: connectionID)) } catch {
                    toolOperations.removeValue(forKey: requestID); throw error
                }
                Task {
                    defer { releaseMachineJobGate(jobId: requestID.uuidString) }
                    await deliverToolStream(stream, envelope: envelope, connectionID: connectionID)
                }
            } catch { releaseMachineJobGate(jobId: requestID.uuidString); throw error }
        case .toolAttach:
            guard case .toolAttach(let attach) = envelope.body else { throw DroneProtocolError.malformedMessage }
            try await handleToolAttach(attach, context: context, connectionID: connectionID)
        case .toolCancel:
            guard case .toolCancel(let cancel) = envelope.body else { throw DroneProtocolError.malformedMessage }
            if cancel.syncTransfer == true {
                guard negotiatedCapabilities[connectionID]?.contains(DroneProtocol.syncWindowCapability) == true else {
                    throw DroneProtocolError.negotiationFailed
                }
                try toolLeases.authorizeReplay(permission: .git, lease: lease, now: Date().timeIntervalSince1970)
                try await syncEngine.cancelWindowedTransfer(cancel.operationRequestID, context: context)
                onAudit?("sync.cancelled")
            } else {
                let permission = try await tools.operationPermission(context: context, operationRequestID: cancel.operationRequestID)
                try toolLeases.authorizeReplay(permission: permission, lease: lease, now: Date().timeIntervalSince1970)
                try await tools.cancel(context: context, operationRequestID: cancel.operationRequestID)
                onAudit?("job.cancelled")
            }
            try await send(DroneEnvelope(kind: .toolCancelled, requestID: requestID, lease: lease, idempotencyKey: idempotencyKey), on: connectionID)
        default: throw DroneProtocolError.malformedMessage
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

    func deliverToolStream(_ stream: AsyncThrowingStream<DroneToolEvent, Error>, envelope: DroneEnvelope, connectionID: DroneConnectionID) async {
        do {
            try await streamTool(stream, envelope: envelope, connectionID: connectionID)
        } catch {
            try? await send(DroneEnvelope(kind: .error, requestID: envelope.requestID, idempotencyKey: envelope.idempotencyKey,
                                          body: .error(Self.makeErrorBody(error))), on: connectionID)
        }
    }

    func streamTool(_ stream: AsyncThrowingStream<DroneToolEvent, Error>, envelope: DroneEnvelope, connectionID: DroneConnectionID) async throws {
        guard let requestID = envelope.requestID, let lease = envelope.lease, let key = envelope.idempotencyKey
        else { throw DroneProtocolError.malformedMessage }
        onAudit?("job.accepted")
        try await deliverTool(DroneEnvelope(kind: .toolAccepted, requestID: requestID, lease: lease, idempotencyKey: key), on: connectionID)
        let requiredPermission = Self.toolPermission(for: envelope) ?? []
        for try await event in stream {
            let stillAuthorized = !revokedControllers.contains(lease.controllerID) && (
                requiredPermission.isEmpty
                    || toolLeases.hasPermissions(requiredPermission, leaseID: lease.id, controllerID: lease.controllerID, now: Date().timeIntervalSince1970)
            )
            guard stillAuthorized else { continue }
            let response: DroneEnvelope
            switch event {
            case .output(let output):
                response = DroneEnvelope(kind: .toolOutput, requestID: requestID, lease: lease, idempotencyKey: key, body: .toolOutput(output))
            case .completed(let completion):
                response = DroneEnvelope(kind: .toolCompletion, requestID: requestID, lease: lease, idempotencyKey: key, body: .toolCompletion(completion))
            }
            try await deliverTool(response, on: connectionID)
        }
        guard !revokedControllers.contains(lease.controllerID),
              requiredPermission.isEmpty
                || toolLeases.hasPermissions(requiredPermission, leaseID: lease.id, controllerID: lease.controllerID, now: Date().timeIntervalSince1970)
        else { toolOperations.removeValue(forKey: requestID); return }
        toolHistoryOrder.removeAll { $0 == requestID }
        toolHistoryOrder.append(requestID)
    }

    func evictOldestToolHistory() {
        guard !toolHistoryOrder.isEmpty else { return }
        toolOperations.removeValue(forKey: toolHistoryOrder.removeFirst())
    }

    func deliverTool(_ envelope: DroneEnvelope, on connectionID: DroneConnectionID) async throws {
        do { try await send(envelope, on: connectionID) } catch DroneProtocolError.disconnected {
            // Keep draining the bounded observer to terminal state even if the subscriber disconnects.
        }
    }
}

// MARK: - Detached Agent Harness Jobs & Harvest

extension DroneWorkerService {
    func refreshTelemetry() async {
        let host = await telemetrySampler.sample()
        let activity = await activitySummary()
        telemetry = DroneFleetTelemetry(cpuFraction: host.cpu, memoryFraction: host.memory, availableMemoryBytes: host.availableMemory,
                                       workspaceFreeBytes: host.workspaceFree, stateFreeBytes: host.stateFree, thermalState: host.thermal,
                                       onACPower: host.onACPower, activeJobs: activity.runningJobs, activeAgentJobs: agentSessions.values.count { !$0.finalized },
                                       maxAgentSlots: maxAgentSlots, liveTerminals: activity.liveTerminals, attachedTerminals: activity.attachedTerminals,
                                       activePipes: await pipes.activeCount, recentOutput: activity.recentOutput)
        await eventBus.publish("host.telemetry", target: nil, owner: nil, payload: .object([:]))
    }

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
        if let prior = try await recoveryCatalog?.match(owner: pairingID, key: idempotencyKey, request: body) {
            guard agentSessions[prior] != nil else { throw DroneWorkerError.operationFailed }
            try await send(DroneEnvelope(kind: .created, requestID: requestID, sessionID: prior, idempotencyKey: idempotencyKey), on: connectionID)
            return
        }
        guard agentCreates.count < DroneLimits.maxIdempotencyEntries else { throw DroneProtocolError.resourceLimit }
        let workingDirectory = try await resolveAgentWorkingDirectory(for: body)
        let sessionID = DroneSessionID()
        let jobId = sessionID.rawValue.uuidString
        try acquireMachineJobGate(jobId: jobId, workspaceId: body.effectiveWorkspaceId)

        var registeredScrubber = false
        do {
            var baseEnvironment = try DroneJobEnvironment.make(requested: body.environment)
            let workspaceTarget = DroneTarget.workspace(body.effectiveWorkspaceId)
            try registerTarget(workspaceTarget)
            let context = DroneEnvironmentPolicy.terminalContext(session: sessionID.rawValue, kind: "agent", workspace: workspaceTarget.id,
                                                                 host: ProcessInfo.processInfo.hostName, release: localReleaseDirectory, path: baseEnvironment["PATH"])
            baseEnvironment.merge(context) { _, trusted in trusted }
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
            let snapshot = try await agentManager.launch(launchRequest, grant: grant, resolvedSecrets: resolvedSecrets)
            do {
                try await saveDetachedAgent(snapshot, session: sessionID, request: body, createKey: idempotencyKey, workingDirectory: workingDirectory,
                                            secrets: resolvedSecrets, preserveEscapes: launchRequest.preserveEscapeSequences)
            } catch {
                _ = try? await agentManager.cancel(jobId: jobId, controllerID: pairingID)
                throw error
            }
            agentJobOwners.register(jobId: jobId, controllerID: pairingID)
            var entry = AgentSessionEntry(
                sessionID: sessionID, jobId: jobId, controllerID: pairingID, workspaceId: body.effectiveWorkspaceId,
                workingDirectory: workingDirectory, harvestSpec: body.harvest, scrubber: spawnEnv.scrubber
            )
            entry.monitorTask = startAgentMonitor(sessionID: sessionID, grant: grant)
            try registerTarget(DroneTarget(kind: .agent, uuid: sessionID.rawValue))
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
            agentSessions[sessionID]?.lostAttachment = nil
            agentSessions[sessionID]?.attachedConnectionID = connectionID
            let status = negotiatedCapabilities[connectionID]?.contains("status.v1") == true
                ? await agentManager.programStatus(jobId: session.jobId, controllerID: pairingID) : nil
            try await send(DroneEnvelope(kind: envelope.kind == .attach ? .attached : .reconnected, requestID: envelope.requestID,
                                         sessionID: sessionID, body: status.map(DroneEnvelope.Body.programStatus) ?? .empty), on: connectionID)
            let cursor = DroneTerminalCursor(sequence: body.afterSequence, offset: body.afterOffset)
            agentSessions[sessionID]?.acknowledgedCursor = cursor
            agentSessions[sessionID]?.sentCursor = cursor
            startAgentOutputPump(
                connectionID: connectionID, sessionID: sessionID, pairingID: pairingID,
                startSequence: body.afterSequence, startByteOffset: body.afterOffset
            )
        case .input:
            guard case .input(let body) = envelope.body, body.isFinal != true else { throw DroneProtocolError.malformedMessage }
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
            if case .close(let body) = envelope.body, body.grace > 0 { throw DroneProtocolError.invalidState }
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            agentSessions[sessionID]?.monitorTask?.cancel()
            try await agentManager.close(jobId: session.jobId, controllerID: pairingID)
            _ = await finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: .exited)
            agentSessions.removeValue(forKey: sessionID)
            activeScrubbers.remove(for: session.jobId)
            await terminals.refreshOutputTransforms()
            try await send(DroneEnvelope(kind: .closed, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
        case .resync:
            outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
            let snapshot = try await agentManager.snapshot(jobId: session.jobId, controllerID: pairingID)
            agentSessions[sessionID]?.lostAttachment = nil
            agentSessions[sessionID]?.attachedConnectionID = connectionID
            try await send(DroneEnvelope(kind: .ack, requestID: envelope.requestID, sessionID: sessionID), on: connectionID)
            let cursor = DroneTerminalCursor(sequence: 0, offset: snapshot.earliestCursor.byteOffset)
            agentSessions[sessionID]?.acknowledgedCursor = cursor
            agentSessions[sessionID]?.sentCursor = cursor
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
        case .acknowledge:
            guard session.attachedConnectionID == connectionID, case .attach(let body) = envelope.body,
                  body.afterSequence >= session.acknowledgedCursor.sequence, body.afterSequence <= session.sentCursor.sequence,
                  body.afterOffset >= session.acknowledgedCursor.offset, body.afterOffset <= session.sentCursor.offset
            else { throw DroneTerminalError.invalidCursor }
            agentSessions[sessionID]?.acknowledgedCursor = DroneTerminalCursor(sequence: body.afterSequence, offset: body.afterOffset)
        default: throw DroneProtocolError.malformedMessage
        }
    }

    func startAgentMonitor(sessionID: DroneSessionID, grant: DroneAgentGrantContext) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            if let agentManager = self.agentSessionManager, let session = await self.agentSessions[sessionID],
               await agentManager.usesEventDrivenStream(jobId: session.jobId) {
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
                    byteOffset = chunk.nextByteOffset
                    // Deltas are scrubbed once at ingestion inside DroneAgentSessionManager.captureIntoRecord.
                    if !chunk.data.isEmpty || chunk.isFinal {
                        try await send(DroneEnvelope(
                            kind: .output, sessionID: sessionID,
                            body: .output(DroneOutputBody(sequence: sequence, offset: chunk.startByteOffset, data: chunk.data, isFinal: chunk.isFinal))
                        ), on: connectionID)
                        sequence += 1
                        if agentSessions[sessionID]?.attachedConnectionID == connectionID {
                            agentSessions[sessionID]?.sentCursor = DroneTerminalCursor(sequence: sequence, offset: chunk.nextByteOffset)
                        }
                    }
                    if chunk.isFinal {
                        if let artifact = await finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: readResult.snapshot.state),
                           agentSessions[sessionID]?.harvestNotified != true {
                            agentSessions[sessionID]?.harvestNotified = true
                            try? await send(DroneEnvelope(kind: .harvestReady, sessionID: sessionID, body: .harvestReady(artifact)), on: connectionID)
                        }
                        if let jobId = agentSessions[sessionID]?.jobId {
                            activeScrubbers.remove(for: jobId)
                            await terminals.refreshOutputTransforms()
                        }
                        return
                    }
                    if chunk.hasMore { continue }
                    try await agentManager.waitForOutput(jobId: session.jobId, controllerID: pairingID, afterByteOffset: byteOffset)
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
        agentJobOwners.finalize(jobId: jobId)
        if harvestSpec == nil || terminalState != .exited || artifact != nil {
            do { try await recoveryCatalog?.remove(sessionID) } catch { storageHealthy = false }
        }
        releaseMachineJobGate(jobId: jobId)
        if agentSessions[sessionID]?.attachedConnectionID == nil {
            activeScrubbers.remove(for: jobId)
            await terminals.refreshOutputTransforms()
        }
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

    func resumeAttachments(previous: DroneConnectionID, replacement: DroneConnectionID, controllerID: UUID) async {
        if controllerGrants[controllerID]?.contains(.terminal) == true {
            await pipes.resumeAttachments(controllerID: controllerID, previous: previous.rawValue, replacement: replacement.rawValue) { [weak self] in
                try await self?.send($0, on: replacement)
            }
            await warmExec.resumeAttachments(controllerID: controllerID, previous: previous.rawValue, replacement: replacement.rawValue) { [weak self] in
                try await self?.send($0, on: replacement)
            }
            let restored = await terminals.resumeAttachments(pairingID: controllerID, previous: previous.rawValue, replacement: replacement.rawValue)
            guard pairings[replacement] == controllerID, !revokedControllers.contains(controllerID) else { return }
            for session in restored { startOutputPump(connectionID: replacement, sessionID: session, pairingID: controllerID) }
        }
        guard controllerGrants[controllerID]?.contains(.agent) == true else { return }
        for (id, session) in agentSessions where session.controllerID == controllerID {
            let active = session.attachedConnectionID == previous
            let lost = session.attachedConnectionID == nil && session.lostAttachment?.connection == previous
                && (session.lostAttachment?.expires ?? .now) > .now
            guard active || lost else { continue }
            outputPumps.cancel(connectionID: previous, sessionID: id)
            agentSessions[id]?.attachedConnectionID = replacement
            agentSessions[id]?.lostAttachment = nil
            startAgentOutputPump(connectionID: replacement, sessionID: id, pairingID: controllerID,
                                 startSequence: session.acknowledgedCursor.sequence, startByteOffset: session.acknowledgedCursor.offset)
        }
    }

    func detachAgentSessions(for connectionID: DroneConnectionID, retainForResume: Bool = false) {
        for sessionID in Array(agentSessions.keys) where agentSessions[sessionID]?.attachedConnectionID == connectionID {
            agentSessions[sessionID]?.lostAttachment = retainForResume ? (connectionID, .now + .seconds(60)) : nil
            agentSessions[sessionID]?.attachedConnectionID = nil
        }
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
        requireSyncBeforeCreate || body.workspaceKey != nil || syncManagedWorkspaces.contains(body.effectiveWorkspaceId)
            || !workspaces.contains(workspaceID: body.workspaceID)
    }

    func pruneExpiredAgentCreates(now: TimeInterval) {
        agentCreates = agentCreates.filter { now - $0.value.storedAt < DroneLimits.idempotencyLifetime }
    }
}
