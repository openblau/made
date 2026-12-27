#if os(macOS)
import Darwin
import Foundation
import os

// MARK: - Persistent Warm Remote Exec Engine (`exec.v1`)

/// Runs routed commands directly via `openpty`/`pipe` + `posix_spawn` + `DispatchSource` +
/// `DISPATCH_SOURCE_TYPE_PROC` without `/usr/bin/script`, remote Perl, or `IO::Select` polling.
/// Maintains a memory-only cached login environment and per-copy FSEvents dirty-generation watchers.
actor DroneWarmExecEngine {
    typealias Send = @Sendable (DroneEnvelope) async throws -> Void
    typealias LoginEnvironmentLoader = @Sendable () async -> [String: String]

    struct Configuration: Sendable {
        var maxSessionsPerController = 32
        var maxTotalSessions = 64
        var maxWatchers = 64
        var maxRetainedOutputBytes = 8 * 1_048_576
        var loginEnvironmentTTL: Duration = .seconds(600)
        var finishedRetention: Duration = .seconds(60)
        var orphanLifetime: Duration = .seconds(30 * 60)
    }

    private final class Session {
        let id: DroneSessionID
        let controllerID: UUID
        let copyFolder: String?
        let process: DroneWarmExecProcess
        var connectionID: UUID?
        var lostAttachment: (connection: UUID, expires: ContinuousClock.Instant)?
        var send: Send?
        var chunks: [DroneExecOutputBody] = []
        var bufferedBytes = 0
        var nextSequence: UInt64 = 0
        var deliveredSequence: UInt64 = 0
        var exited: DroneExecExitedBody?
        var exitDelivered = false
        var acceptedInputOffset: UInt64 = 0
        var deliveryTask: Task<Void, Never>?
        var expiryTask: Task<Void, Never>?
        var waiters: [CheckedContinuation<Void, Never>] = []

        init(id: DroneSessionID, controllerID: UUID, copyFolder: String?, process: DroneWarmExecProcess, connectionID: UUID, send: @escaping Send) {
            self.id = id
            self.controllerID = controllerID
            self.copyFolder = copyFolder
            self.process = process
            self.connectionID = connectionID
            self.send = send
        }

        func wake() {
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private static let strippedEnvironmentKeys: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_"]
    private static let maxLoginEnvBytes = 256 * 1_024
    private static let maxLoginEnvEntries = 4_096

    let workspaceRoot: URL
    private let canonicalRootPath: String
    private let configuration: Configuration
    private let loginLoader: LoginEnvironmentLoader
    private let admit: @Sendable (DroneSessionID, String?) throws -> Void
    private let release: @Sendable (DroneSessionID) -> Void

    private var sessions: [DroneSessionID: Session] = [:]
    private var watchers: [String: (watcher: DroneRemoteCopyWatcher, lastUsed: ContinuousClock.Instant)] = [:]
    private var cachedLoginEnv: (values: [String: String], loadedAt: ContinuousClock.Instant)?
    private var loginEnvTask: Task<[String: String], Never>?

    var activeSessionCount: Int {
        sessions.values.count { $0.exited == nil }
    }

    init(
        workspaceRoot: URL,
        configuration: Configuration = Configuration(),
        loginEnvironmentLoader: LoginEnvironmentLoader? = nil,
        admit: @escaping @Sendable (DroneSessionID, String?) throws -> Void = { _, _ in },
        release: @escaping @Sendable (DroneSessionID) -> Void = { _ in }
    ) {
        let canonical = Self.canonicalPath(of: workspaceRoot.path)
        self.workspaceRoot = URL(fileURLWithPath: canonical, isDirectory: true)
        canonicalRootPath = canonical
        self.configuration = configuration
        self.loginLoader = loginEnvironmentLoader ?? Self.defaultLoginEnvironmentLoader
        self.admit = admit
        self.release = release
    }

    // MARK: - Envelope Handling

    func handle(
        _ envelope: DroneEnvelope,
        controllerID: UUID,
        connectionID: UUID,
        send: @escaping Send
    ) async throws {
        guard case .exec(let message) = envelope.body else { throw DroneProtocolError.malformedMessage }
        switch (envelope.kind, message) {
        case (.execProbe, .probe(let probe)):
            let result = try await probeCopy(folder: probe.folder)
            try await send(DroneEnvelope(
                kind: .execProbeResult, requestID: envelope.requestID, body: .exec(.probeResult(result))
            ))
        case (.execStart, .start(let start)):
            try await handleStart(start, requestID: envelope.requestID, controllerID: controllerID, connectionID: connectionID, send: send)
        case (.execAttach, .attach(let attach)):
            try await handleAttach(attach, sessionID: envelope.sessionID, requestID: envelope.requestID, controllerID: controllerID, connectionID: connectionID, send: send)
        case (.execInput, .input(let input)):
            try await handleInput(input, sessionID: envelope.sessionID, requestID: envelope.requestID, controllerID: controllerID, send: send)
        case (.execResize, .resize(let size)):
            try await handleResize(size, sessionID: envelope.sessionID, requestID: envelope.requestID, controllerID: controllerID, send: send)
        case (.execCancel, .empty):
            try await handleCancel(sessionID: envelope.sessionID, requestID: envelope.requestID, controllerID: controllerID, send: send)
        case (.execClose, .empty):
            try await handleClose(sessionID: envelope.sessionID, requestID: envelope.requestID, controllerID: controllerID, send: send)
        default:
            throw DroneProtocolError.malformedMessage
        }
    }

    /// Lightweight O(1) remote dirty-generation check: flushes FSEvents and reads `.git/blau-synced`
    /// directly without spawning `git` or a shell.
    func probeCopy(folder: String) async throws -> DroneExecProbeResultBody {
        let candidate = try resolveContainedDirectory(relative: folder, mustExist: false)
        let canonical: String?
        if let resolved = realpath(candidate.path, nil) {
            defer { free(resolved) }
            let path = String(cString: resolved)
            let prefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
            guard path == canonicalRootPath || path.hasPrefix(prefix) else {
                throw DroneProtocolError.unauthorized
            }
            canonical = path
        } else {
            canonical = nil
        }
        guard let canonical else {
            return DroneExecProbeResultBody(canonicalFolder: nil, syncedCommit: nil, dirtyGeneration: 0)
        }
        let watcher = ensureWatcher(for: folder, canonicalPath: canonical)
        let generation = await watcher.flush()
        let synced = await DroneProcessWorkerPool.io.runAsync {
            Self.readSyncedMarker(in: canonical)
        }
        return DroneExecProbeResultBody(canonicalFolder: canonical, syncedCommit: synced, dirtyGeneration: generation)
    }

    func disconnect(_ connectionID: UUID, retainForResume: Bool = false) {
        for session in sessions.values where session.connectionID == connectionID {
            session.deliveryTask?.cancel()
            session.deliveryTask = nil
            session.connectionID = nil
            session.send = nil
            session.lostAttachment = retainForResume ? (connectionID, .now + .seconds(60)) : nil
            session.wake()
            scheduleOrphanExpiry(session)
        }
    }

    func resumeAttachments(controllerID: UUID, previous: UUID, replacement: UUID, send: @escaping Send) {
        for session in sessions.values where session.controllerID == controllerID {
            let active = session.connectionID == previous
            let lost = session.connectionID == nil && session.lostAttachment?.connection == previous
                && (session.lostAttachment?.expires ?? .now) > .now
            guard active || lost else { continue }
            session.deliveryTask?.cancel()
            session.expiryTask?.cancel()
            session.lostAttachment = nil
            session.connectionID = replacement
            session.send = send
            startDelivery(session, connectionID: replacement, send: send)
            session.wake()
        }
    }

    func closeAll(controllerID: UUID? = nil) async {
        let targets = sessions.values.filter { controllerID == nil || $0.controllerID == controllerID }
        for session in targets {
            sessions.removeValue(forKey: session.id)
            session.deliveryTask?.cancel()
            session.expiryTask?.cancel()
            session.wake()
        }
        for session in targets {
            await session.process.cancelAndReap()
            release(session.id)
        }
        if controllerID == nil {
            for entry in watchers.values { entry.watcher.stop() }
            watchers.removeAll()
        }
    }

    // MARK: - Execution Handlers

    private func handleStart(
        _ start: DroneExecStartBody,
        requestID: UUID?,
        controllerID: UUID,
        connectionID: UUID,
        send: @escaping Send
    ) async throws {
        let ownedActive = sessions.values.count { $0.controllerID == controllerID && $0.exited == nil }
        guard ownedActive < configuration.maxSessionsPerController,
              activeSessionCount < configuration.maxTotalSessions
        else { throw DroneTerminalError.resourceLimit }

        let workingDir = try resolveWorkingDirectory(start.workingDirectory)
        var resolvedCopyRoot: String?
        if let copyFolder = start.copyFolder {
            let dir = try resolveContainedDirectory(relative: copyFolder, mustExist: true)
            let canonical = dir.path
            resolvedCopyRoot = canonical
            _ = ensureWatcher(for: copyFolder, canonicalPath: canonical)
        }

        let env = await buildSpawnEnvironment(overrides: start.environment, tty: start.tty)
        let sessionID = DroneSessionID()
        try admit(sessionID, start.copyFolder)
        var committed = false
        defer { if !committed { release(sessionID) } }

        let process = try DroneWarmExecProcess(
            shell: start.shell,
            command: start.command,
            workingDirectory: workingDir,
            environment: env,
            tty: start.tty,
            columns: start.columns,
            rows: start.rows,
            xpixel: start.xpixel,
            ypixel: start.ypixel,
            captureCWD: start.captureCWD,
            onOutput: { [weak self] stream, data in
                Task { await self?.recordOutput(sessionID: sessionID, stream: stream, data: data) }
            },
            onExit: { [weak self] outcome in
                Task { await self?.recordExit(sessionID: sessionID, outcome: outcome) }
            }
        )
        let session = Session(
            id: sessionID, controllerID: controllerID, copyFolder: start.copyFolder,
            process: process, connectionID: connectionID, send: send
        )
        sessions[sessionID] = session
        committed = true

        try await send(DroneEnvelope(
            kind: .execStarted,
            requestID: requestID,
            sessionID: sessionID,
            body: .exec(.started(DroneExecStartedBody(workingDirectory: workingDir, copyRoot: resolvedCopyRoot)))
        ))
        startDelivery(session, connectionID: connectionID, send: send)
    }

    private func handleAttach(
        _ attach: DroneExecAttachBody,
        sessionID: DroneSessionID?,
        requestID: UUID?,
        controllerID: UUID,
        connectionID: UUID,
        send: @escaping Send
    ) async throws {
        guard let sessionID, let session = sessions[sessionID], session.controllerID == controllerID else {
            throw DroneTerminalError.invalidSession
        }
        if let first = session.chunks.first, attach.afterSequence < first.sequence {
            throw DroneTerminalError.outputGap
        }
        session.deliveryTask?.cancel()
        session.expiryTask?.cancel()
        session.lostAttachment = nil
        session.connectionID = connectionID
        session.send = send
        session.deliveredSequence = attach.afterSequence
        session.exitDelivered = false
        try await send(DroneEnvelope(kind: .ack, requestID: requestID, sessionID: sessionID))
        startDelivery(session, connectionID: connectionID, send: send)
    }

    private func handleInput(
        _ input: DroneExecInputBody,
        sessionID: DroneSessionID?,
        requestID: UUID?,
        controllerID: UUID,
        send: @escaping Send
    ) async throws {
        guard let sessionID, let session = sessions[sessionID], session.controllerID == controllerID else {
            throw DroneTerminalError.invalidSession
        }
        if let offset = input.offset {
            let (end, overflow) = offset.addingReportingOverflow(UInt64(input.data.count))
            guard !overflow else { throw DroneProtocolError.malformedMessage }
            if end <= session.acceptedInputOffset {
                try await send(DroneEnvelope(kind: .ack, requestID: requestID, sessionID: sessionID))
                return
            }
            let skip = offset < session.acceptedInputOffset ? Int(session.acceptedInputOffset - offset) : 0
            let slice = skip == 0 ? input.data : Data(input.data.dropFirst(skip))
            if !slice.isEmpty { try session.process.write(slice) }
            session.acceptedInputOffset = end
        } else if !input.data.isEmpty {
            try session.process.write(input.data)
            session.acceptedInputOffset += UInt64(input.data.count)
        }
        try await send(DroneEnvelope(kind: .ack, requestID: requestID, sessionID: sessionID))
    }

    private func handleResize(
        _ size: DroneExecResizeBody,
        sessionID: DroneSessionID?,
        requestID: UUID?,
        controllerID: UUID,
        send: @escaping Send
    ) async throws {
        guard let sessionID, let session = sessions[sessionID], session.controllerID == controllerID else {
            throw DroneTerminalError.invalidSession
        }
        if session.exited == nil {
            try? session.process.resize(columns: size.columns, rows: size.rows, xpixel: size.xpixel, ypixel: size.ypixel)
        }
        try await send(DroneEnvelope(kind: .ack, requestID: requestID, sessionID: sessionID))
    }

    private func handleCancel(
        sessionID: DroneSessionID?,
        requestID: UUID?,
        controllerID: UUID,
        send: @escaping Send
    ) async throws {
        guard let sessionID, let session = sessions[sessionID], session.controllerID == controllerID else {
            throw DroneTerminalError.invalidSession
        }
        session.process.cancelDetached()
        try await send(DroneEnvelope(kind: .ack, requestID: requestID, sessionID: sessionID))
    }

    private func handleClose(
        sessionID: DroneSessionID?,
        requestID: UUID?,
        controllerID: UUID,
        send: @escaping Send
    ) async throws {
        guard let sessionID, let session = sessions[sessionID], session.controllerID == controllerID else {
            throw DroneTerminalError.invalidSession
        }
        sessions.removeValue(forKey: sessionID)
        session.deliveryTask?.cancel()
        session.expiryTask?.cancel()
        session.wake()
        await session.process.cancelAndReap()
        release(sessionID)
        try await send(DroneEnvelope(kind: .ack, requestID: requestID, sessionID: sessionID))
    }

    // MARK: - Output Buffering & Ordered Delivery

    private func recordOutput(sessionID: DroneSessionID, stream: DroneExecStream, data: Data) {
        guard let session = sessions[sessionID], !data.isEmpty else { return }
        var rest = data[...]
        while !rest.isEmpty {
            let piece = Data(rest.prefix(DroneLimits.maxOutputChunkBytes))
            let chunk = DroneExecOutputBody(sequence: session.nextSequence, stream: stream, data: piece)
            session.nextSequence += 1
            session.chunks.append(chunk)
            session.bufferedBytes += piece.count
            while session.bufferedBytes > configuration.maxRetainedOutputBytes, !session.chunks.isEmpty {
                session.bufferedBytes -= session.chunks.removeFirst().data.count
            }
            rest = rest.dropFirst(piece.count)
        }
        session.wake()
    }

    private func recordExit(sessionID: DroneSessionID, outcome: DroneWarmExecProcess.ExitOutcome) async {
        guard let session = sessions[sessionID], session.exited == nil else { return }
        let dirtyGen: UInt64?
        if let copyFolder = session.copyFolder, let entry = watchers[copyFolder] {
            dirtyGen = await entry.watcher.flush()
        } else {
            dirtyGen = nil
        }
        guard let live = sessions[sessionID], live.exited == nil else { return }
        live.exited = DroneExecExitedBody(
            exitCode: outcome.exitCode,
            signal: outcome.signal,
            cwd: outcome.cwd,
            dirtyGeneration: dirtyGen
        )
        release(sessionID)
        live.wake()
        scheduleFinishedExpiry(live)
    }

    private func startDelivery(_ session: Session, connectionID: UUID, send: @escaping Send) {
        session.deliveryTask?.cancel()
        let sessionID = session.id
        session.deliveryTask = Task { [weak self] in
            await self?.runDeliveryLoop(sessionID: sessionID, connectionID: connectionID, send: send)
        }
    }

    private func runDeliveryLoop(sessionID: DroneSessionID, connectionID: UUID, send: Send) async {
        while !Task.isCancelled, let session = sessions[sessionID], session.connectionID == connectionID {
            let pending = session.chunks.filter { $0.sequence >= session.deliveredSequence }
            if !pending.isEmpty {
                for chunk in pending {
                    guard !Task.isCancelled, sessions[sessionID] === session, session.connectionID == connectionID else { return }
                    do {
                        try await send(DroneEnvelope(kind: .execOutput, sessionID: sessionID, body: .exec(.output(chunk))))
                        session.deliveredSequence = chunk.sequence + 1
                    } catch {
                        return
                    }
                }
                continue
            }
            if let exited = session.exited, !session.exitDelivered {
                do {
                    try await send(DroneEnvelope(kind: .execExited, sessionID: sessionID, body: .exec(.exited(exited))))
                    session.exitDelivered = true
                } catch {
                    return
                }
                return
            }
            if session.exitDelivered { return }
            await withCheckedContinuation { session.waiters.append($0) }
        }
    }

    private func scheduleOrphanExpiry(_ session: Session) {
        session.expiryTask?.cancel()
        let lifetime = session.exited == nil ? configuration.orphanLifetime : configuration.finishedRetention
        session.expiryTask = Task { [weak self, id = session.id] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            await self?.expireSession(id)
        }
    }

    private func scheduleFinishedExpiry(_ session: Session) {
        session.expiryTask?.cancel()
        let lifetime = configuration.finishedRetention
        session.expiryTask = Task { [weak self, id = session.id] in
            try? await Task.sleep(for: lifetime)
            guard !Task.isCancelled else { return }
            await self?.expireSession(id)
        }
    }

    private func expireSession(_ id: DroneSessionID) async {
        guard let session = sessions[id], session.connectionID == nil || session.exitDelivered else { return }
        sessions.removeValue(forKey: id)
        session.deliveryTask?.cancel()
        session.wake()
        if session.exited == nil {
            await session.process.cancelAndReap()
            release(id)
        }
    }

    // MARK: - Path Validation, Watchers & Memory-Only Login Environment

    private static func canonicalPath(of path: String) -> String {
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        var current = URL(fileURLWithPath: path).standardized
        var tail: [String] = []
        while current.path != "/" {
            tail.append(current.lastPathComponent)
            current = current.deletingLastPathComponent()
            if let resolved = realpath(current.path, nil) {
                defer { free(resolved) }
                var base = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
                for component in tail.reversed() {
                    base.appendPathComponent(component)
                }
                return base.path
            }
        }
        return URL(fileURLWithPath: path).standardized.path
    }

    private func resolveWorkingDirectory(_ requested: String) throws -> String {
        if requested.isEmpty {
            return canonicalRootPath
        }
        let candidatePath: String
        if requested.hasPrefix("/") {
            candidatePath = requested
        } else {
            candidatePath = try resolveContainedDirectory(relative: requested, mustExist: true).path
        }
        guard let resolved = realpath(candidatePath, nil) else {
            throw DroneTerminalError.invalidState
        }
        defer { free(resolved) }
        let canonical = String(cString: resolved)
        let prefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
        guard canonical == canonicalRootPath || canonical.hasPrefix(prefix) else {
            throw DroneProtocolError.unauthorized
        }
        var info = stat()
        guard stat(canonical, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw DroneTerminalError.invalidState
        }
        return canonical
    }

    private func resolveContainedDirectory(relative: String, mustExist: Bool) throws -> URL {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\\"), !relative.utf8.contains(0),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw DroneProtocolError.unauthorized }
        let prefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
        let candidatePath = prefix + relative
        guard candidatePath.hasPrefix(prefix) else { throw DroneProtocolError.unauthorized }
        if mustExist {
            guard let resolved = realpath(candidatePath, nil) else { throw DroneTerminalError.invalidState }
            defer { free(resolved) }
            let canonical = String(cString: resolved)
            guard canonical.hasPrefix(prefix) else { throw DroneProtocolError.unauthorized }
            return URL(fileURLWithPath: canonical, isDirectory: true)
        }
        return URL(fileURLWithPath: candidatePath, isDirectory: true)
    }

    private func ensureWatcher(for folder: String, canonicalPath: String) -> DroneRemoteCopyWatcher {
        if let existing = watchers[folder], existing.watcher.canonicalRoot == canonicalPath {
            watchers[folder]?.lastUsed = .now
            return existing.watcher
        }
        watchers[folder]?.watcher.stop()
        while watchers.count >= configuration.maxWatchers,
              let oldest = watchers.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            watchers.removeValue(forKey: oldest)?.watcher.stop()
        }
        let watcher = DroneRemoteCopyWatcher(canonicalRoot: canonicalPath)
        watchers[folder] = (watcher, .now)
        return watcher
    }

    private static func readSyncedMarker(in canonicalFolder: String) -> String? {
        let path = canonicalFolder + "/.git/blau-synced"
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0, info.st_size <= 128 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: 128)
        let n = Darwin.read(fd, &buffer, buffer.count)
        guard n > 0 else { return nil }
        let text = String(decoding: buffer.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count == 40 || text.utf8.count == 64,
              text.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return text
    }

    func loginEnvironment() async -> [String: String] {
        if let cachedLoginEnv, ContinuousClock.now - cachedLoginEnv.loadedAt < configuration.loginEnvironmentTTL {
            return cachedLoginEnv.values
        }
        if let inFlight = loginEnvTask { return await inFlight.value }
        let loader = loginLoader
        let task = Task { await loader() }
        loginEnvTask = task
        let loaded = await task.value
        loginEnvTask = nil
        let sanitized = Self.sanitizeLoginEnvironment(loaded)
        cachedLoginEnv = (sanitized, .now)
        return sanitized
    }

    private func buildSpawnEnvironment(overrides: [String: String], tty: Bool) async -> [String: String] {
        var env = await loginEnvironment()
        for (key, value) in overrides where DroneEnvironmentPolicy.allowedStandardEnvironmentNames.contains(key) {
            env[key] = value
        }
        for key in Self.strippedEnvironmentKeys { env.removeValue(forKey: key) }
        let home = env["HOME"] ?? NSHomeDirectory()
        env["HOME"] = home
        env["USER"] = NSUserName()
        env["LOGNAME"] = NSUserName()
        env["TMPDIR"] = env["TMPDIR"] ?? FileManager.default.temporaryDirectory.path
        env["LANG"] = env["LANG"] ?? "en_US.UTF-8"
        let basePath = env["PATH"] ?? ""
        let extras = ["\(home)/.local/bin", "\(home)/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        var parts = basePath.split(separator: ":").map(String.init)
        for dir in extras where !parts.contains(dir) { parts.append(dir) }
        env["PATH"] = parts.joined(separator: ":")
        if tty {
            env["TERM"] = overrides["TERM"] ?? "xterm-256color"
            if env["COLORTERM"] == nil { env["COLORTERM"] = "truecolor" }
        }
        return env
    }

    static func sanitizeLoginEnvironment(_ raw: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        var totalBytes = 0
        for (key, value) in raw.sorted(by: { $0.key < $1.key }) {
            guard result.count < maxLoginEnvEntries,
                  !strippedEnvironmentKeys.contains(key),
                  DroneEnvironmentPolicy.allowedStandardEnvironmentNames.contains(key),
                  !value.utf8.contains(0),
                  value.utf8.count <= DroneLimits.maxEnvironmentValueBytes
            else { continue }
            totalBytes += key.utf8.count + value.utf8.count + 2
            guard totalBytes <= maxLoginEnvBytes else { break }
            result[key] = value
        }
        return result
    }

    private static let defaultLoginEnvironmentLoader: LoginEnvironmentLoader = {
        await DroneProcessWorkerPool.io.runAsync {
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            guard FileManager.default.isExecutableFile(atPath: shell) else { return [:] }
            let fields = DroneEnvironmentPolicy.allowedStandardEnvironmentNames.sorted().map { name in
                "if [ \"${\(name)+x}\" = x ]; then printf '%s\\0' \"\(name)=$\(name)\" >&9; fi"
            }
            let command = "\"$SHELL\" -l -i -c " + shellQuoted(fields.joined(separator: "; ")) + " 9>&1 </dev/null >/dev/null 2>&1"
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.environment = [
                "HOME": NSHomeDirectory(),
                "USER": NSUserName(),
                "LOGNAME": NSUserName(),
                "SHELL": shell,
                "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                "TMPDIR": FileManager.default.temporaryDirectory.path,
            ]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let done = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in done.signal() }
            do { try process.run() } catch { return [:] }
            let reader = output.fileHandleForReading
            let collected = OSAllocatedUnfairLock<Data>(initialState: Data())
            let readGroup = DispatchGroup()
            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { readGroup.leave() }
                var local = Data()
                while local.count < maxLoginEnvBytes {
                    guard let chunk = try? reader.read(upToCount: min(8_192, maxLoginEnvBytes - local.count)),
                          !chunk.isEmpty else { break }
                    local.append(chunk)
                }
                let captured = local
                collected.withLock { $0 = captured }
            }
            if done.wait(timeout: .now() + .seconds(5)) == .timedOut {
                process.terminate()
                _ = done.wait(timeout: .now() + .seconds(1))
            }
            _ = readGroup.wait(timeout: .now() + .seconds(1))
            let rawOutput = collected.withLock { $0 }
            var parsed: [String: String] = [:]
            for field in rawOutput.split(separator: 0).prefix(maxLoginEnvEntries) {
                guard let eq = field.firstIndex(of: 61),
                      let key = String(data: field[..<eq], encoding: .utf8),
                      let value = String(data: field[field.index(after: eq)...], encoding: .utf8)
                else { continue }
                parsed[key] = value
            }
            return parsed
        }
    }

    private static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
#endif
