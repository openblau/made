import Darwin
import Foundation
import Testing

// MARK: - DRONE-REX-11: Zero-Holdback Streaming, Cursor Replay & Non-Blocking Harvest

@Suite("DRONE-REX-11: Zero-Holdback Streaming & Completion Telemetry (tools.v2)")
struct DroneToolStreamingV2Tests {
    @Test("tools.v2 emits completed NDJSON lines immediately with zero 1-byte holdback while v1 preserves truncated marker")
    func zeroHoldbackNDJSONAndV1Compat() async throws {
        let sandbox = try StreamingTestSandbox(prefix: "rex11-holdback")
        defer { sandbox.cleanup() }
        let workspace = try sandbox.makeDirectory("workspace")
        let workspaceID = UUID()
        let controllerID = UUID()
        let droneID = UUID()
        let jobs = try DroneJobEngine(
            stateURL: sandbox.url.appendingPathComponent("jobs"),
            workspaces: try DroneWorkspaceRegistry(workspaces: [workspaceID: workspace])
        )
        defer { Task { _ = await jobs.shutdown(timeout: 5) } }
        let tools = DroneJobToolEngine(jobs: jobs)

        // Interactive script prints line 1 with trailing '\n', signals ready, then blocks on `.go`.
        let script = """
        printf '{"step":1,"ok":true}\\n'
        : > .line1-ready
        ticks=0
        while [ ! -f .go ] && [ "$ticks" -lt 250 ]; do
            /bin/sleep 0.02
            ticks=$((ticks + 1))
        done
        printf '{"step":2,"done":true}\\n'
        """
        let v2Stream = try await tools.run(
            DroneToolProcessRequest(executable: "sh", arguments: ["-c", script]),
            context: makeToolContext(
                controllerID: controllerID,
                droneID: droneID,
                workspaceID: workspaceID,
                idempotencyKey: "rex11-v2-ndjson-0001"
            ),
            protocolVersion: .v2
        )

        var iterator = v2Stream.makeAsyncIterator()
        let firstEvent = try await iterator.next()
        guard case .output(let firstOutput)? = firstEvent else {
            Issue.record("Expected immediate output frame for line 1 under tools.v2")
            return
        }
        // `.go` has NOT been created yet: line 1 MUST already contain its trailing '\n'!
        #expect(!FileManager.default.fileExists(atPath: workspace.appendingPathComponent(".go").path))
        let line1 = String(decoding: firstOutput.data, as: UTF8.self)
        #expect(line1 == "{\"step\":1,\"ok\":true}\n")
        #expect(firstOutput.sequence == 0 && firstOutput.offset == 0 && !firstOutput.truncated)

        // Release line 2 and collect completion telemetry.
        try Data("go\n".utf8).write(to: workspace.appendingPathComponent(".go"))
        var remainingText = ""
        var completion: DroneToolCompletionBody?
        while let event = try await iterator.next() {
            switch event {
            case .output(let out):
                remainingText += String(decoding: out.data, as: UTF8.self)
            case .completed(let body):
                completion = body
            }
        }
        #expect(remainingText == "{\"step\":2,\"done\":true}\n")
        let v2Done = try #require(completion)
        #expect(v2Done.status == .succeeded && v2Done.exitCode == 0 && v2Done.signal == nil)
        #expect(v2Done.standardOutputTruncated == false && v2Done.standardErrorTruncated == false)
        #expect(v2Done.failureCode == nil && v2Done.failureReason == nil)
        let usage = try #require(v2Done.rusage)
        #expect(usage.peakRssBytes > 0)

        // Verify tools.v1 retains legacy 1-byte holdback `truncated` flag & omits v2 completion fields.
        let v1Events = try await collectStream(tools.run(
            DroneToolProcessRequest(executable: "printf", arguments: ["123456789"], outputLimit: 4),
            context: makeToolContext(
                controllerID: controllerID,
                droneID: droneID,
                workspaceID: workspaceID,
                idempotencyKey: "rex11-v1-trunc-0001"
            ),
            protocolVersion: .v1
        ))
        #expect(v1Events.contains {
            if case .output(let out) = $0 { return out.truncated }
            return false
        })
        if case .completed(let v1Done)? = v1Events.last {
            #expect(v1Done.standardOutputTruncated == nil && v1Done.rusage == nil && v1Done.failureCode == nil)
        } else {
            Issue.record("Missing v1 completion event")
        }

        // Verify tools.v2 reports per-stream truncation flags on DroneToolCompletionBody.
        let v2TruncEvents = try await collectStream(tools.run(
            DroneToolProcessRequest(executable: "printf", arguments: ["123456789"], outputLimit: 4),
            context: makeToolContext(
                controllerID: controllerID,
                droneID: droneID,
                workspaceID: workspaceID,
                idempotencyKey: "rex11-v2-trunc-0001"
            ),
            protocolVersion: .v2
        ))
        let v2TruncData = v2TruncEvents.reduce(into: Data()) { acc, event in
            if case .output(let out) = event { acc.append(out.data) }
        }
        #expect(v2TruncData == Data("1234".utf8))
        guard case .completed(let v2TruncDone)? = v2TruncEvents.last else {
            Issue.record("Missing v2 truncated completion")
            return
        }
        #expect(v2TruncDone.standardOutputTruncated == true)
        #expect(v2TruncDone.standardErrorTruncated == false)
        _ = await jobs.shutdown(timeout: 5)
    }

    @Test("tools.v2 completion surfaces structured failureCode, signal, scrubbed OS failureReason, and rusage")
    func structuredCompletionTelemetryAndSecretScrubbing() async throws {
        let sandbox = try StreamingTestSandbox(prefix: "rex11-telemetry")
        defer { sandbox.cleanup() }
        let workspace = try sandbox.makeDirectory("workspace")
        let workspaceID = UUID()
        let controllerID = UUID()
        let droneID = UUID()
        let jobs = try DroneJobEngine(
            stateURL: sandbox.url.appendingPathComponent("jobs"),
            workspaces: try DroneWorkspaceRegistry(workspaces: [workspaceID: workspace])
        )
        defer { Task { _ = await jobs.shutdown(timeout: 5) } }
        let tools = DroneJobToolEngine(jobs: jobs)

        // 1. Non-zero exit code + CPU/RSS rusage.
        let nonZeroEvents = try await collectStream(tools.run(
            DroneToolProcessRequest(executable: "sh", arguments: ["-c", "exit 7"]),
            context: makeToolContext(
                controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
                idempotencyKey: "rex11-nonzero-0001"
            ),
            protocolVersion: .v2
        ))
        guard case .completed(let nonZeroDone)? = nonZeroEvents.last else {
            Issue.record("Missing non-zero completion")
            return
        }
        try DroneToolValidation.validate(completion: nonZeroDone)
        #expect(nonZeroDone.status == .failed && nonZeroDone.exitCode == 7 && nonZeroDone.signal == nil)
        #expect(nonZeroDone.failureCode == DroneJobFailureCode.nonZeroExit.rawValue)
        #expect(nonZeroDone.failureReason?.contains("7") == true)
        #expect((nonZeroDone.rusage?.peakRssBytes ?? 0) > 0)

        // 2. Signal termination (`kill -9 $$`).
        let sigEvents = try await collectStream(tools.run(
            DroneToolProcessRequest(executable: "sh", arguments: ["-c", "kill -9 $$"]),
            context: makeToolContext(
                controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
                idempotencyKey: "rex11-signal-0001"
            ),
            protocolVersion: .v2
        ))
        guard case .completed(let sigDone)? = sigEvents.last else {
            Issue.record("Missing signal completion")
            return
        }
        try DroneToolValidation.validate(completion: sigDone)
        #expect(sigDone.status == .failed && sigDone.exitCode == nil && sigDone.signal == SIGKILL)
        #expect(sigDone.failureCode == DroneJobFailureCode.nonZeroExit.rawValue)
        #expect(sigDone.failureReason?.contains("\(SIGKILL)") == true)

        // 3. Sanitized OS POSIX failure reason (never opaque "Operation failed.") + secret scrubbing.
        let enoentReason = DroneJobFailureSanitizer.sanitize(POSIXError(.ENOENT), scrubber: nil)
        #expect(enoentReason != "Operation failed." && enoentReason.contains("POSIX \(ENOENT)"))
        let harvestReason = DroneJobFailureSanitizer.sanitize(
            DroneHarvestError.symlinkEscape("secret/path"), scrubber: nil
        )
        #expect(harvestReason.contains("symbolic link") && !harvestReason.contains("secret/path"))

        let secret = "sk-rex11-diagnostic-secret-998877"
        let scrubber = DroneSecretScrubber(secretValues: [secret])
        let scrubbed = DroneJobFailureSanitizer.clampAndScrub(
            "Launch failed with token=\(secret)\nnext",
            scrubber: scrubber
        )
        #expect(!scrubbed.contains(secret) && scrubber.assertNoSecretsInLog(scrubbed))
        #expect(!scrubbed.contains("\n"))

        // 4. Wire round-trip compatibility for tools.v2 completion & tools.v1 empty toolAttached.
        let lease = makeToolContext(
            controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
            idempotencyKey: "rex11-wire-rt-0001"
        ).lease
        let completionEnvelope = DroneEnvelope(
            kind: .toolCompletion, requestID: UUID(), lease: lease,
            idempotencyKey: "rex11-wire-rt-0001", body: .toolCompletion(nonZeroDone)
        )
        let encodedCompletion = try DroneProtocolCodec.encode(completionEnvelope)
        #expect(try DroneProtocolCodec.decode(encodedCompletion) == completionEnvelope)

        let attachedBody = DroneToolAttachedBody(
            resynced: true, nextSequence: 12,
            offsets: DroneToolStreamOffsets(standardOutput: 4_096),
            droppedBytes: DroneToolStreamOffsets(standardOutput: 1_024),
            droppedEvents: 4
        )
        let attachedV2 = DroneEnvelope(
            kind: .toolAttached, requestID: UUID(), lease: lease,
            idempotencyKey: "rex11-wire-rt-0002", body: .toolAttached(attachedBody)
        )
        #expect(try DroneProtocolCodec.decode(try DroneProtocolCodec.encode(attachedV2)) == attachedV2)
        let attachedV1 = DroneEnvelope(
            kind: .toolAttached, requestID: UUID(), lease: lease,
            idempotencyKey: "rex11-wire-rt-0003", body: .empty
        )
        #expect(try DroneProtocolCodec.decode(try DroneProtocolCodec.encode(attachedV1)) == attachedV1)
        #expect(DroneProtocol.supportedCapabilities.contains(DroneProtocol.toolsV2Capability))
        _ = await jobs.shutdown(timeout: 5)
    }
}

