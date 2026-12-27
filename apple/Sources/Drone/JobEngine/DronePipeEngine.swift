#if os(macOS)
import Darwin
import Foundation

/// Runs one program per session with plain pipes for stdin and stdout, so a
/// controller can speak a byte protocol to it. A terminal cannot carry that:
/// its PTY and tmux rewrite the bytes.
///
/// A program can do whatever a terminal already allows, so callers require the
/// `terminal` permission. Output waits for acknowledgement and input carries
/// its offset, so a controller that reconnects neither loses nor repeats bytes.
actor DronePipeEngine {
    struct Configuration: Sendable {
        var maximumSessionsPerController = 32
        /// The program blocks once this much of its output is unacknowledged.
        /// Large enough to keep a fast network busy during a slow round trip.
        var maximumUnacknowledgedBytes: UInt64 = 8 * 1_048_576
        /// Input held for a program that has not read it yet.
        var maximumWaitingInputBytes = DroneLimits.maxPipeWindowBytes
        var maximumWaitingInputPieces = 1_024
        var maximumUnacknowledgedRecords: UInt64 = 16_000
        /// How long a program keeps running with no controller attached.
        var orphanLifetime: Duration = .seconds(30 * 60)
    }

    typealias Send = @Sendable (DroneEnvelope) async throws -> Void

    private final class Session {
        let id: DroneSessionID
        let controllerID: UUID
        let key: String
        let command: String
        let workspace: String?
        let process: any DronePipeBackend
        var buffer: DroneTerminalOutputBuffer
        var acknowledged = DroneTerminalCursor.zero
        /// Everything before this has been taken by the program.
        var inputOffset: UInt64 = 0
        /// Input that arrived but is not written yet, by its offset.
        var waitingInput: [UInt64: Data] = [:]
        var waitingInputBytes = 0
        var pendingInputAcks = 0
        var isWriting = false
        var finalInputOffset: UInt64?
        var refusesInput = false
        var lostAttachment: (connection: UUID, expires: ContinuousClock.Instant)?
        var forwardConnection: UUID?
        var connectionID: UUID?
        var delivery: Task<Void, Never>?
        var expiry: Task<Void, Never>?
        var waiters: [CheckedContinuation<Void, Never>] = []

        init(id: DroneSessionID, workspace: String?, controllerID: UUID, key: String, command: String, process: any DronePipeBackend, configuration: Configuration) {
            self.id = id
            self.workspace = workspace
            self.controllerID = controllerID
            self.key = key
            self.command = command
            self.process = process
            buffer = DroneTerminalOutputBuffer(
                maximumBytes: Int(configuration.maximumUnacknowledgedBytes) + DroneLimits.maxOutputChunkBytes
            )
        }

        func wake() {
            let current = waiters
            waiters.removeAll()
            current.forEach { $0.resume() }
        }
    }

    private let directory: URL
    private let releaseDirectory: URL?
    private let configuration: Configuration
    private var sessions: [DroneSessionID: Session] = [:]

    private var running: Set<DroneSessionID> = []
    var activeCount: Int { running.count }

    private let admit: @Sendable (DroneSessionID, String?) throws -> Void
    private let release: @Sendable (DroneSessionID) -> Void

    init(directory: URL, releaseDirectory: URL? = nil, configuration: Configuration = Configuration(),
         admit: @escaping @Sendable (DroneSessionID, String?) throws -> Void = { _, _ in },
         release: @escaping @Sendable (DroneSessionID) -> Void = { _ in }) {
        self.admit = admit
        self.release = release
        self.directory = directory
        self.releaseDirectory = releaseDirectory
        self.configuration = configuration
    }

    func portOwner(_ id: DroneSessionID) -> UUID? { sessions[id]?.controllerID }

    func liveProcessGroup(id: DroneSessionID, controllerID: UUID) throws -> DroneProcessGroupRecord? {
        guard let session = sessions[id] else { throw DroneTerminalError.invalidSession }
        guard session.controllerID == controllerID else { throw DroneTerminalError.unauthorized }
        return running.contains(id) ? session.process.processGroup : nil
    }

    func owns(_ envelope: DroneEnvelope) -> Bool {
        if case .create(let body) = envelope.body { return body.pipe != nil }
        return envelope.sessionID.map { sessions[$0] != nil } ?? false
    }

    func handle(_ envelope: DroneEnvelope, controllerID: UUID, connectionID: UUID, deferInputAck: Bool = false, send: @escaping Send) async throws {
        if case .create(let body) = envelope.body, let command = body.pipe, let key = envelope.idempotencyKey {
            let id = try create(command, key: key, workspace: body.workspaceKey, controllerID: controllerID)
            return try await send(DroneEnvelope(kind: .created, requestID: envelope.requestID, sessionID: id, idempotencyKey: key))
        }
        guard let id = envelope.sessionID, let session = sessions[id], session.controllerID == controllerID
        else { throw DroneTerminalError.invalidSession }
        if let generation = session.forwardConnection, generation != connectionID { throw DroneTerminalError.unauthorized }
        func reply(_ kind: DroneMessageKind) async throws {
            try await send(DroneEnvelope(kind: kind, requestID: envelope.requestID, sessionID: id))
        }
        switch (envelope.kind, envelope.body) {
        case (.attach, .attach(let body)):
            let cursor = DroneTerminalCursor(sequence: body.afterSequence, offset: body.afterOffset)
            guard session.buffer.contains(cursor) else { throw DroneTerminalError.outputGap }
            detach(session)
            session.expiry?.cancel()
            session.lostAttachment = nil
            session.connectionID = connectionID
            acknowledge(cursor, session)
            do { try await reply(.attached) } catch {
                if session.connectionID == connectionID { detach(session) }
                throw error
            }
            guard session.connectionID == connectionID, sessions[id] === session else { return }
            session.delivery = Task { await self.deliver(session, after: cursor, connectionID: connectionID, send: send) }
        case (.input, .input(let body)):
            guard let offset = body.offset else { throw DroneProtocolError.malformedMessage }
            guard session.pendingInputAcks < configuration.maximumWaitingInputPieces else { throw DroneTerminalError.resourceLimit }
            let (limit, overflow) = offset.addingReportingOverflow(UInt64(body.data.count))
            guard !overflow, session.finalInputOffset.map({ limit <= $0 }) ?? true else { throw DroneTerminalError.invalidCursor }
            if body.isFinal == true {
                guard session.finalInputOffset.map({ $0 == limit }) ?? true, limit >= session.inputOffset,
                      limit - session.inputOffset <= UInt64(configuration.maximumWaitingInputBytes),
                      session.waitingInput.allSatisfy({ $0.key + UInt64($0.value.count) <= limit }) else { throw DroneTerminalError.invalidCursor }
            }
            let end = body.data.isEmpty ? limit : try enqueueInput(body.data, at: offset, to: session)
            if body.isFinal == true {
                session.finalInputOffset = end
                if session.inputOffset == end { session.process.closeInput() }
            }
            if deferInputAck {
                // Let later offsets and stdout credits enter while the child is blocked on its pipes.
                session.pendingInputAcks += 1
                Task {
                    defer { session.pendingInputAcks -= 1 }
                    do {
                        try await self.waitForInput(end, session: session, connectionID: connectionID)
                        try await send(DroneEnvelope(kind: .ack, requestID: envelope.requestID, sessionID: id))
                    } catch {
                        let disconnected = (error as? DroneProtocolError) == .disconnected
                        let body = DroneErrorBody(code: disconnected ? "disconnected" : "invalid_state", retryable: disconnected)
                        try? await send(DroneEnvelope(kind: .error, requestID: envelope.requestID, sessionID: id, body: .error(body)))
                    }
                }
            } else {
                try await waitForInput(end, session: session, connectionID: connectionID)
                try await reply(.ack)
            }
        case (.acknowledge, .attach(let body)):
            let cursor = DroneTerminalCursor(sequence: body.afterSequence, offset: body.afterOffset)
            guard session.buffer.contains(cursor) else { throw DroneTerminalError.invalidCursor }
            acknowledge(cursor, session)
        case (.close, _):
            close(session)
            try await reply(.closed)
        default:
            throw DroneProtocolError.malformedMessage
        }
    }

    func disconnect(_ connectionID: UUID, retainForResume: Bool = false) {
        for session in sessions.values where session.forwardConnection == connectionID { close(session) }
        for session in sessions.values where session.connectionID == connectionID {
            detach(session)
            session.lostAttachment = retainForResume ? (connectionID, .now + .seconds(60)) : nil
        }
    }

    func resumeAttachments(controllerID: UUID, previous: UUID, replacement: UUID, send: @escaping Send) {
        for session in sessions.values where session.controllerID == controllerID {
            let active = session.connectionID == previous
            let lost = session.connectionID == nil && session.lostAttachment?.connection == previous
                && (session.lostAttachment?.expires ?? .now) > .now
            guard active || lost, session.buffer.contains(session.acknowledged) else { continue }
            session.delivery?.cancel()
            session.expiry?.cancel()
            session.lostAttachment = nil
            session.connectionID = replacement
            let cursor = session.acknowledged
            session.delivery = Task { await self.deliver(session, after: cursor, connectionID: replacement, send: send) }
            session.wake()
        }
    }

    /// Ends every program, or only those a controller may no longer run.
    func closeAll(controllerID: UUID? = nil) {
        for session in sessions.values where controllerID == nil || session.controllerID == controllerID { close(session) }
    }

    func forwardCount(owner: UUID) -> Int {
        sessions.values.filter { $0.controllerID == owner && $0.forwardConnection != nil }.count
    }

    func discardForward(_ id: DroneSessionID, owner: UUID, generation: UUID) {
        if let session = sessions[id], session.controllerID == owner, session.forwardConnection == generation { close(session) }
    }

    func openForward(_ socket: DroneForwardSocket, listener: DroneSessionPort, owner: UUID, generation: UUID) throws -> DroneSessionID {
        let live = sessions.values.filter { $0.controllerID == owner && $0.forwardConnection != nil }
        let target = listener.sessionID.uuidString + "/" + listener.bindFamily + "/" + String(listener.port)
        let listeners = Set(live.map(\.key))
        guard live.count < 64, listeners.contains(target) || listeners.count < 16 else { throw DroneTerminalError.resourceLimit }
        let id = DroneSessionID()
        let session = Session(id: id, workspace: nil, controllerID: owner, key: target, command: "", process: socket, configuration: configuration)
        session.forwardConnection = generation
        sessions[id] = session
        expireUnlessAttached(session)
        Task { await self.collect(session) }
        return id
    }

    private func create(_ command: String, key: String, workspace: String?, controllerID: UUID) throws -> DroneSessionID {
        let owned = sessions.values.filter { $0.controllerID == controllerID }
        if let existing = owned.first(where: { $0.key == key }) {
            guard existing.command == command, existing.workspace == workspace else { throw DroneProtocolError.idempotencyConflict }
            return existing.id
        }
        guard owned.count < configuration.maximumSessionsPerController else { throw DroneTerminalError.resourceLimit }
        let id = DroneSessionID()
        try admit(id, workspace)
        var committed = false
        defer { if !committed { release(id) } }
        let process = try DronePipeProcess(command: command, directory: directory, sessionID: id.rawValue, releaseDirectory: releaseDirectory) { [weak self, release] in
            release(id)
            Task { await self?.didReap(id) }
        }
        running.insert(id)
        let session = Session(
            id: id, workspace: workspace, controllerID: controllerID, key: key, command: command,
            process: process, configuration: configuration
        )
        sessions[session.id] = session
        committed = true
        expireUnlessAttached(session)
        Task { await self.collect(session) }
        return session.id
    }

    private func didReap(_ id: DroneSessionID) { running.remove(id) }

    /// Reads the program's output for as long as the controller keeps up.
    private func collect(_ session: Session) async {
        while let data = await session.process.read() {
            guard sessions[session.id] === session, (try? session.buffer.append(data: data)) != nil else { return }
            session.wake()
            while sessions[session.id] === session, isFull(session) { await wait(session) }
        }
        try? session.buffer.append(data: Data(), isFinal: true)
        session.wake()
    }

    private func isFull(_ session: Session) -> Bool {
        let end = session.buffer.endCursor
        return end.offset - session.acknowledged.offset >= configuration.maximumUnacknowledgedBytes
            || end.sequence - session.acknowledged.sequence >= configuration.maximumUnacknowledgedRecords
    }

    private func deliver(_ session: Session, after start: DroneTerminalCursor, connectionID: UUID, send: Send) async {
        var cursor = start
        while !Task.isCancelled, session.connectionID == connectionID, sessions[session.id] === session {
            guard let chunks = try? session.buffer.replay(after: cursor, maximumChunks: 16) else { return }
            for chunk in chunks {
                guard !Task.isCancelled,
                      (try? await send(DroneEnvelope(kind: .output, sessionID: session.id, body: .output(chunk)))) != nil
                else { return }
                cursor = DroneTerminalCursor(output: chunk)
                if chunk.isFinal { return }
            }
            if chunks.isEmpty, cursor == session.buffer.endCursor { await wait(session) }
        }
    }

    /// Stages input without waiting for gaps or a blocked child. Pieces can arrive in any
    /// order, and again after a reconnection; each is written once, in place.
    private func enqueueInput(_ data: Data, at offset: UInt64, to session: Session) throws -> UInt64 {
        let sum = offset.addingReportingOverflow(UInt64(data.count))
        guard !sum.overflow else { throw DroneProtocolError.malformedMessage }
        let end = sum.partialValue
        if end <= session.inputOffset { return end }
        guard offset >= session.inputOffset else { throw DroneTerminalError.invalidCursor }
        if let waiting = session.waitingInput[offset] {
            guard waiting.count == data.count else { throw DroneTerminalError.invalidCursor }
        } else {
            guard end - session.inputOffset <= UInt64(configuration.maximumWaitingInputBytes),
                  session.waitingInputBytes + data.count <= configuration.maximumWaitingInputBytes,
                  offset == session.inputOffset || session.waitingInput.count < configuration.maximumWaitingInputPieces
            else { throw DroneTerminalError.resourceLimit }
            session.waitingInput[offset] = data
            session.waitingInputBytes += data.count
        }
        if !session.isWriting, session.waitingInput[session.inputOffset] != nil {
            session.isWriting = true
            Task { await self.writeWaitingInput(session) }
        }
        return end
    }

    private func waitForInput(_ end: UInt64, session: Session, connectionID: UUID) async throws {
        while session.inputOffset < end {
            guard !session.refusesInput, sessions[session.id] === session else { throw DroneTerminalError.invalidState }
            // Do not hold a request open for a piece that may never come.
            guard session.connectionID == connectionID else { throw DroneProtocolError.disconnected }
            await wait(session)
        }
    }

    private func writeWaitingInput(_ session: Session) async {
        defer { session.isWriting = false }
        while !session.refusesInput, let next = session.waitingInput[session.inputOffset] {
            let written = await session.process.write(next)
            // The piece stays listed while it is written so a repeat waits too.
            session.waitingInput[session.inputOffset] = nil
            session.waitingInputBytes -= next.count
            if written {
                session.inputOffset += UInt64(next.count)
                if session.finalInputOffset == session.inputOffset { session.process.closeInput() }
            } else {
                session.refusesInput = true
                if session.forwardConnection != nil { session.process.close() }
            }
            session.wake()
        }
    }

    private func acknowledge(_ cursor: DroneTerminalCursor, _ session: Session) {
        guard cursor.sequence > session.acknowledged.sequence else { return }
        session.acknowledged = cursor
        session.wake()
    }

    private func detach(_ session: Session) {
        session.delivery?.cancel()
        session.delivery = nil
        session.connectionID = nil
        session.wake()
        expireUnlessAttached(session)
    }

    private func expireUnlessAttached(_ session: Session) {
        session.expiry?.cancel()
        session.expiry = Task { [weak self, id = session.id, lifetime = configuration.orphanLifetime] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            await self?.expire(id)
        }
    }

    private func expire(_ id: DroneSessionID) {
        guard let session = sessions[id], session.connectionID == nil else { return }
        close(session)
    }

    private func close(_ session: Session) {
        sessions.removeValue(forKey: session.id)
        session.delivery?.cancel()
        session.expiry?.cancel()
        session.process.close()
        session.wake()
    }

    private func wait(_ session: Session) async {
        await withCheckedContinuation { session.waiters.append($0) }
    }
}

