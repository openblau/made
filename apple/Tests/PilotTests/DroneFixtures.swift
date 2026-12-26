import Foundation
@testable import Pilot
import Testing

/// A Git project on this Mac.
struct LocalProject {
    let root: URL
    private let holder: URL

    init(name: String, isRepository: Bool = true) throws {
        let base = try #require(realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) })
        holder = URL(fileURLWithPath: base).appendingPathComponent("pilot-project-\(UUID().uuidString)")
        root = holder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if isRepository { git("init -q -b main && git config user.name T && git config user.email t@example.com") }
    }

    func sync(_ drone: LocalDrone, subfolder: String = "", id: UUID = UUID(), historyDepth: Int = 50) async throws -> DroneProjectSync {
        try await DroneProjectSync.open(directory: root.appendingPathComponent(subfolder).path, id: id, shell: DroneShell(endpoint: drone.endpoint),
                                        environment: ["PATH": "/usr/bin:/bin", "HOME": holder.path], historyDepth: historyDepth)
    }

    @discardableResult
    func shell(_ command: String) -> String { Self.shell(command, in: root) }

    func write(_ name: String, _ text: String) {
        let file = root.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: file, atomically: true, encoding: .utf8)
    }

    func read(_ name: String) -> String? { Self.read(root, name) }
    static func read(_ root: URL, _ name: String) -> String? {
        try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
    }

    @discardableResult
    func git(_ command: String) -> String { Self.shell("git " + command, in: root) }

    @discardableResult
    static func shell(_ command: String, in directory: URL) -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = directory
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.deletingLastPathComponent().path,
                               "GIT_AUTHOR_NAME": "A", "GIT_AUTHOR_EMAIL": "a@example.com",
                               "GIT_COMMITTER_NAME": "A", "GIT_COMMITTER_EMAIL": "a@example.com"]
        process.standardOutput = output
        try? process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    func remove() { try? FileManager.default.removeItem(at: holder) }
}

/// Stands in for a Drone: real processes, chunks delivered out of order, and
/// connections that can be dropped.
final class LocalDrone: @unchecked Sendable {
    let root: URL
    let home: URL
    let workspace: URL
    private let lock = NSLock()
    private var current: LocalDroneClient?
    private var offline = false
    private var programs: [UUID: LocalProgram] = [:]
    /// Like Drone 0.0.8 and later; false is one piece at a time.
    let takesInputAhead: Bool
    /// Simulates persistent warm `exec.v1` alongside legacy `DronePipe`.
    let supportsWarmExec: Bool
    /// How long every request takes on top of its own time.
    let delay: Duration
    private var receivedBytes = 0
    private var warmSessions: [UUID: LocalWarmSession] = [:]
    private var remoteWatchers: [String: DroneProjectWatcher] = [:]
    /// Input for every program so far.
    var received: Int { lock.withLock { receivedBytes } }
    func count(_ bytes: Int) { lock.withLock { receivedBytes += bytes } }

