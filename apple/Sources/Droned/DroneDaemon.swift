import Darwin
import Foundation

#if !DRONE_PROOF
@main
enum DroneDaemonMain {
    static func main() {
        umask(0o077)
        if CommandLine.arguments.dropFirst().first == "--agent-prompt-stdin" {
            DronePromptInput.execWithInput(Array(CommandLine.arguments.dropFirst(2)))
        }
        // A peer may close during any response, including a queued launchd handoff.
        // Child process launchers reset signal dispositions before exec.
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.dropFirst().first == "--version" {
            print(DroneVersion.report)
            return
        }
        let options = Array(CommandLine.arguments.dropFirst())
        if options.count == 2, options[0] == "--resume-bootstrap" { DroneResumeBootstrap.run(options[1]) }
        guard options.isEmpty || options == ["--restore=false"] else {
            FileHandle.standardError.write(Data("usage: droned [--version | --restore=false]\n".utf8))
            exit(64)
        }
        do {
            let paths = DronePaths()
            try paths.prepareWorkerDirectories()
            try DroneFileSystem.withFileLock(at: paths.daemonLock) {
                let requested = try paths.consumeNoRestoreRequest()
                let daemon = try DroneDaemon(paths: paths, restore: options.isEmpty && !requested)
                try daemon.run()
                if daemon.relaunchRequested { throw DroneRelaunch.requested }
            }
        } catch DroneRelaunch.requested { exit(75) } catch {
            FileHandle.standardError.write(Data("droned: startup failed\n".utf8))
            exit(1)
        }
    }
}

#endif

private enum DroneRelaunch: Error { case requested }

final class DroneDaemon {
    private(set) var relaunchRequested = false
    private var socketActivated = false
    private let paths: DronePaths
    private let reloader: DroneConfigurationReloader
    private let temporaryExecution: URL?
    private let log: DroneLog
    private let machineGate: DroneMachineStateGate
    private let secretStore: DroneKeychainSecretStore
    private var listener: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var signalSources: [DispatchSourceSignal] = []
    private let workerService: DroneWorkerService?
    private var isStopping = false

