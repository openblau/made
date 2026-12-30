#if os(macOS)
import AppKit
#endif
import Darwin
import Foundation
import Observation

@Observable
@MainActor
final class DroneStore {
    static let shared: DroneStore = {
        let environment = ProcessInfo.processInfo.environment
        if environment["BLAU_COCKPIT_FIXTURE"] != nil || environment["XCTestConfigurationFilePath"] != nil {
            return isolated()
        }
        return DroneStore()
    }()

    static func isolated() -> DroneStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cockpit-fixture-\(UUID().uuidString)", isDirectory: true)
        let persistence = DroneRegistryPersistence(url: directory.appendingPathComponent("drones.json"))
        return DroneStore(
            persistence: persistence,
            transport: UnavailableDroneTransport(),
            discovery: DroneDiscovery(allowsNetwork: false),
            worktreeRegistry: DroneWorktreeRegistry(fileURL: persistence.worktreeRegistryURL),
            tailscaleResolver: DroneTailscaleResolver(storageURL: persistence.tailscaleHostsURL)
        )
    }

    @ObservationIgnored lazy var portForwards = DronePortForwards(store: self)
    private(set) var records: [DroneRecord]
    private(set) var states: [UUID: DroneConnectionState] = [:]
    private(set) var diagnostics: [UUID: DroneDiagnostics] = [:]
    @ObservationIgnored var pairingPromptChanged: ((DronePairingRequest?, UUID?) -> Void)?
    private(set) var pairingRequests: [UUID: DronePairingRequest] = [:]
    private(set) var awaitingWorkerApproval: [UUID: DronePairingRequest] = [:]
    private(set) var forgettingIDs: Set<UUID> = []
    private(set) var persistenceError: String?
    private(set) var machineStatuses: [UUID: DroneMachineStatus] = [:]
    private(set) var activeJobIDs: [UUID: String] = [:]
    private(set) var benchmarkingIDs: Set<UUID> = []
    @ObservationIgnored private var benchmarkTasks: [UUID: (token: UUID, task: Task<DroneThroughputBenchmarkResult, Error>)] = [:]
    private(set) var benchmarks: [UUID: DroneThroughputBenchmarkResult] = [:]
    private(set) var worktreeRecords: [String: DroneWorktreeRecord] = [:]
    func acceptProjectSync(_ record: DroneWorktreeRecord) { worktreeRecords[record.workspaceId] = record }
    private(set) var worktreeRecoveryError: String?
    private(set) var queuedWork: [DroneFleetQueuedItem] = []
    private(set) var harvestOrigins: [String: UUID] = [:]
    private(set) var availableHarvests: [String: DroneHarvestArtifact] = [:]
    private(set) var lastDrainRebalance: DroneFleetRebalanceResult?
    var tailnetDomain: String?
    let discovery: DroneDiscovery

    @ObservationIgnored let benchmarkCache: DroneBenchmarkCache
    @ObservationIgnored let benchmarker: DroneThroughputBenchmarker
    static func subscriptionPeerKey(id: UUID) -> String { "DroneSubscriptionPeer." + id.uuidString.lowercased() }

    @ObservationIgnored let cpuSamples = DroneCPUSamples()
    @ObservationIgnored let fleetScheduler: DroneFleetScheduler
    @ObservationIgnored let worktreeRegistry: DroneWorktreeRegistry
    @ObservationIgnored let tailscaleResolver: DroneTailscaleResolver
    @ObservationIgnored var onWorkAssigned: ((DroneFleetAssignment) -> Void)?
    @ObservationIgnored var onHarvestAvailable: ((UUID, DroneHarvestArtifact) -> Void)?

    @ObservationIgnored private let persistence: DroneRegistryPersistence
    @ObservationIgnored let transport: any DroneTransportFactory
    @ObservationIgnored private let timing: DroneSupervisorTiming
    @ObservationIgnored private let date: () -> Date
    @ObservationIgnored private let makeID: () -> UUID
    @ObservationIgnored private let controllerID: UUID
    @ObservationIgnored private let syncExecutor: DroneGitBundleSyncExecutor
    private struct TerminalClientResumeContext {
        let identityFingerprint: String
        let authenticatedDroneID: UUID
        let capabilities: Set<String>
        let supportsSessionResume: Bool
        var disconnectedAt: Date?
    }

    @ObservationIgnored private(set) var supervisors: [UUID: DroneWorkerSupervisor] = [:]
    @ObservationIgnored private var eventTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var terminalClients: [UUID: DroneRemoteTerminalClient] = [:]
    @ObservationIgnored private var terminalClientResumeContexts: [UUID: TerminalClientResumeContext] = [:]
    @ObservationIgnored private var resumeExpiryTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var nodeHarnesses: [UUID: Set<String>] = [:]
    @ObservationIgnored private var nodeAgentGrants: [UUID: Bool] = [:]
    @ObservationIgnored private var connectedGenerations: [UUID: UInt64] = [:]
    @ObservationIgnored private var benchmarkGenerations: [UUID: UInt64] = [:]
    @ObservationIgnored private var invalidationEpochs: [UUID: UInt64] = [:]
    @ObservationIgnored private var appliedInvalidationEpochs: [UUID: UInt64] = [:]
    @ObservationIgnored private var activeWorkspaceByJobID: [String: String] = [:]
    @ObservationIgnored private var harvestInsertionOrder: [String] = []
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    @ObservationIgnored private var forgottenDiscoveryIDs: Set<String> = []
    @ObservationIgnored private let networkMonitor = DroneNetworkMonitor()
    @ObservationIgnored private var wakeObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var lastSystemSleepAt: Date?
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var isRegistryReadOnly = false

    private static let connectedActivityPersistInterval: TimeInterval = 60
    private static let sessionResumeTicketLifetime: TimeInterval = 60
    private static let maxAvailableHarvests = 128

    var authenticatedControllerID: UUID { controllerID }

    init(
        persistence: DroneRegistryPersistence = .production(),
        transport: (any DroneTransportFactory)? = nil,
        discovery: DroneDiscovery = DroneDiscovery(),
        timing: DroneSupervisorTiming = DroneSupervisorTiming(),
        date: @escaping () -> Date = Date.init,
        makeID: @escaping () -> UUID = UUID.init,
        benchmarkCache: DroneBenchmarkCache? = nil,
        benchmarker: DroneThroughputBenchmarker? = nil,
        fleetScheduler: DroneFleetScheduler? = nil,
        worktreeRegistry: DroneWorktreeRegistry? = nil,
        tailscaleResolver: DroneTailscaleResolver? = nil,
        syncPlanner: DroneGitBundleSyncPlanner = DroneGitBundleSyncPlanner()
    ) {
        let resolvedTailscale = tailscaleResolver
            ?? DroneTailscaleResolver(storageURL: persistence.tailscaleHostsURL)
        let isProductionPersistence = persistence.url.standardizedFileURL
            == DroneRegistryPersistence.production().url.standardizedFileURL
        let resolvedWorktreeRegistry: DroneWorktreeRegistry
        if let worktreeRegistry {
            resolvedWorktreeRegistry = worktreeRegistry
        } else if isProductionPersistence {
            resolvedWorktreeRegistry = .production()
        } else {
            resolvedWorktreeRegistry = DroneWorktreeRegistry(fileURL: persistence.worktreeRegistryURL)
        }
        let resolvedTransport: any DroneTransportFactory
        if let transport {
            resolvedTransport = transport
        } else {
            let fileStorage = DroneFilePairingStorage(
                identityDirectory: persistence.droneIdentityDirectoryURL,
                pairingsDirectory: persistence.dronePairingsDirectoryURL,
                legacyFallback: isProductionPersistence ? KeychainPairingSecretStorage() : nil
            )
            _ = fileStorage.migrateLegacyAccountsIfNeeded(role: .controller)
            resolvedTransport = DroneLANTransportFactory(
                identityStore: DroneIdentityStore(role: .controller, storage: fileStorage),
                pairingStore: DronePairingStore(role: .controller, storage: fileStorage),
                enrollmentKeyStore: DroneFleetEnrollmentKeyStore(storage: fileStorage),
                tailscaleResolver: resolvedTailscale
            )
        }

        self.persistence = persistence
        self.transport = resolvedTransport
        self.discovery = discovery
        self.timing = timing
        self.date = date
        self.makeID = makeID
        self.benchmarkCache = benchmarkCache ?? DroneBenchmarkCache()
        self.benchmarker = benchmarker ?? DroneThroughputBenchmarker()
        self.fleetScheduler = fleetScheduler ?? DroneFleetScheduler()
        self.worktreeRegistry = resolvedWorktreeRegistry
        self.tailscaleResolver = resolvedTailscale
        self.syncExecutor = DroneGitBundleSyncExecutor(planner: syncPlanner)
        controllerID = (try? resolvedTransport.authenticatedControllerID()) ?? makeID()
        do {
            records = try persistence.load()
        } catch {
            records = []
            persistenceError = "Saved Drones could not be loaded. The registry is read-only so the existing file is not overwritten."
            isRegistryReadOnly = true
        }
        for record in records {
            installSupervisor(for: record)
        }
        resolvedTransport.onPairingRequest = { [weak self] request in
            guard let self, case .connecting = states[request.peerID.rawValue] else { return }
            clearPairingRequests(for: request.peerID.rawValue)
            pairingRequests[request.id] = request
            pairingPromptChanged?(request, nil)
        }
        discovery.onCandidatesChange = { [weak self] candidates in
            self?.applyDiscoveredCandidates(candidates)
        }
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.recoverWorktrees()
            await self.loadTailscaleConfiguration()
        }
    }

    var availableCandidates: [DroneDiscoveryCandidate] {
        let savedDiscoveryIDs = Set(records.compactMap(\.discoveryID))
        return discovery.candidates.filter { !savedDiscoveryIDs.contains($0.id) }
    }

    private func clearPairingRequests(for id: UUID) {
        awaitingWorkerApproval.removeValue(forKey: id)
        guard pairingRequests.values.contains(where: { $0.peerID.rawValue == id }) else { return }
        for request in pairingRequests.values where request.peerID.rawValue == id { pairingPromptChanged?(nil, request.id) }
        pairingRequests = pairingRequests.filter { $0.value.peerID.rawValue != id }
    }

    func resolvePairing(requestID: UUID, approved: Bool) {
        guard let request = pairingRequests.removeValue(forKey: requestID) else { return }
        pairingPromptChanged?(nil, requestID)
        if approved { awaitingWorkerApproval[request.peerID.rawValue] = request }
        transport.resolvePairing(requestID: requestID, approved: approved)
    }

    func cancelPairing(id: UUID, requestID: UUID) {
        guard awaitingWorkerApproval[id]?.id == requestID else { return }
        supervisors[id]?.cancelPairing()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        installWakeObservers()
        supervisors.values.forEach { $0.start() }
        startStatusMonitor()
        if discovery.isNetworkEnabled {
            discovery.start()
            networkMonitor.start { [weak self] in
                guard let self else { return }
                for (id, supervisor) in self.supervisors where !self.forgettingIDs.contains(id) {
                    supervisor.networkDidRecover()
                }
            }
        }
    }

    func stop() {
        isRunning = false
        removeWakeObservers()
        lastSystemSleepAt = nil
        cpuSamples.stop()
        networkMonitor.stop()
        recoveryTask?.cancel()
        recoveryTask = nil
        discovery.stop()
        for task in resumeExpiryTasks.values { task.cancel() }
        resumeExpiryTasks.removeAll()
        terminalClientResumeContexts.removeAll()
        supervisors.values.forEach { $0.stop() }
    }

    func handleSystemDidWake(sleepDuration: TimeInterval? = nil) {
        _ = sleepDuration
        guard isRunning else { return }
        for (id, supervisor) in supervisors where !forgettingIDs.contains(id) { supervisor.networkDidRecover(afterWake: true) }
    }

    private func installWakeObservers() {
        #if os(macOS)
        guard wakeObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        wakeObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lastSystemSleepAt = self?.date() }
        })
        wakeObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let duration = self.lastSystemSleepAt.map { self.date().timeIntervalSince($0) }
                self.lastSystemSleepAt = nil
                self.handleSystemDidWake(sleepDuration: duration)
            }
        })
        #endif
    }

    private func removeWakeObservers() {
        #if os(macOS)
        let center = NSWorkspace.shared.notificationCenter
        for observer in wakeObservers { center.removeObserver(observer) }
        wakeObservers.removeAll()
        #endif
    }

    func startDiscovery() { discovery.start() }

    func stopDiscovery() {
        // Keep background discovery active while the store is running so
        // rebooted or newly enrolled fleet Drones reconnect automatically.
        guard !isRunning else { return }
        discovery.stop()
    }

    func clearForgottenDiscoverySuppression() { forgottenDiscoveryIDs.removeAll() }

    @discardableResult
    func addManual(name: String, host: String, port: String) throws -> UUID {
        let resolved = try resolveManualAddress(host: host, portText: port)
        let endpoint = resolved.droneEndpoint
        let resolvedName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? endpoint.displayText
            : name
        let id = try add(name: resolvedName, endpoints: [endpoint], discoveryID: nil)
        Task { [tailscaleResolver] in
            _ = try? await tailscaleResolver.addHost(
                host: resolved.host,
                port: resolved.port,
                displayName: resolvedName
            )
        }
        return id
    }

    @discardableResult
    func pair(_ candidate: DroneDiscoveryCandidate) throws -> UUID {
        forgottenDiscoveryIDs.remove(candidate.id)
        let matchesFleet = candidate.fleetTag != nil && candidate.fleetTag == transport.activeFleetTag()
        return try add(
            name: candidate.displayName,
            endpoints: [candidate.endpoint],
            discoveryID: candidate.id,
            autoEnroll: matchesFleet
        )
    }

    func rename(id: UUID, to name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 80 else {
            throw DroneRegistryError.invalidName
        }
        try mutateRegistry { records in
            guard let index = records.firstIndex(where: { $0.id == id }) else {
                throw DroneRegistryError.missingDrone
            }
            records[index].name = name
        }
    }

    func retry(id: UUID, requestPairing: Bool = false) {
        guard !forgettingIDs.contains(id), states[id] != .paused else { return }
        if requestPairing {
            switch states[id] {
            case .pairing, .offline, .unauthorized(.unauthorized), .unauthorized(.revoked): break
            default: return
            }
        }
        clearPairingRequests(for: id)
        retireTerminalClient(for: id, postNotification: true)
        markBenchmarkInvalidatedOnReconnect(for: id)
        fleetScheduler.removeNode(droneId: id)
        machineStatuses.removeValue(forKey: id)
        activeJobIDs.removeValue(forKey: id)
        cpuSamples.remove(id)
        supervisors[id]?.retry(requestPairing: requestPairing)
    }

    func forget(id: UUID) async {
        guard !forgettingIDs.contains(id), supervisors[id] != nil else { return }
        let removedRecord = records.first(where: { $0.id == id })
        let removedEndpoints = removedRecord?.endpoints ?? []
        let removedDiscoveryID = removedRecord?.discoveryID
        forgettingIDs.insert(id)
        var pinRevoked = false
        retireTerminalClient(for: id, postNotification: true)
        supervisors[id]?.stop()
        states[id] = .forgetting
        do {
            try await transport.revoke(droneID: id)
            pinRevoked = true
            UserDefaults.standard.removeObject(forKey: DroneStore.subscriptionPeerKey(id: id))
            try mutateRegistry { records in
                guard let index = records.firstIndex(where: { $0.id == id }) else {
                    throw DroneRegistryError.missingDrone
                }
                records.remove(at: index)
            }
            supervisors.removeValue(forKey: id)
            portForwards.handleRevoked(host: id)
            LocalServerCatalog.shared.clearPorts(host: id)
            if let removedDiscoveryID { forgottenDiscoveryIDs.insert(removedDiscoveryID) }
            states.removeValue(forKey: id)
            diagnostics.removeValue(forKey: id)
            machineStatuses.removeValue(forKey: id)
            activeJobIDs.removeValue(forKey: id)
            cpuSamples.remove(id)
            nodeHarnesses.removeValue(forKey: id)
            nodeAgentGrants.removeValue(forKey: id)
            connectedGenerations.removeValue(forKey: id)
            await invalidateBenchmark(for: id)
            fleetScheduler.removeNode(droneId: id)
            queuedWork = fleetScheduler.queuedItems(now: date())
            for endpoint in removedEndpoints {
                if case .hostPort(let host, let port) = endpoint {
                    _ = try? await tailscaleResolver.removeHost(host: host, port: port)
                }
            }
        } catch {
            states[id] = .offline(issue: .revocationFailed, retryAttempt: nil)
            persistenceError = pinRevoked
                ? "The Drone pin was revoked, but its metadata could not be removed. Retry Forget."
                : "The Drone pin could not be revoked. Local metadata is retained. Retry Forget."
        }
        forgettingIDs.remove(id)
    }

    func applyDiscoveredCandidates(_ candidates: [DroneDiscoveryCandidate]) {
        guard !isRegistryReadOnly else { return }
        let byDiscoveryID = Dictionary(
            candidates.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let changedIDs = records.filter {
            guard let discoveryID = $0.discoveryID,
                  let candidate = byDiscoveryID[discoveryID]
            else { return false }
            return $0.endpoints != $0.mergingDiscoveredEndpoint(candidate.endpoint)
        }.map(\.id)
        for record in records {
            guard let discoveryID = record.discoveryID, let candidate = byDiscoveryID[discoveryID] else { continue }
            supervisors[record.id]?.updateDiscoveredFleetTag(candidate.fleetTag)
        }
        if !changedIDs.isEmpty {
            do {
                try mutateRegistry { records in
                    for index in records.indices {
                        guard let discoveryID = records[index].discoveryID,
                              let candidate = byDiscoveryID[discoveryID]
                        else { continue }
                        records[index].endpoints = records[index].mergingDiscoveredEndpoint(candidate.endpoint)
                    }
                }
                for id in changedIDs {
                    guard let record = records.first(where: { $0.id == id }) else { continue }
                    guard !forgettingIDs.contains(id) else { continue }
                    supervisors[id]?.updateRecord(record)
                }
            } catch {
                persistenceError = "The discovered address could not be saved. The previous endpoint remains active."
            }
        }
        let expectedFleetTag = transport.activeFleetTag()
        for record in records where !forgettingIDs.contains(record.id) && !changedIDs.contains(record.id) {
            guard let discoveryID = record.discoveryID, let candidate = byDiscoveryID[discoveryID] else { continue }
            switch states[record.id] {
            case .connected:
                supervisors[record.id]?.notifyLANEndpointDiscovered(candidate.endpoint)
            case .offline(_, let attempt) where attempt != nil:
                supervisors[record.id]?.retry()
            case .unauthorized(.unauthorized)
                where expectedFleetTag != nil && candidate.fleetTag == expectedFleetTag:
                supervisors[record.id]?.retry(autoEnroll: true)
            default:
                break
            }
        }
        guard let expectedFleetTag else { return }
        let savedDiscoveryIDs = Set(records.compactMap(\.discoveryID))
        for candidate in candidates where candidate.fleetTag == expectedFleetTag {
            guard !savedDiscoveryIDs.contains(candidate.id),
                  !forgottenDiscoveryIDs.contains(candidate.id),
                  records.count < DroneLimits.maxPairedWorkers
            else { continue }
            _ = try? add(
                name: candidate.displayName,
                endpoints: [candidate.endpoint],
                discoveryID: candidate.id,
                autoEnroll: true
            )
        }
    }

    func terminalClient(for id: UUID) -> (any DroneTerminalClient)? {
        guard states[id]?.isConnected == true else { return nil }
        return terminalClients[id]
    }

    func pipeClient(for id: UUID) -> (any DronePipeClient)? {
        guard states[id]?.isConnected == true else { return nil }
        return terminalClients[id]
    }

    func toolTransport(for id: UUID) -> (any DroneToolTransport)? {
        guard case .connected(let peer) = states[id],
              let client = terminalClients[id]
        else { return nil }
        return DroneStoreToolTransport(
            droneID: client.authenticatedDroneID,
            controllerID: controllerID,
            capabilities: Set(peer.hello.capabilities),
            client: client
        )
    }

    func toolClient(for id: UUID, lease: DroneToolLease) throws -> DroneToolClient {
        guard let transport = toolTransport(for: id) else {
            throw DroneFleetOffloadError.droneNotConnected(id)
        }
        return try DroneToolClient(
            transport: transport,
            lease: lease,
            now: date().timeIntervalSince1970,
            reconnect: { @MainActor [weak self] request in
                guard let self, let current = self.toolTransport(for: id) else {
                    throw DroneProtocolError.disconnected
                }
                guard current.capabilities.contains(DroneProtocol.leasesCapability),
                      let supervisor = self.supervisors[id],
                      let scope = DroneToolLeaseRegistry.permission(for: request), !scope.isEmpty else {
                    return try DroneToolClient(transport: current, lease: lease, now: self.date().timeIntervalSince1970)
                }
                let grant = try await supervisor.refreshToolLease(lease, scope: scope)
                return try DroneToolClient(transport: current, lease: grant.lease, ttlSeconds: grant.ttlSeconds)
            }
        )
    }

    func add(
        name: String,
        endpoints: [DroneEndpoint],
        discoveryID: String?,
        autoEnroll: Bool = false
    ) throws -> UUID {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 80 else {
            throw DroneRegistryError.invalidName
        }
        guard records.count < DroneLimits.maxPairedWorkers else {
            throw DroneRegistryError.registryFull
        }
        if let discoveryID, records.contains(where: { $0.discoveryID == discoveryID }) {
            throw DroneRegistryError.duplicateDrone
        }
        let record = DroneRecord(id: makeID(), name: name, endpoints: endpoints, discoveryID: discoveryID)
        try record.validate()
        try mutateRegistry { $0.append(record) }
        installSupervisor(for: record, autoEnroll: autoEnroll)
        if isRunning { supervisors[record.id]?.start() }
        return record.id
    }

    private func installSupervisor(for record: DroneRecord, autoEnroll: Bool = false) {
        let supervisor = DroneWorkerSupervisor(
            record: record,
            transport: transport,
            timing: timing,
            autoEnroll: autoEnroll,
            date: date,
            onUpdate: { [weak self] id in self?.publish(id) },
            envelopeConsumer: { [weak self] id in
                guard let client = self?.terminalClients[id] else { return nil }
                return { envelope in await client.handle(envelope) }
            },
            onMachineHeartbeat: { [weak self] id, heartbeat, timestamp in
                self?.handleMachineHeartbeat(id: id, heartbeat: heartbeat, at: timestamp)
            },
            onHarvestReady: { [weak self] id, artifact in
                try? self?.registerHarvestArtifact(artifact, from: id)
            }
        )
        supervisors[record.id] = supervisor
        states[record.id] = record.isPaused ? .paused : initialState(for: record)
        diagnostics[record.id] = supervisor.diagnostics
    }

    private func initialState(for record: DroneRecord) -> DroneConnectionState {
        switch record.lastKnownStatus {
        case .pairing: .pairing
        case .unauthorized: .unauthorized(.unauthorized)
        case .incompatible: .incompatible
        case .busy: .busy(retryAttempt: 0)
        case .online, .offline: .offline(issue: .disconnected, retryAttempt: nil)
        }
    }

    private func publish(_ id: UUID) {
        guard let supervisor = supervisors[id] else { return }
        let previousState = states[id]
        if previousState != supervisor.state {
            clearPairingRequests(for: id)
            states[id] = supervisor.state
        }
        if diagnostics[id] != supervisor.diagnostics {
            diagnostics[id] = supervisor.diagnostics
        }
        let previousClient = terminalClients[id]
        switch supervisor.state {
        case .connected(let peer):
            let generationChanged = connectedGenerations[id] != supervisor.currentGeneration
            let connectionReplaced = previousState?.isConnected != true || generationChanged || terminalClientResumeContexts[id]?.disconnectedAt != nil
            if terminalClients[id] == nil || connectionReplaced, let connection = supervisor.connection {
                resumeExpiryTasks.removeValue(forKey: id)?.cancel()
                let browserGeneration = supervisor.currentGeneration
                let onClientURL: @MainActor @Sendable (UUID, URL) async -> Void = { [weak self, weak supervisor] session, url in
                    guard let self, let supervisor, supervisors[id] === supervisor, supervisor.currentGeneration == browserGeneration, supervisor.state.isConnected else { return }
                    await portForwards.openRequestedURL(url, host: id, session: session)
                }
                if let existing = terminalClients[id], canPreserveTerminalClient(for: id, peer: peer) {
                    terminalClientResumeContexts[id]?.disconnectedAt = nil
                    let swapGeneration = existing.swapConnection(connection, onClientURL: onClientURL)
                    restartEventObservation(for: id, client: existing, reconcileGeneration: swapGeneration)
                } else {
                    let previous = terminalClients.removeValue(forKey: id)
                    Task { await previous?.closeRequests() }
                    let client = DroneRemoteTerminalClient(droneID: id, controllerID: controllerID, connection: connection, onClientURL: onClientURL)
                    terminalClients[id] = client
                    terminalClientResumeContexts[id] = TerminalClientResumeContext(
                        identityFingerprint: peer.identityFingerprint, authenticatedDroneID: client.authenticatedDroneID,
                        capabilities: client.capabilities, supportsSessionResume: peer.hello.capabilities.contains(DroneProtocol.sessionResumeCapability),
                        disconnectedAt: nil
                    )
                    restartEventObservation(for: id, client: client, reconcileGeneration: nil)
                }
            }
            handleDroneConnected(id: id, peer: peer, supervisor: supervisor, wasDisconnected: previousState?.isConnected != true)
        case .offline(let issue, let retryAttempt) where !issue.isTerminal && retryAttempt != nil:
            parkOrRetireTerminalClient(for: id)
            if previousState?.isConnected == true { handleDroneDisconnected(id: id) }
        case .connecting, .busy:
            parkOrRetireTerminalClient(for: id)
            if previousState?.isConnected == true { handleDroneDisconnected(id: id) }
        case .offline, .unauthorized, .incompatible, .pairing, .forgetting, .paused:
            retireTerminalClient(for: id, postNotification: false)
            if case .unauthorized = supervisor.state { portForwards.handleRevoked(host: id); LocalServerCatalog.shared.clearPorts(host: id) }
            if previousState?.isConnected == true { handleDroneDisconnected(id: id) }
        }
        if previousClient.map(ObjectIdentifier.init) != terminalClients[id].map(ObjectIdentifier.init) {
            NotificationCenter.default.post(name: .droneTerminalClientDidChange, object: id)
        }
        persistConnectionMetadata(for: id, state: supervisor.state)
    }

    private func canPreserveTerminalClient(for id: UUID, peer: DroneAuthenticatedPeer) -> Bool {
        guard let context = terminalClientResumeContexts[id], context.supportsSessionResume,
              peer.hello.capabilities.contains(DroneProtocol.sessionResumeCapability),
              context.identityFingerprint == peer.identityFingerprint,
              context.authenticatedDroneID == (peer.hello.workerProfile?.identityID ?? id),
              context.capabilities == Set(peer.hello.capabilities) else { return false }
        if let disconnectedAt = context.disconnectedAt {
            let elapsed = date().timeIntervalSince(disconnectedAt)
            return elapsed >= 0 && elapsed < Self.sessionResumeTicketLifetime
        }
        return true
    }

    private func parkOrRetireTerminalClient(for id: UUID) {
        guard let existing = terminalClients[id], var context = terminalClientResumeContexts[id], context.supportsSessionResume else {
            retireTerminalClient(for: id, postNotification: false); return
        }
        if let disconnectedAt = context.disconnectedAt {
            let elapsed = date().timeIntervalSince(disconnectedAt)
            if elapsed < 0 || elapsed >= Self.sessionResumeTicketLifetime { retireTerminalClient(for: id, postNotification: false) }
            return
        }
        context.disconnectedAt = date(); terminalClientResumeContexts[id] = context
        let suspendedGeneration = existing.suspendTransport()
        eventTasks.removeValue(forKey: id)?.cancel()
        Task { await existing.reconcileTransportSwap(generation: suspendedGeneration) }
        scheduleResumeExpiry(for: id, client: existing)
    }

    private func scheduleResumeExpiry(for id: UUID, client: DroneRemoteTerminalClient) {
        resumeExpiryTasks.removeValue(forKey: id)?.cancel()
        resumeExpiryTasks[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(Self.sessionResumeTicketLifetime)) } catch { return }
            guard let self, !Task.isCancelled, self.terminalClients[id] === client, self.states[id]?.isConnected != true else { return }
            self.retireTerminalClient(for: id, postNotification: true)
        }
    }

    private func retireTerminalClient(for id: UUID, postNotification: Bool) {
        resumeExpiryTasks.removeValue(forKey: id)?.cancel()
        terminalClientResumeContexts.removeValue(forKey: id)
        eventTasks.removeValue(forKey: id)?.cancel()
        guard let client = terminalClients.removeValue(forKey: id) else { return }
        Task { await client.closeRequests() }
        if postNotification { NotificationCenter.default.post(name: .droneTerminalClientDidChange, object: id) }
    }

    private func restartEventObservation(for id: UUID, client: DroneRemoteTerminalClient, reconcileGeneration: UInt64?) {
        eventTasks.removeValue(forKey: id)?.cancel()
        let wantsEvents = client.capabilities.contains(DroneProtocol.eventsCapability)
        guard wantsEvents || reconcileGeneration != nil else { return }
        eventTasks[id] = Task { [weak self] in
            if let reconcileGeneration { await client.reconcileTransportSwap(generation: reconcileGeneration) }
            guard wantsEvents, !Task.isCancelled else { return }
            await client.observeMachineStatus(ports: { [weak self] session, listeners in
                LocalServerCatalog.shared.updatePorts(host: id, session: session, listeners: listeners)
                self?.portForwards.updateDiscoveredPorts(host: id, session: session, listeners: listeners)
            }) { [weak self] status in
                guard let self, !Task.isCancelled, terminalClients[id] === client else { return }
                handleMachineHeartbeat(id: id, heartbeat: DroneHeartbeatBody(status: status, activeJobId: status == .idle ? nil : activeJobIDs[id]), at: date())
            }
        }
    }

    private func persistConnectionMetadata(for id: UUID, state: DroneConnectionState) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        let previous = records[index]
        switch state {
        case .connected(let peer):
            if let expected = previous.verifiedIdentityFingerprint,
               expected != peer.identityFingerprint,
               !peer.verifiedKeyRotation {
                states[id] = .unauthorized(.identityMismatch)
                return
            }
            let now = date()
            let metadataChanged = previous.lastKnownStatus != .online
                || previous.verifiedIdentityFingerprint != peer.identityFingerprint
                || previous.hardware != peer.hardware
                || previous.capabilities != peer.hello.capabilities
            let timestampDue = previous.lastConnectedAt.map {
                now.timeIntervalSince($0) >= Self.connectedActivityPersistInterval
            } ?? true
            if metadataChanged || timestampDue {
                records[index].applyAuthenticatedPeer(peer, at: now)
            }
        case .offline(let issue, _):
            records[index].lastKnownStatus = .offline
            diagnostics[id]?.lastIssue = issue
        case .unauthorized:
            records[index].lastKnownStatus = .unauthorized
        case .incompatible:
            records[index].lastKnownStatus = .incompatible
        case .busy:
            records[index].lastKnownStatus = .busy
        case .pairing:
            records[index].lastKnownStatus = .pairing
        case .connecting, .forgetting, .paused:
            break
        }
        if records[index] != previous {
            do {
                try persistence.save(records)
                persistenceError = nil
            } catch {
                records[index] = previous
                persistenceError = "The latest Drone status could not be saved. It remains visible for this launch."
            }
        }
    }

    func mutateRegistry(_ mutation: (inout [DroneRecord]) throws -> Void) throws {
        guard !isRegistryReadOnly else { throw DroneRegistryError.persistenceUnavailable }
        var updated = records
        try mutation(&updated)
        try persistence.save(updated)
        records = updated
        persistenceError = nil
    }
}