@Suite("DRONE-REX-11: Offset-Indexed Cursor Replay & Tail-Resync")
struct DroneCursorReplayV2Tests {
    @Test("toolAttach seeks directly into .events.bin beyond 512-event RAM window without outputGap across completion & restart")
    func directSeekAndSpillReplayAcrossRestart() async throws {
        let sandbox = try StreamingTestSandbox(prefix: "rex11-spill-replay")
        defer { sandbox.cleanup() }
        let workspace = try sandbox.makeDirectory("workspace")
        let stateURL = sandbox.url.appendingPathComponent("jobs")
        let workspaceID = UUID()
        let controllerID = UUID()
        let droneID = UUID()
        let registry = try DroneWorkspaceRegistry(workspaces: [workspaceID: workspace])

        // Keep RAM window tiny (16 events) while sidecar holds 16 MiB so events spill to `.events.bin`.
        var limits = DroneJobEngineLimits()
        limits.maximumHistoryEvents = 16
        let jobs = try DroneJobEngine(stateURL: stateURL, workspaces: registry, limits: limits)
        let tools = DroneJobToolEngine(jobs: jobs)

        let requestID = UUID()
        let idempotencyKey = "rex11-spill-job-0001"
        let runCtx = makeToolContext(
            controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
            requestID: requestID, idempotencyKey: idempotencyKey
        )
        // Generate > 40 distinct output chunks (well beyond the 16-event RAM window).
        let script = """
        i=0
        while [ "$i" -lt 45 ]; do
            printf 'line-%03d\\n' "$i"
            /bin/sleep 0.005
            i=$((i + 1))
        done
        """
        let fullEvents = try await collectStream(tools.run(
            DroneToolProcessRequest(executable: "sh", arguments: ["-c", script]),
            context: runCtx,
            protocolVersion: .v2
        ))
        let outputs: [DroneToolOutputBody] = fullEvents.compactMap {
            if case .output(let body) = $0 { return body }
            return nil
        }
        #expect(outputs.count > 20, "Expected > 20 distinct spilled output chunks, got \(outputs.count)")

        // Pick an early cursor (sequence 3) that was evicted from the 16-event RAM window into `.events.bin`!
        let resumeIndex = 3
        let resumeOffset = outputs[resumeIndex].offset
        let attachBody = DroneToolAttachBody(
            originalRequestID: requestID,
            nextSequence: UInt64(resumeIndex),
            offsets: DroneToolStreamOffsets(standardOutput: resumeOffset)
        )
        let attachCtx = makeToolContext(
            controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
            idempotencyKey: "rex11-attach-spill-0001"
        )
        let replay = try await tools.attach(attachBody, context: attachCtx, protocolVersion: .v2)
        let attachedMeta = try #require(replay.attached)
        #expect(!attachedMeta.resynced && attachedMeta.droppedEvents == 0 && attachedMeta.totalDroppedBytes == 0)
        #expect(attachedMeta.nextSequence == UInt64(resumeIndex))
        let replayedEvents = try await collectStream(replay.events)
        let replayedOutputs: [DroneToolOutputBody] = replayedEvents.compactMap {
            if case .output(let body) = $0 { return body }
            return nil
        }
        #expect(replayedOutputs == Array(outputs[resumeIndex...]))

        // Verify live-tip attach at `nextSequence == outputs.count` succeeds in O(1) with zero re-emitted output.
        let totalBytes = outputs.reduce(UInt64(0)) { $0 + UInt64($1.data.count) }
        let tipReplay = try await tools.attach(
            DroneToolAttachBody(
                originalRequestID: requestID,
                nextSequence: UInt64(outputs.count),
                offsets: DroneToolStreamOffsets(standardOutput: totalBytes)
            ),
            context: attachCtx,
            protocolVersion: .v2
        )
        let tipEvents = try await collectStream(tipReplay.events)
        #expect(tipEvents.count == 1)
        if case .completed(let tipDone) = tipEvents[0] {
            #expect(tipDone.finalSequence == UInt64(outputs.count))
        } else {
            Issue.record("Expected completion-only stream at live tip")
        }

        // Simulate `droned` restart: reopen DroneJobEngine from disk and replay early spilled cursor!
        _ = await jobs.shutdown(timeout: 5)
        let restartedJobs = try DroneJobEngine(stateURL: stateURL, workspaces: registry, limits: limits)
        defer { Task { _ = await restartedJobs.shutdown(timeout: 5) } }
        let restartedTools = DroneJobToolEngine(jobs: restartedJobs)
        let postRestartReplay = try await restartedTools.attach(
            attachBody, context: attachCtx, protocolVersion: .v2
        )
        #expect(postRestartReplay.attached?.resynced == false)
        let postRestartOutputs: [DroneToolOutputBody] = try await collectStream(postRestartReplay.events).compactMap {
            if case .output(let body) = $0 { return body }
            return nil
        }
        #expect(postRestartOutputs == Array(outputs[resumeIndex...]))

        // Invalid offsets at valid sequence fail closed.
        await #expect(throws: DroneProtocolError.invalidState) {
            _ = try await restartedTools.attach(
                DroneToolAttachBody(
                    originalRequestID: requestID,
                    nextSequence: UInt64(resumeIndex),
                    offsets: DroneToolStreamOffsets(standardOutput: resumeOffset + 1)
                ),
                context: attachCtx,
                protocolVersion: .v2
            )
        }
        _ = await restartedJobs.shutdown(timeout: 5)
    }

    @Test("True retention rollover reports structured droppedBytes tail-resync under tools.v2 and outputGap under tools.v1")
    func retentionRolloverReportsDroppedBytesAndClientResyncs() async throws {
        let sandbox = try StreamingTestSandbox(prefix: "rex11-rollover")
        defer { sandbox.cleanup() }
        let workspaceID = UUID()
        let controllerID = UUID()
        let droneID = UUID()

        // Force real sidecar retention rollover while keeping compacted Base64 canonical JSON well within cap.
        var limits = DroneJobEngineLimits()
        limits.maximumHistoryEvents = 8
        limits.maximumHistoryOutputBytes = 2 * 1_024
        limits.maximumStoredRecordBytes = 8 * 1_024
        let store = try DroneJobStore(stateURL: sandbox.url.appendingPathComponent("store"), limits: limits)
        let requestID = UUID()
        let idempotencyKey = "rex11-rollover-job-0001"
        let created = try store.create(DroneJobCreate(
            controllerID: controllerID,
            idempotencyKey: idempotencyKey,
            request: DroneJobRequest(
                workspaceID: workspaceID,
                operation: .process(DroneProcessOperation(executablePath: "/usr/bin/true")),
                toolCorrelation: DroneJobToolCorrelation(
                    requestID: requestID,
                    idempotencyKey: idempotencyKey,
                    droneID: droneID
                )
            )
        )).snapshot
        try store.markRunning(id: created.id)
        let chunkPayload = Data(repeating: 0x61, count: 512)
        for _ in 0 ..< 25 {
            try store.appendOutput(id: created.id, stream: .standardOutput, data: chunkPayload)
        }
        try store.finish(
            id: created.id,
            state: .completed,
            result: .process(DroneProcessResult(
                exitCode: 0, signal: nil, standardOutputTruncated: false, standardErrorTruncated: false
            )),
            failure: nil
        )

        // Seeking at sequence 1 (512 bytes) after rollover: v1 fails with outputGap, v2 returns structured droppedBytes!
        #expect(throws: DroneJobError.outputGap) {
            _ = try store.seekOutputCursor(
                id: created.id,
                controllerID: controllerID,
                outputSequence: 1,
                offsets: DroneToolStreamOffsets(standardOutput: 512),
                outputLimit: DroneLimits.maxToolOperationBytes,
                isDiff: false,
                allowTailResync: false
            )
        }
        let resync = try store.seekOutputCursor(
            id: created.id,
            controllerID: controllerID,
            outputSequence: 1,
            offsets: DroneToolStreamOffsets(standardOutput: 512),
            outputLimit: DroneLimits.maxToolOperationBytes,
            isDiff: false,
            allowTailResync: true
        )
        #expect(resync.resynced && resync.droppedEvents > 0 && resync.droppedBytes.standardOutput > 0)
        #expect(resync.nextSequence == 1 + resync.droppedEvents)
        #expect(resync.offsets.standardOutput == 512 + resync.droppedBytes.standardOutput)

        // End-to-end DroneToolClient handles `.toolAttached(resynced: true)` seamlessly and exposes `droppedBytes`.
        let lease = makeToolContext(
            controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
            idempotencyKey: idempotencyKey
        ).lease
        let resyncTransport = TailResyncFakeTransport(lease: lease, droppedEvents: 3, droppedBytesPerEvent: 10)
        let client = try DroneToolClient(transport: resyncTransport, lease: lease, now: 1)
        #expect(client.supportsToolsV2)
        let observedAttached = LockedBox<DroneToolAttachedBody?>(nil)
        let receivedChunks = LockedBox<[DroneToolOutputBody]>([])
        let completion = try await client.run(
            DroneToolProcessRequest(executable: "printf", outputLimit: 1_024),
            idempotencyKey: "rex11-client-resync-0001",
            onAttached: { observedAttached.set($0) },
            onEvent: { event in
                if case .output(let body) = event {
                    receivedChunks.mutate { $0.append(body) }
                }
            }
        )
        let attached = try #require(observedAttached.get())
        #expect(attached.resynced && attached.droppedEvents == 3 && attached.droppedBytes.standardOutput == 30)
        #expect(completion.status == .succeeded && completion.finalSequence == 5)
        #expect(receivedChunks.get().map(\.sequence) == [0, 4])

        // Verify DroneToolClient rejects tampered/inconsistent droppedBytes from an adversarial server.
        let tamperedTransport = TailResyncFakeTransport(
            lease: lease, droppedEvents: 3, droppedBytesPerEvent: 10, tamperDroppedBytes: true
        )
        let tamperedClient = try DroneToolClient(transport: tamperedTransport, lease: lease, now: 1)
        await #expect(throws: DroneToolClientError.outputGap) {
            _ = try await tamperedClient.run(
                DroneToolProcessRequest(executable: "printf", outputLimit: 1_024),
                idempotencyKey: "rex11-client-tamper-0001"
            )
        }
    }

    @Test("DroneJobStore F_BARRIERFSYNC creation speed and coalesced launch+processGroup crash recovery")
    func jobStoreBarrierFsyncSpeedAndCrashRecovery() throws {
        let sandbox = try StreamingTestSandbox(prefix: "job-store-barrier")
        defer { sandbox.cleanup() }
        let controllerID = UUID()
        let workspaceID = UUID()
        var limits = DroneJobEngineLimits()
        limits.maximumJobsPerController = 256
        limits.maximumConcurrentJobs = 256

        // 1. Create 200 jobs and verify F_BARRIERFSYNC keeps persistence fast and crash-recoverable.
        let benchDir = sandbox.url.appendingPathComponent("bench-200", isDirectory: true)
        let store = try DroneJobStore(stateURL: benchDir, limits: limits)
        let req = DroneJobRequest(
            workspaceID: workspaceID,
            operation: .process(DroneProcessOperation(executablePath: "/usr/bin/true"))
        )
        let started = ContinuousClock.now
        for idx in 0 ..< 200 {
            _ = try store.create(DroneJobCreate(
                controllerID: controllerID,
                idempotencyKey: "barrier-create-\(idx)",
                request: req
            ))
        }
        let elapsed = ContinuousClock.now - started
        #expect(store.jobCount == 200)
        // Generous ceiling for loaded CI while proving F_BARRIERFSYNC eliminates blocking fsync stalls.
        #expect(elapsed < .seconds(2))

        // 2. Coalesced recordLaunchAndProcessGroup writes both barriers in ONE barrier sync and recovers cleanly.
        let recoveryDir = sandbox.url.appendingPathComponent("recovery", isDirectory: true)
        let seeded = try DroneJobStore(stateURL: recoveryDir, limits: limits)
        let coalescedJob = try seeded.create(DroneJobCreate(
            controllerID: controllerID, idempotencyKey: "coalesced-own-pgrp", request: req
        )).snapshot
        try seeded.markRunning(id: coalescedJob.id)
        try seeded.recordLaunchAndProcessGroup(
            id: coalescedJob.id,
            group: DroneProcessGroupRecord(groupID: getpgrp(), leaderStartSeconds: 0, leaderStartMicroseconds: 0)
        )
        #expect(seeded.sidecarBarrierFsyncCount == 1)

        // Crash after markLaunching (before processGroup recorded) still flags unverified group on recovery.
        let crashBeforeGroup = try seeded.create(DroneJobCreate(
            controllerID: controllerID, idempotencyKey: "crash-before-group", request: req
        )).snapshot
        try seeded.markRunning(id: crashBeforeGroup.id)
        try seeded.markLaunching(id: crashBeforeGroup.id)
        #expect(seeded.sidecarBarrierFsyncCount == 2)

        let recovered = try DroneJobStore(stateURL: recoveryDir, limits: limits)
        #expect(recovered.unverifiedProcessGroupCount == 2)
        #expect(try recovered.snapshot(id: coalescedJob.id, controllerID: controllerID).failure?.code == .workerRestarted)
        #expect(try recovered.snapshot(id: crashBeforeGroup.id, controllerID: controllerID).failure?.code == .workerRestarted)
    }
}

