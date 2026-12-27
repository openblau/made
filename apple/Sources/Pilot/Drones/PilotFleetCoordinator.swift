import Foundation

@MainActor
final class PilotFleetCoordinator {
    @MainActor private final class Job {
        let id = UUID()
        let repo: URL
        let workspace: String
        let argv: [String]
        let harness: String?
        let patterns: [String]
        var droneID: UUID?
        var status = "queued"
        var errorCode: String?
        var exitCode: Int32?
        var output = Data()
        var artifact: DroneHarvestArtifact?
        var terminal: DroneTerminalSessionReference?
        var client: DroneToolClient?
        var monitor: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        var sanitizer = DroneTerminalOutputSanitizer()

        init(repo: URL, workspace: String, argv: [String], harness: String?, patterns: [String]) {
            self.repo = repo
            self.workspace = workspace
            self.argv = argv
            self.harness = harness
            self.patterns = patterns
        }

        var finished: Bool { ["done", "failed", "cancelled"].contains(status) }

        func describe() -> DroneJSON {
            .object(["id": .string(id.uuidString.lowercased()), "status": .string(status), "workspace": .string(workspace),
                     "drone": droneID.map { .string($0.uuidString.lowercased()) } ?? .null,
                     "error_code": errorCode.map(DroneJSON.string) ?? .null,
                     "exit_code": exitCode.map { .integer(Int64($0)) } ?? .null, "harvest_ready": .bool(artifact != nil)])
        }
    }

    private let forwards: DronePortForwards
    private let store: DroneStore
    private var jobs: [UUID: Job] = [:]
    private var finalized: [UUID] = []
    private var server: PilotFleetControlServer?

    init(store: DroneStore) { self.store = store; forwards = store.portForwards }

    func start(directory: URL = DroneControlV2.pilotFleetDirectory) throws {
        guard server == nil else { return }
        let listener = PilotFleetControlServer(directory: directory) { [weak self] method, fields, emit in
            guard let self else { throw CancellationError() }
            return try await handle(method, fields, emit: emit)
        }
        try listener.start()
        server = listener
        store.onWorkAssigned = { [weak self] assignment in
            guard let self, let job = jobs[assignment.request.id], job.status == "queued" else { return }
            dispatch(job, to: assignment)
        }
        store.onHarvestAvailable = { [weak self] host, artifact in
            guard let self else { return }
            let job = jobs.values.first { $0.droneID == host && ($0.terminal?.sessionID.uuidString.caseInsensitiveCompare(artifact.jobId) == .orderedSame || $0.id.uuidString.caseInsensitiveCompare(artifact.jobId) == .orderedSame) }
            job?.artifact = artifact
        }
    }

    struct Activity: Sendable {
        let id: UUID
        let workspaceKey: String
        let directory: URL
        let title: String
        let state: String
        let droneID: UUID?
        let harvestReady: Bool
    }

    var activity: [Activity] {
        jobs.values.map { job in
            Activity(id: job.id, workspaceKey: job.workspace, directory: job.repo,
                     title: job.harness ?? job.argv.first ?? "Workspace sync",
                     state: job.status, droneID: job.droneID, harvestReady: job.artifact.map { store.availableHarvests[$0.jobId] == $0 } ?? false)
        }
    }

    func stop() {
        forwards.stop()
        server?.stop()
        server = nil
        store.onWorkAssigned = nil
        store.onHarvestAvailable = nil
        for job in jobs.values where !job.finished {
            _ = store.cancelQueuedWork(requestId: job.id)
            job.monitor?.cancel()
            finish(job, status: "cancelled")
        }
    }

