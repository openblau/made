#if os(macOS)
import Darwin
import Foundation

struct DroneAgentScrollbackReadResult: Equatable, Sendable {
    let chunk: DroneAgentScrollbackChunk; let snapshot: DroneAgentSessionSnapshot
}

extension DroneAgentTmuxRunner {
    static func pipePaneArguments(target: DroneAgentTmuxTarget, fifoPath: String) throws -> [String] {
        guard isSafePipePath(fifoPath) else { throw DroneAgentHarnessError.unsafeConfigurationFile }
        return target.baseArguments + ["pipe-pane", "-o", "-t", target.sessionName, "exec /bin/cat > '\(fifoPath)'"]
    }

    static func isSafePipePath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard path.hasPrefix("/"), (2 ... 512).contains(bytes.count), !path.contains("..") else { return false }
        return bytes.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0) || (97 ... 122).contains($0)
                || $0 == 47 || $0 == 46 || $0 == 45 || $0 == 95 || $0 == 43
        }
    }

    func startPipePane(target: DroneAgentTmuxTarget, fifoPath: String, environment: [String: String]) throws -> Bool {
        var info = stat()
        guard lstat(fifoPath, &info) == 0, (info.st_mode & S_IFMT) == S_IFIFO,
              info.st_uid == getuid(), (info.st_mode & 0o777) == 0o600 else { return false }
        let args = try Self.pipePaneArguments(target: target, fifoPath: fifoPath)
        return (try run(arguments: args, environment: environment, outputLimit: 8 * 1_024)).status == 0
    }

    func stopPipePane(target: DroneAgentTmuxTarget, environment: [String: String]) throws {
        _ = try? run(arguments: target.baseArguments + ["pipe-pane", "-t", target.sessionName], environment: environment, outputLimit: 8 * 1_024)
    }
}

/// Event-driven legacy `tmux pipe-pane -o` reader backed by a private `0o700`
/// directory + `0o600` FIFO watched via `DispatchSourceRead` (single reusable
/// 64 KiB read buffer) and `EVFILT_PROC` (`NOTE_EXIT`) on the pane PID.
/// Eliminates 150 ms `capture-pane` / `display-message` polling while idle.
final class DroneAgentTmuxPipeSession: @unchecked Sendable {
    let directoryURL: URL
    let fifoPath: String
    let outputStream: AsyncStream<Data>

    private let queue: DispatchQueue
    private let lock = NSLock()
    private let readFD: Int32
    private var keepAliveWriteFD: Int32
    private let readSource: DispatchSourceRead
    private var processSource: DispatchSourceProcess?
    private let continuation: AsyncStream<Data>.Continuation
    private var readBuffer: [UInt8] = []
    private var closed = false
    private(set) var receivedAnyBytes = false

    var streamTask: Task<Void, Never>?
    var deadlineTask: Task<Void, Never>?

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("blau-tmux-pipe-\(UUID().uuidString)", isDirectory: true)
        guard Darwin.mkdir(dir.path, 0o700) == 0 else {
            throw DroneAgentHarnessError.unsafeConfigurationFile
        }
        let fifo = dir.appendingPathComponent("pane.fifo").path
        guard DroneAgentTmuxRunner.isSafePipePath(fifo), Darwin.mkfifo(fifo, 0o600) == 0 else {
            _ = Darwin.rmdir(dir.path)
            throw DroneAgentHarnessError.unsafeConfigurationFile
        }
        let rfd = Darwin.open(fifo, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard rfd >= 0 else {
            _ = Darwin.unlink(fifo); _ = Darwin.rmdir(dir.path)
            throw DroneAgentHarnessError.unsafeConfigurationFile
        }
        let wfd = Darwin.open(fifo, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        guard wfd >= 0 else {
            _ = Darwin.close(rfd); _ = Darwin.unlink(fifo); _ = Darwin.rmdir(dir.path)
            throw DroneAgentHarnessError.unsafeConfigurationFile
        }

        var captured: AsyncStream<Data>.Continuation?
        let stream = AsyncStream<Data> { captured = $0 }
        guard let continuation = captured else {
            _ = Darwin.close(wfd); _ = Darwin.close(rfd); _ = Darwin.unlink(fifo); _ = Darwin.rmdir(dir.path)
            throw DroneAgentHarnessError.unsafeConfigurationFile
        }

        self.directoryURL = dir
        self.fifoPath = fifo
        self.outputStream = stream
        self.continuation = continuation
        self.readFD = rfd
        self.keepAliveWriteFD = wfd
        let q = DispatchQueue(label: "app.blau.drone.tmux-pipe.\(UUID().uuidString.prefix(8))")
        self.queue = q
        let source = DispatchSource.makeReadSource(fileDescriptor: rfd, queue: q)
        self.readSource = source
        source.setCancelHandler { Darwin.close(rfd) }
        source.setEventHandler { [weak self] in self?.drainFIFOOnQueue() }
        source.resume()
    }

    deinit {
        close()
    }

    func watchPaneExit(pid: pid_t, onExit: @escaping @Sendable () -> Void) {
        guard pid > 1 else { return }
        let proc = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        proc.setEventHandler { [weak self] in
            self?.handlePaneExitOnQueue(onExit: onExit)
        }
        let installed: Bool = lock.withLock {
            guard !closed, processSource == nil else { return false }
            processSource = proc
            return true
        }
        if installed {
            proc.resume()
            // Guard against the pane exiting between paneStatus and kqueue attach.
            queue.async { [weak self] in
                if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
                    self?.handlePaneExitOnQueue(onExit: onExit)
                }
            }
        } else {
            proc.cancel()
        }
    }