@Suite("DRONE-REX-11: Non-Blocking Cancellable Streaming Harvest")
struct DroneStreamingHarvestV2Tests {
    @Test("Off-actor harvest does not stall concurrent readArchive, authorizesController, or discardUnharvested")
    func offActorHarvestNeverStallsConcurrentActorCalls() async throws {
        let sandbox = try StreamingTestSandbox(prefix: "rex11-nonblocking-harvest")
        defer { sandbox.cleanup() }
        let workDir = try sandbox.makeDirectory("workspace")
        let stagingRoot = sandbox.url.appendingPathComponent("staging", isDirectory: true)
        try Data("existing-archive-data\n".utf8).write(to: workDir.appendingPathComponent("ready.txt"))
        try Data("slow-entry-1\n".utf8).write(to: workDir.appendingPathComponent("slow-a.txt"))
        try Data("slow-entry-2\n".utf8).write(to: workDir.appendingPathComponent("slow-b.txt"))

        let owner = UUID()
        let gate = PauseGate()
        let manager = DroneHarvestManager(
            stagingRoot: stagingRoot,
            onBeforeEntry: { path in
                if path == "slow-a.txt" { gate.pause() }
            }
        )

        // Stage one completed artifact first for concurrent `readArchive` + `authorizesController`.
        let staged = try await manager.harvest(
            workspaceRoot: workDir, workspaceId: "ws-existing", jobId: "job-ready",
            spec: DroneHarvestSpec(patterns: ["ready.txt"]), ownerControllerId: owner
        )
        _ = try await manager.harvest(
            workspaceRoot: workDir, workspaceId: "ws-discard", jobId: "job-drop",
            spec: DroneHarvestSpec(patterns: ["ready.txt"]), ownerControllerId: owner
        )

        let slowTask = Task {
            try await manager.harvest(
                workspaceRoot: workDir, workspaceId: "ws-slow", jobId: "job-slow",
                spec: DroneHarvestSpec(patterns: ["slow-*.txt"]), ownerControllerId: owner
            )
        }
        #expect(gate.waitUntilPaused(timeoutSeconds: 5))

        // While `slowTask` is actively executing off-actor, actor methods must respond immediately!
        let probeStart = ContinuousClock.now
        let authorized = await manager.authorizesController(owner, workspaceId: "ws-existing", jobId: "job-ready")
        let readResult = try await manager.readArchive(relativePath: staged.archivePath)
        let discarded = try await manager.discardUnharvested(workspaceId: "ws-discard")
        let probeElapsed = probeStart.duration(to: .now)

        #expect(authorized && !readResult.data.isEmpty && discarded == 1)
        #expect(probeElapsed < .milliseconds(500), "Concurrent actor calls stalled: \(probeElapsed)")

        gate.resume()
        let slowArtifact = try await slowTask.value
        #expect(slowArtifact.includedPaths == ["slow-a.txt", "slow-b.txt"])
    }

