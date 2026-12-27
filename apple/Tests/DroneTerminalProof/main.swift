import Darwin
import Foundation

@main
enum DroneTerminalProof {
    static func main() async throws {
        try await provePTYDeliversOneChunkAtATime()
        try await proveCoalescedPTYThroughputAndOrder()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-terminal-proof-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let workspaceID = UUID()
        let pairingID = UUID()
        let connectionID = UUID()
        let state = root.appendingPathComponent("state", isDirectory: true)

        // AC 1 & 2: Start and operate native raw-PTY backend WITHOUT tmux (`tmuxExecutable: nil`).
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: state,
            backendMode: .rawPTY,
            tmuxExecutable: nil
        )
        let body = DroneCreateBody(workspaceID: workspaceID, environment: ["HOME": root.path], columns: 80, rows: 24)
        let created = try await engine.create(body, pairingID: pairingID, idempotencyKey: "terminal-proof-create-0001")
        let duplicate = try await engine.create(body, pairingID: pairingID, idempotencyKey: "terminal-proof-create-0001")
        expect(created.sessionID == duplicate.sessionID, "duplicate create started another terminal")
        _ = try await engine.attach(created.sessionID, pairingID: pairingID, connectionID: connectionID, after: .zero)
        try await engine.input(
            Data("printf '%s-%s\\n' drone pty-✓\n".utf8),
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        let first = try await output(
            containing: "drone-pty-✓",
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID,
            engine: engine
        )
        let active = await engine.activityCounts()
        expect(active.live == 1 && active.attached == 1 && active.recentOutput, "active PTY was not reported")
        try await engine.acknowledge(
            first.cursor,
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        try await engine.resize(
            columns: 100,
            rows: 30,
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        try await engine.input(
            Data("stty size\n".utf8),
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        let resizedPage = try await output(
            containing: "30 100",
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID,
            engine: engine
        )
        try await engine.acknowledge(
            resizedPage.cursor,
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        let resized = try await engine.snapshot(created.sessionID, pairingID: pairingID)
        expect(resized.columns == 100 && resized.rows == 30, "resize did not persist")
        let directory = try await engine.workingDirectory(created.sessionID, pairingID: pairingID)
        let actualDirectory = URL(fileURLWithPath: directory.path).standardizedFileURL.path
        let expectedDirectory = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        expect(actualDirectory == expectedDirectory, "wrong remote working directory: \(actualDirectory) != \(expectedDirectory)")

        // Verify in-process activity + direct PTY runFastCommand (interrupting a busy foreground job).
        try await engine.input(
            Data("/bin/sleep 20\n".utf8),
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        try await waitForAsync("foreground sleep activity") {
            let act = try? await engine.activity(created.sessionID, pairingID: pairingID)
            return act?.isIdle == false
        }
        try await engine.runFastCommand(
            "printf '%s-%s\\n' fast-cmd ok",
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )
        let fastPage = try await output(
            containing: "fast-cmd-ok",
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID,
            engine: engine
        )
        try await engine.acknowledge(
            fastPage.cursor,
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connectionID
        )

        try await engine.detach(created.sessionID, pairingID: pairingID, connectionID: connectionID)
        let detached = await engine.activityCounts()
        expect(detached.live == 1 && detached.attached == 0 && !detached.recentOutput, "detached PTY reported activity")
        let secondConnection = UUID()
        _ = try await engine.attach(
            created.sessionID,
            pairingID: pairingID,
            connectionID: secondConnection,
            after: fastPage.cursor
        )
        try await engine.input(
            Data("printf '%s-%s\\n' after reattach\n".utf8),
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: secondConnection
        )
        _ = try await output(
            containing: "after-reattach",
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: secondConnection,
            engine: engine
        )
        do {
            _ = try await engine.attach(created.sessionID, pairingID: UUID(), connectionID: UUID(), after: .zero)
            throw ProofError.failed("wrong pairing attached to terminal")
        } catch DroneTerminalError.unauthorized {}

        await engine.shutdown()
        let recovered = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: state,
            backendMode: .rawPTY,
            tmuxExecutable: nil
        )
        let recoverySnapshot = try await recovered.snapshot(created.sessionID, pairingID: pairingID)
        expect(recoverySnapshot.requiresResynchronization, "restart did not require an explicit snapshot")
        _ = try await recovered.resynchronize(
            created.sessionID,
            pairingID: pairingID,
            connectionID: secondConnection
        )
        try await recovered.close(created.sessionID, pairingID: pairingID, connectionID: secondConnection)
        try await recovered.close(created.sessionID, pairingID: pairingID, connectionID: secondConnection)
        await recovered.shutdown()

        try await proveDetachedScrollbackAndSlowReaderRecovery(root: root, workspaceID: workspaceID, workspace: workspace)
        try await proveNonBlockingSiblingSessions(root: root, workspaceID: workspaceID, workspace: workspace)
        try await proveParallelShutdownReapsSighupIgnoringGrandchildren(
            root: root,
            workspaceID: workspaceID,
            workspace: workspace
        )
        try await provePreBufferOutputTapAndVTResync(root: root, workspaceID: workspaceID, workspace: workspace)
        try await provePixelGeometryNoOpResizeAndOneRTTRecovery(root: root, workspaceID: workspaceID, workspace: workspace)
        try await proveLegacyTmuxFallbackAndHardening(root: root, workspaceID: workspaceID, workspace: workspace)
        try verifyQuarantinedCatalog(root: root, workspaceID: workspaceID, workspace: workspace)
        try await proveIdempotencyAllowanceIsPerPairing(root: root, workspaceID: workspaceID, workspace: workspace)
        try await proveCatalogBudgetIsPerPairing(root: root, workspaceID: workspaceID, workspace: workspace)
        try await proveFinishedRetentionIsPerPairing(root: root, workspaceID: workspaceID, workspace: workspace)
        print(
            "Drone terminal proof passed: tmux-less raw PTY, coalesced throughput, Unicode, resize, cwd, "
                + "fastCommand, detached 8MiB scrollback, non-blocking sibling ops, parallel SIGHUP->SIGKILL reaping, "
                + "DronePTYOutputTap + VT resync, opt-in hardened legacy tmux, catalog quarantine, and per-pairing budgets."
        )
    }

    private static func proveCoalescedPTYThroughputAndOrder() async throws {
        // Produce 2 MiB of ordered bytes through streaming DronePTY and confirm
        // strict ordering and coalesced multi-KiB chunk delivery without loss.
        let pty = try DronePTY(
            executable: "/bin/sh",
            arguments: ["-c", "dd if=/dev/zero bs=65536 count=32 2>/dev/null | tr '\\0' 'A'"],
            environment: ["PATH": "/usr/bin:/bin"],
            columns: 80,
            rows: 24
        )
        defer { pty.close() }
        var totalBytes = 0
        var chunkCount = 0
        var maxChunk = 0
        for await chunk in pty.outputStream {
            totalBytes += chunk.count
            chunkCount += 1
            maxChunk = max(maxChunk, chunk.count)
            pty.didConsumeOutput(bytes: chunk.count)
        }
        let expected = 32 * 65_536
        expect(totalBytes == expected, "coalesced PTY lost bytes: \(totalBytes) != \(expected)")
        expect(
            chunkCount < expected / 1_024 && maxChunk >= 2_048,
            "coalesced PTY failed to coalesce reads beyond 1 KiB PTY quantum: chunks=\(chunkCount) max=\(maxChunk)"
        )
    }

    private static func proveDetachedScrollbackAndSlowReaderRecovery(
        root: URL,
        workspaceID: UUID,
        workspace: URL
    ) async throws {
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("detached-scrollback-state", isDirectory: true),
            backendMode: .rawPTY,
            tmuxExecutable: nil
        )
        let pairingID = UUID()
        let created = try await engine.create(
            DroneCreateBody(workspaceID: workspaceID, environment: ["HOME": root.path], columns: 80, rows: 24),
            pairingID: pairingID,
            idempotencyKey: "detached-scrollback-0001"
        )
        let slowConn = UUID()
        _ = try await engine.attach(created.sessionID, pairingID: pairingID, connectionID: slowConn, after: .zero)
        // Generate > 300 distinct lines while detached to verify no stall past 256 small reads.
        try await engine.input(
            Data("i=0; while [ $i -lt 320 ]; do printf 'line-%04d\\n' $i; i=$((i+1)); done; printf 'DETACHED_DONE\\n'\n".utf8),
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: slowConn
        )
        try await engine.detach(created.sessionID, pairingID: pairingID, connectionID: slowConn)
        try await waitForAsync("detached shell completion past 256 reads") {
            let snap = try? await engine.snapshot(created.sessionID, pairingID: pairingID)
            return (snap?.cursor.offset ?? 0) > 3_200 && snap?.isBackpressured == false
        }
        let healthyConn = UUID()
        let attached = try await engine.attach(
            created.sessionID,
            pairingID: pairingID,
            connectionID: healthyConn,
            after: .zero
        )
        expect(!attached.isBackpressured, "healthy attach did not clear backpressure")
        _ = try await output(
            containing: "DETACHED_DONE",
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: healthyConn,
            engine: engine
        )
        try await engine.close(created.sessionID, pairingID: pairingID, connectionID: healthyConn)
        await engine.shutdown()
    }

    private static func proveNonBlockingSiblingSessions(
        root: URL,
        workspaceID: UUID,
        workspace: URL
    ) async throws {
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("sibling-nonblocking-state", isDirectory: true),
            backendMode: .rawPTY,
            tmuxExecutable: nil
        )
        let pairingID = UUID()
        let connA = UUID()
        let connB = UUID()
        let body = DroneCreateBody(workspaceID: workspaceID, environment: ["HOME": root.path], columns: 80, rows: 24)
        let sessA = try await engine.create(body, pairingID: pairingID, idempotencyKey: "sibling-nonblocking-A01")
        let sessB = try await engine.create(body, pairingID: pairingID, idempotencyKey: "sibling-nonblocking-B01")
        _ = try await engine.attach(sessA.sessionID, pairingID: pairingID, connectionID: connA, after: .zero)
        _ = try await engine.attach(sessB.sessionID, pairingID: pairingID, connectionID: connB, after: .zero)

        // Pause session A child process (SIGSTOP) and flood its stdin so its TTY input buffer fills up.
        let actA = try await engine.activity(sessA.sessionID, pairingID: pairingID)
        _ = Darwin.kill(-actA.shellPID, SIGSTOP)
        let payload = Data(repeating: 0x78, count: DroneLimits.maxInputBytes)
        for _ in 0 ..< 8 {
            do {
                try await engine.input(payload, sessionID: sessA.sessionID, pairingID: pairingID, connectionID: connA)
            } catch DroneTerminalError.resourceLimit {
                break
            }
        }
        // Measure sibling session B latency while session A's write queue is full/stalled.
        let clock = ContinuousClock()
        let siblingElapsed = try await clock.measure {
            _ = try await engine.activity(sessB.sessionID, pairingID: pairingID)
            _ = try await engine.workingDirectory(sessB.sessionID, pairingID: pairingID)
            try await engine.resize(columns: 110, rows: 35, sessionID: sessB.sessionID, pairingID: pairingID, connectionID: connB)
        }
        _ = Darwin.kill(-actA.shellPID, SIGCONT)
        expect(siblingElapsed < .milliseconds(50), "stalled PTY delayed sibling operations: \(siblingElapsed)")
        await engine.shutdown()
    }

    private static func proveParallelShutdownReapsSighupIgnoringGrandchildren(
        root: URL,
        workspaceID: UUID,
        workspace: URL
    ) async throws {
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("parallel-reap-state", isDirectory: true),
            backendMode: .rawPTY,
            tmuxExecutable: nil
        )
        let pairingID = UUID()
        let body = DroneCreateBody(workspaceID: workspaceID, environment: ["HOME": root.path], columns: 80, rows: 24)
        var pidFiles: [URL] = []
        for idx in 0 ..< 4 {
            let created = try await engine.create(body, pairingID: pairingID, idempotencyKey: "parallel-reap-000\(idx)")
            let conn = UUID()
            _ = try await engine.attach(created.sessionID, pairingID: pairingID, connectionID: conn, after: .zero)
            let pidFile = root.appendingPathComponent("nohup-\(idx).pid")
            pidFiles.append(pidFile)
            let cmd = "sh -c 'trap \"\" HUP; echo $$ > \"\(pidFile.path)\"; exec /bin/sleep 60' &\n"
            try await engine.input(Data(cmd.utf8), sessionID: created.sessionID, pairingID: pairingID, connectionID: conn)
        }
        let trackedFiles = pidFiles
        try await waitForAsync("nohup grandchild PIDs written") {
            trackedFiles.allSatisfy { url in
                guard let text = try? String(contentsOf: url, encoding: .utf8),
                      let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                      pid > 1
                else { return false }
                return Darwin.kill(pid, 0) == 0
            }
        }
        let childPIDs: [pid_t] = pidFiles.compactMap { url in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        expect(childPIDs.count == 4, "expected 4 SIGHUP-ignoring grandchildren")

        let clock = ContinuousClock()
        let shutdownDuration = await clock.measure {
            await engine.shutdown()
        }
        expect(shutdownDuration < .milliseconds(1_500), "parallel shutdown exceeded 1.5s: \(shutdownDuration)")
        for pid in childPIDs {
            let alive = Darwin.kill(pid, 0) == 0 || errno != ESRCH
            expect(!alive, "SIGHUP-ignoring grandchild PID \(pid) survived shutdown")
        }
    }

    private static func provePreBufferOutputTapAndVTResync(
        root: URL,
        workspaceID: UUID,
        workspace: URL
    ) async throws {
        let tap = ProofOSC7501Tap()
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("tap-vt-state", isDirectory: true),
            backendMode: .rawPTY,
            tmuxExecutable: nil,
            outputTapFactory: { _ in tap }
        )
        let pairingID = UUID()
        let conn = UUID()
        let created = try await engine.createSimulatedSession(workspaceID: workspaceID, pairingID: pairingID)
        _ = try await engine.attach(created.sessionID, pairingID: pairingID, connectionID: conn, after: .zero)

        let payload = "\u{1B}[?1049h\u{1B}[?2004h\u{1B}[38;2;10;200;50mTUI-OK\u{1B}[0m\u{1B}]7501;event=ready\u{07}\u{1B}[?25l"
        try await engine.ingestPreBufferOutput(Data(payload.utf8), sessionID: created.sessionID, pairingID: pairingID)
        let page = try await engine.readOutput(created.sessionID, pairingID: pairingID, connectionID: conn, maximumChunks: 16)
        expect(!page.chunks.isEmpty, "tap session emitted no chunks")
        expect(tap.capturedEvents == ["event=ready"], "pre-buffer DronePTYOutputTap missed OSC 7501 event")
        let emitted = String(decoding: page.chunks.reduce(into: Data()) { $0.append($1.data) }, as: UTF8.self)
        expect(!emitted.contains("7501;event=ready"), "pre-buffer tap did not strip private OSC sequence")

        let modes = try await engine.vtModes(for: created.sessionID, pairingID: pairingID)
        expect(modes.alternateScreen && modes.bracketedPaste && !modes.cursorVisible, "VT tracker missed DEC modes")

        _ = try await engine.resynchronize(created.sessionID, pairingID: pairingID, connectionID: conn)
        let resyncPage = try await engine.readOutput(created.sessionID, pairingID: pairingID, connectionID: conn, maximumChunks: 16)
        let resyncText = String(decoding: resyncPage.chunks.reduce(into: Data()) { $0.append($1.data) }, as: UTF8.self)
        expect(resyncText.contains("\u{1B}[?1049h") && resyncText.contains("TUI-OK") && resyncText.contains("\u{1B}[?2004h") && resyncText.contains("\u{1B}[?25l"),
               "VT resync snapshot missed alt-screen/content/DEC modes")
        try await engine.close(created.sessionID, pairingID: pairingID, connectionID: conn)
        await engine.shutdown()
    }

    private static func provePixelGeometryNoOpResizeAndOneRTTRecovery(
        root: URL,
        workspaceID: UUID,
        workspace: URL
    ) async throws {
        // 1. Initial (columns, rows, xpixel, ypixel) propagation + strict no-op resize suppression.
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("rex10-geometry-state", isDirectory: true),
            backendMode: .rawPTY,
            tmuxExecutable: nil
        )
        let pairingID = UUID()
        let connA = UUID()
        let initialBody = DroneCreateBody(
            workspaceID: workspaceID,
            environment: ["HOME": root.path],
            columns: 112,
            rows: 34,
            xpixel: 896,
            ypixel: 544
        )
        let created = try await engine.create(
            initialBody,
            pairingID: pairingID,
            idempotencyKey: "rex10-geometry-0001"
        )
        let attachResult = try await engine.attachWithResult(
            created.sessionID,
            pairingID: pairingID,
            connectionID: connA,
            after: .zero,
            dimensions: DroneResizeBody(columns: 112, rows: 34, xpixel: 896, ypixel: 544),
            resyncIfGapped: true
        )
        let firstAttached = attachResult.attachedBody
        expect(!firstAttached.didResync && firstAttached.droppedBytes == 0, "fresh attach unexpectedly resynced")
        expect(
            firstAttached.columns == 112 && firstAttached.rows == 34
                && firstAttached.xpixel == 896 && firstAttached.ypixel == 544,
            "attachWithResult lost initial pixel geometry: \(firstAttached)"
        )

        let initialDiag = try await engine.geometryDiagnostics(for: created.sessionID, pairingID: pairingID)
        expect(initialDiag.appliedResizes == 0, "matching attach size should emit 0 resizes, got \(initialDiag.appliedResizes)")
        expect(initialDiag.ownerConnectionID == connA, "geometry owner connection not recorded")

        // Verify the live PTY actually opened at 34x112 without any resize RPC.
        try await engine.input(
            Data("stty size\n".utf8),
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connA
        )
        _ = try await output(
            containing: "34 112",
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connA,
            engine: engine
        )

        // Identical cell+pixel resize is strictly suppressed (zero SIGWINCH / TIOCSWINSZ).
        try await engine.resize(
            columns: 112,
            rows: 34,
            xpixel: 896,
            ypixel: 544,
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connA
        )
        let afterNoOp = try await engine.geometryDiagnostics(for: created.sessionID, pairingID: pairingID)
        expect(afterNoOp.appliedResizes == 0, "no-op resize incremented appliedResizes")

        // Pixel-only change applies once; repeating it is suppressed.
        try await engine.resize(
            columns: 112,
            rows: 34,
            xpixel: 904,
            ypixel: 544,
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connA
        )
        try await engine.resize(
            columns: 112,
            rows: 34,
            xpixel: 904,
            ypixel: 544,
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: connA
        )
        let afterPixel = try await engine.geometryDiagnostics(for: created.sessionID, pairingID: pairingID)
        expect(
            afterPixel.appliedResizes == 1 && afterPixel.dimensions.xpixel == 904 && afterPixel.dimensions.ypixel == 544,
            "pixel resize did not apply once and suppress duplicate: \(afterPixel)"
        )
        try await engine.close(created.sessionID, pairingID: pairingID, connectionID: connA)
        await engine.shutdown()

        // 2. 1-RTT resyncIfGapped recovery with VT mode/screen restoration & scrubbed secrets.
        var smallConfig = DroneTerminalConfiguration()
        smallConfig.maximumScrollbackBytes = 4_096
        let secret = "sk-rex10-resync-secret-554433"
        let resyncEngine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("rex10-resync-state", isDirectory: true),
            backendMode: .rawPTY,
            tmuxExecutable: nil,
            configuration: smallConfig,
            outputTapFactory: { _ in SecretMaskingProofTap(secret: secret) }
        )
        let simulated = try await resyncEngine.createSimulatedSession(workspaceID: workspaceID, pairingID: pairingID)
        // Overflow the 4 KiB scrollback buffer so cursor (0, 0) hits outputGap.
        let filler = Data(repeating: 0x58, count: 6_000)
        try await resyncEngine.ingestPreBufferOutput(filler, sessionID: simulated.sessionID, pairingID: pairingID)
        let vtState = "\u{1B}[?1049h\u{1B}[?2004hRESYNC_OK SECRET=\(secret)\r\n"
        try await resyncEngine.ingestPreBufferOutput(
            Data(vtState.utf8),
            sessionID: simulated.sessionID,
            pairingID: pairingID
        )

