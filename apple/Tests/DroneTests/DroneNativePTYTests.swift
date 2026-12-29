import Darwin
import Foundation
import Synchronization
import Testing

@Suite("DRONE-REX-09: Native Raw-PTY Multiplexer, VT Tracker & Event-Driven Agent Host")
struct DroneNativePTYTests {
    // MARK: - AC 1 & AC 2: Tmux-less Boot, terminal.v2 Negotiation & Hardened Legacy Tmux

    @Test("DroneProtocol advertises terminal.v2 while maintaining terminal.v1 backward compatibility")
    func protocolAdvertisesTerminalV2AndPreservesV1() throws {
        #expect(DroneProtocol.supportedCapabilities.contains(DroneProtocol.terminalV2Capability))
        #expect(DroneProtocol.supportedCapabilities.contains(DroneProtocol.terminalV1Capability))

        let v2Response = try DroneHello(capabilities: ["terminal.v1", "terminal.v2", "tools.v1"]).response()
        #expect(v2Response.capabilities.contains("terminal.v2"))
        #expect(v2Response.capabilities.contains("terminal.v1"))

        let v1OnlyResponse = try DroneHello(capabilities: ["terminal.v1"]).response()
        #expect(v1OnlyResponse.capabilities == ["terminal.v1"])
    }

    @Test("DroneTerminalEngine starts and runs live interactive shell with nil tmuxExecutable; legacyTmux throws tmuxUnavailable when absent")
    func tmuxLessBootAndOptInLegacyTmuxError() async throws {
        let root = try makeTempDir(prefix: "rex09-boot")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let workspaceID = UUID()

        // Explicit legacyTmux without tmux MUST throw .tmuxUnavailable.
        #expect(throws: DroneTerminalError.tmuxUnavailable) {
            _ = try DroneTerminalEngine(
                workspaces: [workspaceID: workspace],
                stateDirectory: root.appendingPathComponent("legacy-state", isDirectory: true),
                backendMode: .legacyTmux,
                tmuxExecutable: nil
            )
        }

        // Verify hardened legacy tmux flags.
        let tmuxArgs = DroneTmux.createSubcommandArguments(
            sessionName: "s1",
            directory: workspace.path,
            columns: 90,
            rows: 30
        ).joined(separator: " ")
        #expect(tmuxArgs.contains("escape-time 0"))
        #expect(tmuxArgs.contains("allow-passthrough on"))
        #expect(tmuxArgs.contains("extended-keys on"))
        #expect(tmuxArgs.contains("focus-events on"))
        #expect(tmuxArgs.contains("terminal-features *:hyperlinks"))
        let tmuxHelper = DroneTmux(executable: "/usr/bin/true", socketName: "sock")
        #expect(Array(tmuxHelper.baseArguments.prefix(2)) == ["-f", "/dev/null"])