    func cancelTasks() {
        streamTask?.cancel(); streamTask = nil
        deadlineTask?.cancel(); deadlineTask = nil
    }

    func close() {
        let (shouldClose, wfd, proc): (Bool, Int32, DispatchSourceProcess?) = lock.withLock {
            guard !closed else { return (false, -1, nil) }
            closed = true
            let w = keepAliveWriteFD; keepAliveWriteFD = -1
            let p = processSource; processSource = nil
            return (true, w, p)
        }
        guard shouldClose else { return }
        proc?.cancel()
        readSource.cancel()
        if wfd >= 0 { _ = Darwin.close(wfd) }
        continuation.finish()
        _ = Darwin.unlink(fifoPath)
        _ = Darwin.rmdir(directoryURL.path)
    }

    private func handlePaneExitOnQueue(onExit: @escaping @Sendable () -> Void) {
        let proc: DispatchSourceProcess? = lock.withLock {
            let p = processSource; processSource = nil; return p
        }
        guard let proc else { return }
        proc.cancel()
        // Allow `cat` a brief 25 ms window to flush residual pane bytes through the FIFO.
        queue.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
            self?.drainFIFOOnQueue()
            onExit()
        }
    }

    private func drainFIFOOnQueue() {
        let maxChunk = DroneLimits.maxOutputChunkBytes
        if readBuffer.count < maxChunk { readBuffer = [UInt8](repeating: 0, count: maxChunk) }
        while true {
            guard !lock.withLock({ closed }) else { return }
            var total = 0
            var hitEOF = false
            readBuffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                while total < maxChunk {
                    let n = Darwin.read(readFD, base.advanced(by: total), maxChunk - total)
                    if n > 0 {
                        total += n
                    } else if n == 0 {
                        hitEOF = true; break
                    } else if errno == EINTR {
                        continue
                    } else if errno == EAGAIN || errno == EWOULDBLOCK {
                        break
                    } else {
                        hitEOF = true; break
                    }
                }
            }
            if total > 0 {
                let data = readBuffer.withUnsafeBytes { raw -> Data in
                    guard let base = raw.baseAddress else { return Data() }
                    return Data(bytes: base, count: total)
                }
                lock.withLock { receivedAnyBytes = true }
                continuation.yield(data)
            }
            if total < maxChunk || hitEOF { break }
        }
    }
}

/// Per-session live native raw-PTY handle owned by `DroneAgentSessionManager`
/// when running without legacy `tmux`. Streams coalesced PTY output directly
/// and monitors process exit via `kqueue` (`EVFILT_PROC`/`NOTE_EXIT`).
final class DroneAgentNativePTYSession: @unchecked Sendable {
    let pty: DronePTY
    var streamTask: Task<Void, Never>?
    var deadlineTask: Task<Void, Never>?

    init(pty: DronePTY) {
        self.pty = pty
    }

    func cancelTasks() {
        streamTask?.cancel()
        streamTask = nil
        deadlineTask?.cancel()
        deadlineTask = nil
    }
}