        // Legacy resyncIfGapped: false still throws .outputGap.
        let connB = UUID()
        do {
            _ = try await resyncEngine.attachWithResult(
                simulated.sessionID,
                pairingID: pairingID,
                connectionID: connB,
                after: .zero,
                resyncIfGapped: false
            )
            throw ProofError.failed("resyncIfGapped=false did not throw outputGap")
        } catch DroneTerminalError.outputGap {}

        // 1-RTT resyncIfGapped: true recovers directly and queues bounded VT restoration snapshot.
        let recoveredResult = try await resyncEngine.attachWithResult(
            simulated.sessionID,
            pairingID: pairingID,
            connectionID: connB,
            after: .zero,
            dimensions: DroneResizeBody(columns: 120, rows: 36, xpixel: 960, ypixel: 576),
            resyncIfGapped: true
        )
        let recovered = recoveredResult.attachedBody
        expect(recovered.didResync && recovered.droppedBytes > 0, "1-RTT resyncIfGapped did not report resync/droppedBytes")
        expect(recovered.columns == 120 && recovered.rows == 36, "1-RTT attach did not apply requested dimensions")
        let page = try await resyncEngine.readOutput(
            simulated.sessionID,
            pairingID: pairingID,
            connectionID: connB,
            maximumChunks: 16
        )
        let totalSnapshotBytes = page.chunks.reduce(0) { $0 + $1.data.count }
        let snapshotText = String(decoding: page.chunks.reduce(into: Data()) { $0.append($1.data) }, as: UTF8.self)
        expect(totalSnapshotBytes <= smallConfig.maximumScrollbackBytes, "resync snapshot exceeded maxScrollbackBytes")
        expect(
            snapshotText.contains("\u{1B}[?1049h") && snapshotText.contains("RESYNC_OK") && snapshotText.contains("\u{1B}[?2004h"),
            "1-RTT resync snapshot missed VT state/content"
        )
        expect(!snapshotText.contains(secret), "1-RTT resync snapshot leaked scrubbed secret")
        try await resyncEngine.close(simulated.sessionID, pairingID: pairingID, connectionID: connB)
        await resyncEngine.shutdown()
    }

    private static func proveLegacyTmuxFallbackAndHardening(
        root: URL,
        workspaceID: UUID,
        workspace: URL
    ) async throws {
        // Explicit legacy tmux mode MUST fail with `.tmuxUnavailable` when absent.
        do {
            _ = try DroneTerminalEngine(
                workspaces: [workspaceID: workspace],
                stateDirectory: root.appendingPathComponent("missing-tmux-state", isDirectory: true),
                backendMode: .legacyTmux,
                tmuxExecutable: nil
            )
            throw ProofError.failed("legacy tmux mode succeeded with nil tmux executable")
        } catch DroneTerminalError.tmuxUnavailable {}

        // Verify hardened flags directly.
        let tmuxArgs = DroneTmux.createSubcommandArguments(
            sessionName: "s1", directory: workspace.path, columns: 80, rows: 24
        )
        let joined = tmuxArgs.joined(separator: " ")
        expect(joined.contains("escape-time 0"), "tmux missing escape-time 0")
        expect(joined.contains("allow-passthrough on"), "tmux missing allow-passthrough on")
        expect(joined.contains("extended-keys on"), "tmux missing extended-keys on")
        expect(joined.contains("focus-events on"), "tmux missing focus-events on")
        expect(joined.contains("terminal-features *:hyperlinks"), "tmux missing terminal-features *:hyperlinks")

        guard let tmuxPath = DroneTmux.locate() else { return }
        let socket = "drone-legacy-proof-\(UUID().uuidString.prefix(12))"
        let tmux = DroneTmux(executable: tmuxPath, socketName: socket)
        expect(tmux.baseArguments.prefix(2) == ["-f", "/dev/null"], "tmux missing -f /dev/null")
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("legacy-tmux-state", isDirectory: true),
            backendMode: .legacyTmux,
            tmuxExecutable: tmuxPath,
            tmuxSocketName: socket
        )
        defer {
            let killProc = Process()
            killProc.executableURL = URL(fileURLWithPath: tmuxPath)
            killProc.arguments = ["-f", "/dev/null", "-L", socket, "kill-server"]
            killProc.standardOutput = FileHandle.nullDevice
            killProc.standardError = FileHandle.nullDevice
            try? killProc.run()
            killProc.waitUntilExit()
        }
        let pairingID = UUID()
        let conn = UUID()
        let created = try await engine.create(
            DroneCreateBody(workspaceID: workspaceID, environment: ["HOME": root.path], columns: 80, rows: 24),
            pairingID: pairingID,
            idempotencyKey: "legacy-tmux-create-0001"
        )
        _ = try await engine.attach(created.sessionID, pairingID: pairingID, connectionID: conn, after: .zero)
        try await engine.input(
            Data("printf '%s-%s\\n' legacy tmux-ok\n".utf8),
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: conn
        )
        _ = try await output(
            containing: "legacy-tmux-ok",
            sessionID: created.sessionID,
            pairingID: pairingID,
            connectionID: conn,
            engine: engine
        )
        try await engine.close(created.sessionID, pairingID: pairingID, connectionID: conn)
        await engine.shutdown()
    }

    private static func proveCatalogBudgetIsPerPairing(
        root: URL,
        workspaceID: UUID,
        workspace: URL
    ) async throws {
        var configuration = DroneTerminalConfiguration()
        configuration.maximumPairingCatalogBytes = 4_000
        configuration.maximumCatalogBytes = 2 * configuration.maximumPairingCatalogBytes + 1_024
        let state = root.appendingPathComponent("budget-state", isDirectory: true)
        let body = DroneCreateBody(workspaceID: workspaceID, environment: [:], columns: 80, rows: 24)
        let first = UUID()
        let second = UUID()
        func start() throws -> DroneTerminalEngine {
            try DroneTerminalEngine(
                workspaces: [workspaceID: workspace],
                stateDirectory: state,
                backendMode: .rawPTY,
                tmuxExecutable: nil,
                configuration: configuration
            )
        }
        let engine = try start()
        let heavy = DroneCreateBody(
            workspaceID: workspaceID,
            environment: ["PATH": String(repeating: "/", count: DroneLimits.maxEnvironmentValueBytes)],
            columns: 80,
            rows: 24
        )
        do {
            _ = try await engine.create(heavy, pairingID: first, idempotencyKey: "terminal-budget-heavy-0001")
            throw ProofError.failed("a create past its pairing's catalog budget was admitted")
        } catch DroneTerminalError.resourceLimit {}
        var firstTerminal: DroneTerminalSnapshot?
        for index in 1 ... 3 {
            let terminal = try await engine.create(
                body,
                pairingID: first,
                idempotencyKey: "terminal-budget-first-000\(index)"
            )
            try await engine.close(terminal.sessionID, pairingID: first)
            if index == 1 { firstTerminal = terminal }
        }
        do {
            _ = try await engine.create(body, pairingID: first, idempotencyKey: "terminal-budget-first-0004")
            throw ProofError.failed("a pairing exceeded its catalog budget")
        } catch DroneTerminalError.resourceLimit {}
        let secondTerminal = try await engine.create(
            body,
            pairingID: second,
            idempotencyKey: "terminal-budget-second-0001"
        )
        try await engine.close(secondTerminal.sessionID, pairingID: second)
        try await engine.close(secondTerminal.sessionID, pairingID: second)
        let secondRetry = try await engine.create(
            body,
            pairingID: second,
            idempotencyKey: "terminal-budget-second-0001"
        )
        expect(
            secondRetry.sessionID == secondTerminal.sessionID && secondRetry.state == .closed,
            "another pairing's full budget broke a same-key retry"
        )
        let firstRetry = try await engine.create(
            body,
            pairingID: first,
            idempotencyKey: "terminal-budget-first-0001"
        )
        expect(firstRetry.sessionID == firstTerminal?.sessionID, "a full budget broke the pairing's own retry")
        await engine.shutdown()

        let restarted = try start()
        do {
            _ = try await restarted.create(body, pairingID: first, idempotencyKey: "terminal-budget-first-0005")
            throw ProofError.failed("a pairing's catalog budget reset across restart")
        } catch DroneTerminalError.resourceLimit {}
        let recoveredRetry = try await restarted.create(
            body,
            pairingID: second,
            idempotencyKey: "terminal-budget-second-0001"
        )
        expect(recoveredRetry.sessionID == secondTerminal.sessionID, "restart broke a same-key retry")
        let more = try await restarted.create(
            body,
            pairingID: second,
            idempotencyKey: "terminal-budget-second-0002"
        )
        try await restarted.close(more.sessionID, pairingID: second)
        await restarted.shutdown()
    }

    private static func proveFinishedRetentionIsPerPairing(
        root: URL,
        workspaceID: UUID,
        workspace: URL
    ) async throws {
        var configuration = DroneTerminalConfiguration()
        configuration.maximumRetainedSessionsPerPairing = 1
        let body = DroneCreateBody(workspaceID: workspaceID, environment: [:], columns: 80, rows: 24)
        let first = UUID()
        let second = UUID()
        func start(
            _ name: String,
            _ configuration: DroneTerminalConfiguration
        ) throws -> DroneTerminalEngine {
            try DroneTerminalEngine(
                workspaces: [workspaceID: workspace],
                stateDirectory: root.appendingPathComponent(name, isDirectory: true),
                backendMode: .rawPTY,
                tmuxExecutable: nil,
                configuration: configuration
            )
        }

        let engine = try start("retain-referenced", configuration)
        let secondTerminal = try await engine.create(
            body,
            pairingID: second,
            idempotencyKey: "terminal-retain-second-0001"
        )
        try await engine.close(secondTerminal.sessionID, pairingID: second)
        var firstTerminals: [DroneTerminalSnapshot] = []
        for index in 1 ... 3 {
            let terminal = try await engine.create(
                body,
                pairingID: first,
                idempotencyKey: "terminal-retain-first-000\(index)"
            )
            try await engine.close(terminal.sessionID, pairingID: first)
            firstTerminals.append(terminal)
        }
        func verifyRetries(_ engine: DroneTerminalEngine, _ moment: String) async throws {
            let secondRetry = try await engine.create(
                body,
                pairingID: second,
                idempotencyKey: "terminal-retain-second-0001"
            )
            expect(
                secondRetry.sessionID == secondTerminal.sessionID && secondRetry.state == .closed,
                "another pairing's closed terminals dropped a referenced one \(moment)"
            )
            for (index, terminal) in firstTerminals.enumerated() {
                let retry = try await engine.create(
                    body,
                    pairingID: first,
                    idempotencyKey: "terminal-retain-first-000\(index + 1)"
                )
                expect(
                    retry.sessionID == terminal.sessionID && retry.state == .closed,
                    "retention dropped a terminal a create record references \(moment)"
                )
            }
        }
        try await verifyRetries(engine, "while running")
        await engine.shutdown()
        let restarted = try start("retain-referenced", configuration)
        try await verifyRetries(restarted, "after restart")
        await restarted.shutdown()

        var expiring = configuration
        expiring.idempotencyLifetime = 0.5
        let expiringEngine = try start("retain-expiring", expiring)
        let kept = try await expiringEngine.create(
            body,
            pairingID: second,
            idempotencyKey: "terminal-expire-second-0001"
        )
        try await expiringEngine.close(kept.sessionID, pairingID: second)
        let dropped = try await expiringEngine.create(
            body,
            pairingID: first,
            idempotencyKey: "terminal-expire-first-0001"
        )
        try await expiringEngine.close(dropped.sessionID, pairingID: first)
        try await Task.sleep(for: .seconds(1))
        let newest = try await expiringEngine.create(
            body,
            pairingID: first,
            idempotencyKey: "terminal-expire-first-0002"
        )
        try await expiringEngine.close(newest.sessionID, pairingID: first)
        do {
            try await expiringEngine.close(dropped.sessionID, pairingID: first)
            throw ProofError.failed("a pairing kept more finished terminals than its retention")
        } catch DroneTerminalError.invalidSession {}
        try await expiringEngine.close(newest.sessionID, pairingID: first)
        try await expiringEngine.close(kept.sessionID, pairingID: second)
        await expiringEngine.shutdown()
    }

    private static func proveIdempotencyAllowanceIsPerPairing(
        root: URL,
        workspaceID: UUID,
        workspace: URL
    ) async throws {
        var configuration = DroneTerminalConfiguration()
        configuration.maximumIdempotencyEntries = 1
        let state = root.appendingPathComponent("limit-state", isDirectory: true)
        let body = DroneCreateBody(workspaceID: workspaceID, environment: [:], columns: 80, rows: 24)
        let first = UUID()
        let second = UUID()
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: state,
            backendMode: .rawPTY,
            tmuxExecutable: nil,
            configuration: configuration
        )
        let firstTerminal = try await engine.create(body, pairingID: first, idempotencyKey: "terminal-limit-first-0001")
        try await engine.close(firstTerminal.sessionID, pairingID: first)
        do {
            _ = try await engine.create(body, pairingID: first, idempotencyKey: "terminal-limit-first-0002")
            throw ProofError.failed("a pairing exceeded its idempotency allowance")
        } catch DroneTerminalError.resourceLimit {}
        let secondTerminal = try await engine.create(body, pairingID: second, idempotencyKey: "terminal-limit-second-0001")
        try await engine.close(secondTerminal.sessionID, pairingID: second)
        await engine.shutdown()

        let restarted = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: state,
            backendMode: .rawPTY,
            tmuxExecutable: nil,
            configuration: configuration
        )
        do {
            _ = try await restarted.create(body, pairingID: first, idempotencyKey: "terminal-limit-first-0003")
            throw ProofError.failed("a pairing's idempotency allowance reset across restart")
        } catch DroneTerminalError.resourceLimit {}
        let third = UUID()
        let thirdTerminal = try await restarted.create(body, pairingID: third, idempotencyKey: "terminal-limit-third-0001")
        try await restarted.close(thirdTerminal.sessionID, pairingID: third)
        await restarted.shutdown()
    }

    private static func verifyQuarantinedCatalog(root: URL, workspaceID: UUID, workspace: URL) throws {
        let state = root.appendingPathComponent("quarantine-state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        let catalogURL = state.appendingPathComponent("terminals.json")
        let quarantineURL = state.appendingPathComponent("quarantine", isDirectory: true)
        func start() throws -> DroneTerminalEngine {
            try DroneTerminalEngine(
                workspaces: [workspaceID: workspace],
                stateDirectory: state,
                backendMode: .rawPTY,
                tmuxExecutable: nil
            )
        }

        try Data("{\"records\": [not json".utf8).write(to: catalogURL)
        let garbage = try start()
        expect(garbage.quarantinedCatalogCount == 1, "garbage catalog was not quarantined")
        expect(!FileManager.default.fileExists(atPath: catalogURL.path), "garbage catalog was left in place")

        try Data(#"{"creates":[],"records":[],"schemaVersion":2}"#.utf8).write(to: catalogURL)
        let future = try start()
        expect(future.quarantinedCatalogCount == 2, "newer-version catalog was not quarantined")
        expect(!FileManager.default.fileExists(atPath: catalogURL.path), "newer-version catalog was left in place")

        try Data(#"{"creates":[],"records":[]}"#.utf8).write(to: catalogURL)
        let legacy = try start()
        expect(legacy.quarantinedCatalogCount == 2, "legacy catalog was quarantined or restart hid quarantine")
        expect(FileManager.default.fileExists(atPath: catalogURL.path), "legacy catalog was moved aside")
        let preserved = try FileManager.default.contentsOfDirectory(atPath: quarantineURL.path)
        expect(preserved.count == 2, "quarantined catalogs were not preserved for the owner")
    }

    private static func provePTYDeliversOneChunkAtATime() async throws {
        let recorder = PTYChunkRecorder()
        let pty = try DronePTY(
            executable: "/usr/bin/yes",
            arguments: ["drone-order"],
            environment: ["PATH": "/usr/bin:/bin"],
            columns: 80,
            rows: 24,
            onOutput: { _, data in recorder.record(data) },
            onExit: {}
        )
        defer { pty.close() }
        try await waitFor("first PTY chunk") { recorder.count >= 1 }
        for _ in 0 ..< 20 {
            pty.resumeReading()
            try await Task.sleep(for: .milliseconds(5))
        }
        expect(recorder.count == 1, "resumeReading() read another chunk while one was still in flight")
        pty.completeOutputDelivery(resumeReading: true)
        try await waitFor("second PTY chunk") { recorder.count >= 2 }
        try await Task.sleep(for: .milliseconds(100))
        expect(recorder.count == 2, "PTY read past an undelivered chunk after one completion")
        pty.completeOutputDelivery(resumeReading: false)
        try await Task.sleep(for: .milliseconds(100))
        expect(recorder.count == 2, "completing delivery without resuming still read another chunk")
        pty.resumeReading()
        try await waitFor("PTY chunk after explicit resume") { recorder.count >= 3 }
    }

    private static func waitFor(
        _ description: String,
        _ condition: @Sendable () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw ProofError.failed("timed out waiting for \(description)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func waitForAsync(
        _ description: String,
        _ condition: @Sendable () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                throw ProofError.failed("timed out waiting for \(description)")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func output(
        containing needle: String,
        sessionID: DroneSessionID,
        pairingID: UUID,
        connectionID: UUID,
        engine: DroneTerminalEngine
    ) async throws -> DroneTerminalOutputPage {
        var text = ""
        for _ in 0 ..< 400 {
            let page = try await engine.readOutput(
                sessionID,
                pairingID: pairingID,
                connectionID: connectionID,
                maximumChunks: 64
            )
            text += page.chunks.map { String(decoding: $0.data, as: UTF8.self) }.joined()
            if text.contains(needle) { return page }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ProofError.failed("output did not contain \(needle); received \(text)")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            FileHandle.standardError.write(Data("Drone terminal proof failed: \(message)\n".utf8))
            exit(1)
        }
    }
}

private enum ProofError: Error {
    case failed(String)
}

private final class PTYChunkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks = 0

    var count: Int { lock.withLock { chunks } }

    func record(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.withLock { chunks += 1 }
    }
}

private final class ProofOSC7501Tap: DronePTYOutputTap, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    var capturedEvents: [String] { lock.withLock { events } }

    func processOutput(_ data: Data, sessionID _: DroneSessionID) -> Data {
        let text = String(decoding: data, as: UTF8.self)
        let prefix = "\u{1B}]7501;"
        guard let start = text.range(of: prefix),
              let bel = text[start.upperBound...].firstIndex(of: "\u{07}")
        else { return data }
        let body = String(text[start.upperBound ..< bel])
        lock.withLock { events.append(body) }
        var stripped = text
        stripped.removeSubrange(start.lowerBound ... bel)
        return Data(stripped.utf8)
    }
}

private final class SecretMaskingProofTap: DronePTYOutputTap, @unchecked Sendable {
    private let secret: String

    init(secret: String) {
        self.secret = secret
    }

    func processOutput(_ data: Data, sessionID _: DroneSessionID) -> Data {
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains(secret) else { return data }
        return Data(text.replacingOccurrences(of: secret, with: "[REDACTED]").utf8)
    }
}
