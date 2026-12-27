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
        var rows: String, columns: String, shell: String, command: String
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
    }) { DroneRunTargets.decide(paneID: $0, root: $1) }

    let folder: URL
    var isIdle: Bool { connections.isEmpty }
    private let recordSync: (@Sendable (URL, String, UUID) async throws -> Void)?
    private let decide: @MainActor (UUID, String?) async -> CommandRouteDecision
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
    private(set) var running: [UUID: Int] = [:]
    /// Which Drone each project folder's commands go to, for Smart.
    private(set) var lanes = DroneLanes()
    private(set) var runningByPane: [UUID: Int] = [:]
    private var activeRoutedSessions: [UUID: [(host: UUID, hostName: String, session: UUID, root: String)]] = [:]

    func activeRoutedTargets(for paneID: UUID) -> [(host: UUID, session: UUID)] {
        (activeRoutedSessions[paneID] ?? []).map { ($0.host, $0.session) }
    }

    init(
        folder: URL = CommandRouteTools.defaultFolder, environment: [String: String] = ProcessInfo.processInfo.environment,
        returnLimit: Duration = .seconds(60), endpoint: @escaping @MainActor (UUID) -> DronePipe.Endpoint = { _ in { nil } },
        recordSync: (@Sendable (URL, String, UUID) async throws -> Void)? = nil,
        decide: @escaping @MainActor (UUID, String?) async -> CommandRouteDecision
    ) {
        self.folder = folder
        self.returnLimit = returnLimit
        self.endpoint = endpoint
        self.environment = environment
        self.recordSync = recordSync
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
        running = [:]
        lanes = DroneLanes()
        runningByPane = [:]
        for (paneID, sessions) in activeRoutedSessions {
            for entry in sessions { LocalServerCatalog.shared.unregister(pane: paneID, session: entry.session) }
        }
        activeRoutedSessions = [:]
    }

    private var commands: URL { folder.appendingPathComponent("commands", isDirectory: true) }

    private func count(_ change: Int, on id: UUID, paneID: UUID, name: String, root: String) {
        let paneCount = runningByPane[paneID, default: 0] + change
        runningByPane[paneID] = paneCount > 0 ? paneCount : nil
        let next = running[id, default: 0] + change
        running[id] = next > 0 ? next : nil
        if change > 0 { lanes.began(root, on: id, name: name, now: Date()) } else { lanes.ended(root, on: id, now: Date()) }
    }

    /// Keeps a project folder's commands on one Drone while it is in use.
    func assignLane(_ root: String, to droneID: UUID, name: String, paneID: UUID) {
        lanes.assign(root, to: droneID, name: name, pane: paneID, now: Date())
    }

    // MARK: Commands from an earlier Pilot

    /// Holds on to a command, so its Drone doesn't end it, until its terminal
    /// or agent asks for it.
    private func wait(for file: RoutedCommandFile) {
        let command = file.value, token = file.token
        count(1, on: command.droneID, paneID: command.paneID, name: command.droneName, root: command.root)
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

    /// Ends commands nothing will come back for, and brings back their files.
    func forget(paneID: UUID) {
        lanes.forget(paneID: paneID)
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
        _ = try? await copy(of: value.root, on: target(of: value))?.end()
        command.file.remove()
        count(-1, on: value.droneID, paneID: value.paneID, name: value.droneName, root: value.root)
    }

    private func target(of command: RoutedCommand) -> CommandRouteTarget {
        CommandRouteTarget(id: command.droneID, name: command.droneName, endpoint: endpoint(command.droneID))
    }

    private func resume(
        _ token: UUID, paneID: UUID, from position: RoutedCommandPosition, typed: Data, client: DroneSocketBridge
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
            try await follow(command, in: try? await copy(of: value.root, on: target), on: target, from: position, typed: typed, client: client)
        } catch DroneRemoteTerminalError.remote {
            await fail("\(value.droneName) ended this command while Pilot was closed. Files it changed are back on this Mac.", client)
        }
    }

    /// Marks where a pane's next commands go; nil runs them on this Mac.
    func setDestination(_ name: String?, paneID: UUID) {
        let id = paneID.uuidString.lowercased()
        let mark = folder.appendingPathComponent("on/\(id)")
        introduced = introduced.filter { !$0.hasPrefix(id) }
        if let name { try? Data(name.utf8).write(to: mark, options: .atomic) } else { try? FileManager.default.removeItem(at: mark) }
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
            let bridge = DroneSocketBridge(connected: descriptor)
            let key = ObjectIdentifier(bridge)
            connections[key] = Task {
                await self.serve(bridge)
                await bridge.finishWriting()
                self.connections[key] = nil
            }
        }
    }

    // MARK: One command

    private func serve(_ client: DroneSocketBridge) async {
        guard let message = try? await Self.readMessage(from: client) else { return }
        let request: Request, rest: Data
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
        let target: CommandRouteTarget
        switch await decide(request.paneID, root) {
        case .local:
            return await Self.send("L", Data(), to: client)
        case .here(let reason):
            return await runHere(reason, request, client)
        case .refused(let message):
            return await fail(message, client)
        case .drone(let chosen):
            target = chosen
        }
        do {
            guard let root, let copy = try await copy(of: request.folder, root: root, on: target) else {
                return await Self.send("L", Data("This folder isn't in a Git project, so this ran on this Mac.".utf8), to: client)
            }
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
            } catch where target.isSmart {
                // Nothing has run yet, so running it here is safe.
                return await runHere(Self.explain(error, target: target) + " Commands run on this Mac for now.", request, client)
            }
            try await run(request, in: copy, at: place, on: target, client: client, typed: rest)
        } catch {
            await fail(Self.explain(error, target: target), client)
        }
    }

    /// Runs a command on this Mac and says why, once for each reason.
    private func runHere(_ reason: String, _ request: Request, _ client: DroneSocketBridge) async {
        guard !Task.isCancelled else { return }
        let isNew = introduced.insert(request.paneID.uuidString.lowercased() + "!" + reason).inserted
        await Self.send("L", Data((isNew ? reason : "").utf8), to: client)
    }

    private enum Preparation: Sendable { case ready(DroneProjectCopy.Place), notReady, gone }

    /// Brings the copy up to date and shows how a large one is getting on. A
    /// command stopped meanwhile leaves the copy running for the next one.
    private func prepare(
        _ copy: DroneProjectCopy, for request: Request, on target: CommandRouteTarget, client: DroneSocketBridge
    ) async throws -> Preparation {
        let limit = target.isSmart ? DroneProjectCopy.largeBytes : nil
        let updating = Task { try await copy.begin(limit: limit) }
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
        _ request: Request, in copy: DroneProjectCopy, at place: DroneProjectCopy.Place, on target: CommandRouteTarget,
        client: DroneSocketBridge, typed: Data
    ) async throws {
        // Running on this Mac again later is worth saying again.
        introduced = introduced.filter { !$0.hasPrefix(request.paneID.uuidString.lowercased() + "!") }
        let notes = introduction(request, copy: copy, target: target) + Self.describe(place.changes, target: target)
        if !notes.isEmpty { await note(notes, isTerminal: request.isTerminal, client) }

        let paths = Self.paths(root: copy.root, request: request, home: environment["HOME"])
        let relative = String(request.folder.dropFirst(copy.root.count))
        var fields = [place.folder + relative, request.isTerminal ? "1" : "0", request.rows, request.columns, request.shell,
                      PathRewriter.rewrite(request.command, paths.map { ($0, place.folder) })].map { Data($0.utf8) }
        fields += await copy.loginEnvironment()

        let pipe = try await DronePipe.open(CommandRouteTools.runner, readerAcknowledges: true, endpoint: target.endpoint)
        let file = RoutedCommandFile(RoutedCommand(
            paneID: request.paneID, droneID: target.id, droneName: target.name, root: copy.root, folder: place.folder,
            isTerminal: request.isTerminal, pipeID: pipe.id
        ), in: commands)
        count(1, on: target.id, paneID: file.value.paneID, name: target.name, root: copy.root)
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
        from position: RoutedCommandPosition, typed: Data, client: DroneSocketBridge
    ) async throws {
        let pipe = command.pipe, file = command.file, value = file.value
        activeRoutedSessions[value.paneID, default: []].append((host: target.id, hostName: target.name, session: pipe.id, root: value.root))
        LocalServerCatalog.shared.register(pane: value.paneID, host: target.id, session: pipe.id, root: value.root, hostName: target.name)
        let portSeedTask = Task {
            if let remote = await target.endpoint() as? DroneRemoteTerminalClient,
               let listeners = try? await remote.listeningPorts(session: pipe.id) {
                LocalServerCatalog.shared.updatePorts(host: target.id, session: pipe.id, listeners: listeners)
            }
        }
        defer {
            portSeedTask.cancel()
            activeRoutedSessions[value.paneID]?.removeAll { $0.session == pipe.id }
            if activeRoutedSessions[value.paneID]?.isEmpty == true { activeRoutedSessions[value.paneID] = nil }
            LocalServerCatalog.shared.unregister(pane: value.paneID, session: pipe.id)
        }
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
        do { if let copy { notes = Self.describe(try await copy.end(), target: target) } } catch {
            notes = ["The files this command changed are still on \(target.name) and come back with the next command. "
                + Self.explain(error, target: target)]
        }
        if Task.isCancelled { return await pipe.abandon() }
        if !notes.isEmpty { await note(notes, isTerminal: value.isTerminal, client) }
        if var result {
            // The folder the command ended in, if it is one of the project's.
            let ended = String(decoding: result.dropFirst(), as: UTF8.self)
            result = result.prefix(1)
            if ended == value.folder || ended.hasPrefix(value.folder + "/") {
                result += Data((value.root + ended.dropFirst(value.folder.count)).utf8)
            }
            await Self.send("X", result, to: client)
        }
        // Only now can nothing be asked for again.
        file.remove()
        count(-1, on: target.id, paneID: file.value.paneID, name: target.name, root: value.root)
        await pipe.close(waiting: false)
        if let failure { throw failure }
    }

    // MARK: Project copies

    private func copy(of folder: String, on target: CommandRouteTarget) async throws -> DroneProjectCopy? {
        let root: String
        do { root = try await DroneProjectSync.root(of: folder, environment: environment) } catch DroneProjectSync.Failure.notARepository { return nil }
        return try await copy(of: folder, root: root, on: target)
    }

    private func copy(of folder: String, root: String, on target: CommandRouteTarget) async throws -> DroneProjectCopy? {
        guard folder == root || folder.hasPrefix(root + "/") else { return nil }
        let shell = DroneShell(endpoint: target.endpoint)
        let key = target.id.uuidString + root
        if let existing = copies[key] { return existing }
        // The same project on the same Drone is one copy, whichever pane asks,
        // so installed packages and build products there are used again.
        let digest = Array(SHA256.hash(data: Data(key.utf8)))
        let id = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        // Git commands run here, so the copy needs no history beyond HEAD.
        let sync = try await DroneProjectSync.open(directory: root, id: id, shell: shell, environment: environment, historyDepth: 1) { [recordSync, droneID = target.id] directory, tip in
            try await recordSync?(directory, tip, droneID)
        }
        if let existing = copies[key] { return existing }
        let copy = DroneProjectCopy(sync: sync, shell: shell, root: root, droneID: target.id)
        copies[key] = copy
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

    private func introduction(_ request: Request, copy: DroneProjectCopy, target: CommandRouteTarget) -> [String] {
        guard introduced.insert("\(request.paneID.uuidString.lowercased())\(target.id)\(copy.root)").inserted else { return [] }
        return ["Commands now run on \(target.name), in a synced copy of \(copy.root). Files outside it and files Git ignores aren't there. "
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
    private func note(_ notes: [String], isTerminal: Bool, _ client: DroneSocketBridge) async {
        let end = isTerminal ? "\r\n" : "\n"
        await Self.send("N", Data(notes.map { "[Pilot] \($0)\(end)" }.joined().utf8), to: client)
    }

    private func fail(_ message: String, _ client: DroneSocketBridge) async {
        // A command that never started is asked for again by its `pilot-route`.
        guard !Task.isCancelled else { return }
        await Self.send("N", Data("[Pilot] \(message)\r\n".utf8), to: client)
        await Self.send("X", Data([1]), to: client)
    }

    // MARK: Framing

    private nonisolated static func send(_ kind: String, _ data: Data, to client: DroneSocketBridge) async {
        await RoutedCommandRelay.send(kind, data, to: client)
    }

    private nonisolated static func encode(_ fields: [Data]) -> Data {
        fields.reduce(into: RoutedCommandRelay.length(fields.count)) { $0 += RoutedCommandRelay.length($1.count) + $1 }
    }

    private nonisolated static func readMessage(from client: DroneSocketBridge) async throws -> Message {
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
        guard fields[0] == "1", let pane = UUID(uuidString: fields[1]), fields[2].hasPrefix("/"),
              let rows = UInt16(fields[5]), let columns = UInt16(fields[6]), rows > 0, columns > 0
        else { throw Failure.malformed }
        return .run(Request(
            paneID: pane, folder: fields[2], shownFolder: fields[3], isTerminal: fields[4] == "1", rows: String(rows), columns: String(columns),
            shell: fields[7].hasSuffix("/bash") ? "/bin/bash" : "/bin/zsh", command: fields[8]
        ), typed: buffer)
    }
}