extension DroneStore {
    /// Syncs a local Git repository worktree to a paired Drone using `DroneGitBundleSyncPlanner`
    /// and `DroneToolClient.toolSync`:
    /// 1. Looks up the target Drone's benchmark (refreshing if expired >24h or invalidated on reconnect)
    ///    to enforce §6 bundle compression (`.none` for `.local`, `.zstd` for `.tailnet`/`.remote`).
    /// 2. Builds a full or delta (`refs/sync/<workspace_id>..HEAD`) bundle.
    /// 3. Transfers over the Noise-encrypted link, auto-retrying `workspace_locked` after `retryAfterMs`.
    /// 4. Advances `refs/sync/<workspace_id>` and atomically updates `worktrees.json` on ack.
    func syncWorkspace(
        repoURL: URL,
        workspaceId: String,
        to droneID: UUID,
        lease: DroneToolLease,
        droneAdvertisedCompression: DroneBundleCompression = .none,
        forceFullBundle: Bool = false,
        refreshBenchmarkIfNeeded: Bool = true,
        benchmarkProbeBytes: Int? = nil,
        maxLockRetries: Int = 5,
        defaultLockRetryDelayMs: Int = 1_000,
        maxLockRetryDelayMs: Int = 30_000,
        toolTransport: (any DroneToolTransport)? = nil
    ) async throws -> DroneWorkspaceSyncOutcome {
        try DroneGitBundleSyncValidation.validateWorkspaceId(workspaceId)
        guard let record = records.first(where: { $0.id == droneID }) else {
            throw DroneFleetOffloadError.droneNotFound(droneID)
        }
        if machineStatuses[droneID] == .draining {
            throw DroneFleetOffloadError.droneDraining(droneID)
        }
        guard let resolvedTransport = toolTransport ?? self.toolTransport(for: droneID) else {
            throw DroneFleetOffloadError.droneNotConnected(droneID)
        }

        let benchmark = try await resolveBenchmarkForSync(
            droneID: droneID,
            refreshIfNeeded: refreshBenchmarkIfNeeded && toolTransport == nil,
            probeBytes: benchmarkProbeBytes
        )
        let legacyCompression = DroneBundleCompressionPolicy.compression(
            for: benchmark,
            now: date(),
            droneAdvertised: droneAdvertisedCompression
        )

        let compression: DroneBundleCompression = legacyCompression == .zstd && resolvedTransport.capabilities.contains(DroneProtocol.syncLZFSECapability) ? .lzfse : legacyCompression
        let droneHostname = record.fleetHostname
        let existingWorktree = try? await worktreeRegistry.record(for: workspaceId)
        let droneChanged = existingWorktree.map { $0.droneHostname != droneHostname } ?? false
        let effectiveForceFull = forceFullBundle || droneChanged

        let plan = try await syncExecutor.planSync(
            repoURL: repoURL,
            workspaceId: workspaceId,
            compression: compression,
            forceFullBundle: effectiveForceFull
        )

        switch plan {
        case .upToDate(let wsId, let tip, let baseRef):
            let updatedRecord = try await worktreeRegistry.recordSync(workspaceId: wsId, droneHostname: droneHostname, tip: tip, droneId: droneID, plane: .bundle)
            worktreeRecords[wsId] = updatedRecord
            clearUnharvestedArtifacts(forWorkspace: wsId)
            supervisors[droneID]?.recordDiagnostic("toolSync up-to-date \(wsId) @ \(String(tip.prefix(12)))")
            return DroneWorkspaceSyncOutcome(
                droneID: droneID, droneHostname: droneHostname, workspaceId: wsId, tip: tip,
                baseRef: baseRef, compression: compression, objectCount: 0,
                wasUpToDate: true, attempts: 0, worktreeRecord: updatedRecord
            )

        case .sync(let prepared):
            let started = ContinuousClock.now
            let route = benchmarkKey(for: droneID)
            let generation = supervisors[droneID]?.currentGeneration
            let transfer = DroneTransferCenter.ID(droneID: droneID)
            let (syncResult, attempts) = try await DroneTransferCenter.shared.track(
                id: transfer, kind: .sync, root: repoURL.standardizedFileURL.path, total: prepared.wireBundleData.count
            ) { update in
                try await self.sendToolSyncWithLockRetry(
                    prepared: prepared, droneID: droneID, lease: lease, transport: resolvedTransport,
                    maxLockRetries: maxLockRetries, defaultLockRetryDelayMs: defaultLockRetryDelayMs,
                    maxLockRetryDelayMs: maxLockRetryDelayMs, transferID: transfer.transferID, onProgress: update
                )
            }
            guard syncResult.tip == prepared.tip else {
                throw DroneFleetOffloadError.tipMismatch(expected: prepared.tip, actual: syncResult.tip)
            }
            if attempts == 1 {
                await recordTransfer(bytes: prepared.wireBundleData.count, since: started, for: droneID, route: route, generation: generation)
            }
            try await syncExecutor.recordAckedSync(repoURL: repoURL, workspaceId: workspaceId, tip: syncResult.tip)
            let updatedRecord = try await worktreeRegistry.recordSync(
                workspaceId: workspaceId, droneHostname: droneHostname, tip: syncResult.tip, droneId: droneID, plane: .bundle
            )
            worktreeRecords[workspaceId] = updatedRecord
            clearUnharvestedArtifacts(forWorkspace: workspaceId)
            supervisors[droneID]?.recordDiagnostic(
                "toolSync ok \(workspaceId) @ \(String(syncResult.tip.prefix(12))) (\(compression.rawValue), \(syncResult.objectCount) objects)"
            )
            return DroneWorkspaceSyncOutcome(
                droneID: droneID, droneHostname: droneHostname, workspaceId: workspaceId, tip: syncResult.tip,
                baseRef: prepared.baseRef, compression: compression, objectCount: syncResult.objectCount,
                wasUpToDate: false, attempts: attempts, worktreeRecord: updatedRecord
            )
        }
    }