    @Test("cancelJob and shutdown(timeout:) cancel active harvests cleanly without wedging controls or storageHealthy")
    func cancelJobAndShutdownCancelActiveHarvestsCleanly() async throws {
        let sandbox = try StreamingTestSandbox(prefix: "rex11-harvest-cancel")
        defer { sandbox.cleanup() }
        let workspace = try sandbox.makeDirectory("workspace")
        let stagingRoot = sandbox.url.appendingPathComponent("staging", isDirectory: true)
        try Data("a\n".utf8).write(to: workspace.appendingPathComponent("item-1.txt"))
        try Data("b\n".utf8).write(to: workspace.appendingPathComponent("item-2.txt"))

        let workspaceID = UUID()
        let controllerID = UUID()
        let registry = try DroneWorkspaceRegistry(workspaces: [workspaceID: workspace])

        // 1. Mid-harvest cancelJob releases controls[id], marks job cancelled, and leaves no temp/archive files.
        let cancelGate = PauseGate()
        let cancelManager = DroneHarvestManager(
            stagingRoot: stagingRoot.appendingPathComponent("cancel-case", isDirectory: true),
            onBeforeEntry: { path in
                if path == "item-1.txt" { cancelGate.pause() }
            }
        )
        let cancelEngine = try DroneJobEngine(
            stateURL: sandbox.url.appendingPathComponent("jobs-cancel"),
            workspaces: registry,
            harvestManager: cancelManager
        )
        let cancelJob = try cancelEngine.createJob(DroneJobCreate(
            controllerID: controllerID,
            idempotencyKey: "rex11-cancel-harvest-0001",
            request: DroneJobRequest(
                workspaceID: workspaceID,
                operation: .process(DroneProcessOperation(executablePath: "/usr/bin/true")),
                harvest: DroneHarvestSpec(patterns: ["item-*.txt"])
            )
        ))
        #expect(cancelGate.waitUntilPaused(timeoutSeconds: 5))
        _ = try cancelEngine.cancelJob(id: cancelJob.id, controllerID: controllerID)
        cancelGate.resume()
        let cancelledSnap = try await waitForJobTerminal(
            id: cancelJob.id, controllerID: controllerID, engine: cancelEngine
        )
        #expect(cancelledSnap.state == .cancelled && cancelledSnap.harvestArtifact == nil)
        #expect(cancelEngine.runningJobCount == 0)
        #expect(await cancelEngine.shutdown(timeout: 2))

        // 2. Mid-harvest shutdown(timeout:) cancels active harvest and returns true without flipping storageHealthy.
        let shutdownGate = PauseGate()
        let shutdownManager = DroneHarvestManager(
            stagingRoot: stagingRoot.appendingPathComponent("shutdown-case", isDirectory: true),
            onBeforeEntry: { path in
                if path == "item-1.txt" { shutdownGate.pause() }
            }
        )
        let shutdownEngine = try DroneJobEngine(
            stateURL: sandbox.url.appendingPathComponent("jobs-shutdown"),
            workspaces: registry,
            harvestManager: shutdownManager
        )
        _ = try shutdownEngine.createJob(DroneJobCreate(
            controllerID: controllerID,
            idempotencyKey: "rex11-shutdown-harvest-0001",
            request: DroneJobRequest(
                workspaceID: workspaceID,
                operation: .process(DroneProcessOperation(executablePath: "/usr/bin/true")),
                harvest: DroneHarvestSpec(patterns: ["item-*.txt"])
            )
        ))
        #expect(shutdownGate.waitUntilPaused(timeoutSeconds: 5))
        let shutdownTask = Task { await shutdownEngine.shutdown(timeout: 3) }
        // Release the hook so the worker thread reaches its next cancellation check cleanly.
        try await Task.sleep(for: .milliseconds(50))
        shutdownGate.resume()
        let cleanShutdown = await shutdownTask.value
        #expect(cleanShutdown && shutdownEngine.runningJobCount == 0 && shutdownEngine.unverifiedProcessGroupCount == 0)
    }

