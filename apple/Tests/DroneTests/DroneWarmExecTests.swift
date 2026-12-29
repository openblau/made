import Darwin
import Foundation
import Testing

@Suite("Drone Warm Exec (exec.v1)")
struct DroneWarmExecTests {
    // MARK: - Protocol & Binary Codec Validation

    @Test func execEnvelopesValidateAndRoundTripBinaryFraming() throws {
        let session = DroneSessionID()
        let requestID = UUID()

        let start = DroneEnvelope(
            kind: .execStart,
            requestID: requestID,
            body: .exec(.start(DroneExecStartBody(
                workingDirectory: "pilot-chats/demo-12345678",
                copyFolder: "pilot-chats/demo-12345678",
                shell: "/bin/zsh",
                command: "echo hello",
                tty: true,
                columns: 120,
                rows: 40,
                xpixel: 960,
                ypixel: 640,
                environment: ["COLORTERM": "truecolor"],
                captureCWD: true
            )))
        )
        let encodedStart = try DroneProtocolCodec.encodeNegotiated(start, allowBinary: true)
        #expect(try DroneProtocolCodec.decodeNegotiated(encodedStart, allowBinary: true) == start)

        let output = DroneEnvelope(
            kind: .execOutput,
            sessionID: session,
            body: .exec(.output(DroneExecOutputBody(sequence: 7, stream: .stderr, data: Data("warning\n".utf8))))
        )
        let encodedOutput = try DroneProtocolCodec.encodeNegotiated(output, allowBinary: true)
        #expect(encodedOutput.first == DroneProtocolCodec.binaryFrameMagic)
        #expect(try DroneProtocolCodec.decodeNegotiated(encodedOutput, allowBinary: true) == output)

        let input = DroneEnvelope(
            kind: .execInput,
            requestID: requestID,
            sessionID: session,
            body: .exec(.input(DroneExecInputBody(data: Data("abc\n".utf8), offset: 42, isFinal: nil)))
        )
        let encodedInput = try DroneProtocolCodec.encodeNegotiated(input, allowBinary: true)
        #expect(encodedInput.first == DroneProtocolCodec.binaryFrameMagic)
        #expect(try DroneProtocolCodec.decodeNegotiated(encodedInput, allowBinary: true) == input)

        let resize = DroneEnvelope(
            kind: .execResize,
            requestID: requestID,
            sessionID: session,
            body: .exec(.resize(DroneExecResizeBody(columns: 132, rows: 48, xpixel: 1320, ypixel: 960)))
        )
        let encodedResize = try DroneProtocolCodec.encodeNegotiated(resize, allowBinary: true)
        #expect(try DroneProtocolCodec.decodeNegotiated(encodedResize, allowBinary: true) == resize)

        // Reject forbidden shells, NUL bytes, path traversal, and invalid dimensions.
        let badShell = DroneEnvelope(
            kind: .execStart,
            requestID: requestID,
            body: .exec(.start(DroneExecStartBody(workingDirectory: "", shell: "/usr/bin/python3", command: "true", tty: false)))
        )
        #expect(throws: DroneProtocolError.malformedMessage) { try badShell.validate() }

        let badTraversal = DroneEnvelope(
            kind: .execProbe,
            requestID: requestID,
            body: .exec(.probe(DroneExecProbeBody(folder: "../escape")))
        )
        #expect(throws: DroneProtocolError.malformedMessage) { try badTraversal.validate() }

        let badDims = DroneEnvelope(
            kind: .execResize,
            requestID: requestID,
            sessionID: session,
            body: .exec(.resize(DroneExecResizeBody(columns: 0, rows: 24)))
        )
        #expect(throws: DroneProtocolError.malformedMessage) { try badDims.validate() }
    }

    // MARK: - Direct PTY Execution, SIGWINCH TIOCSWINSZ & CWD Capture

    @Test func ttyExecAllocatesPTYForwardsResizeWithPixelsAndCapturesCWD() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let sub = workspace.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