    /// Schedules an agent job onto the best idle Drone, runs `toolSync` BEFORE sending
    /// the `.create` envelope (§2 job ordering), redirects immediately if a selected Drone
    /// enters `.draining` (§7), and atomically updates `worktrees.json` (§9).
    func offloadAgentJob(
        _ job: DroneAgentJobRequest,
        preferredDroneID: UUID? = nil,
        assignment: DroneFleetAssignment? = nil,
        leaseProvider: @Sendable (UUID) async throws -> DroneToolLease,
        droneAdvertisedCompression: DroneBundleCompression = .none,
        forceFullBundle: Bool = false,
        refreshBenchmarkIfNeeded: Bool = true,
        benchmarkProbeBytes: Int? = nil,
        maxLockRetries: Int = 5,
        toolTransportProvider: ((UUID) -> (any DroneToolTransport)?)? = nil,
        prepareWorkspace: ((UUID, DroneToolLease) async throws -> Void)? = nil
    ) async throws -> DroneAgentOffloadOutcome {
        let createBody = job.createBody
        try DroneAuthorization.validateCreateFields(createBody)
        var workRequest = DroneFleetWorkRequest(
            id: job.id,
            from: createBody,
            priority: job.priority,
            estimatedDurationSeconds: job.estimatedDurationSeconds,
            enqueuedAt: date()
        )
        workRequest.preferredDroneID = preferredDroneID
        try workRequest.validate()

        let maxRedirects = max(1, records.count)
        var reservation = assignment
        for _ in 0 ..< maxRedirects {
            let decision: DroneFleetScheduleDecision
            if let reserved = reservation {
                guard reserved.request.id == job.id else { throw DroneTransportError.remoteRejected }
                decision = .assign(droneId: reserved.droneId, hostname: reserved.hostname, compression: reserved.compression)
                reservation = nil
            } else { decision = try scheduleWork(workRequest) }
            switch decision {
            case .queued(let position, let estimatedWaitSeconds):
                return .queued(
                    requestID: job.id,
                    position: position,
                    estimatedWaitSeconds: estimatedWaitSeconds
                )

            case .assign(let droneID, _, _):
                do {
                    let lease = try await leaseProvider(droneID)
                    let syncOutcome = try await syncWorkspace(
                        repoURL: job.repoURL,
                        workspaceId: job.effectiveWorkspaceId,
                        to: droneID,
                        lease: lease,
                        droneAdvertisedCompression: droneAdvertisedCompression,
                        forceFullBundle: forceFullBundle,
                        refreshBenchmarkIfNeeded: refreshBenchmarkIfNeeded,
                        benchmarkProbeBytes: benchmarkProbeBytes,
                        maxLockRetries: maxLockRetries,
                        toolTransport: toolTransportProvider?(droneID)
                    )
                    try await prepareWorkspace?(droneID, lease)
                    try Task.checkCancellation()
                    guard let supervisor = supervisors[droneID], states[droneID]?.isConnected == true else {
                        throw DroneFleetOffloadError.droneNotConnected(droneID)
                    }
                    let createEnvelope = DroneEnvelope(
                        kind: .create,
                        requestID: UUID(),
                        idempotencyKey: "agent-\(job.id.uuidString)",
                        body: .create(createBody)
                    )
                    let response = try await supervisor.performEnvelopeRequest(createEnvelope)
                    if response.kind == .error, case .error(let errorBody) = response.body {
                        if errorBody.code == DroneWireErrorCode.droneDraining {
                            _ = try? markDroneDraining(droneID)
                            throw DroneFleetOffloadError.droneDraining(droneID)
                        }
                        throw DroneFleetOffloadError.syncFailed(
                            code: errorBody.code, retryable: errorBody.retryable, retryAfterMs: errorBody.retryAfterMs
                        )
                    }
                    guard response.kind == .created, let sessionID = response.sessionID else {
                        throw DroneFleetOffloadError.unexpectedResponse
                    }
                    let jobIdString = sessionID.rawValue.uuidString
                    let worktreeRecord = try await worktreeRegistry.recordJobCreate(
                        workspaceId: job.effectiveWorkspaceId, jobId: jobIdString,
                        droneHostname: syncOutcome.droneHostname, lastSyncedTip: syncOutcome.tip
                    )
                    worktreeRecords[job.effectiveWorkspaceId] = worktreeRecord
                    activeWorkspaceByJobID[jobIdString] = job.effectiveWorkspaceId
                    let now = date()
                    machineStatuses[droneID] = .busy
                    activeJobIDs[droneID] = jobIdString
                    supervisor.applyMachineStatus(.busy, activeJobId: jobIdString)
                    try? fleetScheduler.updateHeartbeat(
                        droneId: droneID, heartbeat: DroneHeartbeatBody(status: .busy, activeJobId: jobIdString), at: now
                    )
                    queuedWork = fleetScheduler.queuedItems(now: now)
                    return .dispatched(DroneAgentDispatchedJob(
                        requestID: job.id, droneID: droneID, droneHostname: syncOutcome.droneHostname,
                        workspaceId: job.effectiveWorkspaceId, sessionID: sessionID,
                        syncOutcome: syncOutcome, worktreeRecord: worktreeRecord
                    ))
                } catch DroneFleetOffloadError.droneDraining {
                    continue
                } catch {
                    if machineStatuses[droneID] != .draining {
                        fleetScheduler.releaseReservation(
                            droneId: droneID, status: machineStatuses[droneID] ?? .idle, now: date()
                        )
                    }
                    queuedWork = fleetScheduler.queuedItems(now: date())
                    throw error
                }
            }
        }
        switch try scheduleWork(workRequest) {
        case .queued(let position, let eta):
            return .queued(requestID: job.id, position: position, estimatedWaitSeconds: eta)
        case .assign(let droneID, _, _):
            fleetScheduler.releaseReservation(droneId: droneID, status: machineStatuses[droneID] ?? .idle, now: date())
            queuedWork = fleetScheduler.queuedItems(now: date())
            throw DroneFleetOffloadError.droneDraining(droneID)
        }
    }