/// A shell command in its own process group, with pipes for stdin and stdout.
final class DronePipeProcess: DronePipeBackend, @unchecked Sendable {
    let processGroup: DroneProcessGroupRecord?
    private let pid: pid_t
    private let input: Int32
    private let output: Int32
    private let inputQueue = DispatchQueue(label: "app.blau.drone.pipe.input")
    private let outputQueue = DispatchQueue(label: "app.blau.drone.pipe.output")
    private let lock = NSLock()
    private var closing = false
    private var inputClosed = false
    private var reaped = false

    init(command: String, directory: URL, sessionID: UUID? = nil, releaseDirectory: URL? = nil, onExit: @escaping @Sendable () -> Void) throws {
        var stdin: [Int32] = [-1, -1]
        var stdout: [Int32] = [-1, -1]
        guard Darwin.pipe(&stdin) == 0 else { throw DroneTerminalError.processFailed }
        guard Darwin.pipe(&stdout) == 0 else {
            stdin.forEach { Darwin.close($0) }
            throw DroneTerminalError.processFailed
        }
        for descriptor in stdin + stdout { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(stdin[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(stdin[1], F_SETFL, O_NONBLOCK)

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
            Darwin.close(stdin[0])
            Darwin.close(stdout[1])
        }
        posix_spawn_file_actions_adddup2(&actions, stdin[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stdout[1], STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir(&actions, directory.path)
        // The daemon ignores SIGTERM and SIGINT; programs must not inherit that.
        var defaults = sigset_t()
        var unblocked = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        sigemptyset(&unblocked)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setsigmask(&attributes, &unblocked)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT
        ))
        DroneProcessSpawnSecurity.applyTCCDisclaim(to: &attributes)
        let arguments = ["/bin/sh", "-c", command].map { strdup($0) }
        var childEnvironment = Self.environment()
        if let sessionID {
            let context = DroneEnvironmentPolicy.terminalContext(
                session: sessionID, kind: "pipe", workspace: nil,
                host: ProcessInfo.processInfo.hostName, release: releaseDirectory, path: childEnvironment["PATH"]
            )
            childEnvironment.merge(context) { _, trusted in trusted }
            DroneEnvironmentPolicy.configureBrowser(in: &childEnvironment, bin: context["DRONE_BIN_DIR"])
        }
        let environment = childEnvironment.map { strdup("\($0.key)=\($0.value)") }
        defer { (arguments + environment).forEach { free($0) } }
        var child: pid_t = 0
        guard posix_spawn(&child, "/bin/sh", &actions, &attributes, arguments + [nil], environment + [nil]) == 0 else {
            Darwin.close(stdin[1])
            Darwin.close(stdout[0])
            throw DroneTerminalError.processFailed
        }
        processGroup = DroneProcessGroupRecord.capture(leader: child)
        pid = child
        input = stdin[1]
        output = stdout[0]
        DroneProcessWorkerPool.io.submit { [self] in
            reap()
            onExit()
        }
    }

    /// The next output, or nil once the program is done with stdout.
    func read() async -> Data? {
        await withCheckedContinuation { continuation in
            outputQueue.async { [self] in
                var buffer = [UInt8](repeating: 0, count: DroneLimits.maxOutputChunkBytes)
                var count = -1
                while !isClosing {
                    var ready = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
                    guard poll(&ready, 1, 250) > 0 else { continue }
                    count = Darwin.read(output, &buffer, buffer.count)
                    if count >= 0 || errno != EINTR { break }
                }
                guard count > 0 else {
                    Darwin.close(output)
                    return continuation.resume(returning: nil)
                }
                continuation.resume(returning: Data(buffer[0..<count]))
            }
        }
    }

    /// Whether the program took all of `data`; waits while it is busy.
    func write(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            inputQueue.async { [self] in
                let written = data.withUnsafeBytes { raw in
                    var offset = 0
                    while offset < raw.count {
                        guard !isClosing else { return false }
                        let count = Darwin.write(input, raw.baseAddress! + offset, raw.count - offset)
                        if count > 0 { offset += count; continue }
                        guard errno == EAGAIN || errno == EINTR else { return false }
                        var ready = pollfd(fd: input, events: Int16(POLLOUT), revents: 0)
                        _ = poll(&ready, 1, 250)
                    }
                    return true
                }
                continuation.resume(returning: written)
            }
        }
    }

    func closeInput() {
        let first = lock.withLock {
            defer { inputClosed = true }
            return !inputClosed
        }
        if first { inputQueue.async { [self] in Darwin.close(input) } }
    }

    /// Ends stdin first so the program can finish on its own, then stops it
    /// and anything it started.
    func close() {
        let first = lock.withLock { () -> Bool in
            defer { closing = true }
            return !closing
        }
        guard first else { return }
        closeInput()
        for (delay, signal) in [(1.0, SIGTERM), (3.0, SIGKILL)] {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [self] in signalGroup(signal) }
        }
    }

    private var isClosing: Bool { lock.withLock { closing } }

    private func signalGroup(_ signal: Int32) {
        // The PID cannot be reused until `reap` collects it.
        lock.withLock { if !reaped { kill(-pid, signal) } }
    }

    private func reap() {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0, errno == EINTR {}
        // A leftover child would hold stdout open and hide that the program ended.
        signalGroup(SIGTERM)
        Thread.sleep(forTimeInterval: 0.5)
        signalGroup(SIGKILL)
        lock.withLock {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
            reaped = true
        }
    }

    private static func environment() -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        return [
            "HOME": NSHomeDirectory(),
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "SHELL": inherited["SHELL"] ?? "/bin/zsh",
            "LANG": "en_US.UTF-8",
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": FileManager.default.temporaryDirectory.path,
        ]
    }
}
#endif
