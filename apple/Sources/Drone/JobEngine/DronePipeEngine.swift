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
        let id = DroneSessionID()
        let controllerID: UUID
        let key: String
        let command: String
        let process: DronePipeProcess
        var buffer: DroneTerminalOutputBuffer
        var acknowledged = DroneTerminalCursor.zero
        /// Everything before this has been taken by the program.
        var inputOffset: UInt64 = 0
        /// Input that arrived but is not written yet, by its offset.
        var waitingInput: [UInt64: Data] = [:]
        var waitingInputBytes = 0
        var isWriting = false
        var refusesInput = false
        var decoupleStdinCredits = false
        var creditSender: Send?
        var connectionID: UUID?
        var delivery: Task<Void, Never>?
        var expiry: Task<Void, Never>?
        var waiters: [CheckedContinuation<Void, Never>] = []

        init(controllerID: UUID, key: String, command: String, process: DronePipeProcess, configuration: Configuration) {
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
    private let configuration: Configuration
    private var sessions: [DroneSessionID: Session] = [:]

    init(directory: URL, configuration: Configuration = Configuration()) {
        self.directory = directory
        self.configuration = configuration
    }

    func owns(_ envelope: DroneEnvelope) -> Bool {
        if case .create(let body) = envelope.body { return body.pipe != nil }
        return envelope.sessionID.map { sessions[$0] != nil } ?? false
    }

    func handle(
        _ envelope: DroneEnvelope,
        controllerID: UUID,
        connectionID: UUID,
        decoupleStdinCredits: Bool = false,
        send: @escaping Send
    ) async throws {
        if case .create(let body) = envelope.body, let command = body.pipe, let key = envelope.idempotencyKey {
            let id = try create(command, key: key, controllerID: controllerID)
            return try await send(DroneEnvelope(kind: .created, requestID: envelope.requestID, sessionID: id, idempotencyKey: key))
        }
        guard let id = envelope.sessionID, let session = sessions[id], session.controllerID == controllerID
        else { throw DroneTerminalError.invalidSession }
        func reply(_ kind: DroneMessageKind) async throws {
            try await send(DroneEnvelope(kind: kind, requestID: envelope.requestID, sessionID: id))
        }
        switch (envelope.kind, envelope.body) {
        case (.attach, .attach(let body)):
            let cursor = DroneTerminalCursor(sequence: body.afterSequence, offset: body.afterOffset)
            guard session.buffer.contains(cursor) else { throw DroneTerminalError.outputGap }
            detach(session)
            session.expiry?.cancel()
            session.connectionID = connectionID
            session.decoupleStdinCredits = decoupleStdinCredits
            session.creditSender = decoupleStdinCredits ? send : nil
            acknowledge(cursor, session)
            do { try await reply(.attached) } catch {
                if session.connectionID == connectionID { detach(session) }
                throw error
            }
            guard session.connectionID == connectionID, sessions[id] === session else { return }
            session.delivery = Task { await self.deliver(session, after: cursor, connectionID: connectionID, send: send) }
        case (.input, .input(let body)):
            guard let offset = body.offset else { throw DroneProtocolError.malformedMessage }
            if decoupleStdinCredits {
                let alreadyConsumed = try enqueueDecoupledInput(
                    body.data,
                    at: offset,
                    to: session,
                    creditSender: send
                )
                // Send immediate transport delivery ACK so Pilot's `DronePipeFlow`
                // tracks pure network RTT/BDP independent of child stdin drain latency.
                try await reply(.ack)
                if alreadyConsumed {
                    let credit = UInt32(min(max(1, body.data.count), Int(DroneWindowUpdateBody.maxCreditIncrement)))
                    try? await send(DroneEnvelope(
                        kind: .windowUpdate,
                        sessionID: id,
                        body: .windowUpdate(DroneWindowUpdateBody(
                            scope: .pipeInput,
                            creditBytes: credit,
                            consumedOffset: session.inputOffset
                        ))
                    ))
                }
            } else {
                try await write(body.data, at: offset, to: session)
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

    func disconnect(_ connectionID: UUID) {
        for session in sessions.values where session.connectionID == connectionID { detach(session) }
    }

    /// Rebinds a live pipe session onto a `sessionResume.v1` resumed connection and
    /// immediately replays unacknowledged delta output starting from `session.acknowledged`.
    func rebindAttachment(
        _ sessionID: DroneSessionID,
        controllerID: UUID,
        connectionID: UUID,
        send: @escaping Send
    ) throws {
        guard let session = sessions[sessionID], session.controllerID == controllerID else {
            throw DroneTerminalError.invalidSession
        }
        let cursor = session.acknowledged
        guard session.buffer.contains(cursor) else { throw DroneTerminalError.outputGap }
        detach(session)
        session.expiry?.cancel()
        session.connectionID = connectionID
        session.delivery = Task { await self.deliver(session, after: cursor, connectionID: connectionID, send: send) }
    }

    /// Ends every program, or only those a controller may no longer run.
    func closeAll(controllerID: UUID? = nil) {
        for session in sessions.values where controllerID == nil || session.controllerID == controllerID { close(session) }
    }

    struct LocalSummary: Equatable, Sendable {
        let sessionID: DroneSessionID
        let controllerID: UUID
        let attached: Bool
        let outputOffset: UInt64
    }

    func listLocalSummaries() -> [LocalSummary] {
        sessions.values
            .sorted { $0.id.rawValue.uuidString < $1.id.rawValue.uuidString }
            .map { session in
                LocalSummary(
                    sessionID: session.id,
                    controllerID: session.controllerID,
                    attached: session.connectionID != nil,
                    outputOffset: session.buffer.endCursor.offset
                )
            }
    }

    func closeLocal(_ sessionID: DroneSessionID) -> Bool {
        guard let session = sessions[sessionID] else { return false }
        close(session)
        return true
    }

    private func create(_ command: String, key: String, controllerID: UUID) throws -> DroneSessionID {
        let owned = sessions.values.filter { $0.controllerID == controllerID }
        if let existing = owned.first(where: { $0.key == key }) {
            guard existing.command == command else { throw DroneProtocolError.idempotencyConflict }
            return existing.id
        }
        guard owned.count < configuration.maximumSessionsPerController else { throw DroneTerminalError.resourceLimit }
        let session = Session(
            controllerID: controllerID, key: key, command: command,
            process: try DronePipeProcess(command: command, directory: directory), configuration: configuration
        )
        sessions[session.id] = session
        expireUnlessAttached(session)
        Task { await self.collect(session) }
        return session.id
    }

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

    /// Returns once the program has taken `data`. Pieces can arrive in any
    /// order, and again after a reconnection; each is written once, in place.
    private func write(_ data: Data, at offset: UInt64, to session: Session) async throws {
        let sum = offset.addingReportingOverflow(UInt64(data.count))
        guard !sum.overflow else { throw DroneProtocolError.malformedMessage }
        let end = sum.partialValue
        if end <= session.inputOffset { return }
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
        if !session.isWriting { await writeWaitingInput(session) }
        while session.inputOffset < end {
            guard !session.refusesInput, sessions[session.id] === session else { throw DroneTerminalError.invalidState }
            // Do not hold a request open for a piece that may never come.
            guard session.connectionID != nil else { throw DroneTerminalError.invalidSession }
            await wait(session)
        }
    }

    private func enqueueDecoupledInput(
        _ data: Data,
        at offset: UInt64,
        to session: Session,
        creditSender: @escaping Send
    ) throws -> Bool {
        let sum = offset.addingReportingOverflow(UInt64(data.count))
        guard !sum.overflow else { throw DroneProtocolError.malformedMessage }
        let end = sum.partialValue
        if end <= session.inputOffset { return true }
        guard !session.refusesInput, sessions[session.id] === session else {
            throw DroneTerminalError.invalidState
        }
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
        session.decoupleStdinCredits = true
        session.creditSender = creditSender
        if !session.isWriting {
            Task { await self.writeWaitingInput(session) }
        }
        return false
    }

    private func writeWaitingInput(_ session: Session) async {
        session.isWriting = true
        defer { session.isWriting = false }
        let creditBatchBytes = 256 * 1_024
        var pendingCreditBytes = 0
        while !session.refusesInput, let next = session.waitingInput[session.inputOffset] {
            let written = await session.process.write(next)
            // The piece stays listed while it is written so a repeat waits too.
            session.waitingInput[session.inputOffset] = nil
            session.waitingInputBytes -= next.count
            if written {
                session.inputOffset += UInt64(next.count)
                if session.decoupleStdinCredits {
                    pendingCreditBytes += next.count
                    let hasContiguousNext = session.waitingInput[session.inputOffset] != nil
                    if pendingCreditBytes >= creditBatchBytes || !hasContiguousNext {
                        let toEmit = pendingCreditBytes
                        pendingCreditBytes = 0
                        if let creditSender = session.creditSender, toEmit > 0 {
                            let clamped = UInt32(min(toEmit, Int(DroneWindowUpdateBody.maxCreditIncrement)))
                            try? await creditSender(DroneEnvelope(
                                kind: .windowUpdate,
                                sessionID: session.id,
                                body: .windowUpdate(DroneWindowUpdateBody(
                                    scope: .pipeInput,
                                    creditBytes: clamped,
                                    consumedOffset: session.inputOffset
                                ))
                            ))
                        }
                    }
                }
            } else {
                session.refusesInput = true
            }
            session.wake()
        }
        if pendingCreditBytes > 0, session.decoupleStdinCredits, let creditSender = session.creditSender {
            let clamped = UInt32(min(pendingCreditBytes, Int(DroneWindowUpdateBody.maxCreditIncrement)))
            try? await creditSender(DroneEnvelope(
                kind: .windowUpdate,
                sessionID: session.id,
                body: .windowUpdate(DroneWindowUpdateBody(
                    scope: .pipeInput,
                    creditBytes: clamped,
                    consumedOffset: session.inputOffset
                ))
            ))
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
        session.creditSender = nil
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
final class DronePipeProcess: @unchecked Sendable {
    private let pid: pid_t
    private let input: Int32
    private let output: Int32
    private let inputQueue = DispatchQueue(label: "app.blau.drone.pipe.input")
    private let outputQueue = DispatchQueue(label: "app.blau.drone.pipe.output")
    private let lock = NSLock()
    private var closing = false
    private var reaped = false

    init(command: String, directory: URL) throws {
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
        let environment = Self.environment().map { strdup("\($0.key)=\($0.value)") }
        defer { (arguments + environment).forEach { free($0) } }
        var child: pid_t = 0
        guard posix_spawn(&child, "/bin/sh", &actions, &attributes, arguments + [nil], environment + [nil]) == 0 else {
            Darwin.close(stdin[1])
            Darwin.close(stdout[0])
            throw DroneTerminalError.processFailed
        }
        pid = child
        input = stdin[1]
        output = stdout[0]
        DroneProcessWorkerPool.io.submit { [self] in reap() }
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

    /// Ends stdin first so the program can finish on its own, then stops it
    /// and anything it started.
    func close() {
        let first = lock.withLock { () -> Bool in
            defer { closing = true }
            return !closing
        }
        guard first else { return }
        inputQueue.async { [self] in Darwin.close(input) }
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