    private func handle(
        _ method: String, _ fields: [String: DroneJSON], emit: @escaping PilotFleetControlServer.ProgressEmitter
    ) async throws -> DroneJSON {
        let target = try drone(fields["drone"]?.text)
        switch method {
        case "fleet.copy":
            return try await copy(fields: fields, target: target, emit: emit)
        case "forward.ls": return .array(await forwards.list(host: target, orphanedOnly: fields["orphaned"] == .bool(true)))
        case "forward.close":
            if fields["orphaned"] == .bool(true) {
                await forwards.closeOrphans(host: target)
            } else if let id = fields["id"]?.text.flatMap(UUID.init(uuidString:)) {
                try forwards.close(id, on: target)
            } else { throw Self.failure("invalid_params", "Choose a forward ID or --orphaned") }
            return .bool(true)
        case "forward.new", "forward.open":
            let ready = store.records.filter { store.terminalClient(for: $0.id) != nil }
            guard let host = target ?? (ready.count == 1 ? ready.first?.id : nil),
                  let selector = fields["session"]?.text,
                  let session = UUID(uuidString: selector.hasPrefix("term:") || selector.hasPrefix("pipe:") ? String(selector.dropFirst(5)) : selector.hasPrefix("job:") ? String(selector.dropFirst(4)) : selector)
            else { throw Self.failure("invalid_params", "Choose a session UUID and a connected Drone") }
            func port(_ key: String) throws -> UInt16? {
                guard let field = fields[key] else { return nil }
                guard case .integer(let raw) = field, let value = UInt16(exactly: raw), value > 0 else { throw Self.failure("invalid_params", "Invalid TCP port") }
                return value
            }
            let desired = try port("port")
            let discovered = try await remote(host).listeningPorts(session: session)
            guard let listener = discovered.first(where: { desired == nil || $0.port == desired }) else { throw Self.failure("not_found", "No matching listener in this session") }
            return try await forwards.open(host: host, target: listener, local: port("local_port"), launchBrowser: method == "forward.open")
        case "fleet.status":
            let nodes = store.rankedFleetNodes().filter { target == nil || $0.droneId == target }
            return .array(try nodes.map { node in
                let json = try JSONDecoder().decode(DroneJSON.self, from: JSONEncoder().encode(node))
                guard case .object(var fields) = json else { return json }
                store.refreshCPU(on: node.droneId)
                fields["cpu_percent"] = store.fleetCPUPercent(on: node.droneId).map { .integer(Int64($0)) } ?? .null
                fields["running_jobs"] = .integer(Int64(store.runningJobs(on: node.droneId)))
                return .object(fields)
            })
        case "fleet.resume-records":
            guard let target, case .integer(let offset) = fields["offset"], (0...8192).contains(offset) else {
                throw Self.failure("invalid_params", "Specify a paired Drone and a valid record offset")
            }
            let page = try await remote(target).resumeRecords(offset: Int(offset))
            let records = page.records.map { hint in
                DroneJSON.object(["session": .string(hint.session.uuidString.lowercased()), "pid": .integer(Int64(hint.pid)),
                                  "trusted": .bool(hint.trusted), "already_tried": .bool(hint.alreadyTried),
                                  "untrusted_reason": hint.untrustedReason.map(DroneJSON.string) ?? .null,
                                  "restart_skip": hint.restartSkip.map(DroneJSON.string) ?? .null])
            }
            return .object(["records": .array(records), "next_offset": page.nextOffset.map { .integer(Int64($0)) } ?? .null])
        case "fleet.jobs":
            return .array(jobs.values.filter { target == nil || $0.droneID == target }.sorted { $0.id.uuidString < $1.id.uuidString }.map { $0.describe() })
        case "fleet.run", "fleet.sync":
            return try await submit(method: method, fields: fields, target: target)
        default:
            guard let text = fields["job"]?.text, let id = UUID(uuidString: text), let job = jobs[id],
                  target == nil || job.droneID == target else { throw Self.failure("not_found", "Fleet job not found") }
            switch method {
            case "fleet.capture": return .string(String(decoding: job.output, as: UTF8.self))
            case "fleet.cancel":
                if !job.finished {
                    if let host = job.droneID, let terminal = job.terminal {
                        try await remote(host).interrupt(terminal)
                    } else if let client = job.client { try await client.cancel(operationRequestID: job.id) }
                    _ = store.cancelQueuedWork(requestId: id)
                    job.monitor?.cancel()
                    finish(job, status: "cancelled")
                }
                return job.describe()
            case "fleet.harvest":
                guard let host = job.droneID, let artifact = job.artifact else { throw Self.failure("not_ready", "Harvest is not ready") }
                guard let destination = fields["destination"]?.text, destination.hasPrefix("/"),
                      !FileManager.default.fileExists(atPath: destination) else { throw Self.failure("invalid_params", "Choose a new absolute archive path") }
                let lease = try await remote(host).fleetLease(permissions: ["files"])
                _ = try await store.fetchHarvestArchive(artifact, from: host, lease: lease, to: URL(fileURLWithPath: destination))
                return .object(["path": .string(destination), "bytes": .integer(Int64(artifact.byteCount))])
            default: throw Self.failure("unknown_method", "Unknown fleet method")
            }
        }
    }