    @Test("Deterministic USTAR/PAX archiver supports >100-byte paths, Unicode, 0o600 permissions, and all security caps")
    func deterministicUSTARPAXAndSecurityCaps() async throws {
        let sandbox = try StreamingTestSandbox(prefix: "rex11-ustar-pax")
        defer { sandbox.cleanup() }
        let workspace = try sandbox.makeDirectory("workspace")
        let staging = sandbox.url.appendingPathComponent("staging", isDirectory: true)
        let extractDir = try sandbox.makeDirectory("extract")

        // 1. Long >110-byte path + Unicode path (triggers PAX extended headers) + normal path.
        let longRelDir = "very-long-directory-segment-one/very-long-directory-segment-two/very-long-directory-segment-three"
        let longDirURL = try sandbox.makeDirectory("workspace/\(longRelDir)")
        let longFileRel = "\(longRelDir)/artifact-output-payload-with-long-name.txt"
        try Data("long-path-content\n".utf8).write(to: longDirURL.appendingPathComponent("artifact-output-payload-with-long-name.txt"))
        let unicodeRel = "café-résumé.txt"
        try Data("unicode-content\n".utf8).write(to: workspace.appendingPathComponent(unicodeRel))
        try Data("plain\n".utf8).write(to: workspace.appendingPathComponent("plain.txt"))

        let manager = DroneHarvestManager(stagingRoot: staging)
        let art1 = try await manager.harvest(
            workspaceRoot: workspace, workspaceId: "ws-det", jobId: "job-1",
            spec: DroneHarvestSpec(patterns: ["**/*.txt"])
        )
        // Mutate file mtime and harvest again: normalized uid/gid/mtime MUST yield byte-for-byte identical archive!
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
            ofItemAtPath: workspace.appendingPathComponent("plain.txt").path
        )
        let art2 = try await manager.harvest(
            workspaceRoot: workspace, workspaceId: "ws-det", jobId: "job-2",
            spec: DroneHarvestSpec(patterns: ["**/*.txt"])
        )
        #expect(art1.sha256 == art2.sha256 && art1.byteCount == art2.byteCount)
        let archiveURL = try await manager.resolveArchiveURL(forRelativePath: art1.archivePath)
        #expect(DroneFileSystem.hasMode(archiveURL, mode: 0o600))
        #expect(DroneFileSystem.hasMode(archiveURL.deletingLastPathComponent(), mode: 0o700))