        // Default rawPTY mode succeeds with tmuxExecutable: nil and runs a real shell.
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("raw-state", isDirectory: true),
            backendMode: .rawPTY,
            tmuxExecutable: nil
        )
        let pairingID = UUID()
        let connectionID = UUID()
        let created = try await engine.create(
            DroneCreateBody(workspaceID: workspaceID, environment: ["HOME": root.path], columns: 88, rows: 26),
            pairingID: pairingID,
            idempotencyKey: "rex09-tmuxless-create-01"
        )
        defer { Task { await engine.shutdown() } }
        _ = try await engine.attach(created.sessionID, pairingID: pairingID, connectionID: connectionID, after: .zero)
        try await engine.input(
            Data("printf '%s-%s\\n' rawpty unicode-✓\n".utf8),
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        let received = try await readUntil(
            containing: "rawpty-unicode-✓",
            engine: engine,
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        #expect(received.contains("rawpty-unicode-✓"))

        let cwd = try await engine.workingDirectory(created.sessionID, pairingID: pairingID)
        #expect(
            URL(fileURLWithPath: cwd.path).standardizedFileURL.path
                == workspace.resolvingSymlinksInPath().standardizedFileURL.path
        )
        let act = try await engine.activity(created.sessionID, pairingID: pairingID)
        #expect(act.shellPID > 1)
        try await engine.close(created.sessionID, pairingID: pairingID, connectionID: connectionID)
        await engine.shutdown()
    }

    // MARK: - AC 3 & AC 4: Coalesced Throughput, Non-Blocking Write Queue & Token Bucket

    @Test("DronePTY coalesces multi-megabyte burst in strict order and never blocks on full write queue")
    func coalescedReadThroughputAndNonBlockingWrites() async throws {
        // 1. Sustained 4 MiB ordered burst through streaming DronePTY.
        let pty = try DronePTY(
            executable: "/bin/sh",
            arguments: ["-c", "dd if=/dev/zero bs=65536 count=64 2>/dev/null | tr '\\0' 'Z'"],
            environment: ["PATH": "/usr/bin:/bin"],
            columns: 80,
            rows: 24
        )
        defer { pty.close() }
        var totalBytes = 0
        var chunks = 0
        var allZ = true
        for await chunk in pty.outputStream {
            totalBytes += chunk.count
            chunks += 1
            if chunk.contains(where: { $0 != 0x5A }) { allZ = false }
            pty.didConsumeOutput(bytes: chunk.count)
        }
        let code = await pty.waitForExit()
        #expect(totalBytes == 64 * 65_536)
        #expect(allZ)
        #expect(chunks < totalBytes / 1_024)
        #expect(code == 0)

        // 2. Non-blocking write queue rejects overflow instantaneously (<100ms) instead of 2s poll().
        let sleeper = try DronePTY(
            executable: "/bin/sh",
            arguments: ["-c", "stty raw -echo; printf READY; exec /bin/sleep 30"],
            environment: ["PATH": "/usr/bin:/bin"],
            columns: 80,
            rows: 24,
            maxQueuedWriteBytes: 64 * 1_024
        )
        defer { sleeper.close() }
        for await chunk in sleeper.outputStream {
            sleeper.didConsumeOutput(bytes: chunk.count)
            if String(decoding: chunk, as: UTF8.self).contains("READY") { break }
        }
        _ = Darwin.kill(-sleeper.childPID, SIGSTOP)
        defer { _ = Darwin.kill(-sleeper.childPID, SIGCONT) }

        let clock = ContinuousClock()
        var hitLimit = false
        let block = Data(repeating: 0x41, count: 32 * 1_024)
        let writeElapsed = clock.measure {
            for _ in 0 ..< 16 {
                do {
                    try sleeper.write(block)
                } catch DroneTerminalError.resourceLimit {
                    hitLimit = true
                    break
                } catch {
                    break
                }
            }
        }
        #expect(hitLimit)
        #expect(writeElapsed < .milliseconds(100))
        await sleeper.closeAndReap()
    }

    @Test("Burst-tolerant token bucket allows bursts up to capacity then caps sustained floods")
    func inputTokenBucketAllowsBurstAndCapsFlood() {
        let start = ContinuousClock.now
        var bucket = DroneInputTokenBucket(ratePerSecond: 100, burstCapacity: 150, now: start)
        for _ in 0 ..< 150 {
            let allowed = bucket.consume(now: start)
            #expect(allowed)
        }
        let burstBlocked = bucket.consume(now: start)
        #expect(!burstBlocked)
        // After 50ms, 5 tokens refill cleanly.
        let later = start + .milliseconds(50)
        for _ in 0 ..< 5 {
            let refilled = bucket.consume(now: later)
            #expect(refilled)
        }
        let afterRefillBlocked = bucket.consume(now: later)
        #expect(!afterRefillBlocked)
    }

    // MARK: - AC 5: Detached 8 MiB Scrollback, Slow-Reader Recovery & Idle Compaction

    @Test("Detached sessions retain full 8 MiB ring past 256 reads, healthy attach clears slow-reader backpressure, and 50 dormant sessions compact cleanly")
    func detachedScrollbackSlowReaderRecoveryAndIdleCompaction() async throws {
        let root = try makeTempDir(prefix: "rex09-scrollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let workspaceID = UUID()
        let pairingID = UUID()

        var config = DroneTerminalConfiguration()
        config.maximumLiveSessions = 64
        config.idleCompactionDelay = 0.05
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("state", isDirectory: true),
            backendMode: .rawPTY,
            tmuxExecutable: nil,
            configuration: config
        )

        // 1. Detached session accumulates > 300 small chunks without backpressure, then wraps cleanly at 8 MiB.
        let detachedSession = try await engine.createSimulatedSession(workspaceID: workspaceID, pairingID: pairingID)
        for index in 0 ..< 400 {
            try await engine.ingestPreBufferOutput(
                Data("detached-record-\(index)\n".utf8),
                sessionID: detachedSession.sessionID,
                pairingID: pairingID
            )
        }
        let afterDetached = try await engine.snapshot(detachedSession.sessionID, pairingID: pairingID)
        #expect(!afterDetached.isBackpressured)
        #expect(afterDetached.cursor.sequence == 400)

        // 2. Slow attached client hits backpressure after >256 unacked chunks;
        // detaching and attaching a healthy client clears backpressure immediately.
        let slowConn = UUID()
        _ = try await engine.attach(detachedSession.sessionID, pairingID: pairingID, connectionID: slowConn, after: afterDetached.cursor)
        for index in 0 ..< 270 {
            try await engine.ingestPreBufferOutput(
                Data("slow-chunk-\(index)\n".utf8),
                sessionID: detachedSession.sessionID,
                pairingID: pairingID
            )
        }
        let stalledSnap = try await engine.snapshot(detachedSession.sessionID, pairingID: pairingID)
        #expect(stalledSnap.isBackpressured)

        try await engine.detach(detachedSession.sessionID, pairingID: pairingID, connectionID: slowConn)
        let clearedAfterDetach = try await engine.snapshot(detachedSession.sessionID, pairingID: pairingID)
        #expect(!clearedAfterDetach.isBackpressured)

        let healthyConn = UUID()
        let healthySnap = try await engine.attach(
            detachedSession.sessionID,
            pairingID: pairingID,
            connectionID: healthyConn,
            after: afterDetached.cursor
        )
        #expect(!healthySnap.isBackpressured)
        try await engine.close(detachedSession.sessionID, pairingID: pairingID, connectionID: healthyConn)

        // 3. 50 dormant sessions compact VT grids & ring storage with significant memory savings.
        var sessionIDs: [DroneSessionID] = []
        var totalBeforeBytes = 0
        for idx in 0 ..< 50 {
            let snap = try await engine.createSimulatedSession(
                workspaceID: workspaceID,
                pairingID: pairingID,
                columns: 120,
                rows: 40
            )
            sessionIDs.append(snap.sessionID)
            try await engine.ingestPreBufferOutput(
                Data("dormant-session-\(idx) ready\r\n".utf8),
                sessionID: snap.sessionID,
                pairingID: pairingID
            )
            let before = try await engine.sessionCompactionState(snap.sessionID, pairingID: pairingID)
            totalBeforeBytes += before.vtBackingBytes
        }
        await engine.compactIdleSessions()
        var totalAfterBytes = 0
        for sid in sessionIDs {
            let after = try await engine.sessionCompactionState(sid, pairingID: pairingID)
            #expect(after.vtCompacted)
            totalAfterBytes += after.vtBackingBytes
        }
        #expect(totalBeforeBytes > totalAfterBytes * 14, "Expected >=14x idle compaction: before=\(totalBeforeBytes) after=\(totalAfterBytes)")
        await engine.shutdown()
    }

    // MARK: - VT Screen/Mode Tracker & Bounded Query-Response Queue

    @Test("Capture respects primary scrollback, VT styling, alternate screens and soft wraps")
    func captureScrollback() {
        var screen = DroneVTScreenTracker(columns: 8, rows: 2)
        screen.feed(Data("\u{1B}[31mfirst\u{1B}[0m\r\nsecond\r\nthird".utf8))
        #expect(screen.visiblePlainText() == "second\nthird")
        #expect(screen.captureText(trim: true, unwrap: false, limit: 3, styled: false) == "first\nsecond\nthird")
        #expect(screen.captureText(trim: true, unwrap: false, limit: 3, styled: true).contains("[0;31mfirst"))
        screen.feed(Data("\u{1B}[?1049hother".utf8))
        #expect(screen.captureText(trim: true, unwrap: false, limit: 3, styled: false) == "other")
        screen.feed(Data("\u{1B}[?1049l".utf8))
        screen.compactForIdle()
        #expect(screen.captureText(trim: true, unwrap: false, limit: 3, styled: false) == "first\nsecond\nthird")
        screen.feed(Data("\u{1B}cabcdefghijklmnopq".utf8))
        #expect(screen.captureText(trim: true, unwrap: true, limit: 2, styled: false) == "abcdefghijklmnopq")
        screen.feed(Data("\u{1B}[3J".utf8))
        #expect(screen.captureText(trim: true, unwrap: false, limit: 3, styled: false).isEmpty)
    }

    @Test("DroneVTScreenTracker tracks Unicode, SGR truecolor, alt-screen, DEC modes, Kitty flags, resize, bounded DA1 floods, and idle compaction")
    func vtScreenTrackerModesResyncAndFloodBounds() {
        var vt = DroneVTScreenTracker(columns: 40, rows: 10)
        // Primary screen content + title + OSC 7 CWD.
        vt.feed(Data("\u{1B}]0;build-pane\u{07}\u{1B}]7;file://localhost/tmp/project\u{07}".utf8))
        vt.feed(Data("\u{1B}[1;38;2;255;128;0mHello 世界 🚀\u{1B}[0m\r\nLine2".utf8))
        #expect(vt.modes.windowTitle == "build-pane")
        #expect(vt.modes.workingDirectoryHint == "/tmp/project")
        let primaryText = vt.visiblePlainText()
        #expect(primaryText.contains("Hello 世界 🚀"))
        #expect(primaryText.contains("Line2"))

        // Enter alt-screen + DEC modes + Kitty keyboard protocol.
        vt.feed(Data("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?2004h\u{1B}[?1004h\u{1B}[?1002h\u{1B}[?1006h\u{1B}[>5u".utf8))
        vt.feed(Data("\u{1B}[2;5H\u{1B}[48;5;21mALT-TUI\u{1B}[0m".utf8))
        #expect(vt.modes.alternateScreen)
        #expect(!vt.modes.cursorVisible)
        #expect(vt.modes.bracketedPaste)
        #expect(vt.modes.focusEvents)
        #expect(vt.modes.mouseTracking == .buttonEvent)
        #expect(vt.modes.mouseSGR)
        #expect(vt.modes.kittyKeyboardFlags == 5)
        let altText = vt.visiblePlainText()
        #expect(altText.contains("ALT-TUI"))

        // Resync snapshot round-trips into a fresh tracker with identical state & visible text.
        let snapshot = vt.renderResyncSnapshot()
        var restored = DroneVTScreenTracker(columns: 40, rows: 10)
        restored.feed(snapshot)
        #expect(restored.modes.alternateScreen == vt.modes.alternateScreen)
        #expect(restored.modes.cursorVisible == vt.modes.cursorVisible)
        #expect(restored.modes.bracketedPaste == vt.modes.bracketedPaste)
        #expect(restored.modes.focusEvents == vt.modes.focusEvents)
        #expect(restored.modes.mouseTracking == vt.modes.mouseTracking)
        #expect(restored.modes.mouseSGR == vt.modes.mouseSGR)
        #expect(restored.modes.kittyKeyboardFlags == vt.modes.kittyKeyboardFlags)
        #expect(restored.cursorRow == vt.cursorRow && restored.cursorColumn == vt.cursorColumn)
        let restoredText = restored.visiblePlainText()
        #expect(restoredText == altText)

        // Exit alt-screen restores primary content cleanly.
        vt.feed(Data("\u{1B}[<1u\u{1B}[?1049l\u{1B}[?25h".utf8))
        #expect(!vt.modes.alternateScreen)
        #expect(vt.modes.cursorVisible)
        #expect(vt.modes.kittyKeyboardFlags == 0)
        let exitedAltText = vt.visiblePlainText()
        #expect(exitedAltText.contains("Hello 世界 🚀"))

        // Bounded query-response queue resists 1,000x unread DA1 flood without growing memory.
        let flood = Data(String(repeating: "\u{1B}[c", count: 1_000).utf8)
        vt.feed(flood, collectQueryResponses: true)
        #expect(vt.pendingQueryResponseCount <= DroneVTScreenTracker.maxPendingQueryResponses)
        #expect(vt.droppedQueryResponses == 1_000 - vt.pendingQueryResponseCount)
        let drained = vt.drainQueryResponses()
        #expect(!drained.isEmpty && vt.pendingQueryResponseCount == 0)

        // Resize & idle compaction preserve visible content upon rehydration.
        vt.resize(columns: 80, rows: 24)
        let bytesBefore = vt.estimatedBackingBytes
        vt.compactForIdle()
        #expect(vt.isCompacted)
        #expect(vt.estimatedBackingBytes < bytesBefore / 10)
        let rehydratedText = vt.visiblePlainText()
        #expect(rehydratedText.contains("Hello 世界 🚀"))
        #expect(!vt.isCompacted)
    }

    // MARK: - AC 7: DronePTYOutputTap Pre-Buffer Seam + Cursor Contiguity

    @Test("DronePTYOutputTap composes secret scrubbing and OSC 7501/7577 hooks pre-buffer with contiguous DroneTerminalCursor offsets")
    func outputTapComposesScrubbingAndOSCExtractionWithContiguousCursors() async throws {
        let root = try makeTempDir(prefix: "rex09-tap")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let workspaceID = UUID()
        let pairingID = UUID()
        let connID = UUID()

        let secret = "sk-rex09-tap-secret-abcdef123456"
        let scrubberRegistry = DroneActiveSecretScrubberRegistry()
        scrubberRegistry.register(DroneSecretScrubber(secretValues: [secret]), for: "job-tap")
        let oscRecorder = TestOSCTap()

        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("state", isDirectory: true),
            backendMode: .rawPTY,
            tmuxExecutable: nil,
            outputTransformFactory: { _ in ScrubberTransformAdapter(streaming: scrubberRegistry.makeStreamingSession()) },
            outputTapFactory: { _ in oscRecorder }
        )

        let created = try await engine.createSimulatedSession(workspaceID: workspaceID, pairingID: pairingID)
        _ = try await engine.attach(created.sessionID, pairingID: pairingID, connectionID: connID, after: .zero)

        try await engine.ingestPreBufferOutput(
            Data(
                "ok-line-1\n\u{1B}]7577;notify=build-done\u{07}ok-mid\nleak=\(secret)\n"
                    .appending("\u{1B}]7577;notify=\(secret)\u{07}\nok-line-2\n").utf8
            ),
            sessionID: created.sessionID,
            pairingID: pairingID
        )
        let page = try await engine.readOutput(created.sessionID, pairingID: pairingID, connectionID: connID, maximumChunks: 32)

        var expectedCursor = DroneTerminalCursor.zero
        var combined = Data()
        for chunk in page.chunks {
            #expect(chunk.sequence == expectedCursor.sequence)
            #expect(chunk.offset == expectedCursor.offset)
            expectedCursor = DroneTerminalCursor(output: chunk)
            try await engine.acknowledge(expectedCursor, sessionID: created.sessionID, pairingID: pairingID, connectionID: connID)
            combined.append(chunk.data)
        }
        let text = String(decoding: combined, as: UTF8.self)
        #expect(text.contains("ok-line-1\n"))
        #expect(text.contains("ok-mid\n"))
        #expect(text.contains("ok-line-2\n"))
        #expect(!text.contains(secret))
        #expect(!text.contains("7577;notify=build-done"))
        // Safe OSC 7577 reached downstream tap; secret-bearing OSC 7577 was stripped fail-closed first.
        #expect(oscRecorder.captured == ["notify=build-done"])
        await engine.shutdown()
    }

    // MARK: - AC 6: Event-Driven Native Raw-PTY Agent Host (Zero 100ms/150ms Polling)

    @Test("DroneAgentSessionManager runs natively on raw-PTY with event-driven waitForOutput, kqueue NOTE_EXIT waitForExit, and secret scrubbing")
    func nativeRawPTYAgentSessionIsEventDrivenAndScrubsSecrets() async throws {
        let root = try makeTempDir(prefix: "rex09-agent")
        defer { try? FileManager.default.removeItem(at: root) }
        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let secret = "sk-agent-native-pty-secret-778899"
        let scriptURL = binDir.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        printf 'AGENT_NATIVE_LINE_1\\n'
        printf 'LEAK_SECRET=%s\\n' "$ANTHROPIC_API_KEY"
        printf 'AGENT_NATIVE_LINE_2\\n'
        exit 7
        """
        try Data(script.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let scrubberRegistry = DroneActiveSecretScrubberRegistry()
        scrubberRegistry.register(DroneSecretScrubber(secretValues: [secret]), for: "native-agent-1")

        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let quotaGate = try DroneAgentQuotaGate()
        // Notice: `tmux: nil` -> native event-driven raw-PTY host with zero tmux dependency!
        let manager = try DroneAgentSessionManager(
            registry: registry,
            quotaGate: quotaGate,
            scrubberRegistry: scrubberRegistry
        )
        #expect(!manager.usesPollingBackend)

        let controllerID = UUID()
        let grant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: nil)
        let request = DroneAgentLaunchRequest(
            jobId: "native-agent-1",
            workspaceId: "ws-native",
            workingDirectory: workDir,
            harnessName: DroneKnownHarness.claudeCode.rawValue,
            templateVariables: ["prompt": "go"],
            environmentReferences: ["ANTHROPIC_API_KEY": "secret-ref"]
        )
        let launched = try await manager.launch(
            request,
            grant: grant,
            resolvedSecrets: ["ANTHROPIC_API_KEY": secret]
        )
        #expect(launched.state == .running)

        // Wait purely event-driven via `waitForExit` (kqueue NOTE_EXIT) + drain via `waitForOutput`.
        let clock = ContinuousClock()
        let exitState = await manager.waitForExit(jobId: "native-agent-1", controllerID: controllerID)
        #expect(exitState == .exited)

        var offset: UInt64 = 0
        var accumulated = Data()
        var finalSeen = false
        let drainTime = try await clock.measure {
            while !finalSeen {
                let page = try await manager.refreshAndReadScrollback(
                    jobId: "native-agent-1",
                    controllerID: controllerID,
                    grant: grant,
                    afterByteOffset: offset
                )
                accumulated.append(page.chunk.data)
                offset = page.chunk.nextByteOffset
                finalSeen = page.chunk.isFinal
                if !finalSeen && !page.chunk.hasMore {
                    try await manager.waitForOutput(jobId: "native-agent-1", controllerID: controllerID, afterByteOffset: offset)
                }
            }
        }
        #expect(drainTime < .seconds(2))

        let outputText = String(decoding: accumulated, as: UTF8.self)
        #expect(outputText.contains("AGENT_NATIVE_LINE_1"))
        #expect(outputText.contains("AGENT_NATIVE_LINE_2"))
        #expect(!outputText.contains(secret))
        #expect(!outputText.contains("LEAK_SECRET"))

        let finalSnap = try await manager.snapshot(jobId: "native-agent-1", controllerID: controllerID)
        #expect(finalSnap.state == .exited)
        #expect(finalSnap.exitCode == 7)
        #expect(await quotaGate.usageSnapshot().activeJobCount == 0)

        try await manager.close(jobId: "native-agent-1", controllerID: controllerID)
        await manager.shutdownNativeSessions()
    }

    // MARK: - AC 8: Parallel Process-Group Reaping & Debounced Atomic 0600 Persistence

    @Test("Parallel multi-session shutdown reaps SIGHUP-ignoring grandchildren in <=1.5s and preserves 0600 atomic terminals.json")
    func parallelReapingAndDebouncedAtomicPersistence() async throws {
        let root = try makeTempDir(prefix: "rex09-reap")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let workspaceID = UUID()
        let pairingID = UUID()

        var config = DroneTerminalConfiguration()
        config.persistenceDebounceInterval = 0.2
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: stateDir,
            backendMode: .rawPTY,
            tmuxExecutable: nil,
            configuration: config
        )

        var pidFiles: [URL] = []
        let body = DroneCreateBody(workspaceID: workspaceID, environment: ["HOME": root.path], columns: 80, rows: 24)
        for index in 0 ..< 3 {
            let snap = try await engine.create(body, pairingID: pairingID, idempotencyKey: "rex09-reap-key-000\(index)")
            let conn = UUID()
            _ = try await engine.attach(snap.sessionID, pairingID: pairingID, connectionID: conn, after: .zero)
            let pidFile = root.appendingPathComponent("grandchild-\(index).pid")
            pidFiles.append(pidFile)
            let cmd = "sh -c 'trap \"\" HUP; echo $$ > \"\(pidFile.path)\"; exec /bin/sleep 60' &\n"
            try await engine.input(Data(cmd.utf8), sessionID: snap.sessionID, pairingID: pairingID, connectionID: conn)
        }

        let waitDeadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < waitDeadline {
            let ready = pidFiles.allSatisfy { url in
                guard let text = try? String(contentsOf: url, encoding: .utf8),
                      let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                      pid > 1
                else { return false }
                return Darwin.kill(pid, 0) == 0
            }
            if ready { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let pids: [pid_t] = pidFiles.compactMap { url in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        #expect(pids.count == 3)

        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await engine.shutdown()
        }
        #expect(elapsed < .milliseconds(1_500))
        for pid in pids {
            let alive = Darwin.kill(pid, 0) == 0 || errno != ESRCH
            #expect(!alive, "Grandchild \(pid) survived parallel shutdown")
        }

        // Verify 0700 state directory and 0600 terminals.json permissions.
        var dirStat = stat()
        #expect(lstat(stateDir.path, &dirStat) == 0 && (dirStat.st_mode & 0o777) == 0o700)
        let catalogURL = stateDir.appendingPathComponent("terminals.json")
        var fileStat = stat()
        #expect(lstat(catalogURL.path, &fileStat) == 0 && (fileStat.st_mode & 0o777) == 0o600)
    }

    @Test("DronePTY 10 ms leading-edge coalescing echoes immediately after idle and coalesces bursts to >=32 KiB chunks")
    func ptyLeadingEdgeCoalescingEchoAndBurst() async throws {
        let workDir = try makeTempDir(prefix: "pty-coalesce")
        defer { try? FileManager.default.removeItem(at: workDir) }

        // 1. Burst test: 1 MiB output coalesces cleanly into large chunks (>= 32 KiB max, <= 64 chunks vs ~1024 raw PTY reads).
        let burst = try DronePTY(
            executable: "/usr/bin/python3",
            arguments: ["-u", "-c", "import sys; sys.stdout.buffer.write(b'B' * (256 * 4096)); sys.stdout.buffer.flush()"],
            workingDirectory: workDir.path,
            environment: ["TERM": "xterm-256color"],
            columns: 80,
            rows: 24
        )
        var burstBytes = 0
        var burstChunks = 0
        var maxChunkSize = 0
        for await chunk in burst.outputStream {
            burstBytes += chunk.count
            burstChunks += 1
            if chunk.count > maxChunkSize { maxChunkSize = chunk.count }
            burst.didConsumeOutput(bytes: chunk.count)
        }
        #expect(burstBytes == 256 * 4_096)
        #expect(maxChunkSize >= 32 * 1_024, "Expected coalesced burst chunk >= 32 KiB, got \(maxChunkSize)")
        #expect(burstChunks <= 64, "Expected <= 64 chunks for 1 MiB burst, got \(burstChunks)")

        // 2. Interactive leading-edge echo after idle flushes immediately (no 10 ms stall).
        let echo = try DronePTY(
            executable: "/bin/cat",
            arguments: [],
            workingDirectory: workDir.path,
            environment: ["TERM": "xterm-256color"],
            columns: 80,
            rows: 24
        )
        defer { echo.close() }
        try await Task.sleep(for: .milliseconds(30))
        let sentAt = ContinuousClock.now
        try echo.write(Data("Q".utf8))
        var firstEchoElapsed: Duration?
        for await chunk in echo.outputStream {
            echo.didConsumeOutput(bytes: chunk.count)
            if String(decoding: chunk, as: UTF8.self).contains("Q") {
                firstEchoElapsed = ContinuousClock.now - sentAt
                break
            }
        }
        let elapsed = try #require(firstEchoElapsed)
        #expect(elapsed < .milliseconds(100))
    }

    @Test("Legacy tmux pipe-pane streams output via DispatchSourceRead with 0 capture-pane spawns while idle and clean fallback")
    func legacyTmuxPipePaneZeroCapturePollingAndFallback() async throws {
        let sandbox = try makeTempDir(prefix: "tmux-pipe-pane")
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let binDir = sandbox.appendingPathComponent("bin", isDirectory: true)
        let workDir = sandbox.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let harness = binDir.appendingPathComponent("claude")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: harness)
        try DroneFileSystem.setMode(0o755, for: harness)

        // Spawn a real dummy child process so EVFILT_PROC monitors a genuine live PID.
        let dummy = Process()
        dummy.executableURL = URL(fileURLWithPath: "/bin/sleep")
        dummy.arguments = ["30"]
        try dummy.run()
        defer { if dummy.isRunning { dummy.terminate() } }

        let stub = PipePaneTmuxStub(panePID: dummy.processIdentifier)
        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let quotaGate = try DroneAgentQuotaGate()
        let secret = "sk-pipe-pane-secret-112233"
        let scrubberReg = DroneActiveSecretScrubberRegistry()
        scrubberReg.register(DroneSecretScrubber(secretValues: [secret]), for: "pipe-job")
        let manager = try DroneAgentSessionManager(
            registry: registry,
            quotaGate: quotaGate,
            tmux: stub,
            scrubberRegistry: scrubberReg
        )

        let controllerID = UUID()
        let grant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: nil)
        let request = DroneAgentLaunchRequest(
            jobId: "pipe-job",
            workspaceId: "ws-pipe",
            workingDirectory: workDir,
            harnessName: "claude-code",
            templateVariables: ["prompt": "go"]
        )
        _ = try await manager.launch(request, grant: grant)
        #expect(await manager.usesEventDrivenStream(jobId: "pipe-job"))

        // Write lines directly into the pipe-pane FIFO (simulating tmux pipe-pane cat).
        try stub.writeToFIFO(Data("streamed-line-1\nleak=\(secret)\nstreamed-line-2\n".utf8))

        // Read scrollback repeatedly — must incur ZERO capture-pane calls!
        var collected = ""
        var offset: UInt64 = 0
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let res = try await manager.refreshAndReadScrollback(
                jobId: "pipe-job", controllerID: controllerID, grant: grant, afterByteOffset: offset
            )
            collected += String(decoding: res.chunk.data, as: UTF8.self)
            offset = res.chunk.nextByteOffset
            if collected.contains("streamed-line-2\n") { break }
            try await manager.waitForOutput(jobId: "pipe-job", controllerID: controllerID, afterByteOffset: offset)
        }
        #expect(collected == "streamed-line-1\nstreamed-line-2\n")
        #expect(!collected.contains(secret))
        #expect(stub.captureCount == 0, "Expected 0 capture-pane calls while pipe-pane is active, got \(stub.captureCount)")

        // Terminate the watched PID -> EVFILT_PROC detects exit event-driven!
        stub.markDead(exitCode: 0)
        dummy.terminate()
        let exitState = await manager.waitForExit(jobId: "pipe-job", controllerID: controllerID)
        #expect(exitState == .exited)
        #expect(stub.captureCount == 0)
        try await manager.close(jobId: "pipe-job", controllerID: controllerID)
    }

    // MARK: - Helpers

    private func makeTempDir(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func readUntil(
        containing needle: String,
        engine: DroneTerminalEngine,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID
    ) async throws -> String {
        var text = ""
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            let page = try await engine.readOutput(sessionID, pairingID: pairingID, connectionID: connectionID, maximumChunks: 64)
            text += page.chunks.map { String(decoding: $0.data, as: UTF8.self) }.joined()
            if text.contains(needle) { return text }
            try await Task.sleep(for: .milliseconds(20))
        }
        return text
    }
}

private struct ScrubberTransformAdapter: DroneTerminalOutputTransforming {
    let streaming: DroneActiveStreamingScrubber
    func transform(_ data: Data) -> Data { streaming.scrub(data) }
    func refreshPolicy() -> Data { streaming.refreshPolicy() }
    func transformResyncSnapshot(_ data: Data) -> Data { streaming.scrubResyncSnapshot(data) }
    func finish() -> Data { streaming.finish() }
}

private final class TestOSCTap: DronePTYOutputTap, @unchecked Sendable {
    private let events = Mutex<[String]>([])

    var captured: [String] { events.withLock { $0 } }

    func processOutput(_ data: Data, sessionID _: DroneSessionID) -> Data {
        let text = String(decoding: data, as: UTF8.self)
        let marker = "\u{1B}]7577;"
        guard let start = text.range(of: marker),
              let bel = text[start.upperBound...].firstIndex(of: "\u{07}")
        else { return data }
        let payload = String(text[start.upperBound ..< bel])
        events.withLock { $0.append(payload) }
        var stripped = text
        stripped.removeSubrange(start.lowerBound ... bel)
        return Data(stripped.utf8)
    }
}

private final class PipePaneTmuxStub: DroneAgentTmuxControlling {
    private struct State: Sendable {
        var fifoPath: String?
        var isRunning = true
        var exitCode: Int32?
        var captureCalls = 0
        let panePID: Int32
    }

    private let state: Mutex<State>

    init(panePID: Int32) {
        self.state = Mutex(State(panePID: panePID))
    }

    var captureCount: Int { state.withLock { $0.captureCalls } }

    func markDead(exitCode: Int32) {
        state.withLock {
            $0.isRunning = false
            $0.exitCode = exitCode
        }
    }

    func writeToFIFO(_ data: Data) throws {
        guard let path = state.withLock({ $0.fifoPath }) else { throw DroneAgentHarnessError.tmuxUnavailable }
        let fd = Darwin.open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw DroneAgentHarnessError.tmuxUnavailable }
        defer { _ = Darwin.close(fd) }
        _ = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return 0 }
            return Darwin.write(fd, base, raw.count)
        }
    }

    func launchDetached(
        target _: DroneAgentTmuxTarget, command _: DroneResolvedAgentCommand,
        workingDirectory _: String, columns _: UInt16, rows _: UInt16,
        environment _: [String: String], historyLimit _: Int
    ) throws {}

    func startPipePane(target _: DroneAgentTmuxTarget, fifoPath: String, environment _: [String: String]) throws -> Bool {
        state.withLock { $0.fifoPath = fifoPath }
        return true
    }

    func stopPipePane(target _: DroneAgentTmuxTarget, environment _: [String: String]) throws {}

    func paneStatus(target _: DroneAgentTmuxTarget, environment _: [String: String]) throws -> DroneAgentTmuxPaneStatus {
        state.withLock {
            DroneAgentTmuxPaneStatus(isRunning: $0.isRunning, exitCode: $0.exitCode, panePID: $0.panePID, currentCommand: "claude")
        }
    }

    func captureScrollback(
        target _: DroneAgentTmuxTarget, environment _: [String: String],
        preserveEscapeSequences _: Bool, outputLimit _: Int
    ) throws -> Data {
        state.withLock { $0.captureCalls += 1 }
        return Data()
    }

    func sendInput(_: Data, target _: DroneAgentTmuxTarget, environment _: [String: String]) throws {}
    func interrupt(target _: DroneAgentTmuxTarget, environment _: [String: String]) throws {}
    func terminate(target _: DroneAgentTmuxTarget, environment _: [String: String]) throws {}
}