extension DroneAgentSessionManager {
    /// Launches a resolved agent harness directly in a single raw PTY with
    /// `posix_spawn`, `POSIX_SPAWN_SETSID`, TCC responsibility disclaiming,
    /// `FD_CLOEXEC`, unblocked signals, `SIG_DFL`, and `memset_s` secret cleanup.
    func launchNativeRawPTY(
        jobId: String,
        command: DroneResolvedAgentCommand,
        workingDirectory: String,
        columns: UInt16,
        rows: UInt16,
        launchEnvironment: [String: String]
    ) async throws -> DronePTY {
        do {
            return try await DroneProcessWorkerPool.io.runAsync {
                let input = try command.standardInput.map { try DronePromptInput($0, keepName: false) }
                return try withExtendedLifetime(input) {
                    try DronePTY(
                        executable: command.executable,
                        arguments: command.arguments,
                        workingDirectory: workingDirectory,
                        argv0: command.executable,
                        environment: launchEnvironment,
                        columns: columns,
                        rows: rows, standardInputFD: input?.descriptor
                    )
                }
            }
        } catch {
            throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1)
        }
    }

    func attachNativePTY(_ pty: DronePTY, to jobId: String, deadlineSeconds: TimeInterval) {
        let host = DroneAgentNativePTYSession(pty: pty)
        host.streamTask = Task { [weak self] in
            for await chunk in pty.outputStream {
                guard !Task.isCancelled, let self else { return }
                await self.receiveNativeOutput(chunk, jobId: jobId, source: pty)
                pty.didConsumeOutput(bytes: chunk.count)
            }
            guard !Task.isCancelled, let self else { return }
            let exitCode = await pty.waitForExit()
            guard !Task.isCancelled else { return }
            await self.receiveNativeExit(exitCode: exitCode, jobId: jobId, source: pty)
        }
        if deadlineSeconds.isFinite, deadlineSeconds > 0 {
            let clamped = min(deadlineSeconds, DroneLimits.maxAgentDurationSecondsCeiling)
            host.deadlineTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(clamped))
                guard !Task.isCancelled, let self else { return }
                await self.enforceNativeDeadlineIfExpired(jobId: jobId)
            }
        }
        nativeSessions[jobId] = host
    }

    func sendNativeInput(_ data: Data, jobId: String) throws {
        guard !data.isEmpty, data.count <= DroneLimits.maxInputBytes else {
            throw DroneAgentHarnessError.invalidCommandTemplate("Input payload exceeds limits.")
        }
        guard let host = nativeSessions[jobId] else {
            throw DroneAgentHarnessError.jobNotFound(jobId)
        }
        do {
            try host.pty.write(data)
            if data.contains(3), var record = sessions[jobId] {
                let revision = record.programStatus.revision
                record.programStatus.processEnded()
                scheduleStatus(&record, previous: revision)
                sessions[jobId] = record
            }
        } catch {
            throw DroneAgentHarnessError.tmuxLaunchFailed(status: -1)
        }
    }

    func resize(
        columns: UInt16,
        rows: UInt16,
        jobId: String,
        controllerID: UUID,
        grant: DroneAgentGrantContext
    ) async throws {
        try requireOwnedGrant(grant, controllerID: controllerID)
        let record = try ownedSession(jobId: jobId, controllerID: controllerID)
        guard record.snapshot.state == .running else { return }
        guard columns > 0, rows > 0,
              columns <= DroneLimits.maxTerminalColumns,
              rows <= DroneLimits.maxTerminalRows
        else { throw DroneAgentHarnessError.invalidCommandTemplate("Terminal dimensions exceed bounds.") }
        if let host = nativeSessions[jobId] {
            try? host.pty.resize(columns: columns, rows: rows)
        }
    }

    /// Returns `true` when this job streams output & exit notifications event-driven
    /// (native raw-PTY OR legacy `tmux pipe-pane -o` + `EVFILT_PROC`), incurring
    /// 0 `capture-pane` spawns/sec while idle.
    func usesEventDrivenStream(jobId: String) -> Bool {
        tmux == nil || pipeSessions[jobId] != nil
    }

    /// Event-driven wait for new scrubbed output past `afterByteOffset` or session exit.
    /// Parks on a cancellation-safe continuation with zero 100ms polling on native raw-PTY
    /// and legacy `tmux pipe-pane` sessions.
    func waitForOutput(
        jobId: String,
        controllerID: UUID,
        afterByteOffset: UInt64
    ) async throws {
        let record = try ownedSession(jobId: jobId, controllerID: controllerID)
        if record.snapshot.cursor.byteOffset > afterByteOffset || record.snapshot.state != .running {
            return
        }
        if usesPollingBackend && pipeSessions[jobId] == nil {
            try await Task.sleep(for: .milliseconds(100))
            return
        }
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled,
                      let current = sessions[jobId],
                      current.snapshot.controllerID == controllerID,
                      current.snapshot.state == .running,
                      current.snapshot.cursor.byteOffset <= afterByteOffset
                else {
                    continuation.resume()
                    return
                }
                outputWaiters[jobId, default: [:]][token] = continuation
            }
        } onCancel: {
            Task { await self.cancelAgentOutputWaiter(jobId: jobId, token: token) }
        }
    }

    /// Event-driven wait for an agent session to leave `.running` (via `kqueue`
    /// `EVFILT_PROC`/`NOTE_EXIT`, timeout, cancellation, or close).
    func waitForExit(jobId: String, controllerID: UUID) async -> DroneAgentSessionState? {
        guard let record = sessions[jobId], record.snapshot.controllerID == controllerID else {
            return nil
        }
        if record.snapshot.state != .running {
            return record.snapshot.state
        }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<DroneAgentSessionState?, Never>) in
                guard !Task.isCancelled,
                      let current = sessions[jobId],
                      current.snapshot.controllerID == controllerID
                else {
                    continuation.resume(returning: nil)
                    return
                }
                if current.snapshot.state != .running {
                    continuation.resume(returning: current.snapshot.state)
                    return
                }
                exitWaiters[jobId, default: [:]][token] = continuation
            }
        } onCancel: {
            Task { await self.cancelAgentExitWaiter(jobId: jobId, token: token) }
        }
    }

    func setStatusSink(_ sink: @escaping @Sendable (String, UUID, DroneProgramStatusSnapshot) async -> Void) {
        statusSink = sink
    }

    func programStatus(jobId: String, controllerID: UUID) -> DroneProgramStatusSnapshot? {
        guard let record = sessions[jobId], record.snapshot.controllerID == controllerID else { return nil }
        return DroneProgramStatusSnapshot(revision: record.programStatus.revision, records: record.programStatus.snapshot)
    }

    private func scheduleStatus(_ record: inout SessionRecord, previous: UInt64) {
        guard previous != record.programStatus.revision, statusSink != nil else { return }
        let snapshot = DroneProgramStatusSnapshot(revision: record.programStatus.revision, records: record.programStatus.snapshot)
        let delay = snapshot.aggregate == .working
        if delay, record.scheduledStatus != nil { return }
        record.scheduledStatus?.cancel()
        let id = record.snapshot.jobId
        let controller = record.snapshot.controllerID
        record.scheduledStatus = Task {
            if delay { try? await Task.sleep(for: .milliseconds(125)) }
            guard !Task.isCancelled, let latest = programStatus(jobId: id, controllerID: controller) else { return }
            sessions[id]?.scheduledStatus = nil
            await statusSink?(id, controller, latest)
        }
    }

    func receiveNativeOutput(_ data: Data, jobId: String, source: DronePTY) async {
        guard var record = sessions[jobId],
              record.snapshot.state == .running,
              nativeSessions[jobId]?.pty === source
        else { return }
        let revision = record.programStatus.revision
        var verifier = record.resumeVerifier
        let registration = record.resumeRegistration
        let controller = record.snapshot.controllerID
        let replies = record.programStatus.consume(data, resume: { body in
            guard let registration else { return }
            let hooks = registration.hooks
            let now = Int64(Date().timeIntervalSince1970)
            if let decision = verifier?.inspect(body, now: now, ownerForPID: { hooks.owner($0, source.childPID) }), decision != .ignored {
                hooks.report(decision, registration.session, controller, source.childPID, registration.context)
            }
        }) { value in
            if let scrubberRegistry { return scrubberRegistry.snapshot().scrubber.scrubText(value) }
            if let outputScrubber { return String(decoding: outputScrubber(Data(value.utf8)), as: UTF8.self) }
            return value
        }
        record.resumeVerifier = verifier
        for _ in 0..<replies { try? source.write(DroneOSCInterceptor.reply) }
        scheduleStatus(&record, previous: revision)
        let display = record.programStatus.displayBytes(data)
        let scrubbed: Data
        if let streaming = record.streamingScrubber {
            scrubbed = display.isEmpty ? Data() : streaming.scrub(display)
        } else if let outputScrubber, !display.isEmpty {
            scrubbed = outputScrubber(display)
        } else {
            scrubbed = display
        }
        let accepted = record.scrollback.append(scrubbed, isFinal: false)
        record.syncSnapshotFromBuffer()
        sessions[jobId] = record
        scheduleAgentIdleFlushIfNeeded(jobId: jobId)
        if !accepted.isEmpty {
            wakeAgentOutputWaiters(for: jobId)
            _ = try? await quotaGate.consumeOutputBytes(accepted.count, for: jobId)
        }
    }

    func receiveNativeExit(exitCode: Int32?, jobId: String, source: DronePTY) async {
        guard var record = sessions[jobId],
              record.snapshot.state == .running,
              nativeSessions[jobId]?.pty === source
        else { return }
        cancelAgentIdleFlush(for: jobId)
        if let streaming = record.streamingScrubber {
            let tail = streaming.finish()
            _ = record.scrollback.append(tail, isFinal: true)
        } else {
            _ = record.scrollback.append(Data(), isFinal: true)
        }
        let revision = record.programStatus.revision
        record.programStatus.processEnded()
        scheduleStatus(&record, previous: revision)
        record.resumeRegistration = nil
        record.resumeVerifier = nil
        record.snapshot.state = .exited
        record.snapshot.exitCode = exitCode
        record.finishedAt = now()
        record.quotaReleased = true
        record.syncSnapshotFromBuffer()
        sessions[jobId] = record

        let host = nativeSessions.removeValue(forKey: jobId)
        host?.cancelTasks()
        host?.pty.close()
        wakeAgentOutputWaiters(for: jobId)
        wakeAgentExitWaiters(for: jobId, state: .exited)
        evictOldestFinishedIfNeeded()
        _ = await quotaGate.release(jobId: jobId)
    }

    func finalizeNativeRunningSession(
        jobId: String,
        terminalState: DroneAgentSessionState
    ) async {
        guard var record = sessions[jobId], record.snapshot.state == .running else { return }
        cancelAgentIdleFlush(for: jobId)
        let host = nativeSessions.removeValue(forKey: jobId)
        host?.cancelTasks()
        if let streaming = record.streamingScrubber {
            let tail = streaming.finish()
            _ = record.scrollback.append(tail, isFinal: true)
        } else {
            _ = record.scrollback.append(Data(), isFinal: true)
        }
        let revision = record.programStatus.revision
        record.programStatus.processEnded()
        scheduleStatus(&record, previous: revision)
        record.snapshot.state = terminalState
        record.finishedAt = now()
        record.quotaReleased = true
        record.syncSnapshotFromBuffer()
        sessions[jobId] = record
        wakeAgentOutputWaiters(for: jobId)
        wakeAgentExitWaiters(for: jobId, state: terminalState)
        evictOldestFinishedIfNeeded()
        if let pty = host?.pty {
            await pty.closeAndReap()
        }
        _ = await quotaGate.release(jobId: jobId)
    }

    func closeNativeSession(jobId: String) async {
        cancelAgentIdleFlush(for: jobId)
        let host = nativeSessions.removeValue(forKey: jobId)
        host?.cancelTasks()
        wakeAgentOutputWaiters(for: jobId)
        wakeAgentExitWaiters(for: jobId, state: nil)
        if let pty = host?.pty {
            await pty.closeAndReap()
        }
    }

    func shutdownNativeSessions() async {
        for task in idleFlushTasks.values { task.cancel() }
        idleFlushTasks.removeAll()
        let pipes = Array(pipeSessions.values)
        pipeSessions.removeAll()
        for pipe in pipes {
            pipe.cancelTasks()
            pipe.close()
        }
        let hosts = Array(nativeSessions.values)
        nativeSessions.removeAll()
        for host in hosts {
            host.cancelTasks()
        }
        let allJobIDs = Array(sessions.keys)
        for jobId in allJobIDs {
            wakeAgentOutputWaiters(for: jobId)
            wakeAgentExitWaiters(for: jobId, state: nil)
        }
        let ptys = hosts.map(\.pty)
        if !ptys.isEmpty {
            await DronePTY.closeAllInParallel(ptys)
        }
    }

    func wakeAgentOutputWaiters(for jobId: String) {
        guard let waiters = outputWaiters.removeValue(forKey: jobId) else { return }
        for continuation in waiters.values {
            continuation.resume()
        }
    }

    func wakeAgentExitWaiters(for jobId: String, state: DroneAgentSessionState?) {
        guard let waiters = exitWaiters.removeValue(forKey: jobId) else { return }
        for continuation in waiters.values {
            continuation.resume(returning: state)
        }
    }

    private func enforceNativeDeadlineIfExpired(jobId: String) async {
        guard let record = sessions[jobId], record.snapshot.state == .running else { return }
        if now() >= record.snapshot.deadlineAt {
            await finalizeNativeRunningSession(jobId: jobId, terminalState: .timedOut)
        }
    }

    private func cancelAgentOutputWaiter(jobId: String, token: UUID) {
        let continuation = outputWaiters[jobId]?.removeValue(forKey: token)
        if outputWaiters[jobId]?.isEmpty == true {
            outputWaiters.removeValue(forKey: jobId)
        }
        continuation?.resume()
    }

    private func cancelAgentExitWaiter(jobId: String, token: UUID) {
        let continuation = exitWaiters[jobId]?.removeValue(forKey: token)
        if exitWaiters[jobId]?.isEmpty == true {
            exitWaiters.removeValue(forKey: jobId)
        }
        continuation?.resume(returning: nil)
    }

    func cancelAgentIdleFlush(for jobId: String) {
        idleFlushTasks.removeValue(forKey: jobId)?.cancel()
    }

    private func scheduleAgentIdleFlushIfNeeded(jobId: String) {
        cancelAgentIdleFlush(for: jobId)
        guard let streaming = sessions[jobId]?.streamingScrubber, streaming.hasPendingData else { return }
        idleFlushTasks[jobId] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
            await self?.performAgentIdleFlush(jobId: jobId)
        }
    }

    private func performAgentIdleFlush(jobId: String) async {
        idleFlushTasks.removeValue(forKey: jobId)
        guard var record = sessions[jobId], record.snapshot.state == .running,
              let flushed = record.streamingScrubber?.flushIdleSafePartial(), !flushed.isEmpty
        else { return }
        let accepted = record.scrollback.append(flushed, isFinal: false)
        record.syncSnapshotFromBuffer()
        sessions[jobId] = record
        if !accepted.isEmpty {
            wakeAgentOutputWaiters(for: jobId)
            _ = try? await quotaGate.consumeOutputBytes(accepted.count, for: jobId)
        }
    }

    // MARK: - Legacy Tmux `pipe-pane -o` Event-Driven Streaming

    func attachTmuxPipePaneIfSupported(jobId: String, deadlineSeconds: TimeInterval) async {
        guard let tmuxBackend = tmux, let record = sessions[jobId], record.snapshot.state == .running else { return }
        guard let pipeSession = try? DroneAgentTmuxPipeSession() else { return }
        let (target, env) = (record.snapshot.tmuxTarget, record.controlEnvironment)
        let started = (try? await DroneProcessWorkerPool.io.runAsync {
            try tmuxBackend.startPipePane(target: target, fifoPath: pipeSession.fifoPath, environment: env)
        }) ?? false
        guard started else {
            pipeSession.close()
            return
        }
        guard sessions[jobId]?.snapshot.state == .running else {
            await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.stopPipePane(target: target, environment: env) }
            pipeSession.close()
            return
        }
        let status = try? await DroneProcessWorkerPool.io.runAsync {
            try tmuxBackend.paneStatus(target: target, environment: env)
        }
        guard let status else {
            await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.stopPipePane(target: target, environment: env) }
            pipeSession.close()
            return
        }
        guard status.isRunning else {
            // Ultra-short command exited before pipe-pane hook settled; finalize once via capture fallback.
            try? await Task.sleep(for: .milliseconds(20))
            await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.stopPipePane(target: target, environment: env) }
            pipeSession.close()
            await finalizeShortLivedTmuxSession(jobId: jobId, exitCode: status.exitCode)
            return
        }
        guard let panePID = status.panePID, panePID > 1 else {
            await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.stopPipePane(target: target, environment: env) }
            pipeSession.close()
            return
        }

        pipeSession.streamTask = Task { [weak self] in
            for await chunk in pipeSession.outputStream {
                guard !Task.isCancelled, let self else { return }
                await self.receiveTmuxPipeOutput(chunk, jobId: jobId, source: pipeSession)
            }
        }
        if deadlineSeconds.isFinite, deadlineSeconds > 0 {
            let clamped = min(deadlineSeconds, DroneLimits.maxAgentDurationSecondsCeiling)
            pipeSession.deadlineTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(clamped))
                guard !Task.isCancelled, let self else { return }
                await self.enforceTmuxPipeDeadline(jobId: jobId)
            }
        }
        pipeSessions[jobId] = pipeSession
        pipeSession.watchPaneExit(pid: panePID) { [weak self] in
            Task { await self?.handleTmuxPipePaneExit(jobId: jobId, source: pipeSession) }
        }
    }

    func closeTmuxPipeSession(
        jobId: String,
        tmuxBackend: any DroneAgentTmuxControlling,
        target: DroneAgentTmuxTarget,
        environment: [String: String]
    ) async {
        guard let pipeSession = pipeSessions.removeValue(forKey: jobId) else { return }
        pipeSession.cancelTasks()
        await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.stopPipePane(target: target, environment: environment) }
        pipeSession.close()
        wakeAgentOutputWaiters(for: jobId)
        wakeAgentExitWaiters(for: jobId, state: nil)
    }

    private func receiveTmuxPipeOutput(_ data: Data, jobId: String, source: DroneAgentTmuxPipeSession) async {
        guard var record = sessions[jobId],
              record.snapshot.state == .running,
              pipeSessions[jobId] === source
        else { return }
        let scrubbed: Data
        if let streaming = record.streamingScrubber {
            scrubbed = data.isEmpty ? Data() : streaming.scrub(data)
        } else if let outputScrubber, !data.isEmpty {
            scrubbed = outputScrubber(data)
        } else {
            scrubbed = data
        }
        let accepted = record.scrollback.append(scrubbed, isFinal: false)
        record.syncSnapshotFromBuffer()
        sessions[jobId] = record
        scheduleAgentIdleFlushIfNeeded(jobId: jobId)
        if !accepted.isEmpty {
            wakeAgentOutputWaiters(for: jobId)
            _ = try? await quotaGate.consumeOutputBytes(accepted.count, for: jobId)
        }
    }

    private func handleTmuxPipePaneExit(jobId: String, source: DroneAgentTmuxPipeSession) async {
        guard let tmuxBackend = tmux,
              let initial = sessions[jobId],
              initial.snapshot.state == .running,
              pipeSessions[jobId] === source
        else { return }
        cancelAgentIdleFlush(for: jobId)
        let (target, env) = (initial.snapshot.tmuxTarget, initial.controlEnvironment)
        let (preserveEsc, maxOutput) = (initial.preserveEscapeSequences, initial.scrollback.maxOutputBytes)
        let pipeReceivedBytes = source.receivedAnyBytes
        pipeSessions.removeValue(forKey: jobId)
        source.cancelTasks()
        await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.stopPipePane(target: target, environment: env) }
        source.close()

        let (pane, fallbackCapture) = await DroneProcessWorkerPool.io.runAsync { () -> (DroneAgentTmuxPaneStatus?, Data?) in
            let p = try? tmuxBackend.paneStatus(target: target, environment: env)
            let cap: Data? = pipeReceivedBytes ? nil : (try? tmuxBackend.captureScrollback(
                target: target, environment: env, preserveEscapeSequences: preserveEsc, outputLimit: maxOutput
            ))
            return (p, cap)
        }
        guard var latest = sessions[jobId], latest.snapshot.state == .running else { return }
        if let fallbackCapture {
            _ = applyCapturedSnapshot(fallbackCapture, to: &latest, isFinal: true)
        } else if let streaming = latest.streamingScrubber {
            let tail = streaming.finish()
            _ = latest.scrollback.append(tail, isFinal: true)
        } else {
            _ = latest.scrollback.append(Data(), isFinal: true)
        }
        latest.snapshot.state = .exited
        latest.snapshot.exitCode = pane?.exitCode
        latest.finishedAt = now()
        latest.quotaReleased = true
        latest.syncSnapshotFromBuffer()
        sessions[jobId] = latest
        wakeAgentOutputWaiters(for: jobId)
        wakeAgentExitWaiters(for: jobId, state: .exited)
        evictOldestFinishedIfNeeded()
        _ = await quotaGate.release(jobId: jobId)
    }

    private func finalizeShortLivedTmuxSession(jobId: String, exitCode: Int32?) async {
        guard let tmuxBackend = tmux, let initial = sessions[jobId], initial.snapshot.state == .running else { return }
        let (target, env) = (initial.snapshot.tmuxTarget, initial.controlEnvironment)
        let (preserveEsc, maxOutput) = (initial.preserveEscapeSequences, initial.scrollback.maxOutputBytes)
        let captured = await DroneProcessWorkerPool.io.runAsync {
            try? tmuxBackend.captureScrollback(target: target, environment: env, preserveEscapeSequences: preserveEsc, outputLimit: maxOutput)
        }
        guard var latest = sessions[jobId], latest.snapshot.state == .running else { return }
        _ = applyCapturedSnapshot(captured, to: &latest, isFinal: true)
        latest.snapshot.state = .exited
        latest.snapshot.exitCode = exitCode
        latest.finishedAt = now()
        latest.quotaReleased = true
        latest.syncSnapshotFromBuffer()
        sessions[jobId] = latest
        wakeAgentOutputWaiters(for: jobId)
        wakeAgentExitWaiters(for: jobId, state: .exited)
        evictOldestFinishedIfNeeded()
        _ = await quotaGate.release(jobId: jobId)
    }

    private func enforceTmuxPipeDeadline(jobId: String) async {
        guard let record = sessions[jobId], record.snapshot.state == .running else { return }
        if now() >= record.snapshot.deadlineAt {
            await finalizeRunningSession(jobId: jobId, terminalState: .timedOut, captureFinalOutput: false)
        }
    }

    // MARK: - Shared Finalization & Legacy Tmux Refresh

    @discardableResult
    func applyCapturedSnapshot(_ rawCapture: Data?, to record: inout SessionRecord, isFinal: Bool) -> Data {
        let delta = rawCapture.map { record.scrollback.extractSnapshotDelta($0) } ?? Data()
        var scrubbed = delta
        if let streaming = record.streamingScrubber {
            scrubbed = delta.isEmpty ? Data() : streaming.scrub(delta)
            if isFinal {
                let tail = streaming.finish()
                if !tail.isEmpty { scrubbed.append(tail) }
            }
        } else if let outputScrubber, !delta.isEmpty {
            scrubbed = outputScrubber(delta)
        }
        return record.scrollback.append(scrubbed, isFinal: isFinal)
    }

    func finalizeRunningSession(jobId: String, terminalState: DroneAgentSessionState, captureFinalOutput: Bool) async {
        guard let tmuxBackend = tmux else {
            await finalizeNativeRunningSession(jobId: jobId, terminalState: terminalState)
            return
        }
        guard let initial = sessions[jobId], initial.snapshot.state == .running else { return }
        cancelAgentIdleFlush(for: jobId)
        let (target, env) = (initial.snapshot.tmuxTarget, initial.controlEnvironment)
        let (preserveEsc, maxOutput) = (initial.preserveEscapeSequences, initial.scrollback.maxOutputBytes)
        let activePipe = pipeSessions.removeValue(forKey: jobId)
        activePipe?.cancelTasks()
        if activePipe != nil {
            await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.stopPipePane(target: target, environment: env) }
            activePipe?.close()
        }
        let needCapture = captureFinalOutput && (activePipe == nil || activePipe?.receivedAnyBytes == false)
        let captured: Data? = needCapture ? await DroneProcessWorkerPool.io.runAsync {
            try? tmuxBackend.captureScrollback(target: target, environment: env, preserveEscapeSequences: preserveEsc, outputLimit: maxOutput)
        } : nil
        var shouldTerminate = false
        if var latest = sessions[jobId], latest.snapshot.state == .running {
            if captured != nil || activePipe == nil {
                _ = applyCapturedSnapshot(captured, to: &latest, isFinal: true)
            } else if let streaming = latest.streamingScrubber {
                let tail = streaming.finish()
                _ = latest.scrollback.append(tail, isFinal: true)
            } else {
                _ = latest.scrollback.append(Data(), isFinal: true)
            }
            latest.snapshot.state = terminalState
            latest.finishedAt = now()
            latest.quotaReleased = true
            latest.syncSnapshotFromBuffer()
            sessions[jobId] = latest
            shouldTerminate = true
            wakeAgentOutputWaiters(for: jobId)
            wakeAgentExitWaiters(for: jobId, state: terminalState)
            evictOldestFinishedIfNeeded()
        }
        if shouldTerminate {
            await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.terminate(target: target, environment: env) }
            _ = await quotaGate.release(jobId: jobId)
        }
    }

    func refreshSession(jobId: String, controllerID: UUID) async throws {
        guard tmux != nil, pipeSessions[jobId] == nil else { return }
        guard try ownedSession(jobId: jobId, controllerID: controllerID).snapshot.state == .running else { return }
        if let inFlight = refreshTasks[jobId] { try await inFlight.value; return }
        let task = Task<Void, any Error> { try await performRefresh(jobId: jobId, controllerID: controllerID) }
        refreshTasks[jobId] = task
        defer { refreshTasks.removeValue(forKey: jobId) }
        try await task.value
    }

    private func performRefresh(jobId: String, controllerID: UUID) async throws {
        guard let tmuxBackend = tmux else { return }
        let initial = try ownedSession(jobId: jobId, controllerID: controllerID)
        guard initial.snapshot.state == .running else { return }
        let (target, env) = (initial.snapshot.tmuxTarget, initial.controlEnvironment)
        let (preserveEsc, maxOutput, deadlineAt) = (
            initial.preserveEscapeSequences, initial.scrollback.maxOutputBytes, initial.snapshot.deadlineAt
        )
        let (status, rawCapture) = try await DroneProcessWorkerPool.io.runAsync { () -> (DroneAgentTmuxPaneStatus, Data?) in
            let pane = try tmuxBackend.paneStatus(target: target, environment: env)
            let data = try? tmuxBackend.captureScrollback(
                target: target, environment: env, preserveEscapeSequences: preserveEsc, outputLimit: maxOutput
            )
            return (pane, data)
        }
        let currentTime = now()
        let isTerminal = !status.isRunning || currentTime >= deadlineAt
        guard var latest = sessions[jobId], latest.snapshot.controllerID == controllerID,
              latest.snapshot.state == .running else { return }
        let accepted = applyCapturedSnapshot(rawCapture, to: &latest, isFinal: isTerminal)
        latest.syncSnapshotFromBuffer()
        let shouldTerminate = isTerminal && status.isRunning
        if isTerminal {
            latest.snapshot.state = status.isRunning ? .timedOut : .exited
            if !status.isRunning { latest.snapshot.exitCode = status.exitCode }
            latest.finishedAt = currentTime
            latest.quotaReleased = true
            sessions[jobId] = latest
            evictOldestFinishedIfNeeded()
        } else {
            sessions[jobId] = latest
        }
        if !accepted.isEmpty { _ = try? await quotaGate.consumeOutputBytes(accepted.count, for: jobId) }
        if shouldTerminate {
            await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.terminate(target: target, environment: env) }
        }
        if isTerminal { _ = await quotaGate.release(jobId: jobId) }
    }
}