        // Verify real `/usr/bin/tar` lists & extracts PAX long paths and Unicode filenames identically.
        let extractResult = try runToolSubprocess(
            executable: "/usr/bin/tar",
            arguments: ["-xf", archiveURL.path, "-C", extractDir.path]
        )
        #expect(extractResult.exitCode == 0)
        #expect(try String(contentsOf: extractDir.appendingPathComponent(longFileRel), encoding: .utf8) == "long-path-content\n")
        #expect(try String(contentsOf: extractDir.appendingPathComponent(unicodeRel), encoding: .utf8) == "unicode-content\n")
        #expect(try String(contentsOf: extractDir.appendingPathComponent("plain.txt"), encoding: .utf8) == "plain\n")

        // 2. Inode cycle, scan limit, depth limit, file count cap, and archive byte cap.
        let cycleDir = try sandbox.makeDirectory("cycle-ws/sub")
        try Data("ok\n".utf8).write(to: cycleDir.appendingPathComponent("ok.txt"))
        #expect(Darwin.symlink("..", cycleDir.appendingPathComponent("loop").path) == 0)
        let cycleArtifact = try await manager.harvest(
            workspaceRoot: sandbox.url.appendingPathComponent("cycle-ws"),
            workspaceId: "ws-cycle", jobId: "job-cycle",
            spec: DroneHarvestSpec(patterns: ["**/*.txt"])
        )
        #expect(cycleArtifact.includedPaths == ["sub/ok.txt"])

        let capConfig = DroneHarvestConfiguration(
            maxIncludedPaths: 2, maxArchiveBytes: 4_096, maxScannedEntries: 2, maxDirectoryDepth: 2
        )
        let cappedManager = DroneHarvestManager(stagingRoot: staging.appendingPathComponent("caps"), configuration: capConfig)
        #expect(DroneHarvestConfiguration.default.maxScannedEntries == 100_000)
        #expect(DroneHarvestConfiguration.default.maxDirectoryDepth == 64)
        #expect(DroneHarvestConfiguration.default.maxIncludedPaths == 1_024)
        #expect(DroneHarvestConfiguration.default.maxArchiveBytes == 64 * 1_024 * 1_024)