    private func sendToolSyncWithLockRetry(
        prepared: DronePreparedGitBundle,
        droneID: UUID,
        lease: DroneToolLease,
        transport: any DroneToolTransport,
        maxLockRetries: Int,
        defaultLockRetryDelayMs: Int,
        maxLockRetryDelayMs: Int,
        transferID: UUID,
        onProgress: @Sendable (Int, Int) -> Void
    ) async throws -> (result: DroneToolSyncResult, attempts: Int) {
        let toolClient = try DroneToolClient(
            transport: transport,
            lease: lease,
            now: date().timeIntervalSince1970
        )
        let request = prepared.makeSyncRequest(transferId: prepared.wireBundleData.count > DroneLimits.maxSyncChunkBytes ? transferID : nil)
        let idempotencyKey = DroneToolClient.makeIdempotencyKey()
        let cappedMaxAttempts = max(1, min(maxLockRetries, 32))
        var attempt = 0

        while attempt < cappedMaxAttempts {
            try Task.checkCancellation()
            attempt += 1
            do {
                let result = try await toolClient.toolSync(
                    request,
                    idempotencyKey: idempotencyKey, onProgress: onProgress
                )
                return (result, attempt)
            } catch let error as DroneToolClientError {
                guard case .remote(let code, let retryable, let retryAfterMs) = error else {
                    throw error
                }
                if code == DroneWireErrorCode.workspaceLocked && retryable {
                    guard attempt < cappedMaxAttempts else {
                        throw DroneFleetOffloadError.workspaceLockedExhausted(
                            workspaceId: prepared.workspaceId,
                            attempts: attempt,
                            lastRetryAfterMs: retryAfterMs
                        )
                    }
                    let clampedMs = Self.clampedLockRetryDelayMs(
                        serverRetryAfterMs: retryAfterMs,
                        fallbackMs: defaultLockRetryDelayMs,
                        ceilingMs: maxLockRetryDelayMs
                    )
                    supervisors[droneID]?.recordDiagnostic(
                        "toolSync workspace_locked (attempt \(attempt)/\(cappedMaxAttempts)); retry in \(clampedMs)ms"
                    )
                    try await timing.sleep(.milliseconds(clampedMs))
                    continue
                }
                if code == DroneWireErrorCode.droneDraining {
                    _ = try? markDroneDraining(droneID)
                    throw DroneFleetOffloadError.droneDraining(droneID)
                }
                throw DroneFleetOffloadError.syncFailed(
                    code: code,
                    retryable: retryable,
                    retryAfterMs: retryAfterMs
                )
            }
        }
        throw DroneFleetOffloadError.workspaceLockedExhausted(
            workspaceId: prepared.workspaceId,
            attempts: attempt,
            lastRetryAfterMs: nil
        )
    }

