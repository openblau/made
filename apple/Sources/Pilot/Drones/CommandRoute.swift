import CryptoKit
import Foundation

/// The Drone a pane's commands go to.
struct CommandRouteTarget: Sendable {
    var id: UUID
    var name: String
    /// Smart keeps commands here while the Drone is not ready for them.
    var isSmart = false
    var endpoint: DronePipe.Endpoint

    init(id: UUID, name: String, isSmart: Bool = false, endpoint: @escaping DronePipe.Endpoint) {
        self.id = id
        self.name = name
        self.isSmart = isSmart
        self.endpoint = endpoint
    }
}

enum CommandRouteDecision: Sendable {
    case local
    /// Smart found no Drone for it; the reason is shown once.
    case here(String)
    case drone(CommandRouteTarget)
    /// The chosen Drone cannot run it. Never falls back to this Mac silently.
    case refused(String)
}

/// Rewrites one folder's path to another's in a stream of bytes.
struct PathRewriter {
    private let pairs: [(from: Data, to: Data)]
    private let isWholeName: Bool
    private(set) var held = Data()

    /// `wholeNames` leaves `/a/made-2` alone when rewriting `/a/made`.
    init(_ pairs: [(from: String, to: String)], wholeNames: Bool = false, held: Data? = nil) {
        self.held = held ?? Data()
        self.pairs = pairs.filter { !$0.from.isEmpty }.map { (Data($0.from.utf8), Data($0.to.utf8)) }
            .sorted { $0.from.count > $1.from.count }
        isWholeName = wholeNames
    }

    /// Holds back an end that may be the start of a path.
    mutating func rewrite(_ data: Data, isLast: Bool = false) -> Data {
        let input = [UInt8](held + data)
        held = Data()
        var output = Data(capacity: input.count)
        var index = 0
        scan: while index < input.count {
            for (from, to) in pairs where input[index] == from[0] {
                let length = min(from.count, input.count - index)
                guard input[index ..< index + length].elementsEqual(from.prefix(length)) else { continue }
                let end = index + length
                if length < from.count || (isWholeName && end == input.count), !isLast {
                    held = Data(input[index...])
                    return output
                }
                guard length == from.count, !isWholeName || end == input.count || !Self.continuesName(input, at: end) else { continue }
                output.append(to)
                index = end
                continue scan
            }
            output.append(input[index])
            index += 1
        }
        return output
    }

    static func rewrite(_ text: String, _ pairs: [(from: String, to: String)]) -> String {
        var rewriter = PathRewriter(pairs, wholeNames: true)
        return String(decoding: rewriter.rewrite(Data(text.utf8), isLast: true), as: UTF8.self)
    }

    private static func continuesName(_ bytes: [UInt8], at index: Int) -> Bool {
        func isName(_ byte: UInt8) -> Bool {
            (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte) || byte == 45 || byte == 95 || byte > 127
        }
        if isName(bytes[index]) { return true }
        return bytes[index] == 46 && index + 1 < bytes.count && isName(bytes[index + 1])
    }
}

/// Runs a terminal's commands on the Drone chosen for its pane.
///
/// The terminal and the agent in it stay on this Mac, with their sign-ins.
/// `pilot-route` asks here over a socket in a folder only this user can open.
/// Each command gets the project's current files first, and what it changed is
/// on this Mac before it is reported as finished.
///
/// A command outlives Pilot: `RoutedCommandFile` says where it is, its
/// `pilot-route` waits, and the next Pilot continues where this one stopped.
@MainActor
final class CommandRouter {
    private struct Request: Sendable {
        var paneID: UUID, folder: String, shownFolder: String, isTerminal: Bool
        var rows: String, columns: String, shell: String, command: String, smartOnly: Bool
        var agentMode: String? = nil
        var provider: DroneSubscription.Provider = .claude
        var subscription: DronePipe.Endpoint?
        var waitForCopy = false
    }

    /// A command from an earlier Pilot whose terminal or agent has not come back yet.
    private struct Waiting { var file: RoutedCommandFile, pipe: DronePipe }

    private enum Message: Sendable {
        case run(Request, typed: Data)
        case resume(paneID: UUID, token: UUID, position: RoutedCommandPosition, typed: Data)
    }

    private enum Failure: Error { case malformed }

    private nonisolated static let maximumRequestBytes = 1_048_576
    private static let maximumConnections = 64

    weak var workspaceStore: WorkspaceStore?
    static let shared = CommandRouter(endpoint: { DroneRunTargets.endpoint($0) }, recordSync: { directory, tip, droneID in
        try await DroneStore.shared.recordProjectSync(root: directory, tip: tip, droneID: droneID)
    }, candidates: { DroneStore.shared.commandCandidates() }, subscription: { DroneSubscription.endpoint(for: $0) },
       googleSignIn: { try await DroneGoogleSignIn.authorize(id: $0) }) { DroneRunTargets.decide(paneID: $0) }

