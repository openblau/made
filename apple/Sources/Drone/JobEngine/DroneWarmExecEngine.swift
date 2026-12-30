#if os(macOS)
import Darwin
import Foundation
import os
import Synchronization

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

    private enum ProcessEvent: Sendable {
        case output(DroneExecStream, Data)
        case exit(DroneWarmExecProcess.ExitOutcome)
    }

    /// O(1) power-of-two ring buffer for strictly contiguous `DroneExecOutputBody`
    /// sequences: O(1) append, O(1) head eviction, and O(1) cursor lookup.
    struct ExecChunkRingBuffer: Sendable {
        private var storage: [DroneExecOutputBody?] = []
        private var head = 0
        private var itemCount = 0
        private(set) var bufferedBytes = 0

        var count: Int { itemCount }
        var isEmpty: Bool { itemCount == 0 }

        var firstSequence: UInt64? {
            !isEmpty ? storage[head]?.sequence : nil
        }

        mutating func append(_ chunk: DroneExecOutputBody, maxBytes: Int) {
            if itemCount == storage.count {
                grow()
            }
            let mask = storage.count - 1
            storage[(head + itemCount) & mask] = chunk
            itemCount += 1
            bufferedBytes += chunk.data.count
            while bufferedBytes > maxBytes, !isEmpty {
                if let evicted = storage[head] {
                    bufferedBytes -= evicted.data.count
                }
                storage[head] = nil
                head = (head + 1) & mask
                itemCount -= 1
            }
        }

        func nextBatch(from sequence: UInt64, limit: Int) -> [DroneExecOutputBody] {
            guard !isEmpty, limit > 0, let first = storage[head] else { return [] }
            let startSeq = max(sequence, first.sequence)
            let offset = Int(startSeq - first.sequence)
            guard offset < itemCount else { return [] }
            let take = min(limit, itemCount - offset)
            let mask = storage.count - 1
            var result: [DroneExecOutputBody] = []
            result.reserveCapacity(take)
            for idx in 0 ..< take {
                if let item = storage[(head + offset + idx) & mask] {
                    result.append(item)
                }
            }
            return result
        }

        private mutating func grow() {
            let newCapacity = max(64, storage.count * 2)
            var next = [DroneExecOutputBody?](repeating: nil, count: newCapacity)
            if !isEmpty {
                let oldMask = storage.count - 1
                for idx in 0 ..< itemCount {
                    next[idx] = storage[(head + idx) & oldMask]
                }
            }
            storage = next
            head = 0
        }
    }

    private final class Session {
        let id: DroneSessionID
        let controllerID: UUID
        let copyFolder: String?
        let process: DroneWarmExecProcess
        let eventContinuation: AsyncStream<ProcessEvent>.Continuation
        var connectionID: UUID?
        var lostAttachment: (connection: UUID, expires: ContinuousClock.Instant)?
        var send: Send?
        var chunkRing = ExecChunkRingBuffer()
        var nextSequence: UInt64 = 0
        var deliveredSequence: UInt64 = 0
        var exited: DroneExecExitedBody?
        var exitDelivered = false
        var acceptedInputOffset: UInt64 = 0
        var ingestTask: Task<Void, Never>?
        var deliveryTask: Task<Void, Never>?
        var expiryTask: Task<Void, Never>?
        var waiters: [CheckedContinuation<Void, Never>] = []

        init(
            id: DroneSessionID,
            controllerID: UUID,
            copyFolder: String?,
            process: DroneWarmExecProcess,
            eventContinuation: AsyncStream<ProcessEvent>.Continuation,
            connectionID: UUID,
            send: @escaping Send
        ) {
            self.id = id
            self.controllerID = controllerID
            self.copyFolder = copyFolder
            self.process = process
            self.eventContinuation = eventContinuation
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
            session.eventContinuation.finish()
            session.ingestTask?.cancel()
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

        let (eventStream, eventContinuation) = AsyncStream<ProcessEvent>.makeStream()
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
            onOutput: { stream, data in
                eventContinuation.yield(.output(stream, data))
            },
            onExit: { outcome in
                eventContinuation.yield(.exit(outcome))
                eventContinuation.finish()
            }
        )
        let session = Session(
            id: sessionID, controllerID: controllerID, copyFolder: start.copyFolder,
            process: process, eventContinuation: eventContinuation, connectionID: connectionID, send: send
        )
        session.ingestTask = Task { [weak self] in
            for await event in eventStream {
                guard !Task.isCancelled, let self else { return }
                switch event {
                case .output(let stream, let data):
                    await self.recordOutput(sessionID: sessionID, stream: stream, data: data)
                    process.didConsumeOutput(bytes: data.count)
                case .exit(let outcome):
                    await self.recordExit(sessionID: sessionID, outcome: outcome)
                }
            }
        }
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
        if let firstSequence = session.chunkRing.firstSequence, attach.afterSequence < firstSequence {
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
        session.eventContinuation.finish()
        session.ingestTask?.cancel()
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
            session.chunkRing.append(chunk, maxBytes: configuration.maxRetainedOutputBytes)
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
            let pending = session.chunkRing.nextBatch(from: session.deliveredSequence, limit: 64)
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
        session.eventContinuation.finish()
        session.ingestTask?.cancel()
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

// MARK: - Worker Ingress Backpressure & Multi-Lane Scheduler (#549)

enum DroneWorkerIOOrderingKey: Hashable, Sendable {
    case session(DroneSessionID)
    case transfer(UUID)
    case workspace(String)
    case idempotency(String)
}

enum DroneWorkerDispatchLane: Hashable, Sendable {
    case fast
    case io(key: DroneWorkerIOOrderingKey?)
}

/// Per-connection ingress scheduler with high/low watermark TCP backpressure,
/// a non-blocking interactive/control fast lane, and bounded concurrent
/// keyed/unkeyed I/O lanes. Eliminates serial HOL blocking and drop-disconnects
/// while preserving strict lifecycle, per-session, per-transfer, and per-workspace ordering.
final class DroneWorkerIngressScheduler<ConnectionID: Hashable & Sendable, Event: Sendable>: Sendable {
    static var defaultHighWatermark: Int { 48 }
    static var defaultLowWatermark: Int { 24 }
    static var defaultMaxConcurrentIO: Int { 8 }

    private struct QueuedItem: Sendable {
        let sequence: UInt64
        let event: Event
    }

    private struct FIFOQueue<Element: Sendable>: Sendable {
        private var storage: [Element] = []
        private var head = 0

        var isEmpty: Bool { head >= storage.count }
        var first: Element? { head < storage.count ? storage[head] : nil }

        mutating func append(_ element: Element) { storage.append(element) }

        mutating func popFirst() -> Element? {
            guard head < storage.count else { return nil }
            let element = storage[head]
            head += 1
            if head == storage.count {
                storage.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 32 && head * 2 >= storage.count {
                storage.removeFirst(head)
                head = 0
            }
            return element
        }
    }

    private struct KeyedIOQueue: Sendable {
        var queue = FIFOQueue<QueuedItem>()
        var inFlight = false
    }

    private struct ConnectionState: Sendable {
        let generation = UUID()
        var pendingCount = 0
        var readPaused = false
        var nextSequence: UInt64 = 0
        var lifecycleRunning = false
        var lifecycleQueue = FIFOQueue<Event>()
        var lifecycleTask: Task<Void, Never>?
        var fastQueue = FIFOQueue<Event>()
        var fastTask: Task<Void, Never>?
        var activeIOCount = 0
        var activeIOTasks: [UUID: Task<Void, Never>] = [:]
        var unkeyedIO = FIFOQueue<QueuedItem>()
        var keyedIO: [DroneWorkerIOOrderingKey: KeyedIOQueue] = [:]
        var readyKeys = FIFOQueue<DroneWorkerIOOrderingKey>()
    }

    private struct State: Sendable {
        var connections: [ConnectionID: ConnectionState] = [:]
        var stopped = false
    }

    let highWatermark: Int
    let lowWatermark: Int
    let maxConcurrentIO: Int

    private let state = Mutex(State())
    private let handle: @Sendable (Event) async -> Void
    private let onBackpressureChanged: (@Sendable (ConnectionID, Bool) -> Void)?

    init(
        highWatermark: Int = 48,
        lowWatermark: Int = 24,
        maxConcurrentIO: Int = 8,
        handle: @escaping @Sendable (Event) async -> Void,
        onBackpressureChanged: (@Sendable (ConnectionID, Bool) -> Void)? = nil
    ) {
        self.highWatermark = max(1, highWatermark)
        self.lowWatermark = max(0, min(lowWatermark, self.highWatermark - 1))
        self.maxConcurrentIO = max(1, maxConcurrentIO)
        self.handle = handle
        self.onBackpressureChanged = onBackpressureChanged
    }

    static func dispatchLane(for envelope: DroneEnvelope) -> DroneWorkerDispatchLane {
        if case .transfer(let message) = envelope.body {
            switch message {
            case .chunk(let id, _, _), .finish(let id, _), .cancel(let id):
                return .io(key: .transfer(id))
            default:
                return .io(key: nil)
            }
        }
        switch envelope.kind {
        case .heartbeat, .benchmarkProbe,
             .input, .resize, .acknowledge, .cancel,
             .execInput, .execResize, .execCancel, .execAttach, .execClose,
             .attach, .reconnect, .detach, .resync, .close, .undoClose,
             .toolAttach, .toolCancel,
             .requestToolLease, .revokeLease, .eventSubscribe:
            return .fast
        case .toolSync:
            if case .toolSync(let request) = envelope.body {
                return .io(key: .workspace(request.workspaceId))
            }
            return .io(key: nil)
        case .toolEdit:
            return .io(key: envelope.lease.map { .workspace($0.workspaceID.uuidString) })
        case .toolRead, .portForwardOpen, .ports, .execStart, .execProbe, .resumeRecords, .displayResize:
            return .io(key: nil)
        case .toolRun, .toolDiff, .create:
            return .io(key: envelope.idempotencyKey.map { .idempotency($0) })
        case .fastCommand, .activity, .workingDirectory:
            return .io(key: envelope.sessionID.map { .session($0) })
        default:
            return .fast
        }
    }

    func acceptEnvelope(_ event: Event, envelope: DroneEnvelope, on connectionID: ConnectionID) -> Bool {
        let result: (accepted: Bool, notifyPause: Bool) = state.withLock { state in
            guard !state.stopped else { return (false, false) }
            var conn = state.connections[connectionID] ?? ConnectionState()
            if conn.pendingCount >= highWatermark {
                let newlyPaused = !conn.readPaused
                conn.readPaused = true
                state.connections[connectionID] = conn
                return (false, newlyPaused)
            }
            enqueueEnvelopeLocked(event, envelope: envelope, into: &conn)
            let generation = conn.generation
            if !conn.lifecycleRunning {
                scheduleWorkersLocked(for: connectionID, generation: generation, conn: &conn)
            }
            state.connections[connectionID] = conn
            return (true, false)
        }
        if result.notifyPause {
            onBackpressureChanged?(connectionID, false)
        }
        return result.accepted
    }

    func enqueueEnvelopeUnbounded(_ event: Event, envelope: DroneEnvelope, on connectionID: ConnectionID) {
        let notifyPause: Bool = state.withLock { state in
            guard !state.stopped else { return false }
            var conn = state.connections[connectionID] ?? ConnectionState()
            enqueueEnvelopeLocked(event, envelope: envelope, into: &conn)
            let newlyPaused: Bool
            if conn.pendingCount >= highWatermark && !conn.readPaused {
                conn.readPaused = true
                newlyPaused = true
            } else {
                newlyPaused = false
            }
            let generation = conn.generation
            if !conn.lifecycleRunning {
                scheduleWorkersLocked(for: connectionID, generation: generation, conn: &conn)
            }
            state.connections[connectionID] = conn
            return newlyPaused
        }
        if notifyPause {
            onBackpressureChanged?(connectionID, false)
        }
    }

    func enqueueLifecycle(_ event: Event, on connectionID: ConnectionID) {
        state.withLock { state in
            guard !state.stopped else { return }
            var conn = state.connections[connectionID] ?? ConnectionState()
            conn.lifecycleQueue.append(event)
            if !conn.lifecycleRunning {
                conn.lifecycleRunning = true
                let generation = conn.generation
                conn.lifecycleTask = Task { [weak self] in
                    await self?.runLifecycleLoop(for: connectionID, generation: generation)
                }
            }
            state.connections[connectionID] = conn
        }
    }

    func endConnection(_ connectionID: ConnectionID, with event: Event) {
        let endedTasks: (lifecycle: Task<Void, Never>?, fast: Task<Void, Never>?)? = state.withLock { state in
            guard !state.stopped else { return nil }
            guard let conn = state.connections.removeValue(forKey: connectionID) else {
                return (nil, nil)
            }
            conn.lifecycleTask?.cancel()
            conn.fastTask?.cancel()
            for task in conn.activeIOTasks.values { task.cancel() }
            return (conn.lifecycleTask, conn.fastTask)
        }
        if let endedTasks {
            Task { [handle] in
                await endedTasks.lifecycle?.value
                await endedTasks.fast?.value
                await handle(event)
            }
        }
    }

    func cancelConnection(_ connectionID: ConnectionID) {
        state.withLock { state in
            guard let conn = state.connections.removeValue(forKey: connectionID) else { return }
            conn.lifecycleTask?.cancel()
            conn.fastTask?.cancel()
            for task in conn.activeIOTasks.values { task.cancel() }
        }
    }

    func stop() {
        state.withLock { state in
            state.stopped = true
            for conn in state.connections.values {
                conn.lifecycleTask?.cancel()
                conn.fastTask?.cancel()
                for task in conn.activeIOTasks.values { task.cancel() }
            }
            state.connections.removeAll()
        }
    }

    private func enqueueEnvelopeLocked(
        _ event: Event,
        envelope: DroneEnvelope,
        into conn: inout ConnectionState
    ) {
        conn.pendingCount += 1
        let seq = conn.nextSequence
        conn.nextSequence &+= 1
        switch Self.dispatchLane(for: envelope) {
        case .fast:
            conn.fastQueue.append(event)
        case .io(nil):
            conn.unkeyedIO.append(QueuedItem(sequence: seq, event: event))
        case .io(.some(let key)):
            var keyed = conn.keyedIO[key] ?? KeyedIOQueue()
            let wasEmpty = keyed.queue.isEmpty
            keyed.queue.append(QueuedItem(sequence: seq, event: event))
            if wasEmpty && !keyed.inFlight { conn.readyKeys.append(key) }
            conn.keyedIO[key] = keyed
        }
    }

    private func scheduleWorkersLocked(
        for connectionID: ConnectionID,
        generation: UUID,
        conn: inout ConnectionState
    ) {
        if conn.fastTask == nil && !conn.fastQueue.isEmpty {
            conn.fastTask = Task { [weak self] in
                await self?.runFastLoop(for: connectionID, generation: generation)
            }
        }
        while conn.activeIOCount < maxConcurrentIO {
            guard let next = popNextReadyIOLocked(from: &conn) else { break }
            let taskID = UUID()
            conn.activeIOCount += 1
            let task = Task<Void, Never> { [weak self] in
                await self?.runIOItem(
                    next.event, key: next.key, taskID: taskID, for: connectionID, generation: generation
                )
            }
            conn.activeIOTasks[taskID] = task
        }
    }

    private func popNextReadyIOLocked(
        from conn: inout ConnectionState
    ) -> (event: Event, key: DroneWorkerIOOrderingKey?)? {
        while let key = conn.readyKeys.first {
            guard let keyed = conn.keyedIO[key], !keyed.inFlight, !keyed.queue.isEmpty else {
                _ = conn.readyKeys.popFirst()
                continue
            }
            break
        }
        let unkeyedNext = conn.unkeyedIO.first
        let keyedHeadKey = conn.readyKeys.first
        let keyedNext = keyedHeadKey.flatMap { conn.keyedIO[$0]?.queue.first }
        switch (unkeyedNext, keyedNext) {
        case (nil, nil): return nil
        case (.some, nil):
            guard let item = conn.unkeyedIO.popFirst() else { return nil }
            return (item.event, nil)
        case (nil, .some):
            return popFrontKeyedIOLocked(from: &conn)
        case (.some(let u), .some(let k)):
            if u.sequence <= k.sequence {
                guard let item = conn.unkeyedIO.popFirst() else { return nil }
                return (item.event, nil)
            }
            return popFrontKeyedIOLocked(from: &conn)
        }
    }

    private func popFrontKeyedIOLocked(
        from conn: inout ConnectionState
    ) -> (event: Event, key: DroneWorkerIOOrderingKey?)? {
        guard let key = conn.readyKeys.popFirst(),
              var keyed = conn.keyedIO[key],
              let item = keyed.queue.popFirst()
        else { return nil }
        keyed.inFlight = true
        conn.keyedIO[key] = keyed
        return (item.event, key)
    }

    private func runLifecycleLoop(for connectionID: ConnectionID, generation: UUID) async {
        while !Task.isCancelled {
            let next: Event? = state.withLock { state in
                guard !state.stopped,
                      var conn = state.connections[connectionID],
                      conn.generation == generation
                else { return nil }
                if let event = conn.lifecycleQueue.popFirst() {
                    state.connections[connectionID] = conn
                    return event
                }
                conn.lifecycleRunning = false
                conn.lifecycleTask = nil
                scheduleWorkersLocked(for: connectionID, generation: generation, conn: &conn)
                state.connections[connectionID] = conn
                return nil
            }
            guard let next else { return }
            await handle(next)
        }
    }

    private func runFastLoop(for connectionID: ConnectionID, generation: UUID) async {
        while !Task.isCancelled {
            let next: Event? = state.withLock { state in
                guard !state.stopped,
                      var conn = state.connections[connectionID],
                      conn.generation == generation
                else { return nil }
                if conn.lifecycleRunning {
                    conn.fastTask = nil
                    state.connections[connectionID] = conn
                    return nil
                }
                if let event = conn.fastQueue.popFirst() {
                    state.connections[connectionID] = conn
                    return event
                }
                conn.fastTask = nil
                state.connections[connectionID] = conn
                return nil
            }
            guard let next else { return }
            await handle(next)
            let shouldResume: Bool = state.withLock { state in
                guard !state.stopped,
                      var conn = state.connections[connectionID],
                      conn.generation == generation
                else { return false }
                conn.pendingCount = max(0, conn.pendingCount - 1)
                let resume = conn.readPaused && conn.pendingCount <= lowWatermark
                if resume { conn.readPaused = false }
                state.connections[connectionID] = conn
                return resume
            }
            if shouldResume {
                onBackpressureChanged?(connectionID, true)
            }
        }
    }

    private func runIOItem(
        _ event: Event,
        key: DroneWorkerIOOrderingKey?,
        taskID: UUID,
        for connectionID: ConnectionID,
        generation: UUID
    ) async {
        if !Task.isCancelled {
            await handle(event)
        }
        let shouldResume: Bool = state.withLock { state in
            guard !state.stopped,
                  var conn = state.connections[connectionID],
                  conn.generation == generation
            else { return false }
            conn.activeIOTasks.removeValue(forKey: taskID)
            conn.activeIOCount = max(0, conn.activeIOCount - 1)
            conn.pendingCount = max(0, conn.pendingCount - 1)
            if let key, var keyed = conn.keyedIO[key] {
                keyed.inFlight = false
                if keyed.queue.isEmpty {
                    conn.keyedIO.removeValue(forKey: key)
                } else {
                    conn.keyedIO[key] = keyed
                    conn.readyKeys.append(key)
                }
            }
            let resume = conn.readPaused && conn.pendingCount <= lowWatermark
            if resume { conn.readPaused = false }
            if !conn.lifecycleRunning {
                scheduleWorkersLocked(for: connectionID, generation: generation, conn: &conn)
            }
            state.connections[connectionID] = conn
            return resume
        }
        if shouldResume {
            onBackpressureChanged?(connectionID, true)
        }
    }
}
#endif
