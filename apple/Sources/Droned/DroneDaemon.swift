import Darwin
import Foundation

#if !DRONE_PROOF
@main
enum DroneDaemonMain {
    static func main() {
        umask(0o077)
        if CommandLine.arguments.dropFirst().first == "--version" {
            print(DroneVersion.report)
            return
        }
        guard CommandLine.arguments.count == 1 else {
            FileHandle.standardError.write(Data("usage: droned [--version]\n".utf8))
            exit(64)
        }
        do {
            let daemon = try DroneDaemon()
            try daemon.run()
        } catch {
            FileHandle.standardError.write(Data("droned: startup failed\n".utf8))
            exit(1)
        }
    }
}

#endif

final class DroneDaemon {
    private let paths: DronePaths
    private let log: DroneLog
    private let machineGate: DroneMachineStateGate
    private let secretStore: DroneKeychainSecretStore
    private var listener: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var signalSources: [DispatchSourceSignal] = []
    private let workerService: DroneWorkerService?
    private var isStopping = false

    init(paths: DronePaths = DronePaths(), workerService suppliedService: DroneWorkerService? = nil) throws {
        self.paths = paths
        log = DroneLog(paths: paths)
        try paths.prepareWorkerDirectories()
        try paths.validateSocketPath()
        if let suppliedService {
            workerService = suppliedService
            machineGate = suppliedService.machineGate
            secretStore = suppliedService.secretStore
        } else {
            let gate = (try? DroneMachineStateGate.restore(persistenceURL: paths.machineStateFile))
                ?? DroneMachineStateGate(persistenceURL: paths.machineStateFile)
            let store = DroneKeychainSecretStore(paths: paths)
            machineGate = gate
            secretStore = store
            if let workspace = paths.workspace {
                workerService = try DroneWorkerService(
                    workspace: workspace,
                    stateDirectory: paths.state.appendingPathComponent("execution", isDirectory: true),
                    permissions: Self.permissionsFromEnvironment(),
                    onAudit: log.record,
                    paths: paths,
                    machineGate: gate,
                    secretStore: store
                )
            } else {
                workerService = nil
            }
        }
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
        if FileManager.default.fileExists(atPath: paths.controlSocket.path) {
            var info = stat()
            guard lstat(paths.controlSocket.path, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFSOCK,
                  info.st_uid == getuid()
            else { throw DroneWorkerError.unsafeFile }
            try FileManager.default.removeItem(at: paths.controlSocket)
        }

        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw DroneWorkerError.operationFailed }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        var address = try DroneUnixSocket.address(for: paths.controlSocket)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(listener, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(paths.controlSocket.path, 0o600) == 0, listen(listener, 4) == 0 else {
            throw DroneWorkerError.operationFailed
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        source.setEventHandler { [weak self] in self?.acceptConnection() }
        source.setCancelHandler { [listener] in _ = Darwin.close(listener) }
        acceptSource = source
        source.resume()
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

    private func acceptConnection() {
        var address = sockaddr_un()
        var length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let client = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                accept(listener, socketAddress, &length)
            }
        }
        guard client >= 0 else { return }
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        // Closing the menu while a refresh is in flight must never kill the worker.
        var noSignal: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var uid = uid_t()
        var gid = gid_t()
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
            _ = Darwin.close(client)
            return
        }

        Task { [workerService, paths, log, machineGate, secretStore] in
            defer { _ = Darwin.close(client) }
            do {
                let data = try DroneUnixSocket.readLine(from: client, maximum: DroneControlCodec.maximumBytes)
                let request = try JSONDecoder().decode(DroneControlRequest.self, from: data)
                try request.validate()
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
                        status.security = await workerService.securityStatus()
                    }
                    if request.command == "status" {
                        status.security = await workerService.securityStatus()
                        let synced = await workerService.syncedWorkspaceSummaries()
                        if !synced.isEmpty { status.syncedWorkspaces = synced }
                    }
                    if let benchmarkSummary {
                        status.benchmarkSummary = benchmarkSummary
                    } else if request.command != "controllers" {
                        status.benchmarkSummary = await workerService.benchmarkSummary()
                    }
                } else if request.command == "status" {
                    status.security = DroneControlSecurityStatus.hostBaseline()
                }
                if request.command != "controllers", let bootstrapRecord = try? DroneBootstrapRecord.load(from: paths.bootstrapManifest) {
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
                var response = try DroneControlCodec.encode(status)
                response.append(0x0A)
                try DroneUnixSocket.writeAll(response, to: client)
            } catch {
                log.record("control.request.rejected")
            }
        }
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
        acceptSource?.cancel()
        acceptSource = nil
        try? FileManager.default.removeItem(at: paths.controlSocket)
    }

    private func shutDown() {
        guard !isStopping else { return }
        isStopping = true
        log.record("daemon.stopping")
        stopControlListener()
        signalSources.forEach { $0.cancel() }
        signalSources.removeAll()
        try? FileManager.default.removeItem(at: paths.controlSocket)
        Task { [workerService] in
            await workerService?.stop()
            RunLoop.main.perform {
                CFRunLoopStop(CFRunLoopGetMain())
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
}