    let folder: URL
    var isIdle: Bool { connections.isEmpty }
    private let recordSync: (@Sendable (URL, String, UUID) async throws -> Void)?
    private let candidates: (@MainActor () -> [DroneSmartCandidate])?
    private var pool = SmartCommandPool()
    private let googleSignIn: (@MainActor (UUID) async throws -> Void)?
    private let subscription: @MainActor (UUID) -> DronePipe.Endpoint?
    private let credential: @Sendable (DroneSubscription.Provider) async throws -> Data
    private var pendingSmartSignIn: Task<UUID, any Error>?
    private var workerChecks: [String: Task<String, Never>] = [:]
    private var workerReadiness: [String: (status: String, checked: ContinuousClock.Instant)] = [:]
    private let decide: @MainActor (UUID) async -> CommandRouteDecision
    private let endpoint: @MainActor (UUID) -> DronePipe.Endpoint
    /// How long an agent's command may take to come back before it is ended.
    private let returnLimit: Duration
    private let environment: [String: String]
    private var waiting: [UUID: Waiting] = [:]
    private var listener: (any DispatchSourceRead)?
    private var connections: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var copies: [String: DroneProjectCopy] = [:]
    private var introduced: Set<String> = []
    /// How many commands each Drone is running for this Mac.
    private(set) var preparing: [UUID: UUID] = [:]
    private(set) var running: [UUID: Int] = [:]

    init(
        folder: URL = CommandRouteTools.defaultFolder, environment: [String: String] = ProcessInfo.processInfo.environment,
        returnLimit: Duration = .seconds(60), endpoint: @escaping @MainActor (UUID) -> DronePipe.Endpoint = { _ in { nil } },
        recordSync: (@Sendable (URL, String, UUID) async throws -> Void)? = nil,
        candidates: (@MainActor () -> [DroneSmartCandidate])? = nil,
        subscription: @escaping @MainActor (UUID) -> DronePipe.Endpoint? = { _ in nil },
        googleSignIn: (@MainActor (UUID) async throws -> Void)? = nil,
        credential: @escaping @Sendable (DroneSubscription.Provider) async throws -> Data = DroneSubscription.credential,
        decide: @escaping @MainActor (UUID) async -> CommandRouteDecision
    ) {
        self.folder = folder
        self.returnLimit = returnLimit
        self.endpoint = endpoint
        self.environment = environment
        self.recordSync = recordSync
        self.candidates = candidates
        self.subscription = subscription
        self.googleSignIn = googleSignIn
        self.credential = credential
        self.decide = decide
    }

