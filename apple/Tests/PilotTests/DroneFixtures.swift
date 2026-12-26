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
    /// How long every request takes on top of its own time.
    let delay: Duration
    private var receivedBytes = 0
    /// Input for every program so far.
    var received: Int { lock.withLock { receivedBytes } }
    func count(_ bytes: Int) { lock.withLock { receivedBytes += bytes } }

    init(takesInputAhead: Bool = true, delay: Duration = .zero) throws {
        self.takesInputAhead = takesInputAhead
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

    func shutDown() {
        lock.withLock { programs.values.map { $0 } }.forEach { $0.stop() }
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

    init(_ drone: LocalDrone) { self.drone = drone }

    func drop() { lock.withLock { dropped = true } }

    var takesPipeInputAhead: Bool { drone.takesInputAhead }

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
