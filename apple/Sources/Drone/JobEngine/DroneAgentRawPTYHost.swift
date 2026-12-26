#if os(macOS)
import Foundation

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
                try DronePTY(
                    executable: command.executable,
                    arguments: command.arguments,
                    workingDirectory: workingDirectory,
                    argv0: command.executable,
                    environment: launchEnvironment,
                    columns: columns,
                    rows: rows
                )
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

    /// Event-driven wait for new scrubbed output past `afterByteOffset` or session exit.
    /// Parks on a cancellation-safe continuation with zero 100ms polling on native raw-PTY.
    func waitForOutput(
        jobId: String,
        controllerID: UUID,
        afterByteOffset: UInt64
    ) async throws {
        let record = try ownedSession(jobId: jobId, controllerID: controllerID)
        if record.snapshot.cursor.byteOffset > afterByteOffset || record.snapshot.state != .running {
            return
        }
        if usesPollingBackend {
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
        let host = nativeSessions.removeValue(forKey: jobId)
        host?.cancelTasks()
        wakeAgentOutputWaiters(for: jobId)
        wakeAgentExitWaiters(for: jobId, state: nil)
        if let pty = host?.pty {
            await pty.closeAndReap()
        }
    }

    func shutdownNativeSessions() async {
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
        let (target, env) = (initial.snapshot.tmuxTarget, initial.controlEnvironment)
        let (preserveEsc, maxOutput) = (initial.preserveEscapeSequences, initial.scrollback.maxOutputBytes)
        let captured: Data? = captureFinalOutput ? await DroneProcessWorkerPool.io.runAsync {
            try? tmuxBackend.captureScrollback(target: target, environment: env, preserveEscapeSequences: preserveEsc, outputLimit: maxOutput)
        } : nil
        var shouldTerminate = false
        if var latest = sessions[jobId], latest.snapshot.state == .running {
            _ = applyCapturedSnapshot(captured, to: &latest, isFinal: true)
            latest.snapshot.state = terminalState
            latest.finishedAt = now()
            latest.quotaReleased = true
            latest.syncSnapshotFromBuffer()
            sessions[jobId] = latest
            shouldTerminate = true
            evictOldestFinishedIfNeeded()
        }
        if shouldTerminate {
            await DroneProcessWorkerPool.io.runAsync { try? tmuxBackend.terminate(target: target, environment: env) }
            _ = await quotaGate.release(jobId: jobId)
        }
    }

    func refreshSession(jobId: String, controllerID: UUID) async throws {
        guard tmux != nil else { return }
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
#endif