    func start() throws {
        guard listener == nil else { return }
        try CommandRouteTools.install(in: folder)
        let path = folder.appendingPathComponent("route").path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0, bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            if descriptor >= 0 { close(descriptor) }
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { target in bytes.withUnsafeBytes { target.copyMemory(from: $0) } }
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, listen(descriptor, 32) == 0 else {
            close(descriptor)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.accept(from: descriptor) } }
        source.setCancelHandler { close(descriptor) }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("on").path)) ?? [] {
            if let pane = UUID(uuidString: name) { updateSmartMark(pane) }
        }
        for file in RoutedCommandFile.load(from: commands) { wait(for: file) }
        source.resume()
        listener = source
    }

    func stop() {
        guard let listener else { return }
        listener.cancel()
        self.listener = nil
        unlink(folder.appendingPathComponent("route").path)
        connections.values.forEach { $0.cancel() }
        for command in waiting.values { Task { await command.pipe.abandon() } }
        waiting = [:]
        preparing = [:]
        running = [:]
        pool = SmartCommandPool()
    }

    private var commands: URL { folder.appendingPathComponent("commands", isDirectory: true) }

    private func count(_ change: Int, on id: UUID) {
        let next = running[id, default: 0] + change
        running[id] = next > 0 ? next : nil
    }

    // MARK: Commands from an earlier Pilot

    /// Holds on to a command, so its Drone doesn't end it, until its terminal
    /// or agent asks for it.
    private func wait(for file: RoutedCommandFile) {
        let command = file.value, token = file.token
        pool.restore(token, command: command)
        count(1, on: command.droneID)
        Task {
            let pipe = await DronePipe.resume(command.pipeID, after: command.output.cursor, endpoint: endpoint(command.droneID))
            guard listener != nil else { return await pipe.abandon() }
            waiting[token] = Waiting(file: file, pipe: pipe)
            if file.isStopped { return await end(token) }
            // A shell returns when its pane is opened, however late. An agent's
            // command is either still waiting here or its agent is gone.
            guard !command.isTerminal else { return }
            try? await Task.sleep(for: returnLimit)
            await end(token)
        }
    }

    func observeSubagent(pane: UUID, child: String, command: String) {
        pool.observe(pane: pane, child: child, command: command)
    }

    func activeDrones(for pane: UUID) -> Set<UUID> { pool.drones(for: pane) }

    private func release(_ token: UUID, pane: UUID) {
        preparing[token] = nil
        if pool.release(token) { NotificationCenter.default.post(name: .smartCommandPlacementChanged, object: pane) }
    }

    /// Ends commands nothing will come back for, and brings back their files.
    func forget(paneID: UUID) {
        pool.forget(pane: paneID)
        for (token, command) in waiting where command.file.value.paneID == paneID { Task { await end(token) } }
    }

    private func end(_ token: UUID) async {
        guard let command = waiting.removeValue(forKey: token) else { return }
        await end(command)
    }

    private func end(_ command: Waiting) async {
        let value = command.file.value
        while await !command.pipe.isSettled {
            guard listener != nil else { return await command.pipe.abandon() }
            try? await Task.sleep(for: .milliseconds(250))
        }
        await command.pipe.close()
        _ = try? await copy(of: value.root, on: target(of: value), workspace: value.agentWorkspace)?.end()
        try? await value.scratch?.finish(DroneShell(endpoint: endpoint(value.droneID)), records: commands)
        release(command.file.token, pane: value.paneID)
        command.file.remove()
        count(-1, on: value.droneID)
    }

    private func target(of command: RoutedCommand) -> CommandRouteTarget {
        CommandRouteTarget(id: command.droneID, name: command.droneName, endpoint: endpoint(command.droneID))
    }

    private func resume(
        _ token: UUID, paneID: UUID, from position: RoutedCommandPosition, typed: Data, client: DroneTerminalBridge
    ) async throws {
        // Reading the records and this request can cross when Pilot starts.
        let deadline = ContinuousClock.now + .seconds(5)
        while waiting[token] == nil, running.values.reduce(0, +) > 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        guard let command = waiting[token], command.file.value.paneID == paneID else {
            return await fail("This command has already ended.", client)
        }
        waiting[token] = nil
        while await !command.pipe.isSettled {
            if Task.isCancelled { return await command.pipe.abandon() }
            if client.isPeerGone {
                if command.file.isStopped { await end(command) } else { waiting[token] = command }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let value = command.file.value, target = self.target(of: value)
        guard value.isSent else {
            await fail("Pilot closed before this command reached \(value.droneName). Run it again.", client)
            return await end(command)
        }
        let next = position.confirmed == value.inputEnd ? value.inputEnd : value.inputStart
        await Self.send("S", Data("\(token.uuidString.lowercased()) \(value.output.shown) \(next)".utf8), to: client)
        do {
            try await follow(command, in: try? await copy(of: value.root, on: target, workspace: value.agentWorkspace), on: target, from: position, typed: typed, client: client)
        } catch DroneRemoteTerminalError.remote {
            await fail("\(value.droneName) ended this command while Pilot was closed. Files it changed are back on this Mac.", client)
        }
    }

    /// Marks where a pane's next commands go; nil runs them on this Mac.
    func setDestination(_ name: String?, paneID: UUID) {
        let id = paneID.uuidString.lowercased()
        updateSmartMark(paneID)
        let mark = folder.appendingPathComponent("on/\(id)")
        introduced = introduced.filter { !$0.hasPrefix(id) }
        if let name { try? Data(name.utf8).write(to: mark, options: .atomic) } else { try? FileManager.default.removeItem(at: mark) }
    }

    private func updateSmartMark(_ pane: UUID) {
        let mark = folder.appendingPathComponent("smart/" + pane.uuidString.lowercased())
        if TerminalRunTargetStore.isSmart(paneID: pane), TerminalRunTargetStore.route(paneID: pane) != nil {
            try? Data().write(to: mark, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: mark)
        }
    }

    private func accept(from listener: Int32) {
        while true {
            let descriptor = Darwin.accept(listener, nil, nil)
            guard descriptor >= 0 else { return }
            var user = uid_t.max, group = gid_t.max
            guard connections.count < Self.maximumConnections, getpeereid(descriptor, &user, &group) == 0, user == getuid() else {
                close(descriptor)
                continue
            }
            _ = fcntl(descriptor, F_SETFL, 0)
            let bridge = DroneTerminalBridge(connected: descriptor)
            let key = ObjectIdentifier(bridge)
            connections[key] = Task {
                await self.serve(bridge)
                await bridge.finishWriting()
                self.connections[key] = nil
            }
        }
    }

    // MARK: One command

    private func serve(_ client: DroneTerminalBridge) async {
        guard let message = try? await Self.readMessage(from: client) else { return }
        var request: Request
        let rest: Data
        switch message {
        case .run(let command, let typed):
            (request, rest) = (command, typed)
        case .resume(let paneID, let token, let position, let typed):
            do { try await resume(token, paneID: paneID, from: position, typed: typed, client: client) } catch {
                await fail("This command couldn't be continued. \(error.localizedDescription)", client)
            }
            return
        }
        let root = try? await DroneProjectSync.root(of: request.folder, environment: environment)
        if request.agentMode != nil, root == nil {
            return await fail("Smart subagents need a Git workspace.", client)
        }
        var plan: DroneScratchpad.Plan?
        let reservation = UUID()
        defer { release(reservation, pane: request.paneID) }
        let target: CommandRouteTarget
        request.waitForCopy = request.agentMode != nil
        switch await decide(request.paneID) {
        case .local:
            return await Self.send("L", Data(), to: client)
        case .here(let reason):
            return await runHere(reason, request, client)
        case .refused(let message):
            return await fail(message, client)
        case .drone(let chosen):
            if request.smartOnly && !chosen.isSmart { return await Self.send("L", Data(), to: client) }
            if chosen.isSmart, !request.isTerminal, !request.smartOnly {
                do {
                    // A linked Git worktree already has its own sync path.
                    let cwd = root == nil ? request.folder : ""
                    plan = try DroneScratchpad.Plan.select(command: request.command, cwd: cwd)
                } catch {
                    return await runHere("This command needs local Claude files or services.", request, client)
                }
            } else if request.agentMode == nil, request.command.contains("/tmp/claude-"), !request.folder.contains("/tmp/claude-") {
                return await runHere("This uses Claude's temporary files, so it ran on this Mac.", request, client)
            }
            if chosen.isSmart, let root = root ?? plan?.root, let candidates {
                let child = request.isTerminal ? nil : pool.child(for: request.command, pane: request.paneID)
                // Avoid falling back to a burst of heavy local builds while
                // Smart prepares fresh copies for parallel subagent work.
                request.waitForCopy = !request.isTerminal && (plan != nil || request.smartOnly || child != nil || !pool.drones(for: request.paneID).isEmpty)
                var unavailable: [UUID: String] = [:]
                var unsignedGoogleWorker: UUID?
                var unpreparedGoogleWorker: UUID?
                var offeredLogin = false
                while true {
                    let eligible = candidates().filter { unavailable[$0.id] == nil }
                    guard let pick = pool.reserve(reservation, pane: request.paneID, root: root, child: child,
                                                  isTerminal: request.isTerminal, home: chosen.id, candidates: eligible) else {
                        if let id = unsignedGoogleWorker ?? unpreparedGoogleWorker, let googleSignIn, !offeredLogin {
                            offeredLogin = true
                            let authorized: UUID
                            do { authorized = try await signInForSmart(id: id, authorize: googleSignIn) } catch { return await fail(error.localizedDescription, client) }
                            guard !client.isPeerGone, !Task.isCancelled else { return }
                            unavailable[authorized] = nil
                            workerReadiness["\(authorized)/agy/false"] = nil
                            continue
                        }
                        if request.agentMode != nil {
                            return await fail(unavailable.isEmpty ? "No Smart Drone has a free slot."
                                              : "No available Drone could start the agent. " + unavailable.values.sorted().joined(separator: " "), client)
                        }
                        return await runHere("No Drone is available, so commands run on this Mac for now.", request, client)
                    }
                    preparing[reservation] = pick.id
                    NotificationCenter.default.post(name: .smartCommandPlacementChanged, object: request.paneID)
                    let candidate = CommandRouteTarget(id: pick.id, name: pick.name, isSmart: true, endpoint: endpoint(pick.id))
                    if request.agentMode != nil {
                        request.subscription = request.provider == .agy ? nil : subscription(candidate.id)
                        let status = await checkAgent(on: candidate, request: request, installMissing: request.provider != .agy)
                        guard !Task.isCancelled, !client.isPeerGone else { return }
                        if status != "ready" {
                            if request.provider == .agy, status == "signed-out", unsignedGoogleWorker == nil { unsignedGoogleWorker = pick.id }
                            if request.provider == .agy, status == "missing", unpreparedGoogleWorker == nil { unpreparedGoogleWorker = pick.id }
                            unavailable[pick.id] = pick.name + (status == "signed-out" ? (request.provider == .agy ? " needs agy login --no-browser." : " needs a subscription sign-in.") : " could not prepare the agent CLI.")
                            release(reservation, pane: request.paneID)
                            continue
                        }
                    }
                    target = candidate
                    break
                }
            } else {
                if request.agentMode != nil {
                    request.subscription = request.provider == .agy ? nil : subscription(chosen.id)
                    let status = await checkAgent(on: chosen, request: request)
                    if status == "signed-out", request.provider == .agy, let googleSignIn {
                        do { try await googleSignIn(chosen.id) } catch { return await fail(error.localizedDescription, client) }
                        workerReadiness["\(chosen.id)/agy/false"] = nil
                    } else if status != "ready" {
                        return await fail("The agent could not be prepared on " + chosen.name + ".", client)
                    }
                }
                target = chosen
            }
        }
        do {
            let shell = DroneShell(endpoint: target.endpoint)
            var scratch: DroneScratchpad?
            if let plan {
                guard root != nil || request.folder == plan.root || request.folder.hasPrefix(plan.root + "/") else {
                    return await runHere("This folder isn't in a Git project or scratchpad.", request, client)
                }
                do {
                    scratch = try await plan.send(to: shell, token: reservation, records: commands)
                } catch {
                    return await runHere("Pilot couldn't safely copy these scratchpad files. This command runs on this Mac.", request, client)
                }
            }
            defer {
                if let scratch, let listener, !listener.isCancelled {
                    let records = commands
                    Task { await scratch.discard(shell, records: records) }
                }
            }
            if root == nil, let pad = scratch {
                var place = DroneProjectCopy.Place(folder: pad.remote, changes: .init())
                if DroneProjectSetup.needsNode(request.command) {
                    place.setup = try await DroneProjectSetup.prepare(shell: shell, folder: pad.remote, requireNode: true)
                }
                try await run(request, in: nil, at: place, on: target, token: reservation, client: client,
                              typed: rest, scratch: pad, started: { scratch = nil })
                return
            }
            guard let root, let copy = try await copy(of: request.folder, root: root, on: target, workspace: request.agentMode == nil ? nil : reservation) else {
                return await Self.send("L", Data("This folder isn't in a Git project, so this ran on this Mac.".utf8), to: client)
            }
            var discardUnusedWorkspace = request.agentMode != nil
            defer { if discardUnusedWorkspace { Task { try? await copy.removeSyncedWorkspace() } } }
            let place: DroneProjectCopy.Place
            do {
                switch try await prepare(copy, for: request, on: target, client: client) {
                case .gone: return
                case .notReady:
                    Task { await copy.fill() }
                    let project = (copy.root as NSString).lastPathComponent
                    return await runHere("Copying \(project) to \(target.name). Commands run on this Mac until it's there.", request, client)
                case .ready(let ready): place = ready
                }
            } catch let error as DroneProjectSetup.Failure {
                return await fail(Self.explain(error, target: target), client)
            } catch where target.isSmart {
                // Nothing has run yet, so running it here is safe.
                if request.agentMode != nil { return await fail(Self.explain(error, target: target), client) }
                return await runHere(Self.explain(error, target: target) + " Commands run on this Mac for now.", request, client)
            }
            try await run(request, in: copy, at: place, on: target, token: reservation, client: client, typed: rest,
                          scratch: scratch, started: { scratch = nil; discardUnusedWorkspace = false })
        } catch {
            await fail(Self.explain(error, target: target), client)
        }
    }

    /// Multiple jobs looking for their first Google worker share one browser
    /// approval; each then reserves capacity on the newly available Mini.
    private func signInForSmart(id: UUID, authorize: @escaping @MainActor (UUID) async throws -> Void) async throws -> UUID {
        if let pendingSmartSignIn { return try await pendingSmartSignIn.value }
        let task = Task { try await authorize(id); return id }
        pendingSmartSignIn = task
        defer { pendingSmartSignIn = nil }
        return try await task.value
    }

    /// A burst of subagents shares one CLI installation and sign-in check per worker.
    private func checkAgent(on target: CommandRouteTarget, request: Request, installMissing: Bool = true) async -> String {
        let shared = request.subscription != nil
        let key = "\(target.id)/\(request.provider.rawValue)/\(shared)"
        if let cached = workerReadiness[key], cached.checked.duration(to: .now) < .seconds(30),
           cached.status != "missing" || !installMissing { return cached.status }
        if let checking = workerChecks[key] { return await checking.value }
        let checking = Task {
            let setup = !shared && request.provider == .claude ? CommandRouteTools.claudeWorkerSetup
                : DroneSubscription.setup(request.provider, installMissing: installMissing, workerLogin: !shared)
            let script = AgentChatDroneRun.Script.inLoginEnvironment(setup)
            return (try? await DroneShell(endpoint: target.endpoint).text(script, timeout: .seconds(600))) ?? "unavailable"
        }
        workerChecks[key] = checking
        let status = await checking.value
        workerChecks[key] = nil
        workerReadiness[key] = (status, .now)
        return status
    }

    /// Runs a command on this Mac and says why, once for each reason.
    private func runHere(_ reason: String, _ request: Request, _ client: DroneTerminalBridge) async {
        guard !Task.isCancelled else { return }
        if request.agentMode != nil { return await fail(reason, client) }
        let isNew = introduced.insert(request.paneID.uuidString.lowercased() + "!" + reason).inserted
        await Self.send("L", Data((isNew ? reason : "").utf8), to: client)
    }

    private enum Preparation: Sendable { case ready(DroneProjectCopy.Place), notReady, gone }

    /// Brings the copy up to date and shows how a large one is getting on. A
    /// command stopped meanwhile leaves the copy running for the next one.
    private func prepare(
        _ copy: DroneProjectCopy, for request: Request, on target: CommandRouteTarget, client: DroneTerminalBridge
    ) async throws -> Preparation {
        let limit = target.isSmart && !request.waitForCopy ? DroneProjectCopy.largeBytes : nil
        let relative = String(request.folder.dropFirst(copy.root.count))
        let needsNode = request.agentMode == nil && DroneProjectSetup.needsNode(request.command)
        let updating = Task { try await copy.begin(limit: limit, relative: relative, requireNode: needsNode) }
        let (events, continuation) = AsyncThrowingStream<Preparation, any Error>.makeStream()
        Task {
            do { continuation.yield(try await updating.value.map { .ready($0) } ?? .notReady) } catch { continuation.finish(throwing: error) }
        }
        let ticker = Task {
            var shown = -1
            let project = (copy.root as NSString).lastPathComponent
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                if client.isPeerGone { continuation.yield(.gone) }
                if copy.isInstalling, shown != -2 {
                    shown = -2
                    await note(["Preparing project dependencies on \(target.name)…"], isTerminal: request.isTerminal, client)
                }
                guard let progress = copy.progress else { continue }
                let text = "[Pilot] Copying \(project) to \(target.name): \(progress.summary())"
                if request.isTerminal {
                    await Self.send("R", Data("\r\u{1B}[2K\(text)".utf8), to: client)
                } else if progress.percent / 10 != shown {
                    // An agent keeps every line it is shown.
                    await Self.send("R", Data((text + "\n").utf8), to: client)
                }
                shown = progress.percent / 10
            }
        }
        defer { ticker.cancel() }
        for try await event in events {
            ticker.cancel()
            _ = await ticker.result
            if request.isTerminal { await Self.send("R", Data("\r\u{1B}[2K".utf8), to: client) }
            if case .gone = event { Task { if (try? await updating.value) != nil { _ = try? await copy.end() } } }
            return event
        }
        throw CancellationError()
    }

    /// Starts copying a project to a Drone that was just chosen for it.
    func prepareCopy(of folder: String, on target: CommandRouteTarget) {
        Task {
            guard let copy = try? await copy(of: folder, on: target) else { return }
            await copy.fill()
        }
    }

    private func run(
        _ request: Request, in copy: DroneProjectCopy?, at place: DroneProjectCopy.Place, on target: CommandRouteTarget,
        token: UUID, client: DroneTerminalBridge, typed: Data, scratch: DroneScratchpad?, started: () -> Void
    ) async throws {
        // Running on this Mac again later is worth saying again.
        introduced = introduced.filter { !$0.hasPrefix(request.paneID.uuidString.lowercased() + "!") }
        guard let root = copy?.root ?? scratch?.root else { throw Failure.malformed }
        var notes = (request.agentMode == nil ? introduction(request, root: root, target: target)
                     : ["Starting a " + request.provider.rawValue + " subagent on " + target.name + " in " + place.folder + "."]) + Self.describe(place.changes, target: target)
        if !place.setup.installed.isEmpty {
            notes.append("Prepared dependencies on \(target.name) with \(place.setup.installed.joined(separator: ", ")).")
        }
        if !notes.isEmpty { await note(notes, isTerminal: request.isTerminal, client) }

        var paths = Self.paths(root: root, request: request, home: environment["HOME"]).map { ($0, place.folder) }
        if let scratch { paths += scratch.aliases.map { ($0, scratch.remote) } }
        let relative = String(request.folder.dropFirst(root.count))
        let command = DroneProjectSetup.portableCommand(request.command, home: environment["HOME"])
        let rewritten = PathRewriter.rewrite(request.agentMode == nil ? command : request.command, paths)
        var execution = request.agentMode.map { CommandRouteTools.claudeWorker(prompt: rewritten, mode: $0) } ?? rewritten
        if let mode = request.agentMode, request.provider != .claude, request.subscription == nil {
            let prefix = #"unset GEMINI_API_KEY GOOGLE_API_KEY AGY_ADC_AUTH OPENAI_API_KEY XAI_API_KEY KIMI_MODEL_API_KEY; export PATH="$HOME/.local/bin:$HOME/.kimi-code/bin:$HOME/.grok/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"; "#
            var args = DroneSubscription.arguments(request.provider, mode: mode)
            if request.provider == .agy { args += ["--print", rewritten] }
            if request.provider == .grok { args.append(rewritten) }
            let command = ([request.provider.rawValue] + args).map(DroneShellCommand.quoted).joined(separator: " ")
            execution = prefix + (request.provider == .codex || request.provider == .kimi
                ? "/usr/bin/printf '%s' " + DroneShellCommand.quoted(rewritten) + " | " + command : "exec " + command)
        }
        var privateFields: [Data] = []
        if request.subscription != nil, let mode = request.agentMode {
            let credential = try await self.credential(request.provider)
            privateFields = [try DroneSubscription.header(credential), Data(rewritten.utf8)]
            execution = DroneSubscription.launcher(provider: request.provider, executable: request.provider.rawValue,
                                                  arguments: DroneSubscription.arguments(request.provider, mode: mode), framed: false)
        }
        var fields = [place.folder + relative, request.isTerminal ? "1" : "0", request.rows, request.columns, request.shell,
                      execution].map { Data($0.utf8) } + privateFields
        if let copy { fields += await copy.loginEnvironment() } else {
            fields += await DroneProjectCopy.loginEnvironment(DroneShell(endpoint: target.endpoint))
        }
        place.setup.apply(to: &fields)
        try Task.checkCancellation()
        guard !client.isPeerGone else { return }

        let pipe = try await DronePipe.open(privateFields.isEmpty ? CommandRouteTools.runner : CommandRouteTools.subscriptionRunner,
                                            readerAcknowledges: true, endpoint: request.subscription ?? target.endpoint)
        let file = RoutedCommandFile(RoutedCommand(
            paneID: request.paneID, droneID: target.id, droneName: target.name, root: root, folder: place.folder,
            isTerminal: request.isTerminal, pipeID: pipe.id, scratch: scratch, agentWorkspace: request.agentMode == nil ? nil : token
        ), token: token, in: commands)
        started()
        preparing[token] = nil
        count(1, on: target.id)
        await Self.send("S", Data("\(file.token.uuidString.lowercased()) 0 0".utf8), to: client)
        let header = Self.encode(fields)
        do {
            try await pipe.write(header)
            try await pipe.flush()
        } catch {
            guard !Task.isCancelled else { return await pipe.abandon() }
            await end(Waiting(file: file, pipe: pipe))
            throw error
        }
        file.update { $0.isSent = true; $0.inputBase = UInt64(header.count) }
        try await follow(Waiting(file: file, pipe: pipe), in: copy, on: target,
                         from: RoutedCommandPosition(shown: 0, confirmed: 0), typed: typed, client: client)
    }

    /// Stays with a command until it ends, or until Pilot does.
    private func follow(
        _ command: Waiting, in copy: DroneProjectCopy?, on target: CommandRouteTarget,
        from position: RoutedCommandPosition, typed: Data, client: DroneTerminalBridge
    ) async throws {
        let pipe = command.pipe, file = command.file, value = file.value
        var result: Data?
        var failure: (any Error)?
        do {
            result = try await withTaskCancellationHandler {
                try await RoutedCommandRelay.run(pipe, file, from: position, typed: typed, client: client)
            } onCancel: { Task { await pipe.abandon() } }
        } catch { failure = error }
        // Pilot is closing. The command goes on, and so does its record.
        if Task.isCancelled { return await pipe.abandon() }
        if result == nil { await pipe.close() }

        // A stopped command may have changed files too.
        var notes: [String] = []
        do {
            if let copy {
                let changes = try await copy.end(requireSyncedWorkspace: value.agentWorkspace != nil)
                notes = Self.describe(changes, target: target)
                if value.agentWorkspace != nil {
                    if changes.conflicts.isEmpty {
                        try? await copy.removeSyncedWorkspace()
                    } else if result?.first == 0 { result = Data([1]) }
                }
            } else if value.agentWorkspace != nil { throw Failure.malformed }
        } catch {
            if value.agentWorkspace != nil {
                notes = ["Subagent changes could not be collected. Recover the workspace at " + value.folder + " on " + target.name + "."]
                if result?.first == 0 { result = Data([1]) }
            } else {
                notes = ["The files this command changed are still on \(target.name) and come back with the next command. "
                    + Self.explain(error, target: target)]
            }
        }
        if Task.isCancelled { return await pipe.abandon() }
        if let scratch = value.scratch {
            do {
                try await scratch.finish(DroneShell(endpoint: target.endpoint), records: commands)
            } catch {
                notes.append("Some scratchpad results couldn't be merged. Local edits were kept. Check \(scratch.remote) on \(target.name).")
                if result?.first == 0 { result = Data([1]) }
            }
        }
        if Task.isCancelled { return await pipe.abandon() }
        if !notes.isEmpty { await note(notes, isTerminal: value.isTerminal, client) }
        if var result {
            // The folder the command ended in, if it is one of the project's.
            let ended = String(decoding: result.dropFirst(), as: UTF8.self)
            result = result.prefix(1)
            if let path = value.returnPaths.first(where: { ended == $0.from || ended.hasPrefix($0.from + "/") }) {
                result += Data((path.to + ended.dropFirst(path.from.count)).utf8)
            }
            await Self.send("X", result, to: client)
        }
        // Only now can nothing be asked for again.
        release(file.token, pane: value.paneID)
        file.remove()
        count(-1, on: target.id)
        await pipe.close(waiting: false)
        if let failure { throw failure }
    }

    // MARK: Project copies

    private func copy(of folder: String, on target: CommandRouteTarget, workspace: UUID? = nil) async throws -> DroneProjectCopy? {
        let root: String
        do { root = try await DroneProjectSync.root(of: folder, environment: environment) } catch DroneProjectSync.Failure.notARepository { return nil }
        return try await copy(of: folder, root: root, on: target, workspace: workspace)
    }

    private func copy(of folder: String, root: String, on target: CommandRouteTarget, workspace: UUID? = nil) async throws -> DroneProjectCopy? {
        guard folder == root || folder.hasPrefix(root + "/") else { return nil }
        let shell = DroneShell(endpoint: target.endpoint)
        let key = target.id.uuidString + root
        if workspace == nil, let existing = copies[key] { return existing }
        // The same project on the same Drone is one copy, whichever pane asks,
        // so installed packages and build products there are used again.
        let digest = Array(SHA256.hash(data: Data(key.utf8)))
        let id = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        // Git commands run here, so the copy needs no history beyond HEAD.
        let sync = try await DroneProjectSync.open(directory: root, id: workspace ?? id, shell: shell, environment: environment, historyDepth: workspace == nil ? 1 : 50) { [recordSync, droneID = target.id] directory, tip in
            try await recordSync?(directory, tip, droneID)
        }
        if workspace == nil, let existing = copies[key] { return existing }
        let name = target.name
        let copy = DroneProjectCopy(sync: sync, shell: shell, root: root) { progress in
            Task { @MainActor in DroneCopyStatus.shared.set(progress, drone: name, root: root) }
        }
        if workspace == nil { copies[key] = copy }
        return copy
    }

    /// The ways a command can name the project's folder.
    private static func paths(root: String, request: Request, home: String?) -> [String] {
        var paths = [root]
        let relative = request.folder.dropFirst(root.count)
        if request.shownFolder != request.folder, request.shownFolder.hasSuffix(relative) {
            paths.append(String(request.shownFolder.dropLast(relative.count)))
        }
        if let home, !home.isEmpty {
            paths += paths.filter { $0.hasPrefix(home + "/") }.flatMap { path in
                ["~", "$HOME", "${HOME}"].map { $0 + path.dropFirst(home.count) }
            }
        }
        return paths.filter { $0.count > 1 }
    }

    // MARK: Messages

    private func introduction(_ request: Request, root: String, target: CommandRouteTarget) -> [String] {
        guard introduced.insert("\(request.paneID.uuidString.lowercased())\(target.id)\(root)").inserted else { return [] }
        return ["Commands now run on \(target.name), in a synced copy of \(root). Unselected files and files Git ignores aren't there. "
            + "git and gh still run on this Mac."]
    }

    static func describe(_ changes: DroneProjectSync.Changes, target: CommandRouteTarget) -> [String] {
        var notes: [String] = []
        if let commit = changes.conflictCommit {
            let names = changes.conflicts.prefix(5).joined(separator: ", ")
            let more = changes.conflicts.count > 5 ? " and \(changes.conflicts.count - 5) more" : ""
            notes.append("\(names)\(more) changed both here and on \(target.name). This Mac's version was kept. "
                + "To see the other one, run `git show \(commit.prefix(12)):<file>`.")
        }
        if let ref = changes.commitsRef { notes.append("Commits made on \(target.name) are in `\(ref)`.") }
        return notes
    }

    static func explain(_ error: any Error, target: CommandRouteTarget) -> String {
        switch error {
        case DronePipe.Failure.unavailable: "\(target.name) isn't connected. Choose another Mac under Run on, or Local."
        case DronePipe.Failure.closed: "\(target.name) ended this command."
        case DroneRemoteTerminalError.remote("unauthorized"): "\(target.name) doesn't let this Mac run commands. Allow terminals for it there."
        case DroneRemoteTerminalError.remote(let code) where code == DroneWireErrorCode.droneDraining:
            "\(target.name) isn't taking new work. Choose another Mac under Run on, or Local."
        case DroneProjectSync.Failure.git(let detail), DroneProjectSync.Failure.copyFailed(let detail):
            "The project couldn't be copied to \(target.name). \(detail)"
        default: "This couldn't run on \(target.name). \(error.localizedDescription)"
        }
    }

    /// Pilot's own words. Not `R`, which is counted as the command's output.
    private func note(_ notes: [String], isTerminal: Bool, _ client: DroneTerminalBridge) async {
        let end = isTerminal ? "\r\n" : "\n"
        await Self.send("N", Data(notes.map { "[Pilot] \($0)\(end)" }.joined().utf8), to: client)
    }

    private func fail(_ message: String, _ client: DroneTerminalBridge) async {
        // A command that never started is asked for again by its `pilot-route`.
        guard !Task.isCancelled else { return }
        await Self.send("N", Data("[Pilot] \(message)\r\n".utf8), to: client)
        await Self.send("X", Data([1]), to: client)
    }

    // MARK: Framing

    private nonisolated static func send(_ kind: String, _ data: Data, to client: DroneTerminalBridge) async {
        await RoutedCommandRelay.send(kind, data, to: client)
    }

    private nonisolated static func encode(_ fields: [Data]) -> Data {
        fields.reduce(into: RoutedCommandRelay.length(fields.count)) { $0 += RoutedCommandRelay.length($1.count) + $1 }
    }

    private nonisolated static func readMessage(from client: DroneTerminalBridge) async throws -> Message {
        let timeout = Task {
            try await Task.sleep(for: .seconds(10))
            client.close()
        }
        defer { timeout.cancel() }
        var buffer = Data()
        var fields: [String] = []
        while fields.count < (fields.first == "2" ? 5 : 9) {
            if buffer.count >= 4 {
                let size = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard size <= maximumRequestBytes else { throw Failure.malformed }
                if buffer.count >= 4 + size {
                    guard let text = String(data: buffer.dropFirst(4).prefix(size), encoding: .utf8), !text.utf8.contains(0) else { throw Failure.malformed }
                    fields.append(text)
                    buffer = Data(buffer.dropFirst(4 + size))
                    continue
                }
            }
            guard let data = await client.readInput() else { throw Failure.malformed }
            buffer.append(data)
        }
        if fields[0] == "2" {
            guard let pane = UUID(uuidString: fields[1]), let token = UUID(uuidString: fields[2]) else { throw Failure.malformed }
            return .resume(paneID: pane, token: token, position: .init(shown: UInt64(fields[3]), confirmed: UInt64(fields[4])), typed: buffer)
        }
        guard ["1", "3"].contains(fields[0]), let pane = UUID(uuidString: fields[1]), fields[2].hasPrefix("/"),
              let rows = UInt16(fields[5]), let columns = UInt16(fields[6]), rows > 0, columns > 0
        else { throw Failure.malformed }
        let parts = fields[4].components(separatedBy: "/")
        let agentMode = parts.first == "agent" && (2...3).contains(parts.count) ? parts.last : nil
        guard let provider = DroneSubscription.Provider(rawValue: parts.count == 3 ? parts[1] : "claude") else { throw Failure.malformed }
        guard (fields[0] == "3") == (agentMode != nil) else { throw Failure.malformed }
        if let agentMode {
            guard ["manual", "plan", "acceptEdits", "auto", "dontAsk"].contains(agentMode),
                  !fields[8].isEmpty, fields[8].utf8.count <= 65_536 else { throw Failure.malformed }
        }
        return .run(Request(
            paneID: pane, folder: fields[2], shownFolder: fields[3], isTerminal: fields[4] == "1", rows: String(rows), columns: String(columns),
            shell: fields[7].hasSuffix("/bash") ? "/bin/bash" : "/bin/zsh", command: fields[8], smartOnly: fields[4] == "worker" || agentMode != nil, agentMode: agentMode, provider: provider
        ), typed: buffer)
    }
}