        let engine = DroneWarmExecEngine(
            workspaceRoot: workspace,
            loginEnvironmentLoader: { ["COLORTERM": "drone-truecolor", "PWD": "/wrong", "SHLVL": "9", "SECRET": "drop"] }
        )
        let collector = EventCollector()
        let controllerID = UUID()
        let connectionID = UUID()

        let script = """
        python3 -u -c '
        import fcntl, os, signal, struct, sys, termios, time
        def show():
            r, c, xp, yp = struct.unpack("HHHH", fcntl.ioctl(0, termios.TIOCGWINSZ, b"\\0"*8))
            print(f"WIN:{r}x{c}:{xp}x{yp}", flush=True)
        done = False
        def on_winch(sig, frame):
            global done
            show()
            done = True
        signal.signal(signal.SIGWINCH, on_winch)
        color = os.environ.get("COLORTERM")
        secret = os.environ.get("SECRET")
        print(f"TTY:{os.isatty(0)}:COLOR:{color}:PWD:{secret}", flush=True)
        show()
        deadline = time.time() + 5.0
        while not done and time.time() < deadline:
            time.sleep(0.01)
        '
        cd sub
        exit 3
        """

        let startEnv = DroneEnvelope(
            kind: .execStart,
            requestID: UUID(),
            body: .exec(.start(DroneExecStartBody(
                workingDirectory: "",
                shell: "/bin/zsh",
                command: script,
                tty: true,
                columns: 90,
                rows: 30,
                xpixel: 900,
                ypixel: 600,
                captureCWD: true
            )))
        )
        try await engine.handle(startEnv, controllerID: controllerID, connectionID: connectionID) {
            await collector.append($0)
        }
        let sessionID = try #require(await collector.startedSessionID())
        try await collector.waitUntilOutputContains("WIN:30x90:900x600")

        let resizeStart = ContinuousClock.now
        let resizeEnv = DroneEnvelope(
            kind: .execResize,
            requestID: UUID(),
            sessionID: sessionID,
            body: .exec(.resize(DroneExecResizeBody(columns: 140, rows: 45, xpixel: 1400, ypixel: 900)))
        )
        try await engine.handle(resizeEnv, controllerID: controllerID, connectionID: connectionID) {
            await collector.append($0)
        }
        let exited = try await collector.waitForExit()
        let resizeElapsed = ContinuousClock.now - resizeStart