        let scanWS = try sandbox.makeDirectory("scan-ws")
        try Data("1".utf8).write(to: scanWS.appendingPathComponent("a.txt"))
        try Data("2".utf8).write(to: scanWS.appendingPathComponent("b.txt"))
        try Data("3".utf8).write(to: scanWS.appendingPathComponent("c.txt"))
        await #expect(throws: DroneHarvestError.scanLimitExceeded) {
            _ = try await cappedManager.harvest(
                workspaceRoot: scanWS, workspaceId: "ws-scan", jobId: "job-scan",
                spec: DroneHarvestSpec(patterns: ["*.txt"])
            )
        }

        let filesCapManager = DroneHarvestManager(
            stagingRoot: staging.appendingPathComponent("files-cap"),
            configuration: DroneHarvestConfiguration(maxIncludedPaths: 2, maxScannedEntries: 100)
        )
        await #expect(throws: DroneHarvestError.tooManyMatchedFiles(count: 3, limit: 2)) {
            _ = try await filesCapManager.harvest(
                workspaceRoot: scanWS, workspaceId: "ws-files", jobId: "job-files",
                spec: DroneHarvestSpec(patterns: ["*.txt"])
            )
        }

        let sizeWS = try sandbox.makeDirectory("size-ws")
        try Data(repeating: 0x5A, count: 5_000).write(to: sizeWS.appendingPathComponent("big.bin"))
        let sizeCapManager = DroneHarvestManager(
            stagingRoot: staging.appendingPathComponent("size-cap"),
            configuration: DroneHarvestConfiguration(maxArchiveBytes: 4_096)
        )
        await #expect(throws: DroneHarvestError.archiveTooLarge(bytes: 5_000, limit: 4_096)) {
            _ = try await sizeCapManager.harvest(
                workspaceRoot: sizeWS, workspaceId: "ws-size", jobId: "job-size",
                spec: DroneHarvestSpec(patterns: ["big.bin"])
            )
        }

        let depthWS = try sandbox.makeDirectory("depth-ws")
        let deepDir = try sandbox.makeDirectory("depth-ws/d1/d2/d3")
        try Data("too-deep\n".utf8).write(to: deepDir.appendingPathComponent("deep.txt"))
        try Data("shallow\n".utf8).write(to: depthWS.appendingPathComponent("d1/ok.txt"))
        let depthManager = DroneHarvestManager(
            stagingRoot: staging.appendingPathComponent("depth-cap"),
            configuration: DroneHarvestConfiguration(maxDirectoryDepth: 2)
        )
        let depthArtifact = try await depthManager.harvest(
            workspaceRoot: depthWS, workspaceId: "ws-depth", jobId: "job-depth",
            spec: DroneHarvestSpec(patterns: ["**/*.txt"])
        )
        #expect(depthArtifact.includedPaths == ["d1/ok.txt"])
    }

    @Test("End-to-end toolRun(harvest:workspaceKey:) produces chunked toolRead archive and gates zstd to tools.v2")
    func endToEndToolRunHarvestAndZstdUnderToolsV2() async throws {
        let sandbox = try StreamingTestSandbox(prefix: "rex11-e2e-harvest")
        defer { sandbox.cleanup() }
        let workspace = try sandbox.makeDirectory("workspace")
        let staging = sandbox.url.appendingPathComponent("staging", isDirectory: true)
        let manager = DroneHarvestManager(stagingRoot: staging)

        let syncedWorktree = try sandbox.makeDirectory("synced-repo")
        let workspaceID = DroneWorkspaceIDs.default
        let controllerID = UUID()
        let droneID = UUID()
        let registry = try DroneWorkspaceRegistry(workspaces: [workspaceID: workspace])
        try registry.registerSyncedWorktree(syncedWorktree, forWorkspaceId: "repo-rex11", mappedWorkspaceID: workspaceID)
        let jobEngine = try DroneJobEngine(
            stateURL: sandbox.url.appendingPathComponent("e2e-jobs"),
            workspaces: registry,
            harvestManager: manager
        )
        defer { Task { _ = await jobEngine.shutdown(timeout: 5) } }
        let toolEngine = DroneJobToolEngine(jobs: jobEngine, harvestManager: manager)

        let e2eReq = DroneToolProcessRequest(
            executable: "sh",
            arguments: ["-c", "mkdir -p out && printf 'e2e-harvest-ok\\n' > out/result.txt"],
            workspaceKey: "repo-rex11",
            harvest: DroneHarvestSpec(patterns: ["out/result.txt"])
        )
        let e2eEvents = try await collectStream(toolEngine.run(
            e2eReq,
            context: makeToolContext(
                controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
                idempotencyKey: "rex11-e2e-harvest-0001"
            ),
            protocolVersion: .v2
        ))
        guard case .completed(let e2eCompletion)? = e2eEvents.last else {
            Issue.record("Missing end-to-end toolRun completion")
            return
        }
        let e2eArtifact = try #require(e2eCompletion.harvestArtifact)
        #expect(e2eArtifact.workspaceId == "repo-rex11" && e2eArtifact.includedPaths == ["out/result.txt"])

        var downloaded = Data()
        var readOffset: UInt64 = 0
        while true {
            let chunk = try await toolEngine.read(
                DroneToolReadRequest(path: e2eArtifact.archivePath, maxBytes: 512, offset: readOffset),
                context: makeToolContext(
                    controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
                    idempotencyKey: "rex11-e2e-read-\(readOffset)"
                )
            )
            downloaded.append(chunk.data)
            readOffset += UInt64(chunk.data.count)
            if !chunk.truncated { break }
        }
        #expect(downloaded.count == e2eArtifact.byteCount)
        #expect(DroneGitBundleSyncValidation.sha256Hex(downloaded) == e2eArtifact.sha256)

        // Optional zstd harvest compression gated to tools.v2.
        let zstdReq = DroneToolProcessRequest(
            executable: "sh",
            arguments: ["-c", "printf 'zstd-harvest-body\\n' > out/zstd.txt"],
            workspaceKey: "repo-rex11",
            harvest: DroneHarvestSpec(patterns: ["out/zstd.txt"], compression: .zstd)
        )
        await #expect(throws: DroneProtocolError.negotiationFailed) {
            _ = try await toolEngine.run(
                zstdReq,
                context: makeToolContext(
                    controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
                    idempotencyKey: "rex11-zstd-v1-reject-001"
                ),
                protocolVersion: .v1
            )
        }
        if let zstdPath = DroneHarvestStreamer.resolveZstdExecutable(override: nil) {
            let zstdEvents = try await collectStream(toolEngine.run(
                zstdReq,
                context: makeToolContext(
                    controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
                    idempotencyKey: "rex11-zstd-v2-ok-0001"
                ),
                protocolVersion: .v2
            ))
            guard case .completed(let zstdDone)? = zstdEvents.last,
                  let zstdArtifact = zstdDone.harvestArtifact else {
                Issue.record("Missing zstd harvest artifact")
                return
            }
            #expect(zstdArtifact.compression == .zstd && zstdArtifact.archivePath.hasSuffix("harvest.tar.zst"))
            let readZst = try await toolEngine.read(
                DroneToolReadRequest(path: zstdArtifact.archivePath, maxBytes: DroneLimits.maxToolReadBytes),
                context: makeToolContext(
                    controllerID: controllerID, droneID: droneID, workspaceID: workspaceID,
                    idempotencyKey: "rex11-zstd-read-0001"
                )
            )
            #expect(!readZst.truncated && readZst.data.count == zstdArtifact.byteCount)
            #expect(Array(readZst.data.prefix(4)) == [0x28, 0xB5, 0x2F, 0xFD])
            #expect(DroneGitBundleSyncValidation.sha256Hex(readZst.data) == zstdArtifact.sha256)
            let zstFile = sandbox.url.appendingPathComponent("downloaded.tar.zst")
            try readZst.data.write(to: zstFile)
            let decompressed = try runToolSubprocess(
                executable: zstdPath, arguments: ["-d", "--stdout", zstFile.path]
            )
            #expect(decompressed.exitCode == 0)
            let rawTar = sandbox.url.appendingPathComponent("decompressed.tar")
            try decompressed.stdout.write(to: rawTar)
            let zstExtract = try sandbox.makeDirectory("zst-extract")
            let untar = try runToolSubprocess(
                executable: "/usr/bin/tar", arguments: ["-xf", rawTar.path, "-C", zstExtract.path]
            )
            #expect(untar.exitCode == 0)
            #expect(try String(contentsOf: zstExtract.appendingPathComponent("out/zstd.txt"), encoding: .utf8) == "zstd-harvest-body\n")
        }
        _ = await jobEngine.shutdown(timeout: 5)
    }
}

// MARK: - Test Support Helpers