    init(paths fallback: DronePaths = DronePaths(), restore: Bool = true, workerService suppliedService: DroneWorkerService? = nil) throws {
        let paths = try DroneWorkerConfiguration.load(from: fallback)?.applying(to: fallback) ?? fallback
        self.paths = paths
        log = DroneLog(paths: paths)
        try paths.prepareWorkerDirectories()
        try paths.validateSocketPath()
        temporaryExecution = restore ? nil : paths.runtime.appendingPathComponent("safe-" + UUID().uuidString, isDirectory: true)
        if let temporaryExecution { try DroneFileSystem.ensurePrivateDirectory(temporaryExecution) }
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
                    recoveryDirectory: temporaryExecution,
                    permissions: Self.ceiling(paths.permissionsPolicy),
                    onAudit: log.record,
                    paths: paths,
                    machineGate: gate,
                    secretStore: store
                )
            } else {
                workerService = nil
            }
        }
        eventBus = workerService?.eventBus ?? DroneEventBus()
        reloader = DroneConfigurationReloader(fallback: fallback, worker: workerService, events: eventBus)
    }

    func run() throws {
        // Handlers first: the control socket tells supervisors the daemon is
        // up, so a SIGTERM sent right after it appears must reach shutDown()
        // instead of the default action killing the process.
        defer { if let temporaryExecution { try? FileManager.default.removeItem(at: temporaryExecution) } }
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

    private let eventBus: DroneEventBus

    func startControlListener() throws {
        if ProcessInfo.processInfo.environment["BLAU_DRONE_SOCKET_ACTIVATION"] == "1" {
            listener = try Self.activateControlSocket(paths: paths)
            socketActivated = true
        } else {
            try bindControlSocket()
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        source.setEventHandler { [weak self] in self?.acceptConnection() }
        source.setCancelHandler { [listener] in _ = Darwin.close(listener) }
        acceptSource = source
        source.resume()
    }

    private static func activateControlSocket(paths: DronePaths) throws -> Int32 {
        return try withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Int32>.self, capacity: 1) { storage in
            var count = 0
            guard let slots = storage.baseAddress, launch_activate_socket("DroneControl", slots, &count) == 0 else { throw DroneWorkerError.launchdUnavailable }
            let descriptors = storage[0]
            defer { free(descriptors) }
            guard count == 1 else {
                for i in 0..<count { _ = Darwin.close(descriptors[i]) }
                throw DroneWorkerError.invalidInstallation
            }
            let fd = descriptors[0]
            var info = stat()
            guard lstat(paths.controlSocket.path, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFSOCK,
                  info.st_mode & 0o077 == 0, listen(fd, 64) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                _ = Darwin.close(fd)
                throw DroneWorkerError.unsafeFile
            }
            return fd
        }
    }

    private func bindControlSocket() throws {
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
        guard bound == 0, chmod(paths.controlSocket.path, 0o600) == 0, listen(listener, 64) == 0 else {
            throw DroneWorkerError.operationFailed
        }
    }

    private func installSignalHandlers() {
        signal(SIGHUP, SIG_IGN)
        let reload = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
        reload.setEventHandler { [reloader, log] in
            Task {
                do { try await reloader.reload() } catch { log.record("config_incomplete") }
            }
        }
        reload.resume()
        signalSources.append(reload)
        for signalNumber in [SIGTERM, SIGINT, SIGUSR1] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { [weak self] in
                self?.relaunchRequested = signalNumber == SIGUSR1
                self?.shutDown()
            }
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

        var peerPID: pid_t = 0, peerSize = socklen_t(MemoryLayout<pid_t>.size)
        let peer = getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &peerSize) == 0 ? DronePortDiscovery.identify(peerPID) : nil
        guard let channel = try? DroneControlChannel(client) else { _ = Darwin.close(client); return }
        Task { [workerService, paths, log, machineGate, secretStore, eventBus, reloader, socketActivated] in
            defer { channel.stop() }
            var requestID: DroneJSON?
            do {
                let data = try await channel.readRequest()
                let value = try JSONDecoder().decode(DroneJSON.self, from: data)
                let request: DroneControlRequest
                if value.fields?["version"] == .integer(2) {
                    requestID = value.fields?["id"] ?? .null
                    let call = try DroneControlV2.request(value)
                    if let result = try DroneControlSchemaRegistry.describe(call.method, params: call.params) {
                        try await channel.writeFrame(DroneControlV2.response(id: call.id, result: result, seq: eventBus.seq, revision: eventBus.revision))
                        return
                    }
                    if call.method == "terminal.capture" {
                        guard let workerService else { throw DroneWorkerError.notInstalled }
                        try await Self.captureTerminal(channel, params: call.params, id: call.id, worker: workerService, bus: eventBus)
                        return
                    }
                    if let jobResult = try await Self.localJobCall(call.method, params: call.params, id: call.id, worker: workerService, channel: channel, peer: peer) {
                        try await channel.writeFrame(DroneControlV2.response(id: call.id, result: jobResult, seq: eventBus.seq, revision: eventBus.revision))
                        return
                    }
                    if call.method == "events.subscribe" {
                        try await Self.streamEvents(channel, id: call.id, params: call.params, bus: eventBus)
                        return
                    }
                    let commands = ["machine.status": "status", "machine.drain": "drain", "machine.resume": "resume", "controller.list": "controllers", "config.reload": "reload-config"]
                    guard let command = commands[call.method] else { throw DroneWorkerError.invalidArguments }
                    request = DroneControlRequest(command: command)
                } else {
                    guard data.count <= DroneControlCodec.maximumBytes else { throw DroneWorkerError.invalidArguments }
                    request = try JSONDecoder().decode(DroneControlRequest.self, from: data)
                }
                try request.validate()
                var lease: DroneControlToolLease?
                var revokedSecretCount: Int?
                var benchmarkSummary: DroneControlBenchmarkSummary?
                var includeSecretReferences = false
                switch request.command {
                case "status", "controllers": break
                case "restart-hint": try await workerService?.announceRestart()
                case "drain", "drain-stop":
                    if let workerService {
                        _ = await workerService.drain(forStop: request.command == "drain-stop")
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
                case "reload-config": try await reloader.reload()
                case "reload-trusted":
                    try await Self.reloadTrusted(workerService, paths: paths)
                default: throw DroneWorkerError.invalidResponse
                }
                let health = await workerService?.healthSnapshot(allowCachedProbe: request.command == "controllers")
                var status = DroneControlResponse(paths: paths, workerHealth: health)
                status.socketActivated = socketActivated
                status.toolLease = lease
                status.revokedSecretCount = revokedSecretCount
                let machineSnapshot = await workerService?.machineStateSnapshot() ?? machineGate.snapshot()
                status.machineStatus = machineSnapshot.status
                status.drainRequested = machineSnapshot.drainRequested
                status.activeJobId = machineSnapshot.activeJobId
                if let workerService {
                    status.approvals = await workerService.approvalSummaries()
                    status.listeningPort = await workerService.listeningPort
                    if request.command == "status" || request.command == "controllers" {
                        status.controllerTransports = await workerService.activeTransportSummaries()
                    }
                    if request.command == "controllers" {
                        status.controllers = await workerService.connectedControllerIDs()
                        status.pairingProgress = await workerService.pairingProgress()
                        status.activity = await workerService.activitySummary()
                        let telemetry = await workerService.telemetry
                        status.cpuFraction = telemetry?.cpuFraction
                        status.memoryFraction = telemetry?.memoryFraction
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
                if request.command != "controllers" {
                    Self.addBootstrapAndSecretStatus(to: &status, paths: paths, secretStore: secretStore, includeReferences: includeSecretReferences)
                }
                await Self.publishControlChange(request, bus: eventBus)
                if let requestID {
                    let result = try DroneJSON.from(status)
                    try await channel.writeFrame(DroneControlV2.response(id: requestID, result: result, seq: eventBus.seq, revision: eventBus.revision))
                } else { try await channel.writeFrame(DroneControlCodec.encode(status)) }
            } catch {
                log.record("control.request.rejected")
                if requestID != nil || error is DroneControlErrorEnvelope {
                    let failure = error as? DroneControlErrorEnvelope ?? DroneControlErrorEnvelope(code: "request_failed", message: "The worker rejected the request")
                    if let body = try? DroneJSON.from(failure) {
                        try? await channel.writeFrame(DroneControlV2.response(id: requestID ?? .null, result: body, seq: eventBus.seq, revision: eventBus.revision, failed: true))
                    }
                }
            }
        }
    }

    private static func addBootstrapAndSecretStatus(to status: inout DroneControlResponse, paths: DronePaths,
                                                    secretStore: DroneKeychainSecretStore, includeReferences: Bool) {
        if let record = try? DroneBootstrapRecord.load(from: paths.bootstrapManifest) {
            status.bootstrapState = record.controlBootstrapState(brewfileCheckPassed: record.isBootstrapped)
        }
        if let references = try? secretStore.listSecretReferenceMetadata() {
            status.secretReferenceCount = references.count
            if includeReferences { status.secretReferences = references }
        }
    }

    private static func reloadTrusted(_ workerService: DroneWorkerService?, paths: DronePaths) async throws {
        if let workerService {
            let identity = DroneMachineIdentity.current(configuredName: paths.displayName)
            try await workerService.reloadTrustedControllers(
                displayName: identity.displayName,
                hostName: identity.hostName,
                hardwareModel: identity.hardwareModel,
                processor: identity.processor
            )
        }
    }

    private static func localJobCall(_ method: String, params: [String: DroneJSON], id: DroneJSON, worker: DroneWorkerService?, channel: DroneControlChannel, peer: DronePortDiscovery.ProcessIdentity?) async throws -> DroneJSON? {
        guard ["browser.open", "ports", "resume.records", "config.check", "terminal.send", "job.run", "job.wait", "target.resolve", "target.list", "target.describe", "target.label"].contains(method) else { return nil }
        guard let worker else { throw DroneControlErrorEnvelope(code: "execution_disabled", message: "The worker has no execution workspace") }
        if method == "resume.records" || method == "config.check" {
            guard let resume = worker.resumeStore else { throw DroneControlErrorEnvelope(code: "config_incomplete", message: "Resume storage is unavailable") }
            if method == "config.check" { return try await resume.configCheck() }
            return await resume.diagnostics()
        }
        if method == "browser.open" {
            guard let peer, let target = params["target"]?.text, let text = params["url"]?.text else { throw DroneWorkerError.invalidArguments }
            try await worker.openControllerURL(text, target: target, caller: peer)
            return .bool(true)
        }
        if method == "ports" {
            guard let selector = params["target"]?.text else { throw DroneWorkerError.invalidArguments }
            let target = try await worker.localTarget(selector)
            guard target.kind == .term || target.kind == .job || target.kind == .pipe else { throw DroneWorkerError.invalidArguments }
            return try .from(await worker.discoveredPorts(session: .init(rawValue: target.uuid), owner: DroneWorkerService.localJobOwner))
        }
        if method == "terminal.send" { return try await worker.sendLocalTerminal(params: params) }
        if method == "job.run" {
            let key: String
            if case .integer(let n) = id { key = "local-integer-" + String(n) } else { key = "local-string-" + (id.text ?? "") }
            return try await worker.runLocalJob(params: params, operationID: key)
        }
        if method == "target.list" { return try .from(await worker.localTargets.map { ["id": $0.id, "label": $0.label ?? ""] }) }
        if method == "target.resolve", case .array(let selectors) = params["targets"] {
            guard params["target"] == nil, !selectors.isEmpty, selectors.count <= 256,
                  selectors.allSatisfy({ $0.text != nil }) else { throw DroneWorkerError.invalidArguments }
            let targets = try DroneTargetResolution.resolve(selectors.compactMap(\.text), among: await worker.localTargets)
            return .array(targets.map { .string($0.id) })
        }
        guard let target = params["target"]?.text else { throw DroneWorkerError.invalidArguments }
        if method == "target.describe" {
            let match = try await worker.localTarget(target)
            return .object(["id": .string(match.id), "kind": .string(match.kind.rawValue), "label": match.label.map(DroneJSON.string) ?? .null])
        }
        if method == "target.label" {
            guard let label = params["label"]?.text else { throw DroneWorkerError.invalidArguments }
            return .string(try await worker.labelTarget(target, label: label).id)
        }
        if method == "job.wait" {
            let wait = Task { try await worker.waitLocalJob(selector: target) }
            channel.onDisconnect { wait.cancel() }
            return try await wait.value
        }
        return .string(try await worker.localTarget(target).id)
    }

    private static func publishControlChange(_ request: DroneControlRequest, bus eventBus: DroneEventBus) async {
        if request.command != "reload-config" && request.command != "status" && request.command != "controllers" && request.command != "bench" && !request.command.hasPrefix("secrets-") {
            let topic: String
            switch request.command {
            case "restart-hint": topic = "machine.restarting"
            case "drain", "drain-stop": topic = "machine.draining"
            case "resume": topic = "machine.resumed"
            case "approve", "reject": topic = "pairing.changed"
            case "grant-tools": topic = "tool_lease.issued"
            case "reload-trusted": topic = "config.reloaded"
            default: topic = "controller.changed"
            }
            await eventBus.publish(topic, target: request.controllerID?.uuidString, payload: .object(["command": .string(request.command)]))
        }
    }

    private static func captureTerminal(_ channel: DroneControlChannel, params: [String: DroneJSON], id: DroneJSON,
                                        worker: DroneWorkerService, bus: DroneEventBus) async throws {
        let target = try await worker.localTerminalID(params)
        let format = params["format"]?.text ?? "text"
        guard ["text", "html", "vt"].contains(format),
              ["follow", "trim", "unwrap"].allSatisfy({ params[$0] == nil || params[$0] == .bool(true) || params[$0] == .bool(false) }) else {
            throw DroneWorkerError.invalidArguments
        }
        let initial: UInt64?
        if case .integer(let value) = params["offset"], value >= 0 { initial = UInt64(value) } else if params["offset"] == nil { initial = nil } else { throw DroneWorkerError.invalidArguments }
        let lines: Int?
        if case .integer(let value) = params["lines"], (1...4096).contains(value) { lines = Int(value) } else if params["lines"] == nil { lines = nil } else { throw DroneWorkerError.invalidArguments }
        let task = Task {
            var offset = initial
            while !Task.isCancelled {
                let capture = try await worker.terminals.captureLocal(target, format: format, trim: params["trim"] == .bool(true),
                                                                      unwrap: params["unwrap"] == .bool(true), lines: lines, offset: offset)
                let result = DroneJSON.object(["data": .string(capture.text), "next_offset": .integer(Int64(clamping: capture.next)), "final": .bool(capture.final)])
                try await channel.writeFrame(DroneControlV2.response(id: id, result: result, seq: bus.seq, revision: bus.revision))
                guard params["follow"] == .bool(true), !capture.final else { return }
                await worker.terminals.waitLocalOutput(target, after: capture.next)
                if initial != nil || format == "vt" { offset = capture.next }
            }
        }
        channel.onDisconnect { task.cancel() }
        try await task.value
    }

    private static func streamEvents(_ channel: DroneControlChannel, id: DroneJSON, params: [String: DroneJSON], bus: DroneEventBus) async throws {
        guard case .array(let filters) = params["topics"] ?? .array([]), filters.allSatisfy({ $0.text != nil }),
              params["target"] == nil || params["target"]?.text != nil else {
            throw DroneControlErrorEnvelope(code: "invalid_params", message: "Expected string topics and an optional string target")
        }
        let sub = try await bus.subscribe(topics: filters.compactMap(\.text), target: params["target"]?.text)
        channel.onDisconnect { Task { await bus.unsubscribe(sub.id) } }
        do {
            let snapshot = DroneJSON.object(["snapshot_seq": .integer(sub.snapshotSeq), "events": try .from(sub.snapshot)])
            try await channel.writeFrame(DroneControlV2.response(id: id, result: snapshot, seq: sub.snapshotSeq, revision: sub.revision))
            while !Task.isCancelled {
                let event = try await bus.next(sub.id)
                try await channel.writeFrame(DroneControlV2.response(id: id, result: try .from(event), seq: event.seq, revision: event.revision))
            }
        } catch {
            await bus.unsubscribe(sub.id)
            throw error
        }
        await bus.unsubscribe(sub.id)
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

    fileprivate static func ceiling(_ policy: String?) -> DroneControllerPermissions {
        let raw = (policy ?? "")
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
        if !socketActivated { try? FileManager.default.removeItem(at: paths.controlSocket) }
    }

    private func shutDown() {
        guard !isStopping else { return }
        isStopping = true
        log.record("daemon.stopping")
        stopControlListener()
        signalSources.forEach { $0.cancel() }
        signalSources.removeAll()
        if !socketActivated { try? FileManager.default.removeItem(at: paths.controlSocket) }
        Task { [workerService] in
            await workerService?.stop()
            RunLoop.main.perform {
                CFRunLoopStop(CFRunLoopGetMain())
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
}

private actor DroneConfigurationReloader {
    let fallback: DronePaths
    let worker: DroneWorkerService?
    let events: DroneEventBus
    var current: Task<Void, any Error>?

    init(fallback: DronePaths, worker: DroneWorkerService?, events: DroneEventBus) {
        self.fallback = fallback
        self.worker = worker
        self.events = events
    }

    func reload() async throws {
        if let current { return try await current.value }
        let task = Task { [fallback, worker, events] in
            do {
                let (paths, harnesses) = try await DroneProcessWorkerPool.io.runAsync {
                    let paths = try DroneWorkerConfiguration.load(from: fallback)?.applying(to: fallback) ?? fallback
                    let registry = try DroneAgentHarnessRegistry.load(fromConfigDirectory: paths.configuration)
                    return (paths, registry)
                }
                let name = DroneMachineIdentity.current(configuredName: paths.displayName).displayName
                try await worker?.applyConfiguration(ceiling: DroneDaemon.ceiling(paths.permissionsPolicy), name: name, harnesses: harnesses)
                await events.publish("config.reloaded", payload: .object([:]))
            } catch {
                throw DroneControlErrorEnvelope(code: "config_incomplete", message: "Worker settings or harness definitions are invalid")
            }
        }
        current = task
        defer { current = nil }
        try await task.value
    }
}