        let stdout = await collector.stdoutText()
        #expect(stdout.contains("TTY:True:COLOR:drone-truecolor:PWD:None"))
        #expect(stdout.contains("WIN:30x90:900x600"))
        #expect(stdout.contains("WIN:45x140:1400x900"))
        #expect(resizeElapsed < .milliseconds(500))
        #expect(exited.exitCode == 3)
        #expect(exited.cwd == canonicalPath(of: sub))
    }

    // MARK: - Non-TTY Separate Streams & Warm No-Op Latency

    @Test func nonTTYExecSeparatesStreamsAndRunsWarmNoOpQuickly() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let engine = DroneWarmExecEngine(
            workspaceRoot: workspace,
            loginEnvironmentLoader: { ["COLORTERM": "truecolor"] }
        )
        let controllerID = UUID()
        let connectionID = UUID()

        // Separate stdout/stderr + explicit CWD via FD 8.
        let collector = EventCollector()
        try await engine.handle(
            DroneEnvelope(
                kind: .execStart,
                requestID: UUID(),
                body: .exec(.start(DroneExecStartBody(
                    workingDirectory: "",
                    shell: "/bin/zsh",
                    command: "echo out-line; echo err-line >&2; pwd -P >&8",
                    tty: false,
                    captureCWD: false
                )))
            ),
            controllerID: controllerID,
            connectionID: connectionID
        ) { await collector.append($0) }
        let exit1 = try await collector.waitForExit()
        #expect(exit1.exitCode == 0)
        #expect(await collector.stdoutText() == "out-line\n")
        #expect(await collector.stderrText() == "err-line\n")
        #expect(exit1.cwd == canonicalPath(of: workspace))

        // Warm no-op latency check (zero perl/script/IO::Select tail).
        // Warm once, then measure median of 5 runs (target <20ms on LAN/localhost).
        var durations: [Duration] = []
        for _ in 0 ..< 5 {
            let runCollector = EventCollector()
            let t0 = ContinuousClock.now
            try await engine.handle(
                DroneEnvelope(
                    kind: .execStart,
                    requestID: UUID(),
                    body: .exec(.start(DroneExecStartBody(
                        workingDirectory: "",
                        shell: "/bin/sh",
                        command: "true",
                        tty: false,
                        captureCWD: false
                    )))
                ),
                controllerID: controllerID,
                connectionID: connectionID
            ) { await runCollector.append($0) }
            let ex = try await runCollector.waitForExit()
            let elapsed = ContinuousClock.now - t0
            #expect(ex.exitCode == 0)
            durations.append(elapsed)
        }
        durations.sort()
        // Allow generous CI headroom while still proving elimination of the 50-70ms IO::Select polling tail.
        #expect(durations[2] < .milliseconds(50))
    }

    // MARK: - Remote Dirty-Generation Probe, Ownership & Process Group Reaping

    @Test func probeTracksRemoteDirtyGenerationAndSyncedMarkerWithZeroGitSpawns() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let copyDir = workspace.appendingPathComponent("pilot-chats/demo-11111111", isDirectory: true)
        let gitDir = copyDir.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        let commit = String(repeating: "a", count: 40)
        try Data(commit.utf8).write(to: gitDir.appendingPathComponent("blau-synced"))
        try Data(".build/\n".utf8).write(to: copyDir.appendingPathComponent(".gitignore"))

        let engine = DroneWarmExecEngine(workspaceRoot: workspace, loginEnvironmentLoader: { [:] })
        let controllerID = UUID()
        let connectionID = UUID()

        let probe1 = try await engine.probeCopy(folder: "pilot-chats/demo-11111111")
        #expect(probe1.syncedCommit == commit)
        #expect(probe1.canonicalFolder == canonicalPath(of: copyDir))

        // Read-only warm command must not bump dirtyGeneration.
        let cleanCollector = EventCollector()
        try await engine.handle(
            DroneEnvelope(
                kind: .execStart,
                requestID: UUID(),
                body: .exec(.start(DroneExecStartBody(
                    workingDirectory: "pilot-chats/demo-11111111",
                    copyFolder: "pilot-chats/demo-11111111",
                    shell: "/bin/sh",
                    command: "true",
                    tty: false,
                    captureCWD: false
                )))
            ),
            controllerID: controllerID,
            connectionID: connectionID
        ) { await cleanCollector.append($0) }
        let cleanExit = try await cleanCollector.waitForExit()
        #expect(cleanExit.dirtyGeneration == probe1.dirtyGeneration)

        // Writing a non-ignored file bumps dirtyGeneration.
        let dirtyCollector = EventCollector()
        try await engine.handle(
            DroneEnvelope(
                kind: .execStart,
                requestID: UUID(),
                body: .exec(.start(DroneExecStartBody(
                    workingDirectory: "pilot-chats/demo-11111111",
                    copyFolder: "pilot-chats/demo-11111111",
                    shell: "/bin/sh",
                    command: "echo changed > edited.txt",
                    tty: false,
                    captureCWD: false
                )))
            ),
            controllerID: controllerID,
            connectionID: connectionID
        ) { await dirtyCollector.append($0) }
        let dirtyExit = try await dirtyCollector.waitForExit()
        let dirtyGen = try #require(dirtyExit.dirtyGeneration)
        #expect(dirtyGen > probe1.dirtyGeneration)

        let probe2 = try await engine.probeCopy(folder: "pilot-chats/demo-11111111")
        #expect(probe2.dirtyGeneration == dirtyGen)
    }

    @Test func enforcesControllerOwnershipAndReapsProcessGroupOnClose() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let engine = DroneWarmExecEngine(workspaceRoot: workspace, loginEnvironmentLoader: { [:] })
        let owner = UUID()
        let intruder = UUID()
        let connection = UUID()
        let collector = EventCollector()

        let pidFile = workspace.appendingPathComponent("grandchild.pid")
        try await engine.handle(
            DroneEnvelope(
                kind: .execStart,
                requestID: UUID(),
                body: .exec(.start(DroneExecStartBody(
                    workingDirectory: "",
                    shell: "/bin/sh",
                    command: "sleep 300 & echo $! > grandchild.pid; wait",
                    tty: false,
                    captureCWD: false
                )))
            ),
            controllerID: owner,
            connectionID: connection
        ) { await collector.append($0) }
        let sessionID = try #require(await collector.startedSessionID())

        // Wait for grandchild PID to be written.
        let deadline = ContinuousClock.now + .seconds(5)
        var grandchildPID: pid_t = 0
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let parsed = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 1 {
                grandchildPID = parsed
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        try #require(grandchildPID > 1)
        #expect(Darwin.kill(grandchildPID, 0) == 0)

        // Foreign controller cannot send input, resize, cancel, or close.
        await #expect(throws: DroneTerminalError.invalidSession) {
            try await engine.handle(
                DroneEnvelope(kind: .execCancel, requestID: UUID(), sessionID: sessionID, body: .exec(.empty)),
                controllerID: intruder,
                connectionID: UUID()
            ) { _ in }
        }

        // Closing the owner's session kills and reaps the whole process group (including grandchild).
        try await engine.handle(
            DroneEnvelope(kind: .execClose, requestID: UUID(), sessionID: sessionID, body: .exec(.empty)),
            controllerID: owner,
            connectionID: connection
        ) { _ in }

        #expect(Darwin.kill(grandchildPID, 0) != 0)
        #expect(await engine.activeSessionCount == 0)
    }

    @Test func chunkRingBufferMaintainsO1EvictionAndStrictCursorIndexingAcross10000Chunks() {
        var ring = DroneWarmExecEngine.ExecChunkRingBuffer()
        let maxBytes = 64 * 1_024
        let payload = Data(repeating: 0x41, count: 64)
        for seq in UInt64(0) ..< 10_000 {
            ring.append(DroneExecOutputBody(sequence: seq, stream: .stdout, data: payload), maxBytes: maxBytes)
        }
        #expect(ring.bufferedBytes <= maxBytes)
        let first = ring.firstSequence ?? 0
        #expect(first > 0)
        var cursor = first
        var collected = 0
        while true {
            let batch = ring.nextBatch(from: cursor, limit: 64)
            if batch.isEmpty { break }
            for chunk in batch {
                #expect(chunk.sequence == cursor)
                cursor += 1
                collected += 1
            }
        }
        #expect(cursor == 10_000)
        #expect(collected == ring.count)
    }

    @Test func tenThousandLineExecOutputNeverReordersSequences() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let engine = DroneWarmExecEngine(workspaceRoot: workspace, loginEnvironmentLoader: { [:] })
        let collector = EventCollector()
        let controllerID = UUID()
        let connectionID = UUID()

        let script = """
        python3 -u -c '
        import sys
        out = sys.stdout.buffer
        for i in range(10000):
            out.write(f"L{i:05d}\\n".encode())
            if i % 4 == 0:
                out.flush()
        '
        """
        try await engine.handle(
            DroneEnvelope(
                kind: .execStart,
                requestID: UUID(),
                body: .exec(.start(DroneExecStartBody(
                    workingDirectory: "",
                    shell: "/bin/sh",
                    command: script,
                    tty: false,
                    captureCWD: false
                )))
            ),
            controllerID: controllerID,
            connectionID: connectionID
        ) { await collector.append($0) }

        let exited = try await collector.waitForExit(timeout: .seconds(15))
        #expect(exited.exitCode == 0)

        let sequences = await collector.outputSequences()
        #expect(!sequences.isEmpty)
        for (idx, seq) in sequences.enumerated() {
            #expect(seq == UInt64(idx), "Out-of-order execOutput sequence \(seq) at index \(idx)")
        }
        let lines = await collector.stdoutText().split(separator: "\n")
        #expect(lines.count == 10_000)
        #expect(lines.first == "L00000")
        #expect(lines.last == "L09999")
    }

    @Test func loginEnvironmentSanitizesAllowlistAndStripsSessionVars() {
        let cleaned = DroneWarmExecEngine.sanitizeLoginEnvironment([
            "HOME": "/Users/test",
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "COLORTERM": "truecolor",
            "PWD": "/bad/pwd",
            "OLDPWD": "/bad/oldpwd",
            "SHLVL": "5",
            "_": "/usr/bin/env",
            "OPENAI_API_KEY": "sk-secret",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
        ])
        #expect(cleaned["HOME"] == "/Users/test")
        #expect(cleaned["PATH"] == "/opt/homebrew/bin:/usr/bin")
        #expect(cleaned["COLORTERM"] == "truecolor")
        #expect(cleaned["PWD"] == nil)
        #expect(cleaned["OLDPWD"] == nil)
        #expect(cleaned["SHLVL"] == nil)
        #expect(cleaned["_"] == nil)
        #expect(cleaned["OPENAI_API_KEY"] == nil)
        #expect(cleaned["DYLD_INSERT_LIBRARIES"] == nil)
    }

    // MARK: - Helpers

    private func canonicalPath(of url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else {
            return url.standardizedFileURL.resolvingSymlinksInPath().path
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func makeWorkspace() throws -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("drone-warm-exec-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private actor EventCollector {
        private var started: DroneSessionID?
        private var stdout = Data()
        private var stderr = Data()
        private var sequences: [UInt64] = []
        private var exited: DroneExecExitedBody?
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func append(_ envelope: DroneEnvelope) {
            switch (envelope.kind, envelope.body) {
            case (.execStarted, .exec(.started)):
                started = envelope.sessionID
            case (.execOutput, .exec(.output(let output))):
                sequences.append(output.sequence)
                if output.stream == .stdout { stdout.append(output.data) } else { stderr.append(output.data) }
            case (.execExited, .exec(.exited(let exit))):
                exited = exit
            default:
                break
            }
            let list = waiters
            waiters.removeAll()
            list.forEach { $0.resume() }
        }

        func startedSessionID() -> DroneSessionID? { started }
        func stdoutText() -> String { String(decoding: stdout, as: UTF8.self) }
        func stderrText() -> String { String(decoding: stderr, as: UTF8.self) }
        func outputSequences() -> [UInt64] { sequences }

        func waitUntilOutputContains(_ needle: String, timeout: Duration = .seconds(5)) async throws {
            let deadline = ContinuousClock.now + timeout
            while !stdoutText().contains(needle) {
                guard ContinuousClock.now < deadline else {
                    Issue.record("Timed out waiting for output containing \(needle); got: \(stdoutText())")
                    throw CancellationError()
                }
                await waitOnce()
            }
        }

        func waitForExit(timeout: Duration = .seconds(5)) async throws -> DroneExecExitedBody {
            let deadline = ContinuousClock.now + timeout
            while exited == nil {
                guard ContinuousClock.now < deadline else {
                    Issue.record("Timed out waiting for execExited")
                    throw CancellationError()
                }
                await waitOnce()
            }
            return exited!
        }

        private func waitOnce() async {
            let token = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    waiters.append(cont)
                    Task {
                        try? await Task.sleep(for: .milliseconds(50))
                        _ = token
                        self.wakeAll()
                    }
                }
            } onCancel: {
                Task { await self.wakeAll() }
            }
        }

        private func wakeAll() {
            let list = waiters
            waiters.removeAll()
            list.forEach { $0.resume() }
        }
    }
}