private struct StreamingTestSandbox {
    let url: URL

    init(prefix: String) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: dir)
        url = dir
    }

    func makeDirectory(_ relativePath: String) throws -> URL {
        let dir = url.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: dir)
        return dir
    }

    func cleanup() { try? FileManager.default.removeItem(at: url) }
}

private final class PauseGate: @unchecked Sendable {
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func pause() {
        entered.signal()
        _ = released.wait(timeout: .now() + 10)
    }

    func waitUntilPaused(timeoutSeconds: TimeInterval) -> Bool {
        entered.wait(timeout: .now() + timeoutSeconds) == .success
    }

    func resume() {
        released.signal()
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
    func mutate(_ transform: (inout Value) -> Void) { lock.withLock { transform(&value) } }
}

private actor TailResyncFakeTransport: DroneToolTransport {
    let authenticatedControllerID: UUID
    let authenticatedDroneID: UUID
    let capabilities: Set<String> = ["terminal.v1", "tools.v1", "tools.v2"]

    private let lease: DroneToolLease
    private let droppedEvents: UInt64
    private let droppedBytesPerEvent: UInt64
    private let tamperDroppedBytes: Bool
    private var originalRequestID: UUID?
    private var originalKey: String?

    init(
        lease: DroneToolLease,
        droppedEvents: UInt64,
        droppedBytesPerEvent: UInt64,
        tamperDroppedBytes: Bool = false
    ) {
        self.lease = lease
        authenticatedControllerID = lease.controllerID
        authenticatedDroneID = lease.droneID
        self.droppedEvents = droppedEvents
        self.droppedBytesPerEvent = droppedBytesPerEvent
        self.tamperDroppedBytes = tamperDroppedBytes
    }

    func perform(_ request: DroneEnvelope) async throws -> AsyncThrowingStream<DroneEnvelope, Error> {
        guard let reqID = request.requestID, let key = request.idempotencyKey else {
            throw DroneProtocolError.malformedMessage
        }
        if request.kind == .toolRun {
            originalRequestID = reqID
            originalKey = key
            let firstChunk = Data(repeating: 0x30, count: Int(droppedBytesPerEvent))
            return AsyncThrowingStream { continuation in
                continuation.yield(DroneEnvelope(
                    kind: .toolAccepted, requestID: reqID, lease: lease, idempotencyKey: key
                ))
                continuation.yield(DroneEnvelope(
                    kind: .toolOutput, requestID: reqID, lease: lease, idempotencyKey: key,
                    body: .toolOutput(DroneToolOutputBody(
                        sequence: 0, offset: 0, stream: .standardOutput, data: firstChunk, truncated: false
                    ))
                ))
                continuation.finish(throwing: DroneProtocolError.disconnected)
            }
        }
        guard request.kind == .toolAttach,
              case .toolAttach(let attach) = request.body,
              let opID = originalRequestID, let opKey = originalKey
        else { throw DroneProtocolError.invalidIdentifier }

        let nextSeq = attach.nextSequence + droppedEvents
        let droppedStd = droppedEvents * droppedBytesPerEvent
        let nextOffset = attach.offsets.standardOutput + droppedStd
        let reportedDropped = tamperDroppedBytes ? (droppedStd + 1) : droppedStd
        let tailChunk = Data(repeating: 0x31, count: Int(droppedBytesPerEvent))
        let attached = DroneToolAttachedBody(
            resynced: true,
            nextSequence: nextSeq,
            offsets: DroneToolStreamOffsets(standardOutput: nextOffset),
            droppedBytes: DroneToolStreamOffsets(standardOutput: reportedDropped),
            droppedEvents: droppedEvents
        )
        return AsyncThrowingStream { continuation in
            continuation.yield(DroneEnvelope(
                kind: .toolAttached, requestID: reqID, lease: lease, idempotencyKey: key,
                body: .toolAttached(attached)
            ))
            continuation.yield(DroneEnvelope(
                kind: .toolOutput, requestID: opID, lease: lease, idempotencyKey: opKey,
                body: .toolOutput(DroneToolOutputBody(
                    sequence: nextSeq, offset: nextOffset, stream: .standardOutput,
                    data: tailChunk, truncated: false
                ))
            ))
            continuation.yield(DroneEnvelope(
                kind: .toolCompletion, requestID: opID, lease: lease, idempotencyKey: opKey,
                body: .toolCompletion(DroneToolCompletionBody(
                    status: .succeeded, exitCode: 0, finalSequence: nextSeq + 1,
                    droppedBytes: DroneToolStreamOffsets(standardOutput: droppedStd)
                ))
            ))
            continuation.finish()
        }
    }
}

private func makeToolContext(
    controllerID: UUID,
    droneID: UUID,
    workspaceID: UUID,
    requestID: UUID = UUID(),
    idempotencyKey: String
) -> DroneToolRequestContext {
    DroneToolRequestContext(
        lease: DroneToolLease(
            id: UUID(),
            controllerID: controllerID,
            droneID: droneID,
            jobID: DroneJobID(),
            workspaceID: workspaceID,
            expiresAt: Date().timeIntervalSince1970 + 600
        ),
        requestID: requestID,
        idempotencyKey: idempotencyKey
    )
}

private func collectStream(
    _ stream: AsyncThrowingStream<DroneToolEvent, Error>
) async throws -> [DroneToolEvent] {
    var events: [DroneToolEvent] = []
    for try await event in stream { events.append(event) }
    return events
}

private func waitForJobTerminal(
    id: DroneJobID,
    controllerID: UUID,
    engine: DroneJobEngine,
    timeoutSeconds: TimeInterval = 10
) async throws -> DroneJobSnapshot {
    let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
    var lastSequence: UInt64 = 0
    while ContinuousClock.now < deadline {
        let snapshot = try engine.snapshot(id: id, controllerID: controllerID)
        if snapshot.state.isTerminal { return snapshot }
        lastSequence = snapshot.latestSequence
        await engine.waitForChange(id: id, controllerID: controllerID, afterSequence: lastSequence)
    }
    Issue.record("Timed out waiting for job \(id.rawValue) to finish")
    return try engine.snapshot(id: id, controllerID: controllerID)
}

private func runToolSubprocess(
    executable: String,
    arguments: [String]
) throws -> (exitCode: Int32, stdout: Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let outPipe = Pipe()
    process.standardOutput = outPipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = outPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, data)
}