    private func resolveBenchmarkForSync(
        droneID: UUID,
        refreshIfNeeded: Bool,
        probeBytes: Int?
    ) async throws -> DroneThroughputBenchmarkResult? {
        if let cached = await cachedBenchmark(for: droneID) {
            return cached
        }
        if let rtt = supervisors[droneID]?.connection?.routeSnapshot?.lastRTTMilliseconds,
           rtt >= DroneLinkClassifier.localLatencyCeilingMs {
            let passive = DroneThroughputBenchmarkResult(latencyMs: rtt, throughputMbps: 0, measuredAt: date())
            try await recordBenchmark(passive, for: droneID)
            return passive
        }
        guard refreshIfNeeded,
              supervisors[droneID]?.connection != nil,
              states[droneID]?.isConnected == true
        else { return nil }
        do {
            return try await runBenchmark(for: droneID, probeBytes: probeBytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fall back conservatively to `.zstd` if the remote does not support benchmark probes.
            return nil
        }
    }

}

// MARK: - §6 Throughput Benchmark & Expiry

extension DroneStore {
    /// Measures RTT and runs a bounded pipelined probe on low-latency routes over the authenticated Noise link, classifies the link
    /// (`.local` / `.tailnet` / `.remote`), caches it for 24 h, and updates the fleet scheduler.
    @discardableResult
    func runBenchmark(
        for droneID: UUID,
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil
    ) async throws -> DroneThroughputBenchmarkResult {
        if let active = benchmarkTasks[droneID] { return try await active.task.value }
        let token = UUID()
        let task = Task { try await measureBenchmark(for: droneID, probeBytes: probeBytes, chunkBytes: chunkBytes) }
        benchmarkTasks[droneID] = (token, task)
        benchmarkingIDs.insert(droneID)
        defer {
            if benchmarkTasks[droneID]?.token == token {
                benchmarkTasks.removeValue(forKey: droneID)
                benchmarkingIDs.remove(droneID)
            }
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func cancelBenchmark(for id: UUID) { benchmarkTasks[id]?.task.cancel() }

    func addDiagnosticMark(_ text: String, to id: UUID) {
        let mark = DroneDiagnosticEntry.markText(text)
        if !mark.isEmpty { supervisors[id]?.recordDiagnostic(mark, category: .mark) }
    }

    private func measureBenchmark(
        for droneID: UUID, probeBytes: Int?, chunkBytes: Int?
    ) async throws -> DroneThroughputBenchmarkResult {
        guard let supervisor = supervisors[droneID], states[droneID]?.isConnected == true else {
            throw DroneFleetOffloadError.droneNotConnected(droneID)
        }
        let startGeneration = supervisor.currentGeneration
        let startRoute = benchmarkKey(for: droneID)
        await flushPendingBenchmarkInvalidation(for: droneID)

        let result = try await benchmarker.runOverEnvelope(
            probeBytes: probeBytes,
            chunkBytes: chunkBytes ?? (supervisor.connection?.peer.hello.capabilities.contains("binary.v1") == true
                ? DroneBenchmarkConstants.defaultChunkBytes : benchmarker.chunkByteCount)
        ) { envelope in
            try await supervisor.performEnvelopeRequest(envelope)
        }

        // Discard results if the Drone disconnected or reconnected while the probe ran.
        guard supervisors[droneID]?.currentGeneration == startGeneration, benchmarkKey(for: droneID) == startRoute,
              states[droneID]?.isConnected == true
        else {
            throw DroneTransportError.disconnected
        }

        try await storeBenchmarkResult(result, for: droneID, generation: startGeneration, now: date())
        let formattedThroughput = String(format: "%.1f", result.throughputMbps)
        let formattedLatency = String(format: "%.1f", result.latencyMs)
        supervisor.recordDiagnostic(
            "benchmark: \(result.linkClass.rawValue) \(formattedThroughput) Mbps, \(formattedLatency) ms"
        )
        return result
    }

    /// Returns the non-expired cached benchmark for `droneID`, clearing stale entries after 24 h.
    func cachedBenchmark(for droneID: UUID, now: Date? = nil) async -> DroneThroughputBenchmarkResult? {
        await flushPendingBenchmarkInvalidation(for: droneID)
        let cached = await benchmarkCache.result(for: benchmarkKey(for: droneID), now: now ?? date())
        if cached == nil, benchmarks[droneID] != nil {
            benchmarks.removeValue(forKey: droneID); benchmarkGenerations.removeValue(forKey: droneID)
            supervisors[droneID]?.updateBenchmarkDiagnostics(nil); fleetScheduler.invalidateBenchmark(droneId: droneID)
        }
        return cached
    }

    /// Returns the cached benchmark when fresh, or runs a new probe when missing, expired (>24 h), or invalidated after reconnect.
    func validBenchmarkOrRefresh(
        for droneID: UUID, probeBytes: Int? = nil, chunkBytes: Int? = nil, now: Date? = nil
    ) async throws -> DroneThroughputBenchmarkResult {
        if let cached = await cachedBenchmark(for: droneID, now: now) { return cached }
        return try await runBenchmark(for: droneID, probeBytes: probeBytes, chunkBytes: chunkBytes)
    }

    /// Records an externally measured benchmark into cache, diagnostics, and scheduler.
    func recordBenchmark(_ result: DroneThroughputBenchmarkResult, for droneID: UUID, now: Date? = nil) async throws {
        await flushPendingBenchmarkInvalidation(for: droneID)
        try await storeBenchmarkResult(result, for: droneID, generation: supervisors[droneID]?.currentGeneration ?? 0, now: now ?? date())
    }

    /// Immediately invalidates cached throughput measurements for `droneID` (e.g., on reconnect).
    func invalidateBenchmark(for droneID: UUID) async {
        await benchmarkCache.invalidateOnReconnect(droneId: droneID)
        markBenchmarkInvalidatedOnReconnect(for: droneID)
        await flushPendingBenchmarkInvalidation(for: droneID)
    }

    /// Resolves effective git-bundle compression for `droneID` (§6): `.none` only for non-expired
    /// `.local` links, and `.zstd` for `.tailnet`, `.remote`, unmeasured, or expired links.
    func bundleCompression(
        for droneID: UUID, droneAdvertisedCompression: DroneBundleCompression = .none, now: Date? = nil
    ) async -> DroneBundleCompression {
        await flushPendingBenchmarkInvalidation(for: droneID)
        return await benchmarkCache.bundleCompression(
            for: benchmarkKey(for: droneID), droneAdvertisedCompression: droneAdvertisedCompression, now: now ?? date()
        )
    }

    func formatBenchmarkDoctorOutput(
        for droneID: UUID, droneAdvertisedCompression: DroneBundleCompression? = nil, now: Date? = nil
    ) async -> String? {
        await flushPendingBenchmarkInvalidation(for: droneID)
        guard let cached = await cachedBenchmark(for: droneID, now: now) else { return nil }
        return DroneBenchmarkCache.formatDoctorOutput(for: cached, droneId: droneID.uuidString, droneAdvertisedCompression: droneAdvertisedCompression)
    }

    private func storeBenchmarkResult(_ result: DroneThroughputBenchmarkResult, for droneID: UUID, generation: UInt64, now: Date) async throws {
        try await benchmarkCache.store(result, for: benchmarkKey(for: droneID), now: now)
        let stored = await benchmarkCache.result(for: benchmarkKey(for: droneID), now: now)
        benchmarks[droneID] = stored
        if stored != nil { benchmarkGenerations[droneID] = generation } else { benchmarkGenerations.removeValue(forKey: droneID) }
        supervisors[droneID]?.updateBenchmarkDiagnostics(stored)
        try? fleetScheduler.updateBenchmark(droneId: droneID, result: stored)
    }

    private func recordTransfer(
        bytes: Int, since start: ContinuousClock.Instant, for id: UUID, route: String, generation: UInt64?, duration: Duration? = nil
    ) async {
        guard bytes >= 64 * 1_024, let generation, supervisors[id]?.currentGeneration == generation,
              benchmarkKey(for: id) == route, let rtt = supervisors[id]?.connection?.routeSnapshot?.lastRTTMilliseconds else { return }
        let time = (duration ?? start.duration(to: .now)).components
        let seconds = Double(time.seconds) + Double(time.attoseconds) / 1e18
        guard seconds > 0 else { return }
        let observed = Double(bytes) * 8 / seconds / 1_000_000
        let previous = benchmarks[id]?.throughputMbps ?? 0
        let rate = previous > 0 ? previous * 0.75 + observed * 0.25 : observed
        let now = date()
        let result = DroneThroughputBenchmarkResult(latencyMs: rtt, throughputMbps: rate, measuredAt: now)
        try? await storeBenchmarkResult(result, for: id, generation: generation, now: now)
    }

    private func benchmarkKey(for id: UUID) -> String {
        guard let route = supervisors[id]?.connection?.routeSnapshot else { return id.uuidString }
        return id.uuidString + ":" + route.benchmarkFingerprint
    }

    private func markBenchmarkInvalidatedOnReconnect(for droneID: UUID) {
        benchmarkTasks.removeValue(forKey: droneID)?.task.cancel()
        benchmarkingIDs.remove(droneID)
        invalidationEpochs[droneID, default: 0] &+= 1
        benchmarks.removeValue(forKey: droneID)
        benchmarkGenerations.removeValue(forKey: droneID)
        supervisors[droneID]?.updateBenchmarkDiagnostics(nil)
        fleetScheduler.invalidateBenchmark(droneId: droneID)
        Task { [weak self] in
            await self?.flushPendingBenchmarkInvalidation(for: droneID)
        }
    }

    private func flushPendingBenchmarkInvalidation(for droneID: UUID) async {
        let targetEpoch = invalidationEpochs[droneID] ?? 0
        guard (appliedInvalidationEpochs[droneID] ?? 0) < targetEpoch else { return }
        await benchmarkCache.invalidateOnReconnect(droneId: droneID.uuidString)
        appliedInvalidationEpochs[droneID] = max(appliedInvalidationEpochs[droneID] ?? 0, targetEpoch)
    }
}

// MARK: - §7 Fleet Scheduling, Heartbeat Tracking & Drain Rebalance

extension DroneStore {
    func updateDroneCapabilities(for droneID: UUID, supportedHarnesses: Set<String>? = nil, hasAgentGrant: Bool? = nil) throws {
        if let supportedHarnesses {
            for harness in supportedHarnesses { try DroneToolValidation.validate(harness: harness) }
            nodeHarnesses[droneID] = supportedHarnesses
        }
        if let hasAgentGrant { nodeAgentGrants[droneID] = hasAgentGrant }
        if states[droneID]?.isConnected == true { upsertSchedulerNode(for: droneID, at: date()); drainQueuedWork(now: date()) }
    }

    func scheduleWork(_ request: DroneFleetWorkRequest) throws -> DroneFleetScheduleDecision {
        let now = date(); let decision = try fleetScheduler.schedule(request, now: now)
        queuedWork = fleetScheduler.queuedItems(now: now); return decision
    }

    @discardableResult
    func cancelQueuedWork(requestId: UUID) -> DroneFleetWorkRequest? {
        let cancelled = fleetScheduler.cancelQueued(requestId: requestId)
        queuedWork = fleetScheduler.queuedItems(now: date()); return cancelled
    }

    func rankedFleetNodes() -> [DroneFleetNodeSnapshot] { fleetScheduler.rankedNodes(now: date()) }
    func eligibleIdleNodes(for request: DroneFleetWorkRequest? = nil) -> [DroneFleetNodeSnapshot] { fleetScheduler.eligibleIdleNodes(for: request, now: date()) }

    @discardableResult
    func markDroneDraining(_ droneID: UUID, interruptedRequests: [DroneFleetWorkRequest] = []) throws -> DroneFleetRebalanceResult {
        let now = date(); machineStatuses[droneID] = .draining
        supervisors[droneID]?.applyMachineStatus(.draining, activeJobId: activeJobIDs[droneID])
        let rebalance = try fleetScheduler.rebalanceAfterDrain(drainingDroneId: droneID, interruptedRequests: interruptedRequests, now: now)
        lastDrainRebalance = rebalance; queuedWork = rebalance.stillQueued
        for assignment in rebalance.reassigned { onWorkAssigned?(assignment) }
        return rebalance
    }

    func resumeDrone(_ droneID: UUID) {
        guard states[droneID]?.isConnected == true else { return }
        let now = date(); let nextStatus: DroneMachineStatus = activeJobIDs[droneID] == nil ? .idle : .busy
        machineStatuses[droneID] = nextStatus; supervisors[droneID]?.applyMachineStatus(nextStatus, activeJobId: activeJobIDs[droneID])
        upsertSchedulerNode(for: droneID, at: now)
        if nextStatus == .idle { drainQueuedWork(now: now) }
    }

    private func handleDroneConnected(id: UUID, peer: DroneAuthenticatedPeer, supervisor: DroneWorkerSupervisor, wasDisconnected: Bool = false) {
        let generation = supervisor.currentGeneration; let previousGeneration = connectedGenerations[id]
        if previousGeneration != generation || wasDisconnected {
            connectedGenerations[id] = generation
            if previousGeneration != nil || benchmarkGenerations[id] != generation { markBenchmarkInvalidatedOnReconnect(for: id) }
            applyPeerCapabilityHints(peer.hello.capabilities, for: id)
            machineStatuses[id] = supervisor.machineStatus; activeJobIDs[id] = supervisor.activeJobId
            let now = date(); upsertSchedulerNode(for: id, at: now); drainQueuedWork(now: now)
            portForwards.handleConnected(host: id)
        }
    }

    private func handleDroneDisconnected(id: UUID) {
        eventTasks.removeValue(forKey: id)?.cancel(); portForwards.handleDisconnected(host: id)
        LocalServerCatalog.shared.clearPorts(host: id); markBenchmarkInvalidatedOnReconnect(for: id)
        machineStatuses.removeValue(forKey: id); activeJobIDs.removeValue(forKey: id); cpuSamples.remove(id)
        fleetScheduler.removeNode(droneId: id); queuedWork = fleetScheduler.queuedItems(now: date())
    }

    private func handleMachineHeartbeat(id: UUID, heartbeat: DroneHeartbeatBody, at timestamp: Date) {
        let previousStatus = machineStatuses[id]; let previousJobId = activeJobIDs[id]
        machineStatuses[id] = heartbeat.status; activeJobIDs[id] = heartbeat.activeJobId
        if fleetScheduler.node(for: id) == nil { upsertSchedulerNode(for: id, at: timestamp) }
        try? fleetScheduler.updateHeartbeat(droneId: id, heartbeat: heartbeat, at: timestamp)
        if isRunning { refreshCPU(on: id, minInterval: runningJobs(on: id) > 0 ? .seconds(5) : .seconds(10)) } else if runningJobs(on: id) > 0 { refreshCPU(on: id) }
        if let finishedJobId = previousJobId, heartbeat.activeJobId != finishedJobId || heartbeat.status == .idle,
           let workspaceId = activeWorkspaceByJobID.removeValue(forKey: finishedJobId) {
            Task { [weak self] in _ = try? await self?.recordJobComplete(workspaceId: workspaceId, jobId: finishedJobId) }
        }
        if heartbeat.status == .draining, previousStatus != .draining {
            if let rebalance = try? fleetScheduler.rebalanceAfterDrain(drainingDroneId: id, now: timestamp) {
                lastDrainRebalance = rebalance; queuedWork = rebalance.stillQueued
                for assignment in rebalance.reassigned { onWorkAssigned?(assignment) }
            }
            return
        }
        if heartbeat.status == .idle { drainQueuedWork(now: timestamp) } else { queuedWork = fleetScheduler.queuedItems(now: timestamp) }
    }

    private func upsertSchedulerNode(for id: UUID, at timestamp: Date) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        let activeBenchmark = benchmarks[id].flatMap { $0.isExpired(now: timestamp) ? nil : $0 }
        var snapshot = DroneFleetNodeSnapshot(
            droneId: id, hostname: record.fleetHostname, status: machineStatuses[id] ?? .idle,
            activeJobId: activeJobIDs[id], benchmark: activeBenchmark, lastHeartbeatAt: timestamp,
            supportedHarnesses: nodeHarnesses[id] ?? [], hasAgentGrant: nodeAgentGrants[id] ?? false
        )
        snapshot.telemetry = fleetScheduler.node(for: id)?.telemetry
        snapshot.reservedWorkspaces = fleetScheduler.node(for: id)?.reservedWorkspaces
        try? fleetScheduler.upsertNode(snapshot)
    }

    private func drainQueuedWork(now: Date) {
        let assignments = fleetScheduler.drainAssignableWork(now: now)
        queuedWork = fleetScheduler.queuedItems(now: now)
        for assignment in assignments {
            onWorkAssigned?(assignment)
        }
    }

    private func applyPeerCapabilityHints(_ capabilities: [String], for droneID: UUID) {
        if nodeAgentGrants[droneID] == nil, capabilities.contains("agent.v1") {
            nodeAgentGrants[droneID] = true
        }
        var harnesses = nodeHarnesses[droneID] ?? []
        for capability in capabilities where capability.hasPrefix("harness:") {
            let name = String(capability.dropFirst("harness:".count))
            if (try? DroneToolValidation.validate(harness: name)) != nil {
                harnesses.insert(name)
            }
        }
        if !harnesses.isEmpty {
            nodeHarnesses[droneID] = harnesses
        }
    }
}

// MARK: - §8 Harvest Fetch

extension DroneStore {
    func registerHarvestArtifact(_ artifact: DroneHarvestArtifact, from droneID: UUID) throws {
        try DroneToolValidation.validate(harvestArtifact: artifact)
        guard harvestOrigins[artifact.jobId] == nil || harvestOrigins[artifact.jobId] == droneID else { throw DroneFleetOffloadError.invalidHarvestArtifact }
        harvestOrigins[artifact.jobId] = droneID
        if availableHarvests[artifact.jobId] == nil {
            harvestInsertionOrder.append(artifact.jobId)
            while harvestInsertionOrder.count > Self.maxAvailableHarvests {
                let evicted = harvestInsertionOrder.removeFirst()
                availableHarvests.removeValue(forKey: evicted)
                harvestOrigins.removeValue(forKey: evicted)
            }
        }
        availableHarvests[artifact.jobId] = artifact
        onHarvestAvailable?(droneID, artifact)
    }

