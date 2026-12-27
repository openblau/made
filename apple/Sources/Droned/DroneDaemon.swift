import Darwin
import Foundation

final class DroneDaemon {
    private let paths: DronePaths
    private let log: DroneLog
    private let machineGate: DroneMachineStateGate
    private let secretStore: DroneKeychainSecretStore
    let eventBus: DroneEventBus
    private var controlServer: DroneControlServer?
    private var signalSources: [DispatchSourceSignal] = []
    private let workerService: DroneWorkerService?
    private var isStopping = false

    init(paths: DronePaths = DronePaths(), workerService suppliedService: DroneWorkerService? = nil) throws {
        self.paths = paths
        log = DroneLog(paths: paths)
        try paths.prepareWorkerDirectories()
        try paths.validateResolvedSocketPath()
        if let suppliedService {
            workerService = suppliedService
            machineGate = suppliedService.machineGate
            secretStore = suppliedService.secretStore
            eventBus = suppliedService.eventBus
        } else {
            let gate = (try? DroneMachineStateGate.restore(persistenceURL: paths.machineStateFile))
                ?? DroneMachineStateGate(persistenceURL: paths.machineStateFile)
            let store = DroneKeychainSecretStore(paths: paths)
            let bus = DroneEventBus()
            machineGate = gate
            secretStore = store
            eventBus = bus
            if let workspace = paths.workspace {
                workerService = try DroneWorkerService(
                    workspace: workspace,
                    stateDirectory: paths.state.appendingPathComponent("execution", isDirectory: true),
                    permissions: Self.permissionsFromEnvironment(),
                    onAudit: log.record,
                    paths: paths,
                    machineGate: gate,
                    secretStore: store,
                    eventBus: bus
                )
            } else {
                workerService = nil
            }
        }
    }

    var boundControlSocketURL: URL {
        controlServer?.boundSocketURL ?? paths.resolvedControlSocket
    }

    func run() throws {
        // Handlers first: the control socket tells supervisors the daemon is
        // up, so a SIGTERM sent right after it appears must reach shutDown()
        // instead of the default action killing the process.
        installSignalHandlers()
        try startControlListener()
        if let workerService {
            let identity = DroneMachineIdentity.current(configuredName: paths.displayName)
            let bonjourID = try bonjourInstanceID(identity: identity)
            let fleetTag = DroneTrustedControllerStore(paths: paths).primaryFleetTag()
            let portPlan = Self.resolveListenPort(configuredPort: paths.listenPort)
            if portPlan.fellBackFromDefault {
                log.record("listener.default_port_\(DroneTransportDefaults.defaultListenPort)_occupied.fallback_ephemeral")
            }
            let bonjourMetadata = DroneBonjourMetadata(
                displayName: identity.displayName,
                hostName: identity.hostName,
                hardwareModel: identity.hardwareModel,
                processor: identity.processor,
                fleetTag: fleetTag,
                boundPort: portPlan.port > 0 ? portPlan.port : nil
            )
            Task {
                await workerService.start(
                    port: portPlan.port,
                    bonjourInstanceID: bonjourID,
                    bonjourMetadata: bonjourMetadata
                )
            }
        }
        Task.detached(priority: .utility) { [log] in
            for warning in Self.startupMTUWarnings() {
                log.record(warning.warningLogEvent)
            }
        }
        log.record("daemon.started")
        CFRunLoopRun()
    }

    static func resolveListenPort(
        configuredPort: UInt16?,
        defaultPort: UInt16 = DroneTransportDefaults.defaultListenPort,
        isPortAvailable: (UInt16) -> Bool = DroneTransportPolicy.canBindTCPPort
    ) -> (port: UInt16, fellBackFromDefault: Bool) {
        DroneTransportPolicy.resolveListenPort(
            configuredPort: configuredPort,
            defaultPort: defaultPort,
            isPortAvailable: isPortAvailable
        )
    }

    static func startupMTUWarnings(
        samples: [DroneInterfaceMTUSample] = DroneInterfaceMTUInspector.activeLANAndTunnelInterfaces()
    ) -> [DroneInterfaceMTUSample] {
        DroneInterfaceMTUInspector.lowMTUWarnings(from: samples)
    }