    private func submit(method: String, fields: [String: DroneJSON], target: UUID?) async throws -> DroneJSON {
        guard let path = fields["workspace"]?.text, path.hasPrefix("/") else { throw Self.failure("invalid_params", "An absolute workspace path is required") }
        let repo = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        let key = DroneEnvironmentPolicy.workspaceUUID(repo.path).uuidString.lowercased()
        let argv = try Self.strings(fields["argv"])
        let patterns = try Self.strings(fields["patterns"])
        if !patterns.isEmpty { try DroneToolValidation.validate(harvest: DroneHarvestSpec(patterns: patterns)) }
        if method == "fleet.run", argv.isEmpty { throw Self.failure("invalid_params", "Pass an executable and its arguments after --") }
        if method == "fleet.run", fields["harness"]?.text == nil, let program = argv.first {
            let request = DroneToolProcessRequest(executable: program, arguments: Array(argv.dropFirst()))
            do { try DroneToolValidation.validate(process: request) } catch {
                throw Self.failure("invalid_params", "Use an executable name from the worker's search path and valid process arguments")
            }
        }
        guard jobs.values.filter({ !$0.finished }).count < 64 else { throw Self.failure("capacity", "The fleet queue is full") }
        let job = Job(repo: repo, workspace: key, argv: argv, harness: fields["harness"]?.text, patterns: patterns)
        var request = DroneFleetWorkRequest(id: job.id, workspaceId: key, requiredHarness: job.harness, requiresAgentGrant: job.harness != nil)
        request.preferredDroneID = target
        let decision = try store.scheduleWork(request)
        jobs[job.id] = job
        if case .assign(let host, let name, let compression) = decision {
            dispatch(job, to: DroneFleetAssignment(request: request, droneId: host, hostname: name, compression: compression))
        }
        if method == "fleet.sync" || fields["wait"] == .bool(true) { try await wait(job) }
        return job.describe()
    }

    private func dispatch(_ job: Job, to assignment: DroneFleetAssignment) {
        let host = assignment.droneId
        job.droneID = host
        job.status = "syncing"
        job.monitor = Task { [weak self] in
            guard let self else { return }
            defer { store.fleetScheduler.releaseReservation(droneId: host, workspaceID: job.workspace, status: store.machineStatuses[host] ?? .idle) }
            do {
                let remote = try remote(host)
                let harvest = job.patterns.isEmpty ? nil : DroneHarvestSpec(patterns: job.patterns, discardUnharvested: false)
                let needsSetup = DroneProjectSetup.needsSetup(at: job.repo)
                if let harness = job.harness {
                    let launch = DroneAgentJobRequest(id: job.id, repoURL: job.repo, workspaceKey: job.workspace,
                                                      harness: harness, commandTemplate: job.argv, harvest: harvest)
                    let outcome = try await store.offloadAgentJob(
                        launch, preferredDroneID: host, assignment: assignment,
                        leaseProvider: { [self] id in try await self.remote(id).fleetLease(permissions: needsSetup ? ["git", "jobs"] : ["git"]) },
                        prepareWorkspace: { [self] id, lease in
                            guard needsSetup else { return }
                            job.status = "installing"
                            let client = try DroneToolClient(transport: self.remote(id), lease: lease)
                            _ = try await DroneProjectSetup.prepare(client: client, workspace: job.workspace, requireNode: false)
                        }
                    )
                    guard case .dispatched(let active) = outcome else { throw DroneTransportError.remoteRejected }
                    try Task.checkCancellation()
                    let ref = DroneTerminalSessionReference(droneID: host, sessionID: active.sessionID.rawValue, generation: 1)
                    job.terminal = ref
                    job.status = "running"
                    await remote.setOutputHandler({ [weak self, id = job.id] output in
                        Task { @MainActor in self?.appendTerminal(output, jobID: id) }
                        return true
                    }, for: ref)
                    try await remote.attachTerminal(ref)
                    return
                }
                let lease = try await remote.fleetLease(permissions: job.argv.isEmpty ? ["git"] : ["git", "jobs"])
                _ = try await store.syncWorkspace(repoURL: job.repo, workspaceId: job.workspace, to: host, lease: lease)
                try Task.checkCancellation()
                guard let executable = job.argv.first else { job.exitCode = 0; finish(job, status: "done"); return }
                let client = try DroneToolClient(transport: remote, lease: lease)
                let needsNode = DroneProjectSetup.needsNode(executable)
                var setup = DroneProjectSetup.Environment()
                if needsSetup || needsNode {
                    job.status = "installing"
                    setup = try await DroneProjectSetup.prepare(client: client, workspace: job.workspace, requireNode: needsNode)
                    try Task.checkCancellation()
                }
                job.client = client
                job.status = "running"
                let process = DroneProjectSetup.process(executable: executable, arguments: Array(job.argv.dropFirst()),
                                                        workspace: job.workspace, harvest: harvest, setup: setup)
                let completed = try await client.run(process, operationID: job.id, idempotencyKey: job.id.uuidString, onEvent: { [weak self, id = job.id] event in
                    if case .output(let record) = event { await self?.append(record.data, jobID: id) }
                })
                job.exitCode = completed.exitCode
                job.artifact = completed.harvestArtifact
                finish(job, status: completed.status == .succeeded ? "done" : completed.status == .cancelled ? "cancelled" : "failed")
            } catch {
                if let failure = error as? DroneProjectSetup.Failure {
                    append(Data(failure.localizedDescription.utf8), jobID: job.id)
                }
                job.errorCode = Self.errorCode(error)
                finish(job, status: Task.isCancelled ? "cancelled" : "failed")
            }
        }
    }