    /// Fetches a completed job's staged harvest `.tar` archive via chunked `toolRead` BEFORE the
    /// next `toolSync` wipes the drone workspace (§8), verifying exact byte count and SHA-256.
    func fetchHarvestArchive(
        _ artifact: DroneHarvestArtifact,
        from droneID: UUID,
        lease: DroneToolLease,
        to destinationURL: URL? = nil,
        chunkBytes: Int = DroneLimits.maxToolReadBytes,
        maxArchiveBytes: Int = DroneLimits.maxHarvestArchiveBytes,
        toolTransport: (any DroneToolTransport)? = nil
    ) async throws -> DroneFetchedHarvest {
        do {
            try DroneToolValidation.validate(harvestArtifact: artifact)
        } catch {
            throw DroneFleetOffloadError.invalidHarvestArtifact
        }
        let effectiveMaxBytes = min(max(1, maxArchiveBytes), DroneLimits.maxHarvestArchiveBytes)
        let effectiveChunkBytes = min(max(1, chunkBytes), DroneLimits.maxToolReadBytes)
        guard artifact.byteCount <= effectiveMaxBytes else {
            throw DroneFleetOffloadError.harvestArchiveTooLarge(bytes: artifact.byteCount, limit: effectiveMaxBytes)
        }
        if let destinationURL, !destinationURL.isFileURL { throw DroneFleetOffloadError.invalidHarvestArtifact }
        guard let resolvedTransport = toolTransport ?? self.toolTransport(for: droneID) else {
            throw DroneFleetOffloadError.droneNotConnected(droneID)
        }

        let toolClient = try DroneToolClient(transport: resolvedTransport, lease: lease, now: date().timeIntervalSince1970)
        let transferStart = ContinuousClock.now
        let route = benchmarkKey(for: droneID)
        let generation = supervisors[droneID]?.currentGeneration
        let result = try await DroneTransferCenter.shared.track(
            id: .init(droneID: droneID), kind: .harvest, root: destinationURL?.deletingLastPathComponent().path ?? artifact.workspaceId, total: artifact.byteCount
        ) { update in
            try await DroneHarvestDownload.receive(artifact, client: toolClient, chunkBytes: effectiveChunkBytes, destination: destinationURL, onProgress: update)
        }
        await recordTransfer(bytes: result.data.count, since: transferStart, for: droneID, route: route,
                             generation: generation, duration: transferStart.duration(to: .now))
        dismissHarvest(artifact, from: droneID)
        supervisors[droneID]?.recordDiagnostic("harvest fetched: \(artifact.jobId) (\(result.data.count) bytes)", category: .transfer)
        return DroneFetchedHarvest(
            droneID: droneID, artifact: artifact, archiveData: result.data, sha256: result.digest, savedURL: result.destination
        )
    }