    func startControlListener() throws {
        let router = DroneControlV2Router(
            paths: paths,
            log: log,
            machineGate: machineGate,
            secretStore: secretStore,
            eventBus: eventBus,
            workerService: workerService
        )
        let server = DroneControlServer(
            paths: paths,
            v1Handler: { [workerService, paths, log, machineGate, secretStore] request in
                try await Self.handleV1Request(
                    request,
                    workerService: workerService,
                    paths: paths,
                    log: log,
                    machineGate: machineGate,
                    secretStore: secretStore
                )
            },
            v2Handler: { request, writer in
                await router.handle(request, writer: writer)
            },
            onAudit: log.record
        )
        try server.start()
        controlServer = server
    }

    private func installSignalHandlers() {
        for signalNumber in [SIGTERM, SIGINT] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { [weak self] in self?.shutDown() }
            source.resume()
            signalSources.append(source)
        }
    }

    private static func handleV1Request(
        _ request: DroneControlRequest,
        workerService: DroneWorkerService?,
        paths: DronePaths,
        log: DroneLog,
        machineGate: DroneMachineStateGate,
        secretStore: DroneKeychainSecretStore
    ) async throws -> DroneControlResponse {
        var lease: DroneControlToolLease?
        var revokedSecretCount: Int?
        var benchmarkSummary: DroneControlBenchmarkSummary?
        var includeSecretReferences = false
        switch request.command {
        case "status", "controllers": break
        case "drain":
            if let workerService {
                _ = await workerService.drain()
            } else {
                _ = machineGate.drain()
                log.record("machine.draining")
            }
        case "resume":
            if let workerService {
                _ = await workerService.resume()
            } else {
                _ = machineGate.resume()
                log.record("machine.resumed")
            }
        case "bench":
            guard let workerService else { throw DroneWorkerError.invalidResponse }
            benchmarkSummary = try await workerService.runLocalBenchmark(bytes: request.benchBytes)
        case "secrets-list":
            includeSecretReferences = true
        case "secrets-register":
            guard let secretName = request.secretName else { throw DroneWorkerError.invalidArguments }
            _ = try secretStore.registerSecretReference(name: secretName)
            log.record("secrets.registered")
            includeSecretReferences = true
        case "secrets-remove":
            guard let secretName = request.secretName else { throw DroneWorkerError.invalidArguments }
            try await secretStore.deleteSecretAsync(name: secretName)
            log.record("secrets.removed")
            includeSecretReferences = true
        case "secrets-verify":
            if let secretName = request.secretName {
                _ = try await secretStore.verifySecretAsync(name: secretName)
            } else {
                _ = try await secretStore.verifyAllSecretsAsync()
            }
            log.record("secrets.verified")
            includeSecretReferences = true
        case "secrets-revoke":
            if let secretName = request.secretName {
                try await secretStore.deleteSecretAsync(name: secretName)
            } else {
                _ = try await secretStore.revokeAllSecretsAsync()
            }
            log.record("secrets.revoked")
            includeSecretReferences = true
        case "approve":
            guard let requestID = request.requestID, let workerService else {
                throw DroneWorkerError.invalidResponse
            }
            if let names = request.permissions {
                try await workerService.approvePairing(
                    requestID: requestID,
                    initialGrants: Self.permissions(from: names)
                )
            } else {
                await workerService.resolvePairing(requestID: requestID, approved: true)
            }
        case "reject":
            guard let requestID = request.requestID, let workerService else {
                throw DroneWorkerError.invalidResponse
            }
            await workerService.resolvePairing(requestID: requestID, approved: false)
        case "grant", "revoke-grants", "grant-tools", "revoke":
            guard let workerService else { throw DroneWorkerError.invalidResponse }
            let result = try await workerService.ownerControl(request)
            lease = result.toolLease
            revokedSecretCount = result.revokedSecretCount
        case "reload-trusted":
            if let workerService {
                let identity = DroneMachineIdentity.current(configuredName: paths.displayName)
                try await workerService.reloadTrustedControllers(
                    displayName: identity.displayName,
                    hostName: identity.hostName,
                    hardwareModel: identity.hardwareModel,
                    processor: identity.processor
                )
            }
        default: throw DroneWorkerError.invalidResponse
        }

        let health = await workerService?.healthSnapshot(allowCachedProbe: request.command == "controllers")
        var status = DroneControlResponse(paths: paths, workerHealth: health)
        status.toolLease = lease
        status.revokedSecretCount = revokedSecretCount
        let machineSnapshot = await workerService?.machineStateSnapshot() ?? machineGate.snapshot()
        status.machineStatus = machineSnapshot.status
        status.drainRequested = machineSnapshot.drainRequested
        status.activeJobId = machineSnapshot.activeJobId
        if let workerService {
            status.approvals = await workerService.approvalSummaries()
            status.listeningPort = await workerService.listeningPort
            if request.command == "controllers" {
                status.controllers = await workerService.connectedControllerIDs()
                status.pairingProgress = await workerService.pairingProgress()
                status.activity = await workerService.activitySummary()
            }
            if request.command == "status" {
                let synced = await workerService.syncedWorkspaceSummaries()
                if !synced.isEmpty { status.syncedWorkspaces = synced }
            }
            if let benchmarkSummary {
                status.benchmarkSummary = benchmarkSummary
            } else if request.command != "controllers" {
                status.benchmarkSummary = await workerService.benchmarkSummary()
            }
        }
        if request.command != "controllers",
           let bootstrapRecord = try? DroneBootstrapRecord.load(from: paths.bootstrapManifest) {
            status.bootstrapState = bootstrapRecord.controlBootstrapState(
                brewfileCheckPassed: bootstrapRecord.isBootstrapped
            )
        }
        if request.command != "controllers", let references = try? secretStore.listSecretReferenceMetadata() {
            status.secretReferenceCount = references.count
            if includeSecretReferences {
                status.secretReferences = references
            }
        }
        return status
    }

    private func bonjourInstanceID(identity: DroneMachineIdentity) throws -> String {
        let url = paths.configuration.appendingPathComponent("bonjour-id")
        if let data = try? DroneFileSystem.readPrivateRegularFile(at: url, maxBytes: 128, requirePrivateMode: false),
           let identifier = String(data: data, encoding: .utf8),
           (16 ... 64).contains(identifier.utf8.count) {
            return identifier
        }
        let identifier = DroneMachineIdentity.makeBonjourInstanceID(
            configuredName: paths.displayName,
            hostName: identity.hostName,
            fallbackName: identity.displayName
        )
        try DroneFileSystem.writeAtomically(Data(identifier.utf8), to: url, mode: 0o600)
        return identifier
    }

    private static func permissionsFromEnvironment() -> DroneControllerPermissions {
        let raw = (ProcessInfo.processInfo.environment["BLAU_DRONE_PERMISSIONS"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if raw == "all" { return .all }
        let names = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return permissions(from: names)
    }

    private static func permissions(from names: [String]) -> DroneControllerPermissions {
        var permissions: DroneControllerPermissions = []
        if names.contains("terminal") { permissions.insert(.terminal) }
        if names.contains("jobs") { permissions.insert(.jobs) }
        if names.contains("files") { permissions.insert(.files) }
        if names.contains("git") { permissions.insert(.git) }
        if names.contains("agent") { permissions.insert(.agent) }
        return permissions
    }

    func stopControlListener() {
        controlServer?.stop()
        controlServer = nil
        paths.removeControlSockets()
    }

    private func shutDown() {
        guard !isStopping else { return }
        isStopping = true
        log.record("daemon.stopping")
        stopControlListener()
        signalSources.forEach { $0.cancel() }
        signalSources.removeAll()
        Task { [workerService, eventBus] in
            await eventBus.stopAll()
            await workerService?.stop()
            RunLoop.main.perform {
                CFRunLoopStop(CFRunLoopGetMain())
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
}