    init(takesInputAhead: Bool = true, supportsWarmExec: Bool = false, delay: Duration = .zero) throws {
        self.takesInputAhead = takesInputAhead
        self.supportsWarmExec = supportsWarmExec
        self.delay = delay
        let base = try #require(realpath(NSTemporaryDirectory(), nil).map { String(cString: $0) })
        root = URL(fileURLWithPath: base).appendingPathComponent("pilot-drone-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try Self.installAgents(in: home, place: "the drone")
        current = LocalDroneClient(self)
    }

    var endpoint: DronePipe.Endpoint {
        { [self] in lock.withLock { offline ? nil : current } }
    }

    var isOffline: Bool {
        get { lock.withLock { offline } }
        set { lock.withLock { offline = newValue } }
    }

    func reconnect() {
        let old = lock.withLock { () -> LocalDroneClient? in
            defer { current = LocalDroneClient(self) }
            return current
        }
        old?.drop()
        NotificationCenter.default.post(name: .droneTerminalClientDidChange, object: nil)
    }

    func program(_ id: UUID) throws -> LocalProgram {
        guard let program = lock.withLock({ programs[id] }) else { throw DroneRemoteTerminalError.remote(code: "invalidSession") }
        return program
    }

    func add(_ program: LocalProgram) -> UUID {
        let id = UUID()
        lock.withLock { programs[id] = program }
        return id
    }

    func remove(_ id: UUID) { lock.withLock { programs.removeValue(forKey: id) }?.stop() }

    static func canonicalURL(of url: URL) -> URL {
        if let resolved = realpath(url.path, nil) {
            defer { free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        }
        return url.standardized
    }

    func probeWarmCopy(folder: String) async throws -> DroneExecProbeResultBody {
        let dir = workspace.appendingPathComponent(folder, isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            return DroneExecProbeResultBody(canonicalFolder: nil, syncedCommit: nil, dirtyGeneration: 0)
        }
        let canonical = Self.canonicalURL(of: dir)
        let watcher = ensureRemoteWatcher(for: folder, canonical: canonical)
        let gen = await watcher.flush()
        let marker = canonical.appendingPathComponent(".git/blau-synced")
        let synced = (try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        return DroneExecProbeResultBody(canonicalFolder: canonical.path, syncedCommit: synced, dirtyGeneration: gen)
    }

    func ensureRemoteWatcher(for folder: String, canonical: URL) -> DroneProjectWatcher {
        lock.withLock {
            if let existing = remoteWatchers[folder] { return existing }
            let watcher = DroneProjectWatcher(root: canonical, gitDirectory: canonical.appendingPathComponent(".git", isDirectory: true))
            remoteWatchers[folder] = watcher
            return watcher
        }
    }

    func addWarmSession(_ session: LocalWarmSession) -> DroneSessionID {
        let id = DroneSessionID()
        lock.withLock { warmSessions[id.rawValue] = session }
        return id
    }

    func warmSession(_ id: DroneSessionID) throws -> LocalWarmSession {
        guard let session = lock.withLock({ warmSessions[id.rawValue] }) else {
            throw DroneRemoteTerminalError.remote(code: "invalidSession")
        }
        return session
    }

    func removeWarmSession(_ id: DroneSessionID) {
        lock.withLock { warmSessions.removeValue(forKey: id.rawValue) }?.stop()
    }

    func shutDown() {
        lock.withLock { programs.values.map { $0 } }.forEach { $0.stop() }
        lock.withLock { warmSessions.values.map { $0 } }.forEach { $0.stop() }
        lock.withLock { remoteWatchers.values.map { $0 } }.forEach { $0.stop() }
        try? FileManager.default.removeItem(at: root)
    }

    /// A stand-in login shell and agents that keep Claude Code's file layout.
    static func installAgents(in home: URL, place: String) throws {
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let agent = #"""
        #!/usr/bin/python3
        import json, os, re, sys, uuid
        root = os.path.join(os.environ["HOME"], "claude", "projects")
        native = "kimi" not in sys.argv[0]
        path = None; history = []
        def out(m): sys.stdout.write(json.dumps(dict(m, jsonrpc="2.0")) + "\n"); sys.stdout.flush()
        def say(sid, kind, text): out({"method": "session/update", "params": {"sessionId": sid, "update": {"sessionUpdate": kind, "content": {"type": "text", "text": text}}}})
        def save(role, text):
            history.append((role, text))
            if path: open(path, "a").write(json.dumps([role, text]) + "\n")
        for line in sys.stdin:
            m = json.loads(line); p = m.get("params", {}); kind = m.get("method")
            if kind == "initialize": out({"id": m["id"], "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
            elif kind in ("session/new", "session/load"):
                folder = os.path.join(root, re.sub(r"[^A-Za-z0-9]", "-", p["cwd"])); os.makedirs(folder, exist_ok=True)
                sid = p.get("sessionId") or str(uuid.uuid4()); file = os.path.join(folder, sid + ".jsonl")
                if kind == "session/load":
                    if not native or not os.path.exists(file): out({"id": m["id"], "error": {"code": -32602, "message": "Unknown session"}}); continue
                    history = [json.loads(l) for l in open(file)]
                    for role, text in history: say(sid, "user_message_chunk" if role == "user" else "agent_message_chunk", text)
                path = file if native else None
                mode = "plan" if "this mac" in "PLACE" else "default"
                out({"id": m["id"], "result": {"sessionId": sid, "modes": {"currentModeId": mode, "availableModes": [{"id": "default", "name": "Default"}, {"id": "plan", "name": "Plan"}]}}})
            elif kind == "session/set_mode": out({"id": m["id"], "result": {}})
            elif kind == "session/prompt":
                sid = p["sessionId"]; text = "\n".join(b["text"] for b in p["prompt"]); save("user", text)
                extra = ""
                if text.startswith("write "):
                    out({"id": "ask", "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "t", "title": "Write", "kind": "edit"},
                         "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}, {"optionId": "no", "name": "Reject", "kind": "reject_once"}]}})
                    answer = json.loads(sys.stdin.readline())
                    if answer["result"]["outcome"].get("optionId") == "allow": open(text[6:], "w").write("written on PLACE")
                    extra = " sees " + open("local.txt").read() + " at " + os.getcwd()
                reply = "history: " + " | ".join(t for r, t in history if r == "user") + extra
                save("assistant", reply); say(sid, "agent_message_chunk", reply)
                out({"id": m["id"], "result": {"stopReason": "end_turn"}})
        """#.replacingOccurrences(of: "PLACE", with: place)
        let shell = """
        #!/bin/sh
        echo 'Welcome to your shell'; cat >/dev/null
        export WHERE='\(place)' COLORTERM='\(place)' PATH='\(bin.path):/usr/bin:/bin' CLAUDE_CONFIG_DIR='\(home.path)/claude'
        exec /bin/sh -c "$4"
        """
        for (name, text) in ["claude-agent-acp": agent, "kimi": agent, "claude": "#!/bin/sh\n", "login-shell": shell] {
            let file = bin.appendingPathComponent(name)
            try text.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
    }
}

final class LocalDroneClient: DronePipeClient, @unchecked Sendable {
    private let drone: LocalDrone
    private let lock = NSLock()
    private var dropped = false
    private var disconnectHandlers: [UUID: @Sendable () -> Void] = [:]

    init(_ drone: LocalDrone) { self.drone = drone }

    func drop() {
        let handlers = lock.withLock { () -> [@Sendable () -> Void] in
            dropped = true
            let list = Array(disconnectHandlers.values)
            disconnectHandlers.removeAll()
            return list
        }
        handlers.forEach { $0() }
    }

    var takesPipeInputAhead: Bool { drone.takesInputAhead }
    var supportsWarmExec: Bool { drone.supportsWarmExec }

    func probeWarmCopy(folder: String) async throws -> DroneExecProbeResultBody {
        try check()
        guard drone.supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        return try await drone.probeWarmCopy(folder: folder)
    }

    func startWarmExec(
        _ request: DroneExecStartBody,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> (sessionID: DroneSessionID, started: DroneExecStartedBody) {
        try check()
        guard drone.supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        let workingDir = LocalDrone.canonicalURL(
            of: request.workingDirectory.hasPrefix("/")
                ? URL(fileURLWithPath: request.workingDirectory, isDirectory: true)
                : drone.workspace.appendingPathComponent(request.workingDirectory, isDirectory: true)
        )
        let copyRoot = request.copyFolder.map { LocalDrone.canonicalURL(of: drone.workspace.appendingPathComponent($0, isDirectory: true)) }
        let watcher = request.copyFolder.flatMap { folder in copyRoot.map { drone.ensureRemoteWatcher(for: folder, canonical: $0) } }
        let token = UUID()
        lock.withLock { disconnectHandlers[token] = onDisconnect }
        let session = try LocalWarmSession(
            request: request, workingDirectory: workingDir, home: drone.home, watcher: watcher,
            onOutput: onOutput,
            onExit: { [weak self] exited in
                self?.lock.withLock { _ = self?.disconnectHandlers.removeValue(forKey: token) }
                onExit(exited)
            }
        )
        let id = drone.addWarmSession(session)
        return (id, DroneExecStartedBody(workingDirectory: workingDir.path, copyRoot: copyRoot?.path))
    }

    func attachWarmExec(
        _ sessionID: DroneSessionID,
        afterSequence: UInt64,
        inputOffset: UInt64?,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws {
        try check()
        guard drone.supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        let token = UUID()
        lock.withLock { disconnectHandlers[token] = onDisconnect }
        try drone.warmSession(sessionID).attach(afterSequence: afterSequence, onOutput: onOutput) { [weak self] exited in
            self?.lock.withLock { _ = self?.disconnectHandlers.removeValue(forKey: token) }
            onExit(exited)
        }
    }

    func sendWarmExecInput(_ data: Data, at offset: UInt64?, isFinal: Bool?, to sessionID: DroneSessionID) async throws {
        try check()
        try drone.warmSession(sessionID).write(data)
    }

    func resizeWarmExec(_ size: DroneExecResizeBody, to sessionID: DroneSessionID) async throws {
        try check()
        try drone.warmSession(sessionID).resize(size)
    }

    func cancelWarmExec(_ sessionID: DroneSessionID) async throws {
        try check()
        try drone.warmSession(sessionID).stop()
    }

    func closeWarmExec(_ sessionID: DroneSessionID) async throws {
        drone.removeWarmSession(sessionID)
    }

    private func check() throws {
        if lock.withLock({ dropped }) || drone.isOffline { throw DroneTransportError.disconnected }
    }

    func createPipe(_ command: String, key: String) async throws -> UUID {
        try check()
        return drone.add(try LocalProgram(command, home: drone.home, directory: drone.workspace))
    }

    func attachPipe(_ id: UUID, after cursor: DroneTerminalCursor, handler: @escaping @Sendable (DroneOutputBody) -> Void) async throws {
        try check()
        try drone.program(id).attach(after: cursor) { [weak self] output in
            guard let self, !lock.withLock({ dropped }) else { return }
            handler(output)
        }
    }

    func sendPipeInput(_ data: Data, at offset: UInt64, to id: UUID) async throws {
        try check()
        if drone.delay > .zero { try await Task.sleep(for: drone.delay) }
        #expect(data.count <= (takesPipeInputAhead ? DroneLimits.maxPipeInputBytes : DroneLimits.maxInputBytes))
        drone.count(data.count)
        guard try await drone.program(id).write(data, at: offset) else { throw DroneRemoteTerminalError.remote(code: "invalidState") }
        try check()
    }

    func acknowledgePipe(_ id: UUID, through cursor: DroneTerminalCursor) async {}
    func closePipe(_ id: UUID) async throws { drone.remove(id) }
}

final class LocalProgram: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let queue = DispatchQueue(label: "local-program")
    private let writes = DispatchQueue(label: "local-program.input")
    private var records: [DroneOutputBody] = []
    private var end = DroneTerminalCursor.zero
    private var received: UInt64 = 0
    private var early: [UInt64: (data: Data, done: CheckedContinuation<Bool, Never>)] = [:]
    private var handler: (@Sendable (DroneOutputBody) -> Void)?

    init(_ command: String, home: URL, directory: URL) throws {
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = directory
        process.environment = ["HOME": home.path, "SHELL": home.appendingPathComponent("bin/login-shell").path, "PATH": "/usr/bin:/bin",
                               "TMPDIR": NSTemporaryDirectory()]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        Thread.detachNewThread { [self] in
            while true {
                let data = output.fileHandleForReading.availableData
                queue.sync {
                    var rest = data[...]
                    repeat {
                        let chunk = Data(rest.prefix(DroneLimits.maxOutputChunkBytes))
                        let record = DroneOutputBody(sequence: end.sequence, offset: end.offset, data: chunk, isFinal: data.isEmpty)
                        records.append(record)
                        end = DroneTerminalCursor(output: record)
                        handler?(record)
                        rest = rest.dropFirst(chunk.count)
                    } while !rest.isEmpty
                }
                if data.isEmpty { return }
            }
        }
    }

    /// Replays in reverse, because arrival order is not guaranteed.
    func attach(after cursor: DroneTerminalCursor, _ handler: @escaping @Sendable (DroneOutputBody) -> Void) {
        queue.sync {
            self.handler = handler
            records.filter { $0.sequence >= cursor.sequence }.reversed().forEach(handler)
        }
    }

    func write(_ data: Data, at offset: UInt64) async -> Bool {
        await withCheckedContinuation { continuation in
            writes.async { [self] in
                if offset + UInt64(data.count) <= received { return continuation.resume(returning: true) }
                early[offset] = (data, continuation)
                while let next = early.removeValue(forKey: received) {
                    let isWritten = (try? input.fileHandleForWriting.write(contentsOf: next.data)) != nil
                    if isWritten { received += UInt64(next.data.count) }
                    next.done.resume(returning: isWritten)
                }
            }
        }
    }

    func stop() {
        writes.async { [self] in
            early.values.forEach { $0.done.resume(returning: false) }
            early = [:]
        }
        try? input.fileHandleForWriting.close()
        for child in children(of: process.processIdentifier) { kill(child, SIGTERM) }
        process.terminate()
    }

    private func children(of parent: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 256)
        let count = proc_listchildpids(parent, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(max(0, Int(count))).flatMap { [$0] + children(of: $0) }
    }
}

/// Stand-in `exec.v1` warm session using real `openpty` / pipes + `TIOCSWINSZ` + `posix_spawn`.
final class LocalWarmSession: @unchecked Sendable {
    private let pid: pid_t
    private let masterFD: Int32
    private let lock = NSLock()
    private var seq: UInt64 = 0
    private var history: [DroneExecOutputBody] = []
    private var exitedBody: DroneExecExitedBody?
    private var onOutput: (@Sendable (DroneExecOutputBody) -> Void)?
    private var onExit: (@Sendable (DroneExecExitedBody) -> Void)?
    private var closed = false

    init(
        request: DroneExecStartBody,
        workingDirectory: URL,
        home: URL,
        watcher: DroneProjectWatcher?,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void
    ) throws {
        self.onOutput = onOutput
        self.onExit = onExit

        var cwdPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&cwdPipe) == 0 else { throw DronePipe.Failure.closed }
        _ = fcntl(cwdPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(cwdPipe[1], F_SETFD, FD_CLOEXEC)

        var env: [String: String] = [
            "HOME": home.path,
            "PATH": "\(home.path)/bin:/usr/bin:/bin",
            "COLORTERM": "the drone",
            "TERM": "xterm-256color",
            "TMPDIR": NSTemporaryDirectory(),
        ]
        for (k, v) in request.environment { env[k] = v }

        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attr)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attr)
        }
        var unblocked = sigset_t(); sigemptyset(&unblocked)
        var defaults = sigset_t(); sigfillset(&defaults); sigdelset(&defaults, SIGKILL); sigdelset(&defaults, SIGSTOP)
        posix_spawnattr_setsigmask(&attr, &unblocked)
        posix_spawnattr_setsigdefault(&attr, &defaults)
        posix_spawn_file_actions_addchdir(&actions, workingDirectory.path)
        posix_spawn_file_actions_adddup2(&actions, cwdPipe[1], 8)

        var spawned: pid_t = 0
        if request.tty {
            var m: Int32 = -1, s: Int32 = -1
            var nameBuf = [CChar](repeating: 0, count: 256)
            var win = winsize(ws_row: request.rows, ws_col: request.columns, ws_xpixel: request.xpixel, ws_ypixel: request.ypixel)
            guard openpty(&m, &s, &nameBuf, nil, &win) == 0 else {
                Darwin.close(cwdPipe[0]); Darwin.close(cwdPipe[1])
                throw DronePipe.Failure.closed
            }
            _ = fcntl(m, F_SETFD, FD_CLOEXEC)
            _ = fcntl(s, F_SETFD, FD_CLOEXEC)
            let slavePath = nameBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
            posix_spawn_file_actions_adddup2(&actions, s, 0)
            posix_spawn_file_actions_adddup2(&actions, s, 1)
            posix_spawn_file_actions_adddup2(&actions, s, 2)
            let script = request.captureCWD
                ? "trap '_ec=$?; pwd -P >&8 2>/dev/null; exit $_ec' EXIT\n" + request.command
                : request.command
            let bootstrap = #"exec <>"$1" >&0 2>&0; shift; exec "$@""#
            let argvC = ["/bin/sh", "-c", bootstrap, "_", slavePath, request.shell, "-c", script].map { strdup($0) }
            let envC = env.map { strdup("\($0.key)=\($0.value)") }
            defer { argvC.forEach { free($0) }; envC.forEach { free($0) } }
            var argv = argvC + [nil]; var envp = envC + [nil]
            let rc = posix_spawn(&spawned, "/bin/sh", &actions, &attr, &argv, &envp)
            Darwin.close(s); Darwin.close(cwdPipe[1])
            guard rc == 0 else { Darwin.close(m); Darwin.close(cwdPipe[0]); throw DronePipe.Failure.closed }
            masterFD = m
            pid = spawned
            startReaders(stdoutFD: m, stderrFD: -1, cwdFD: cwdPipe[0], watcher: watcher)
        } else {
            var outP: [Int32] = [-1, -1], errP: [Int32] = [-1, -1]
            guard Darwin.pipe(&outP) == 0, Darwin.pipe(&errP) == 0 else {
                Darwin.close(cwdPipe[0]); Darwin.close(cwdPipe[1])
                throw DronePipe.Failure.closed
            }
            for fd in outP + errP { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            posix_spawnattr_setpgroup(&attr, 0)
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, outP[1], 1)
            posix_spawn_file_actions_adddup2(&actions, errP[1], 2)
            let script = request.captureCWD ? "trap '_ec=$?; pwd -P >&8 2>/dev/null; exit $_ec' EXIT\n" + request.command : request.command
            let argvC = [request.shell, "-c", script].map { strdup($0) }
            let envC = env.map { strdup("\($0.key)=\($0.value)") }
            defer { argvC.forEach { free($0) }; envC.forEach { free($0) } }
            var argv = argvC + [nil]; var envp = envC + [nil]
            let rc = posix_spawn(&spawned, request.shell, &actions, &attr, &argv, &envp)
            Darwin.close(outP[1]); Darwin.close(errP[1]); Darwin.close(cwdPipe[1])
            guard rc == 0 else {
                Darwin.close(outP[0]); Darwin.close(errP[0]); Darwin.close(cwdPipe[0])
                throw DronePipe.Failure.closed
            }
            masterFD = -1
            pid = spawned
            startReaders(stdoutFD: outP[0], stderrFD: errP[0], cwdFD: cwdPipe[0], watcher: watcher)
        }
    }

    private func startReaders(stdoutFD: Int32, stderrFD: Int32, cwdFD: Int32, watcher: DroneProjectWatcher?) {
        let group = DispatchGroup()
        nonisolated(unsafe) var cwdData = Data()
        let cwdLock = NSLock()

        func pump(_ fd: Int32, stream: DroneExecStream) {
            group.enter()
            Thread.detachNewThread { [self] in
                defer {
                    if fd != masterFD { Darwin.close(fd) }
                    group.leave()
                }
                var buf = [UInt8](repeating: 0, count: 32_768)
                while true {
                    let n = Darwin.read(fd, &buf, buf.count)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { break }
                    emit(stream: stream, data: Data(buf.prefix(n)))
                }
            }
        }
        pump(stdoutFD, stream: .stdout)
        if stderrFD >= 0 { pump(stderrFD, stream: .stderr) }

        group.enter()
        Thread.detachNewThread {
            defer { Darwin.close(cwdFD); group.leave() }
            var buf = [UInt8](repeating: 0, count: 1_024)
            while true {
                let n = Darwin.read(cwdFD, &buf, buf.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                cwdLock.withLock { cwdData.append(contentsOf: buf.prefix(n)) }
            }
        }

        Thread.detachNewThread { [self] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            group.wait()
            if masterFD >= 0 { Darwin.close(masterFD) }
            let sig = status & 0x7F
            let code: Int32 = sig == 0 ? ((status >> 8) & 0xFF) : (128 + sig)
            let cwd = String(decoding: cwdLock.withLock { cwdData }, as: UTF8.self).trimmingCharacters(in: .newlines)
            Task {
                let dirtyGen = await watcher?.flush()
                let body = DroneExecExitedBody(exitCode: code, signal: sig == 0 ? nil : sig, cwd: cwd.isEmpty ? nil : cwd, dirtyGeneration: dirtyGen)
                let cb = self.lock.withLock { () -> (@Sendable (DroneExecExitedBody) -> Void)? in
                    self.exitedBody = body
                    return self.onExit
                }
                cb?(body)
            }
        }
    }

    private func emit(stream: DroneExecStream, data: Data) {
        let (chunk, cb): (DroneExecOutputBody, (@Sendable (DroneExecOutputBody) -> Void)?) = lock.withLock {
            let body = DroneExecOutputBody(sequence: seq, stream: stream, data: data)
            seq += 1
            history.append(body)
            return (body, onOutput)
        }
        cb?(chunk)
    }

    func attach(
        afterSequence: UInt64,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void
    ) {
        let (replay, exited) = lock.withLock { () -> ([DroneExecOutputBody], DroneExecExitedBody?) in
            self.onOutput = onOutput
            self.onExit = onExit
            return (history.filter { $0.sequence >= afterSequence }, exitedBody)
        }
        replay.forEach(onOutput)
        if let exited { onExit(exited) }
    }

    func write(_ data: Data) {
        guard masterFD >= 0 else { return }
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(masterFD, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                offset += n
            }
        }
    }

    func resize(_ size: DroneExecResizeBody) {
        guard masterFD >= 0 else { return }
        var win = winsize(ws_row: size.rows, ws_col: size.columns, ws_xpixel: size.xpixel, ws_ypixel: size.ypixel)
        _ = ioctl(masterFD, TIOCSWINSZ, &win)
    }

    func stop() {
        let first = lock.withLock { () -> Bool in
            defer { closed = true }
            return !closed
        }
        guard first else { return }
        _ = Darwin.kill(-pid, SIGTERM)
        _ = Darwin.kill(pid, SIGTERM)
    }
}