    func dismissHarvest(_ artifact: DroneHarvestArtifact, from droneID: UUID) {
        guard harvestOrigins[artifact.jobId] == droneID, availableHarvests[artifact.jobId] == artifact else { return }
        availableHarvests.removeValue(forKey: artifact.jobId)
        harvestOrigins.removeValue(forKey: artifact.jobId)
        harvestInsertionOrder.removeAll { $0 == artifact.jobId }
    }

    private func clearUnharvestedArtifacts(forWorkspace workspaceId: String) {
        let staleJobIDs = availableHarvests.values
            .filter { $0.workspaceId == workspaceId }
            .map(\.jobId)
        for jobId in staleJobIDs {
            availableHarvests.removeValue(forKey: jobId)
            harvestOrigins.removeValue(forKey: jobId)
        }
        if !staleJobIDs.isEmpty {
            let staleSet = Set(staleJobIDs)
            harvestInsertionOrder.removeAll { staleSet.contains($0) }
        }
    }
}

// MARK: - §9 Atomic Worktree Registry (`worktrees.json`)

extension DroneStore {
    @discardableResult
    func recoverWorktrees() async -> [String: DroneWorktreeRecord] {
        do { return try await loadWorktreeRecoveryMap() } catch {
            worktreeRecoveryError = "Worktree recovery map could not be loaded."
            return worktreeRecords
        }
    }

    @discardableResult
    func loadWorktreeRecoveryMap() async throws -> [String: DroneWorktreeRecord] {
        let recovered = try await worktreeRegistry.loadRecoveryMap()
        worktreeRecords = recovered; worktreeRecoveryError = nil; activeWorkspaceByJobID.removeAll()
        for record in recovered.values { for activeJobId in record.jobs { activeWorkspaceByJobID[activeJobId] = record.workspaceId } }
        return recovered
    }

    @discardableResult
    func recordJobComplete(workspaceId: String, jobId: String? = nil) async throws -> DroneWorktreeRecord {
        let updated = try await worktreeRegistry.recordJobComplete(workspaceId: workspaceId, jobId: jobId)
        worktreeRecords[workspaceId] = updated
        if let jobId { activeWorkspaceByJobID.removeValue(forKey: jobId) }
        return updated
    }

    @discardableResult
    func removeWorktree(workspaceId: String) async throws -> Bool {
        let removed = try await worktreeRegistry.removeWorktree(workspaceId: workspaceId)
        if let old = worktreeRecords.removeValue(forKey: workspaceId), let jobId = old.activeJobId {
            activeWorkspaceByJobID.removeValue(forKey: jobId)
        }
        return removed
    }

}
