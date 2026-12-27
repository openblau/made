import CryptoKit
import Darwin
import Foundation
import os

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

// MARK: - Off-MainActor Command Route Server

/// Owns `~/.pilot/route` socket accept, frame decoding, cached Git-root lookup,
/// bounded project-copy/introduction caches, and warm `exec.v1` / fallback `DronePipe`
/// relay completely off `@MainActor`.
actor CommandRouteServer {
    struct ActiveRoutedSession: Sendable {
        var host: UUID
        var hostName: String
        var session: UUID
        var root: String
    }

    struct StateSnapshot: Sendable {
        var isRunning = false
        var generation: UInt64 = 0
        var running: [UUID: Int] = [:]
        var runningByPane: [UUID: Int] = [:]
        var preparing: [UUID: UUID] = [:]
        var pool = SmartCommandPool()
        var lanes = DroneLanes()
        var activeRoutedSessions: [UUID: [ActiveRoutedSession]] = [:]
        var connections = 0
    }

    struct Request: Sendable {
        var paneID: UUID, folder: String, shownFolder: String, isTerminal: Bool
        var rows: UInt16, columns: UInt16, xpixel: UInt16, ypixel: UInt16
        var shell: String, command: String
        var framed: Bool
        var smartOnly = false
        var agentMode: String? = nil
        var provider: DroneSubscription.Provider = .claude
        var subscription: DronePipe.Endpoint?
        var waitForCopy = false
    }

    private struct Waiting {
        var file: RoutedCommandFile
        var pipe: DronePipe?
        var warmSessionID: DroneSessionID?
        var warmStream: AsyncStream<RoutedWarmExecRelay.Event>?
        var warmContinuation: AsyncStream<RoutedWarmExecRelay.Event>.Continuation?
        var warmClient: (any DronePipeClient)?
        var warmSettled = false
    }

    private enum Message: Sendable {
        case run(Request, typed: Data)
        case resume(paneID: UUID, token: UUID, position: RoutedCommandPosition, typed: Data, framed: Bool)
    }

    private enum Failure: Error { case malformed }

    private struct StatStamp: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int

        static func of(_ path: String) -> StatStamp? {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            return StatStamp(dev: info.st_dev, ino: info.st_ino, mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec)
        }
    }

    private struct CachedRoot: Sendable {
        let root: String
        let folderStamp: StatStamp
        let gitPath: String
        let gitStamp: StatStamp
        let ancestors: [(path: String, stamp: StatStamp)]
        var lastUsed: ContinuousClock.Instant

        func isValid(for folder: String) -> Bool {
            guard StatStamp.of(folder) == folderStamp, StatStamp.of(gitPath) == gitStamp else { return false }
            for item in ancestors where StatStamp.of(item.path) != item.stamp { return false }
            return true
        }
    }

    private nonisolated static let maximumRequestBytes = 1_048_576
    static let maximumConnections = 64
    static let maximumCopies = 64
    static let maximumIntroduced = 512
    static let maximumCachedRoots = 256

    nonisolated let folder: URL
    nonisolated let stateLock = OSAllocatedUnfairLock<StateSnapshot>(initialState: StateSnapshot())
    private let recordSync: (@Sendable (URL, String, UUID) async throws -> Void)?
    private let usesLanes: @MainActor (UUID) -> Bool
    private let candidates: (@MainActor () -> [DroneSmartCandidate])?
    private let googleSignIn: (@MainActor (UUID) async throws -> Void)?
    private let subscription: @MainActor (UUID) -> DronePipe.Endpoint?
    private let credential: @Sendable (DroneSubscription.Provider) async throws -> Data
    private var pendingSmartSignIn: Task<UUID, any Error>?
    private var workerChecks: [String: Task<String, Never>] = [:]
    private var workerReadiness: [String: (status: String, checked: ContinuousClock.Instant)] = [:]
    private let decide: @Sendable (UUID, String?) async -> CommandRouteDecision
    private let endpoint: @Sendable (UUID) async -> DronePipe.Endpoint
    /// How long an agent's command may take to come back before it is ended.
    private let returnLimit: Duration
    private let environment: [String: String]

    private var waiting: [UUID: Waiting] = [:]
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var restoredReaders: [String: [UUID: String]] = [:]
    private var copies: [String: (copy: DroneProjectCopy, lastUsed: ContinuousClock.Instant)] = [:]
    private var introducedSet: Set<String> = []
    private var introducedOrder: [String] = []
    private var rootCache: [String: CachedRoot] = [:]
    private(set) var rootCacheHits = 0
    private(set) var rootCacheMisses = 0

    init(
        folder: URL,
        environment: [String: String],
        returnLimit: Duration,
        endpoint: @escaping @Sendable (UUID) async -> DronePipe.Endpoint,
        recordSync: (@Sendable (URL, String, UUID) async throws -> Void)?,
        usesLanes: @escaping @MainActor (UUID) -> Bool = { _ in true },
        candidates: (@MainActor () -> [DroneSmartCandidate])? = nil,
        subscription: @escaping @MainActor (UUID) -> DronePipe.Endpoint? = { _ in nil },
        googleSignIn: (@MainActor (UUID) async throws -> Void)? = nil,
        credential: @escaping @Sendable (DroneSubscription.Provider) async throws -> Data = DroneSubscription.credential,
        decide: @escaping @Sendable (UUID, String?) async -> CommandRouteDecision
    ) {
        self.folder = folder
        self.environment = environment
        self.returnLimit = returnLimit
        self.endpoint = endpoint
        self.recordSync = recordSync
        self.usesLanes = usesLanes
        self.candidates = candidates
        self.subscription = subscription
        self.googleSignIn = googleSignIn
        self.credential = credential
        self.decide = decide
    }

    var cachedCopyCount: Int { copies.count }
    var introducedCount: Int { introducedSet.count }
    var cachedRootCount: Int { rootCache.count }

    private var commands: URL { folder.appendingPathComponent("commands", isDirectory: true) }

    nonisolated static func bindListenerSocket(in folder: URL) throws -> Int32 {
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
        return descriptor
    }

    nonisolated func makeListenerSource(
        descriptor: Int32, queue: DispatchQueue, generation: UInt64
    ) -> any DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in
            while true {
                let fd = Darwin.accept(descriptor, nil, nil)
                guard fd >= 0 else { return }
                var user = uid_t.max, group = gid_t.max
                guard let self, getpeereid(fd, &user, &group) == 0, user == getuid(), self.tryReserveConnection() else {
                    close(fd)
                    continue
                }
                _ = fcntl(fd, F_SETFL, 0)
                let bridge = DroneSocketBridge(connected: fd)
                Task { await self.handleAccepted(bridge, generation: generation) }
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    nonisolated func tryReserveConnection() -> Bool {
        stateLock.withLock { state in
            guard state.connections < Self.maximumConnections else { return false }
            state.connections += 1
            return true
        }
    }

    nonisolated func releaseConnection() {
        stateLock.withLock { state in
            state.connections = max(0, state.connections - 1)
        }
    }

    private var isRunning: Bool { stateLock.withLock { $0.isRunning } }

    nonisolated func beginListening() -> UInt64 {
        stateLock.withLock { state in
            state.isRunning = true
            state.generation &+= 1
            return state.generation
        }
    }

    nonisolated func endListening() -> (generation: UInt64, activeSessions: [UUID: [ActiveRoutedSession]]) {
        stateLock.withLock { state in
            state.pool = SmartCommandPool()
            state.preparing.removeAll()
            state.isRunning = false
            state.generation &+= 1
            state.running.removeAll()
            state.runningByPane.removeAll()
            state.lanes = DroneLanes()
            let previousSessions = state.activeRoutedSessions
            state.activeRoutedSessions.removeAll()
            state.connections = 0
            return (state.generation, previousSessions)
        }
    }

    func restore(files: [RoutedCommandFile], generation: UInt64) {
        guard stateLock.withLock({ $0.isRunning && $0.generation == generation }) else { return }
        for file in files {
            let command = file.value
            restoredReaders[command.droneID.uuidString + command.root + (command.agentWorkspace?.uuidString ?? ""), default: [:]][file.token] = command.folder
            wait(for: file)
        }
    }

    func stop(generation: UInt64) async {
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
        let oldWaiting = waiting.values
        waiting.removeAll()
        for command in oldWaiting {
            if let pipe = command.pipe { await pipe.abandon() }
            command.warmContinuation?.finish()
        }
        let oldCopies = copies.values.map(\.copy)
        copies.removeAll()
        restoredReaders.removeAll()
        rootCache.removeAll()
        for copy in oldCopies { await copy.stop() }
        stateLock.withLock { state in
            guard state.generation == generation else { return }
            state.running.removeAll()
            state.runningByPane.removeAll()
            state.lanes = DroneLanes()
            state.connections = 0
        }
    }

    func handleAccepted(_ bridge: DroneSocketBridge, generation: UInt64) {
        guard stateLock.withLock({ $0.isRunning && $0.generation == generation }) else {
            bridge.close()
            releaseConnection()
            return
        }
        let key = ObjectIdentifier(bridge)
        activeTasks[key] = Task {
            await self.serve(bridge)
            await bridge.finishWriting()
            self.finishConnection(key)
        }
    }

    private func finishConnection(_ key: ObjectIdentifier) {
        activeTasks.removeValue(forKey: key)
        releaseConnection()
    }

    func clearIntroductions(for paneID: UUID) {
        let prefix = paneID.uuidString.lowercased()
        introducedSet = introducedSet.filter { !$0.hasPrefix(prefix) }
        introducedOrder.removeAll { $0.hasPrefix(prefix) }
    }

    func forget(paneID: UUID) {
        stateLock.withLock { state in
            state.pool.forget(pane: paneID)
            state.lanes.forget(paneID: paneID)
        }
        for (token, command) in waiting where command.file.value.paneID == paneID {
            Task { await self.end(token) }
        }
    }

    func prepareCopy(of folder: String, on target: CommandRouteTarget) {
        Task {
            guard let copy = try? await self.copy(of: folder, on: target) else { return }
            await copy.fill()
        }
    }

    /// Keeps a project folder's commands on one Drone while it is in use.
    nonisolated func assignLane(_ root: String, to droneID: UUID, name: String, paneID: UUID) {
        stateLock.withLock { $0.lanes.assign(root, to: droneID, name: name, pane: paneID, now: Date()) }
    }

    private func count(_ change: Int, on id: UUID, paneID: UUID, name: String, root: String) {
        stateLock.withLock { state in
            let paneCount = state.runningByPane[paneID, default: 0] + change
            state.runningByPane[paneID] = paneCount > 0 ? paneCount : nil
            let next = state.running[id, default: 0] + change
            state.running[id] = next > 0 ? next : nil
            if change > 0 {
                state.lanes.began(root, on: id, name: name, now: Date())
            } else {
                state.lanes.ended(root, on: id, now: Date())
            }
        }
    }

    private func release(_ token: UUID, pane: UUID) {
        let changed = stateLock.withLock { state in
            state.preparing[token] = nil
            return state.pool.release(token)
        }
        if changed { Task { @MainActor in NotificationCenter.default.post(name: .smartCommandPlacementChanged, object: pane) } }
    }

    private func recordIntroduced(_ key: String) -> Bool {
        guard introducedSet.insert(key).inserted else { return false }
        introducedOrder.append(key)
        while introducedOrder.count > Self.maximumIntroduced {
            introducedSet.remove(introducedOrder.removeFirst())
        }
        return true
    }

    private func removeIntroduced(prefix: String) {
        introducedSet = introducedSet.filter { !$0.hasPrefix(prefix) }
        introducedOrder.removeAll { $0.hasPrefix(prefix) }
    }

    // MARK: Restored Commands

    private func wait(for file: RoutedCommandFile) {
        let command = file.value, token = file.token
        count(1, on: command.droneID, paneID: command.paneID, name: command.droneName, root: command.root)
        Task {
            let ep = await endpoint(command.droneID)
            if command.isWarmExec {
                await self.waitWarm(file: file, endpoint: ep)
            } else {
                let pipe = await DronePipe.resume(command.pipeID, after: command.output.cursor, endpoint: ep)
                guard isRunning else { return await pipe.abandon() }
                waiting[token] = Waiting(file: file, pipe: pipe)
                if file.isStopped { return await end(token) }
                guard !command.isTerminal else { return }
                try? await Task.sleep(for: returnLimit)
                await end(token)
            }
        }
    }

    private func waitWarm(file: RoutedCommandFile, endpoint: @escaping DronePipe.Endpoint) async {
        let command = file.value, token = file.token
        let sessionID = DroneSessionID(rawValue: command.pipeID)
        let (stream, continuation) = AsyncStream<RoutedWarmExecRelay.Event>.makeStream()
        var entry = Waiting(
            file: file, pipe: nil, warmSessionID: sessionID,
            warmStream: stream, warmContinuation: continuation, warmClient: nil, warmSettled: false
        )
        waiting[token] = entry
        let deadline = ContinuousClock.now + .seconds(15)
        while isRunning, ContinuousClock.now < deadline {
            if let client = await endpoint(), client.supportsWarmExec {
                do {
                    try await client.attachWarmExec(
                        sessionID, afterSequence: command.output.cursor.sequence, inputOffset: command.inputEnd,
                        onOutput: { continuation.yield(.output($0)) },
                        onExit: { continuation.yield(.exited($0)); continuation.finish() },
                        onDisconnect: { continuation.finish() }
                    )
                    entry.warmClient = client
                    entry.warmSettled = true
                    if waiting[token] != nil { waiting[token] = entry }
                    break
                } catch {
                    entry.warmSettled = true
                    continuation.finish()
                    if waiting[token] != nil { waiting[token] = entry }
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard isRunning else { continuation.finish(); return }
        if !entry.warmSettled {
            entry.warmSettled = true
            continuation.finish()
            if waiting[token] != nil { waiting[token] = entry }
        }
        if file.isStopped { return await end(token) }
        guard !command.isTerminal else { return }
        try? await Task.sleep(for: returnLimit)
        await end(token)
    }

    private func end(_ token: UUID) async {
        guard let command = waiting.removeValue(forKey: token) else { return }
        await end(command)
    }

    private func end(_ command: Waiting) async {
        let value = command.file.value
        if let pipe = command.pipe {
            while await !pipe.isSettled {
                guard isRunning else { return await pipe.abandon() }
                try? await Task.sleep(for: .milliseconds(250))
            }
            await pipe.close()
        } else if let sessionID = command.warmSessionID {
            try? await command.warmClient?.closeWarmExec(sessionID)
            command.warmContinuation?.finish()
        }
        _ = try? await copy(of: value.root, on: await target(of: value), workspace: value.agentWorkspace)?.end(token: command.file.token)
        if let scratch = value.scratch { try? await scratch.finish(DroneShell(endpoint: await endpoint(value.droneID)), records: commands) }
        command.file.remove()
        count(-1, on: value.droneID, paneID: value.paneID, name: value.droneName, root: value.root)
    }

    private func target(of command: RoutedCommand) async -> CommandRouteTarget {
        CommandRouteTarget(id: command.droneID, name: command.droneName, endpoint: await endpoint(command.droneID))
    }

    private func resume(
        _ token: UUID, paneID: UUID, from position: RoutedCommandPosition,
        typed: Data, framed: Bool, client: DroneSocketBridge
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while waiting[token] == nil, stateLock.withLock({ $0.running.values.reduce(0, +) }) > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let initial = waiting[token], initial.file.value.paneID == paneID else {
            return await fail("This command has already ended.", client)
        }
        if initial.file.value.isWarmExec {
            while let current = waiting[token], !current.warmSettled {
                if Task.isCancelled { return }
                if client.isPeerGone {
                    if current.file.isStopped { await end(token) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        guard let command = waiting.removeValue(forKey: token), command.file.value.paneID == paneID else {
            return await fail("This command has already ended.", client)
        }
        if let pipe = command.pipe {
            while await !pipe.isSettled {
                if Task.isCancelled { return await pipe.abandon() }
                if client.isPeerGone {
                    if command.file.isStopped { await end(command) } else { waiting[token] = command }
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        let value = command.file.value
        let routeTarget = await target(of: value)
        guard value.isSent else {
            await fail("Pilot closed before this command reached \(value.droneName). Run it again.", client)
            return await end(command)
        }
        let next = position.confirmed == value.inputEnd ? value.inputEnd : value.inputStart
        await Self.send("S", Data("\(token.uuidString.lowercased()) \(value.output.shown) \(next)".utf8), to: client)
        do {
            if value.isWarmExec, let sessionID = command.warmSessionID, let warmStream = command.warmStream,
               let warmClient = command.warmClient {
                try await followWarm(
                    file: command.file, sessionID: sessionID, stream: warmStream, remoteClient: warmClient,
                    in: try? await copy(of: value.root, on: routeTarget), on: routeTarget,
                    from: position, typed: typed, framed: framed, client: client
                )
            } else if command.pipe != nil {
                try await followPipe(
                    command, in: try? await copy(of: value.root, on: routeTarget), on: routeTarget,
                    from: position, typed: typed, framed: framed, client: client
                )
            } else {
                await fail("\(value.droneName) ended this command while Pilot was closed. Files it changed are back on this Mac.", client)
            }
        } catch DroneRemoteTerminalError.remote {
            await fail("\(value.droneName) ended this command while Pilot was closed. Files it changed are back on this Mac.", client)
        }
    }

    // MARK: Serving One Command

    private func serve(_ client: DroneSocketBridge) async {
        guard let message = try? await Self.readMessage(from: client) else { return }
        var request: Request
        let rest: Data
        switch message {
        case .run(let command, let typed):
            (request, rest) = (command, typed)
        case .resume(let paneID, let token, let position, let typed, let framed):
            do { try await resume(token, paneID: paneID, from: position, typed: typed, framed: framed, client: client) } catch {
                await fail("This command couldn't be continued. \(error.localizedDescription)", client)
            }
            return
        }
        let needsRoot = await usesLanes(request.paneID)
        var root = needsRoot || request.agentMode != nil ? try? await resolveGitRoot(of: request.folder) : nil
        if request.agentMode != nil, root == nil {
            return await fail("Smart subagents need a Git workspace.", client)
        }
        var plan: DroneScratchpad.Plan?
        let reservation = UUID()
        defer { release(reservation, pane: request.paneID) }
        let target: CommandRouteTarget
        request.waitForCopy = request.agentMode != nil
        switch await decide(request.paneID, request.agentMode == nil ? root : nil) {
        case .local:
            return await Self.send("L", Data(), to: client)
        case .here(let reason):
            return await runHere(reason, request, client)
        case .refused(let message):
            return await fail(message, client)
        case .drone(let chosen):
            if !needsRoot, request.agentMode == nil { root = try? await resolveGitRoot(of: request.folder) }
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
                let paneID = request.paneID, isTerminal = request.isTerminal, command = request.command
                let child = isTerminal ? nil : stateLock.withLock { $0.pool.child(for: command, pane: paneID) }
                // Avoid falling back to a burst of heavy local builds while
                // Smart prepares fresh copies for parallel subagent work.
                request.waitForCopy = request.agentMode != nil || !request.isTerminal && (plan != nil || request.smartOnly || child != nil || stateLock.withLock { !$0.pool.drones(for: paneID).isEmpty })
                var unavailable: [UUID: String] = [:]
                var unsignedGoogleWorker: UUID?
                var unpreparedGoogleWorker: UUID?
                var offeredLogin = false
                while true {
                    let eligible = await candidates().filter { unavailable[$0.id] == nil }
                    guard let pick = stateLock.withLock({ $0.pool.reserve(reservation, pane: paneID, root: root, child: child,
                                                  isTerminal: isTerminal, home: chosen.id, candidates: eligible) }) else {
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
                    stateLock.withLock { $0.preparing[reservation] = pick.id }
                    await MainActor.run { NotificationCenter.default.post(name: .smartCommandPlacementChanged, object: request.paneID) }
                    let candidate = CommandRouteTarget(id: pick.id, name: pick.name, isSmart: true, endpoint: await endpoint(pick.id))
                    if request.agentMode != nil {
                        request.subscription = request.provider == .agy ? nil : await subscription(candidate.id)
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
                    request.subscription = request.provider == .agy ? nil : await subscription(chosen.id)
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
                if let scratch, isRunning {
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
                switch try await prepare(copy, token: reservation, for: request, on: target, client: client) {
                case .gone: return
                case .notReady:
                    Task { await copy.fill() }
                    let project = (copy.root as NSString).lastPathComponent
                    return await runHere("Copying \(project) to \(target.name). Commands run on this Mac until it's there.", request, client)
                case .ready(let ready): place = ready
                }
            } catch let error as DroneProjectSetup.Failure {
                return await fail(CommandRouter.explain(error, target: target), client)
            } catch where target.isSmart {
                // Nothing has run yet, so running it here is safe.
                if request.agentMode != nil { return await fail(CommandRouter.explain(error, target: target), client) }
                return await runHere(CommandRouter.explain(error, target: target) + " Commands run on this Mac for now.", request, client)
            }
            do { try await run(request, in: copy, at: place, on: target, token: reservation, client: client, typed: rest,
                          scratch: scratch, started: { scratch = nil; discardUnusedWorkspace = false })
            } catch {
                _ = try? await copy.end(token: reservation)
                throw error
            }
        } catch {
            await fail(CommandRouter.explain(error, target: target), client)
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
    private func runHere(_ reason: String, _ request: Request, _ client: DroneSocketBridge) async {
        guard !Task.isCancelled else { return }
        if request.agentMode != nil { return await fail(reason, client) }
        let isNew = recordIntroduced(request.paneID.uuidString.lowercased() + "!" + reason)
        await Self.send("L", Data((isNew ? reason : "").utf8), to: client)
    }

    private enum Preparation: Sendable { case ready(DroneProjectCopy.Place), notReady, gone }

    private func prepare(
        _ copy: DroneProjectCopy, token: UUID, for request: Request, on target: CommandRouteTarget, client: DroneSocketBridge
    ) async throws -> Preparation {
        let limit = target.isSmart && !request.waitForCopy ? DroneProjectCopy.largeBytes : nil
        let relative = String(request.folder.dropFirst(copy.root.count))
        let needsNode = request.agentMode == nil && DroneProjectSetup.needsNode(request.command)
        let updating = Task { try await copy.begin(token: token, limit: limit, relative: relative, requireNode: needsNode) }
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
            if case .gone = event { Task { if (try? await updating.value) != nil { _ = try? await copy.end(token: token) } } }
            return event
        }
        throw CancellationError()
    }

    private func run(
        _ request: Request, in copy: DroneProjectCopy?, at place: DroneProjectCopy.Place, on target: CommandRouteTarget,
        token: UUID, client: DroneSocketBridge, typed: Data, scratch: DroneScratchpad?, started: () -> Void
    ) async throws {
        // Running on this Mac again later is worth saying again.
        removeIntroduced(prefix: request.paneID.uuidString.lowercased() + "!")
        guard let root = copy?.root ?? scratch?.root else { throw Failure.malformed }
        var notes = (request.agentMode == nil ? introduction(request, root: root, target: target)
                     : ["Starting a " + request.provider.rawValue + " subagent on " + target.name + " in " + place.folder + "."]) + CommandRouter.describe(place.changes, target: target)
        if !place.setup.installed.isEmpty {
            notes.append("Prepared dependencies on \(target.name) with \(place.setup.installed.joined(separator: ", ")).")
        }
        if !notes.isEmpty { await note(notes, isTerminal: request.isTerminal, client) }

        var paths = Self.paths(root: root, request: request, home: environment["HOME"]).map { ($0, place.folder) }
        if let scratch { paths += scratch.aliases.map { ($0, scratch.remote) } }
        let relative = String(request.folder.dropFirst(root.count))
        let command = DroneProjectSetup.portableCommand(request.command, home: environment["HOME"])
        let rewritten = PathRewriter.rewrite(request.agentMode == nil ? command : request.command, paths)
        if request.agentMode == nil, scratch == nil, let copy, let remoteClient = await target.endpoint(), remoteClient.supportsWarmExec {
            started()
            stateLock.withLock { $0.preparing[token] = nil }
            try await runWarm(
                request, token: token, in: copy, at: place, remoteFolder: place.folder + relative,
                rewrittenCommand: place.setup.export + rewritten, on: target, remoteClient: remoteClient,
                client: client, typed: typed
            )
            return
        }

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
        var fields = [place.folder + relative, request.isTerminal ? "1" : "0", String(request.rows), String(request.columns), request.shell,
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
        stateLock.withLock { $0.preparing[token] = nil }
        count(1, on: target.id, paneID: request.paneID, name: target.name, root: root)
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
        try await followPipe(Waiting(file: file, pipe: pipe), in: copy, on: target,
                         from: RoutedCommandPosition(shown: 0, confirmed: 0), typed: typed, framed: request.framed, client: client)
    }

    private func registerRoutedSession(
        paneID: UUID, host: UUID, hostName: String, session: UUID, root: String, endpoint: @escaping DronePipe.Endpoint
    ) async -> Task<Void, Never> {
        stateLock.withLock { state in
            state.activeRoutedSessions[paneID, default: []].append(
                ActiveRoutedSession(host: host, hostName: hostName, session: session, root: root)
            )
        }
        await MainActor.run {
            LocalServerCatalog.shared.register(pane: paneID, host: host, session: session, root: root, hostName: hostName)
        }
        return Task {
            if let remote = await endpoint() as? DroneRemoteTerminalClient,
               let listeners = try? await remote.listeningPorts(session: session) {
                await MainActor.run {
                    LocalServerCatalog.shared.updatePorts(host: host, session: session, listeners: listeners)
                }
            }
        }
    }

    private func unregisterRoutedSession(paneID: UUID, session: UUID, seedTask: Task<Void, Never>) {
        seedTask.cancel()
        stateLock.withLock { state in
            state.activeRoutedSessions[paneID]?.removeAll { $0.session == session }
            if state.activeRoutedSessions[paneID]?.isEmpty == true { state.activeRoutedSessions[paneID] = nil }
        }
        Task { @MainActor in LocalServerCatalog.shared.unregister(pane: paneID, session: session) }
    }

    private func runWarm(
        _ request: Request, token: UUID, in copy: DroneProjectCopy, at place: DroneProjectCopy.Place,
        remoteFolder: String, rewrittenCommand: String, on target: CommandRouteTarget,
        remoteClient: any DronePipeClient, client: DroneSocketBridge, typed: Data
    ) async throws {
        let (stream, continuation) = AsyncStream<RoutedWarmExecRelay.Event>.makeStream()
        let startBody = DroneExecStartBody(
            workingDirectory: remoteFolder,
            copyFolder: copy.relativeCopyFolder,
            shell: request.shell,
            command: rewrittenCommand,
            tty: request.isTerminal,
            columns: request.columns,
            rows: request.rows,
            xpixel: request.xpixel,
            ypixel: request.ypixel,
            environment: [:],
            captureCWD: request.isTerminal
        )
        let (sessionID, _) = try await remoteClient.startWarmExec(
            startBody,
            onOutput: { continuation.yield(.output($0)) },
            onExit: { continuation.yield(.exited($0)); continuation.finish() },
            onDisconnect: { continuation.finish() }
        )
        var record = RoutedCommand(
            paneID: request.paneID, droneID: target.id, droneName: target.name, root: copy.root, folder: place.folder,
            isTerminal: request.isTerminal, pipeID: sessionID.rawValue, isWarmExec: true
        )
        record.isSent = true
        let file = RoutedCommandFile(record, token: token, in: commands)
        count(1, on: target.id, paneID: file.value.paneID, name: target.name, root: copy.root)
        await Self.send("S", Data("\(file.token.uuidString.lowercased()) 0 0".utf8), to: client)
        try await followWarm(
            file: file, sessionID: sessionID, stream: stream, remoteClient: remoteClient,
            in: copy, on: target, from: RoutedCommandPosition(shown: 0, confirmed: 0),
            typed: typed, framed: request.framed, client: client
        )
    }

    private func followWarm(
        file: RoutedCommandFile, sessionID: DroneSessionID, stream: AsyncStream<RoutedWarmExecRelay.Event>,
        remoteClient: any DronePipeClient, in copy: DroneProjectCopy?, on target: CommandRouteTarget,
        from position: RoutedCommandPosition, typed: Data, framed: Bool, client: DroneSocketBridge
    ) async throws {
        let value = file.value
        let portSeedTask = await registerRoutedSession(
            paneID: value.paneID, host: target.id, hostName: target.name,
            session: sessionID.rawValue, root: value.root, endpoint: target.endpoint
        )
        defer { unregisterRoutedSession(paneID: value.paneID, session: sessionID.rawValue, seedTask: portSeedTask) }
        var result: RoutedWarmExecRelay.Result?
        var failure: (any Error)?
        do {
            result = try await RoutedWarmExecRelay.run(
                sessionID: sessionID, stream: stream, remoteClient: remoteClient, file: file,
                from: position, typed: typed, framed: framed, client: client
            )
        } catch { failure = error }
        if Task.isCancelled { return }
        if result == nil { try? await remoteClient.closeWarmExec(sessionID) }

        var notes: [String] = []
        do {
            if let copy {
                notes = CommandRouter.describe(try await copy.end(token: file.token, remoteGeneration: result?.dirtyGeneration), target: target)
            }
        } catch {
            notes = ["The files this command changed are still on \(target.name) and come back with the next command. "
                + CommandRouter.explain(error, target: target)]
        }
        if Task.isCancelled { return }
        if !notes.isEmpty { await note(notes, isTerminal: value.isTerminal, client) }
        if let result {
            var exitPayload = Data([result.exitCode])
            if let ended = result.cwd, ended == value.folder || ended.hasPrefix(value.folder + "/") {
                exitPayload += Data((value.root + ended.dropFirst(value.folder.count)).utf8)
            }
            await Self.send("X", exitPayload, to: client)
        }
        file.remove()
        count(-1, on: target.id, paneID: file.value.paneID, name: target.name, root: value.root)
        try? await remoteClient.closeWarmExec(sessionID)
        if let failure { throw failure }
    }

    private func followPipe(
        _ command: Waiting, in copy: DroneProjectCopy?, on target: CommandRouteTarget,
        from position: RoutedCommandPosition, typed: Data, framed: Bool, client: DroneSocketBridge
    ) async throws {
        guard let pipe = command.pipe else { return }
        let file = command.file, value = file.value
        let portSeedTask = await registerRoutedSession(
            paneID: value.paneID, host: target.id, hostName: target.name,
            session: pipe.id, root: value.root, endpoint: target.endpoint
        )
        defer { unregisterRoutedSession(paneID: value.paneID, session: pipe.id, seedTask: portSeedTask) }
        var result: Data?
        var failure: (any Error)?
        do {
            result = try await withTaskCancellationHandler {
                try await RoutedCommandRelay.run(pipe, file, from: position, typed: typed, framed: framed, client: client)
            } onCancel: { Task { await pipe.abandon() } }
        } catch { failure = error }
        if Task.isCancelled { return await pipe.abandon() }
        if result == nil { await pipe.close() }

        var notes: [String] = []
        do {
            if let copy {
                let changes = try await copy.end(token: file.token, requireSyncedWorkspace: value.agentWorkspace != nil)
                notes = CommandRouter.describe(changes, target: target)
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
                    + CommandRouter.explain(error, target: target)]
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
        count(-1, on: target.id, paneID: file.value.paneID, name: target.name, root: value.root)
        await pipe.close(waiting: false)
        if let failure { throw failure }
    }

}

// MARK: - Cached Git Roots and Project Copies

extension CommandRouteServer {

    func resolveGitRoot(of folder: String) async throws -> String? {
        if var cached = rootCache[folder] {
            if cached.isValid(for: folder) {
                cached.lastUsed = .now
                rootCache[folder] = cached
                rootCacheHits += 1
                return cached.root
            }
            rootCache.removeValue(forKey: folder)
        }
        rootCacheMisses += 1
        let root: String
        do {
            root = try await DroneProjectSync.root(of: folder, environment: environment)
        } catch DroneProjectSync.Failure.notARepository {
            return nil
        }
        guard folder == root || folder.hasPrefix(root + "/") else { return nil }
        if let folderStamp = StatStamp.of(folder),
           let gitStamp = StatStamp.of(root + "/.git") {
            var ancestors: [(path: String, stamp: StatStamp)] = []
            var cursor = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL
            let rootPath = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL.path
            while cursor.path != rootPath && cursor.path.hasPrefix(rootPath + "/") {
                cursor = cursor.deletingLastPathComponent()
                if cursor.path != rootPath, let stamp = StatStamp.of(cursor.path) {
                    ancestors.append((cursor.path, stamp))
                }
            }
            while rootCache.count >= Self.maximumCachedRoots,
                  let oldest = rootCache.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                rootCache.removeValue(forKey: oldest)
            }
            rootCache[folder] = CachedRoot(
                root: root, folderStamp: folderStamp, gitPath: root + "/.git",
                gitStamp: gitStamp, ancestors: ancestors, lastUsed: .now
            )
        }
        return root
    }

    private func invalidateRootCache(under root: String) {
        rootCache = rootCache.filter { _, entry in entry.root != root }
    }

    private func copy(of folder: String, on target: CommandRouteTarget, workspace: UUID? = nil) async throws -> DroneProjectCopy? {
        guard let root = try await resolveGitRoot(of: folder) else { return nil }
        return try await copy(of: folder, root: root, on: target, workspace: workspace)
    }

    private func copy(of folder: String, root: String, on target: CommandRouteTarget, workspace: UUID? = nil) async throws -> DroneProjectCopy? {
        guard folder == root || folder.hasPrefix(root + "/") else { return nil }
        let shell = DroneShell(endpoint: target.endpoint)
        let key = target.id.uuidString + root + (workspace?.uuidString ?? "")
        if var existing = copies[key] {
            existing.lastUsed = .now
            copies[key] = existing
            return existing.copy
        }
        let digest = Array(SHA256.hash(data: Data(key.utf8)))
        let id = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        let sync = try await DroneProjectSync.open(
            directory: root, id: workspace ?? id, shell: shell, environment: environment, historyDepth: workspace == nil ? 1 : 50,
            onRootInvalidated: { [weak self] in Task { await self?.invalidateRootCache(under: root) } }
        ) { [recordSync, droneID = target.id] directory, tip in
            try await recordSync?(directory, tip, droneID)
        }
        if var existing = copies[key] {
            await sync.stopWatcher()
            existing.lastUsed = .now
            copies[key] = existing
            return existing.copy
        }
        await evictIdleCopiesIfNeeded()
        let copy = DroneProjectCopy(sync: sync, shell: shell, root: root, droneID: target.id, restored: restoredReaders.removeValue(forKey: key) ?? [:])
        copies[key] = (copy, .now)
        return copy
    }

    private func evictIdleCopiesIfNeeded() async {
        while copies.count >= Self.maximumCopies {
            let sorted = copies.sorted { $0.value.lastUsed < $1.value.lastUsed }
            var evicted = false
            for (key, entry) in sorted {
                if await entry.copy.isIdle {
                    copies.removeValue(forKey: key)
                    await entry.copy.stop()
                    evicted = true
                    break
                }
            }
            if !evicted { break }
        }
    }

}

// MARK: - Command Protocol

extension CommandRouteServer {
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

    private func introduction(_ request: Request, root: String, target: CommandRouteTarget) -> [String] {
        guard recordIntroduced("\(request.paneID.uuidString.lowercased())\(target.id)\(root)") else { return [] }
        return ["Commands now run on \(target.name), in a synced copy of \(root). Unselected files and files Git ignores aren't there. "
            + "git and gh still run on this Mac."]
    }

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
        func expectedCount() -> Int {
            switch fields.first {
            case "2", "5": 5
            case "4": 11
            default: 9
            }
        }
        while fields.count < expectedCount() {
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
        if fields[0] == "2" || fields[0] == "5" {
            guard let pane = UUID(uuidString: fields[1]), let token = UUID(uuidString: fields[2]) else { throw Failure.malformed }
            return .resume(paneID: pane, token: token, position: .init(shown: UInt64(fields[3]), confirmed: UInt64(fields[4])),
                           typed: buffer, framed: fields[0] == "5")
        }
        let parts = fields[4].components(separatedBy: "/")
        let mode = parts.first == "agent" && (2...3).contains(parts.count) ? parts.last : nil
        guard let provider = DroneSubscription.Provider(rawValue: parts.count == 3 ? parts[1] : "claude"),
              mode == nil || ["manual", "plan", "acceptEdits", "auto", "dontAsk"].contains(mode!),
              mode == nil || (!fields.last!.isEmpty && fields.last!.utf8.count <= 65_536)
        else { throw Failure.malformed }
        let smartOnly = mode != nil || fields[4] == "worker"
        if fields[0] == "4" {
            guard let pane = UUID(uuidString: fields[1]), fields[2].hasPrefix("/"),
                  let rows = UInt16(fields[5]), let columns = UInt16(fields[6]),
                  let xpixel = UInt16(fields[7]), let ypixel = UInt16(fields[8]),
                  rows > 0, columns > 0
            else { throw Failure.malformed }
            return .run(Request(
                paneID: pane, folder: fields[2], shownFolder: fields[3], isTerminal: fields[4] == "1",
                rows: rows, columns: columns, xpixel: xpixel, ypixel: ypixel,
                shell: fields[9].hasSuffix("/bash") ? "/bin/bash" : "/bin/zsh", command: fields[10], framed: true, smartOnly: smartOnly, agentMode: mode, provider: provider
            ), typed: buffer)
        }
        guard fields[0] == (mode == nil ? "1" : "3"), let pane = UUID(uuidString: fields[1]), fields[2].hasPrefix("/"),
              let rows = UInt16(fields[5]), let columns = UInt16(fields[6]), rows > 0, columns > 0
        else { throw Failure.malformed }
        return .run(Request(
            paneID: pane, folder: fields[2], shownFolder: fields[3], isTerminal: fields[4] == "1",
            rows: rows, columns: columns, xpixel: 0, ypixel: 0,
            shell: fields[7].hasSuffix("/bash") ? "/bin/bash" : "/bin/zsh", command: fields[8], framed: false, smartOnly: smartOnly, agentMode: mode, provider: provider
        ), typed: buffer)
    }
}

// MARK: - MainActor Facade

/// Runs a terminal's commands on the Drone chosen for its pane.
///
/// The terminal and the agent in it stay on this Mac, with their sign-ins.
/// `pilot-route` asks here over a socket in a folder only this user can open.
/// All socket accept, decoding, git-root caching, sync coordination, and relay
/// execute off `@MainActor` inside `CommandRouteServer`.
@MainActor
final class CommandRouter {
    weak var workspaceStore: WorkspaceStore?
    static let shared = CommandRouter(endpoint: { DroneRunTargets.endpoint($0) }, recordSync: { directory, tip, droneID in
        try await DroneStore.shared.recordProjectSync(root: directory, tip: tip, droneID: droneID)
    }, usesLanes: { TerminalRunTargetStore.isSmart(paneID: $0) }, candidates: { DroneStore.shared.commandCandidates() }, subscription: { DroneSubscription.endpoint(for: $0) },
       googleSignIn: { try await DroneGoogleSignIn.authorize(id: $0) }) { DroneRunTargets.decide(paneID: $0, root: $1) }

    let folder: URL
    let server: CommandRouteServer
    private let acceptQueue = DispatchQueue(label: "app.blau.pilot.command-route.accept")
    private var listener: (any DispatchSourceRead)?

    var isIdle: Bool { server.stateLock.withLock { $0.connections == 0 } }
    var running: [UUID: Int] { server.stateLock.withLock { $0.running } }
    var lanes: DroneLanes { server.stateLock.withLock { $0.lanes } }
    var runningByPane: [UUID: Int] { server.stateLock.withLock { $0.runningByPane } }

    var preparing: [UUID: UUID] { server.stateLock.withLock { $0.preparing } }

    func observeSubagent(pane: UUID, child: String, command: String) {
        server.stateLock.withLock { $0.pool.observe(pane: pane, child: child, command: command) }
    }

    func activeDrones(for pane: UUID) -> Set<UUID> { server.stateLock.withLock { $0.pool.drones(for: pane) } }

    func activeRoutedTargets(for paneID: UUID) -> [(host: UUID, session: UUID)] {
        server.stateLock.withLock { ($0.activeRoutedSessions[paneID] ?? []).map { ($0.host, $0.session) } }
    }

    init(
        folder: URL = CommandRouteTools.defaultFolder, environment: [String: String] = ProcessInfo.processInfo.environment,
        returnLimit: Duration = .seconds(60), endpoint: @escaping @MainActor (UUID) -> DronePipe.Endpoint = { _ in { nil } },
        recordSync: (@Sendable (URL, String, UUID) async throws -> Void)? = nil,
        usesLanes: @escaping @MainActor (UUID) -> Bool = { _ in true },
        candidates: (@MainActor () -> [DroneSmartCandidate])? = nil,
        subscription: @escaping @MainActor (UUID) -> DronePipe.Endpoint? = { _ in nil },
        googleSignIn: (@MainActor (UUID) async throws -> Void)? = nil,
        credential: @escaping @Sendable (DroneSubscription.Provider) async throws -> Data = DroneSubscription.credential,
        decide: @escaping @MainActor (UUID, String?) async -> CommandRouteDecision
    ) {
        self.folder = folder
        server = CommandRouteServer(
            folder: folder,
            environment: environment,
            returnLimit: returnLimit,
            endpoint: { id in await MainActor.run { endpoint(id) } },
            recordSync: recordSync, usesLanes: usesLanes, candidates: candidates, subscription: subscription, googleSignIn: googleSignIn, credential: credential,
            decide: { paneID, root in await decide(paneID, root) }
        )
    }

    /// Keeps a project folder's commands on one Drone while it is in use.
    func assignLane(_ root: String, to droneID: UUID, name: String, paneID: UUID) {
        server.assignLane(root, to: droneID, name: name, paneID: paneID)
    }

    func start() throws {
        guard listener == nil else { return }
        try CommandRouteTools.install(in: folder)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("on").path)) ?? [] {
            if let pane = UUID(uuidString: name) { updateSmartMark(pane) }
        }
        let descriptor = try CommandRouteServer.bindListenerSocket(in: folder)
        let files = RoutedCommandFile.load(from: folder.appendingPathComponent("commands", isDirectory: true))
        let routeServer = server
        let generation = routeServer.beginListening()
        let source = routeServer.makeListenerSource(descriptor: descriptor, queue: acceptQueue, generation: generation)
        Task { await routeServer.restore(files: files, generation: generation) }
        listener = source
    }

    func stop() {
        guard let listener else { return }
        listener.cancel()
        self.listener = nil
        unlink(folder.appendingPathComponent("route").path)
        let routeServer = server
        let (stopGeneration, activeSessions) = routeServer.endListening()
        for (paneID, sessions) in activeSessions {
            for entry in sessions { LocalServerCatalog.shared.unregister(pane: paneID, session: entry.session) }
        }
        Task { await routeServer.stop(generation: stopGeneration) }
    }

    /// Ends commands nothing will come back for, and brings back their files.
    func forget(paneID: UUID) {
        let routeServer = server
        Task { await routeServer.forget(paneID: paneID) }
    }

    /// Marks where a pane's next commands go; nil runs them on this Mac.
    func setDestination(_ name: String?, paneID: UUID) {
        let id = paneID.uuidString.lowercased()
        updateSmartMark(paneID)
        let mark = folder.appendingPathComponent("on/\(id)")
        let routeServer = server
        Task { await routeServer.clearIntroductions(for: paneID) }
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

    /// Starts copying a project to a Drone that was just chosen for it.
    func prepareCopy(of folder: String, on target: CommandRouteTarget) {
        let routeServer = server
        Task { await routeServer.prepareCopy(of: folder, on: target) }
    }

    nonisolated static func describe(_ changes: DroneProjectSync.Changes, target: CommandRouteTarget) -> [String] {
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

    nonisolated static func explain(_ error: any Error, target: CommandRouteTarget) -> String {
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
}