/// A one-shot owner-only prompt. Native PTYs receive an anonymous descriptor.
/// A detached tmux server opens the named file in its child and unlinks it before exec.
final class DronePromptInput {
    let descriptor: Int32
    let url: URL
    private let keepName: Bool

    init(_ data: Data, keepName: Bool) throws {
        guard data.count <= DroneLimits.maxCommandTemplateTotalBytes else { throw DroneAgentHarnessError.invalidTemplateVariable("Prompt size") }
        url = FileManager.default.temporaryDirectory.appendingPathComponent("blau-prompt-" + UUID().uuidString)
        self.keepName = keepName
        descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw DroneAgentHarnessError.unsafeConfigurationFile }
        do {
            if !keepName, Darwin.unlink(url.path) != 0 { throw DroneAgentHarnessError.unsafeConfigurationFile }
            try data.withUnsafeBytes { input in
                var offset = 0
                while offset < input.count {
                    let written = Darwin.write(descriptor, input.baseAddress!.advanced(by: offset), input.count - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw DroneAgentHarnessError.unsafeConfigurationFile }
                    offset += written
                }
            }
            guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw DroneAgentHarnessError.unsafeConfigurationFile }
        } catch {
            removeNamedFile()
            throw error
        }
    }

    deinit {
        removeNamedFile()
        if descriptor >= 0 { _ = Darwin.close(descriptor) }
    }

    private func removeNamedFile() {
        guard keepName, descriptor >= 0 else { return }
        var opened = stat()
        var named = stat()
        if fstat(descriptor, &opened) == 0, lstat(url.path, &named) == 0,
           opened.st_dev == named.st_dev, opened.st_ino == named.st_ino { _ = Darwin.unlink(url.path) }
    }

    static func execWithInput(_ arguments: [String]) -> Never {
        guard arguments.count >= 2, arguments[1].hasPrefix("/") else { _exit(64) }
        let path = URL(fileURLWithPath: arguments[0]).standardizedFileURL
        guard path.deletingLastPathComponent().resolvingSymlinksInPath().path == FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path,
              path.lastPathComponent.hasPrefix("blau-prompt-"), UUID(uuidString: String(path.lastPathComponent.dropFirst(12))) != nil
        else { _exit(64) }
        let fd = Darwin.open(path.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFREG,
              info.st_mode & 0o777 == 0o600, info.st_nlink == 1, info.st_size <= DroneLimits.maxCommandTemplateTotalBytes,
              Darwin.unlink(path.path) == 0, dup2(fd, STDIN_FILENO) >= 0 else { _exit(66) }
        if fd != STDIN_FILENO { _ = Darwin.close(fd) }
        var argv = arguments.dropFirst().map { strdup($0) } + [nil]
        _ = execv(arguments[1], &argv)
        _exit(126)
    }
}
#endif