    private func appendTerminal(_ output: DroneOutputBody, jobID: UUID) {
        append(output.data, jobID: jobID)
        if output.isFinal, let job = jobs[jobID] { finish(job, status: "done") }
    }

    private func append(_ bytes: Data, jobID: UUID) {
        guard let job = jobs[jobID], !job.finished else { return }
        job.output.append(job.sanitizer.sanitize(bytes))
        if job.output.count > 64 * 1024 { job.output.removeFirst(job.output.count - 64 * 1024) }
    }

    private func finish(_ job: Job, status: String) {
        guard !job.finished else { return }
        job.status = status
        job.client = nil
        job.monitor = nil
        finalized.append(job.id)
        if finalized.count > 256 { jobs.removeValue(forKey: finalized.removeFirst()) }
        let waiters = job.waiters.values
        job.waiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func wait(_ job: Job) async throws {
        if job.finished { return }
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) } else { job.waiters[token] = continuation }
            }
        } onCancel: {
            Task { @MainActor in job.waiters.removeValue(forKey: token)?.resume(throwing: CancellationError()) }
        }
    }

    func remote(_ id: UUID) throws -> DroneRemoteTerminalClient {
        guard let remote = store.terminalClient(for: id) as? DroneRemoteTerminalClient else { throw Self.failure("disconnected", "Drone is disconnected") }
        return remote
    }

    func fleetFailure(_ code: String, _ message: String) -> DroneControlErrorEnvelope {
        Self.failure(code, message)
    }

    var fleetStore: DroneStore { store }

    private func drone(_ text: String?) throws -> UUID? {
        guard let text, text != "smart" else { return nil }
        let matches = store.records.filter { $0.id.uuidString.caseInsensitiveCompare(text) == .orderedSame || $0.name.caseInsensitiveCompare(text) == .orderedSame }
        guard matches.count == 1 else { throw Self.failure("not_found", "Drone ID or label must match one paired worker") }
        return matches[0].id
    }

    private static func strings(_ field: DroneJSON?) throws -> [String] {
        guard let field else { return [] }
        guard case .array(let values) = field, values.count <= 256, values.allSatisfy({ $0.text != nil }) else {
            throw failure("invalid_params", "Expected an array of strings")
        }
        return values.compactMap(\.text)
    }

    private static func errorCode(_ error: any Error) -> String {
        switch error {
        case DroneRemoteTerminalError.remote(let code), DroneToolClientError.remote(let code, _, _),
             DroneFleetOffloadError.syncFailed(let code, _, _): return code
        case let error as DroneProtocolError: return String(describing: error)
        case let error as DroneTransportError: return String(describing: error)
        case is DroneProjectSetup.Failure: return "dependency_setup_failed"
        case DroneGitBundleSyncError.zstdUnavailable: return "zstd_unavailable"
        case DroneGitBundleSyncError.gitCommandFailed: return "git_command_failed"
        case let error as DroneGitBundleSyncError: return error.wireErrorCode ?? "git_bundle_failed"
        default: return String(describing: type(of: error))
        }
    }

    private static func failure(_ code: String, _ message: String) -> DroneControlErrorEnvelope {
        DroneControlErrorEnvelope(code: code, message: message)
    }
}
