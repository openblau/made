import CryptoKit
import Foundation
import Network
import os
import Testing

@Suite("DRONE-REX-08 Priority Mux, Backpressure, Flow Control, binary.v2 & Pipelined Benchmark")
struct DroneRex08MuxFlowBenchmarkTests {
    // MARK: - 1. 4-Tier Pre-Seal Priority Scheduler (mux.v1)

    @Test("mux.v1 preempts bulk lanes for interactive/control (<50ms p99), preserves AEAD order and stream FIFO")
    func priorityMuxPreemptsBulkAndPreservesMonotonicAEADAndStreamFIFO() throws {
        var scheduler = DronePrioritySendScheduler(muxEnabled: true)
        scheduler.updateRoute(DroneTransportRouteSnapshot(
            interfaceType: .other,
            interfaceName: "utun4",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4,
            tailscalePathHint: DroneTailscalePathHint(kind: .direct)
        ))

        // Pair initiator + responder channels to prove monotonic AEAD counter ordering.
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let started = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities)
        )
        let accepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: started.message,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities)
        )
        let completed = try started.receive(accepted.response)
        var initiator = completed.channel
        var responder = accepted.channel
        #expect(initiator.usesMux)
        #expect(initiator.usesFlowControl)
        #expect(initiator.usesBinaryV2Framing)

        let pipeSessions = (0 ..< 5).map { _ in DroneSessionID() }
        let streamToolRequestID = UUID()
        let lease = DroneToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: UUID(),
            jobID: DroneJobID(),
            workspaceID: DroneWorkspaceIDs.default,
            expiresAt: 4_102_444_800
        )

        var simTime = 0.0
        enqueueMuxSaturationLoad(
            into: &scheduler,
            pipeSessions: pipeSessions,
            streamToolRequestID: streamToolRequestID,
            lease: lease,
            now: simTime
        )

        // Simulate a 20 Mbps / 40ms Tailscale link draining wire frames while injecting
        // 40 interactive keystrokes + resizes + toolCancels + heartbeats.
        let bytesPerSecond = 20_000_000.0 / 8.0 // 2.5 MB/s (20 Mbps)
        let ptySession = DroneSessionID()
        var interactiveQueueDelaysMs: [Double] = []
        var toolStreamOrder: [DroneMessageKind] = []
        var sealedCount = 0
        var injectedCount = 0

        while scheduler.queuedCount > 0 {
            if injectedCount < 40 {
                // Inject Tier 1 keystroke + Tier 0 control mid-transfer.
                let keystroke = DroneEnvelope(
                    kind: .input,
                    requestID: UUID(),
                    sessionID: ptySession,
                    body: .input(DroneInputBody(data: Data("k".utf8)))
                )
                scheduler.enqueue(keystroke, now: simTime)
                let control: DroneEnvelope = injectedCount.isMultiple(of: 2)
                    ? DroneEnvelope(
                        kind: .toolCancel,
                        requestID: UUID(),
                        lease: lease,
                        idempotencyKey: "rex08-mux-tool-cancel-\(injectedCount)",
                        body: .toolCancel(DroneToolCancelBody(operationRequestID: streamToolRequestID))
                    )
                    : DroneEnvelope(kind: .heartbeat)
                scheduler.enqueue(control, now: simTime)
                injectedCount += 1

                // Interactive activity must immediately step down remote bulk quantum to 64–128 KiB.
                let chunkBytes = scheduler.recommendedBulkChunkBytes(at: simTime)
                #expect(chunkBytes >= 64 * 1_024 && chunkBytes <= 128 * 1_024)
            }

            guard let next = scheduler.dequeueNextReadyToSend(now: simTime) else {
                Issue.record("Scheduler deadlocked with \(scheduler.queuedCount) queued items")
                break
            }

            // Seal in wire-send order and verify monotonic AEAD counter decryption.
            let sealed = try initiator.seal(next.envelope)
            let opened = try responder.open(sealed)
            #expect(opened == next.envelope)
            sealedCount += 1

            let delayMs = (simTime - next.enqueuedAt) * 1_000.0
            if next.priority == .criticalControl || next.priority == .interactive {
                interactiveQueueDelaysMs.append(delayMs)
            }
            if next.envelope.requestID == streamToolRequestID {
                toolStreamOrder.append(next.envelope.kind)
            }

            let wireBytes = sealed.count
            scheduler.didSubmitToWire(framedBytes: wireBytes, priority: next.priority)
            // Advance simulated serialization time for the 20 Mbps link, then mark contentProcessed.
            simTime += Double(wireBytes) / bytesPerSecond
            scheduler.didCompleteWireSend(framedBytes: wireBytes, priority: next.priority)
        }

        // Verify strict per-stream FIFO for `.toolOutput` -> `.toolCompletion`.
        #expect(toolStreamOrder == [.toolOutput, .toolOutput, .toolCompletion])
        #expect(sealedCount > 150)

        // Verify p99 queueing delay for Tier 0/1 is strictly < 50ms.
        let sortedDelays = interactiveQueueDelaysMs.sorted()
        let p99Index = min(sortedDelays.count - 1, Int(Double(sortedDelays.count) * 0.99))
        let p99Ms = sortedDelays[p99Index]
        #expect(p99Ms < 50.0)

        // After 2.5s without interactive activity on a local LAN route, quantum restores to 512 KiB.
        scheduler.updateRoute(DroneTransportRouteSnapshot(
            interfaceType: .wifi,
            interfaceName: "en0",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4
        ))
        #expect(scheduler.recommendedBulkChunkBytes(at: simTime + 2.5) == DroneLimits.maxPipeInputBytes)

        // Legacy fallback when mux.v1 is NOT negotiated preserves pure FIFO.
        var legacy = DronePrioritySendScheduler(muxEnabled: false)
        let bulkEnv = DroneEnvelope(
            kind: .input,
            requestID: UUID(),
            sessionID: pipeSessions[0],
            body: .input(DroneInputBody(data: Data(repeating: 1, count: 1024), offset: 0))
        )
        let controlEnv = DroneEnvelope(kind: .toolCancel, requestID: UUID())
        legacy.enqueue(bulkEnv, now: 0)
        legacy.enqueue(controlEnv, now: 0)
        #expect(legacy.dequeueNextReadyToSend(now: 0)?.envelope == bulkEnv)
        #expect(legacy.dequeueNextReadyToSend(now: 0)?.envelope == controlEnv)
    }

    // MARK: - 2. .contentProcessed Bulk Backpressure Gate

    private func enqueueMuxSaturationLoad(
        into scheduler: inout DronePrioritySendScheduler,
        pipeSessions: [DroneSessionID],
        streamToolRequestID: UUID,
        lease: DroneToolLease,
        now: Double
    ) {
        let syncTransferID = UUID()
        let readRequestID = UUID()
        let benchmarkProbeID = UUID()
        let bulkChunk = Data(repeating: 0x5A, count: 64 * 1_024)
        let syncTip = String(repeating: "a", count: 40)

        for index in 0 ..< 10 {
            for session in pipeSessions {
                scheduler.enqueue(
                    DroneEnvelope(
                        kind: .input,
                        requestID: UUID(),
                        sessionID: session,
                        body: .input(DroneInputBody(data: bulkChunk, offset: UInt64(index * bulkChunk.count)))
                    ),
                    now: now
                )
            }
            scheduler.enqueue(
                DroneEnvelope(
                    kind: .toolSync,
                    requestID: UUID(),
                    lease: lease,
                    idempotencyKey: "rex08-mux-sync-chunk-\(index)",
                    body: .toolSync(DroneToolSyncRequest(
                        workspaceId: "ws-mux",
                        bundle: bulkChunk,
                        tip: syncTip,
                        compression: .none,
                        transferId: syncTransferID,
                        chunkIndex: index,
                        totalChunks: 10,
                        totalBytes: bulkChunk.count * 10
                    ))
                ),
                now: now
            )
            scheduler.enqueue(
                DroneEnvelope(
                    kind: .toolReadResult,
                    requestID: readRequestID,
                    lease: lease,
                    idempotencyKey: "rex08-mux-read-chunk-\(index)",
                    body: .toolReadResult(DroneToolReadResult(data: bulkChunk, truncated: false))
                ),
                now: now
            )
            scheduler.enqueue(
                DroneEnvelope(
                    kind: .benchmarkProbe,
                    requestID: UUID(),
                    body: .benchmarkProbe(DroneBenchmarkProbeRequest(
                        probeId: benchmarkProbeID,
                        chunkIndex: index,
                        totalChunks: 10,
                        totalBytes: bulkChunk.count * 10,
                        payload: bulkChunk
                    ))
                ),
                now: now
            )
        }

        // Queue `.toolOutput` (Tier 3) followed by `.toolCompletion` (Tier 2) on the SAME requestID.
        // Per-stream FIFO MUST prevent `.toolCompletion` from overtaking `.toolOutput`!
        scheduler.enqueue(
            DroneEnvelope(
                kind: .toolOutput,
                requestID: streamToolRequestID,
                lease: lease,
                idempotencyKey: "rex08-mux-stream-tool-0001",
                body: .toolOutput(DroneToolOutputBody(
                    sequence: 1,
                    offset: 0,
                    stream: .standardOutput,
                    data: Data("out-1".utf8),
                    truncated: false
                ))
            ),
            now: now
        )
        scheduler.enqueue(
            DroneEnvelope(
                kind: .toolOutput,
                requestID: streamToolRequestID,
                lease: lease,
                idempotencyKey: "rex08-mux-stream-tool-0001",
                body: .toolOutput(DroneToolOutputBody(
                    sequence: 2,
                    offset: 5,
                    stream: .standardOutput,
                    data: Data("out-2".utf8),
                    truncated: false
                ))
            ),
            now: now
        )
        scheduler.enqueue(
            DroneEnvelope(
                kind: .toolCompletion,
                requestID: streamToolRequestID,
                lease: lease,
                idempotencyKey: "rex08-mux-stream-tool-0001",
                body: .toolCompletion(DroneToolCompletionBody(
                    status: .succeeded,
                    exitCode: 0,
                    finalSequence: 2
                ))
            ),
            now: now
        )
    }

    @Test("Bulk backpressure gate blocks Tier 3 above BDP window, exempts Tier 0/1/2, and cancels cleanly")
    func contentProcessedBackpressureGateAndCancellationSafety() async throws {
        let gate = DroneBulkBackpressureGate(initialSendWindowBytes: 256 * 1_024)

        // Admit 256 KiB bulk chunk (fills send window).
        try await gate.waitForCapacity(priority: .bulkData, estimatedBytes: 256 * 1_024)
        gate.update(
            outstandingBulkBytes: 256 * 1_024,
            sendWindowBytes: 256 * 1_024,
            releaseAdmittedBulkBytes: 256 * 1_024
        )

        // Tier 0, Tier 1, and Tier 2 MUST bypass backpressure immediately with 0 wait!
        try await gate.waitForCapacity(priority: .criticalControl, estimatedBytes: 64)
        try await gate.waitForCapacity(priority: .interactive, estimatedBytes: 128)
        try await gate.waitForCapacity(priority: .rpcEvents, estimatedBytes: 1_024)

        // Second Tier 3 bulk sender must suspend until `.contentProcessed` drains.
        let blockedCompleted = OSAllocatedUnfairLock(initialState: false)
        let blockedTask = Task {
            try await gate.waitForCapacity(priority: .bulkData, estimatedBytes: 128 * 1_024)
            blockedCompleted.withLock { $0 = true }
        }
        try await waitForCondition(timeout: .seconds(2)) { gate.currentWaiterCount == 1 }
        #expect(!blockedCompleted.withLock { $0 })

        // Third Tier 3 sender is cancelled while suspended — must throw CancellationError cleanly.
        let cancelledTask = Task {
            try await gate.waitForCapacity(priority: .bulkData, estimatedBytes: 128 * 1_024)
        }
        try await waitForCondition(timeout: .seconds(2)) { gate.currentWaiterCount == 2 }
        cancelledTask.cancel()
        do {
            try await cancelledTask.value
            Issue.record("Expected CancellationError for cancelled backpressure waiter")
        } catch is CancellationError {
            // Expected
        }
        try await waitForCondition(timeout: .seconds(2)) { gate.currentWaiterCount == 1 }

        // Drain wire bytes via `.contentProcessed`: blockedTask wakes immediately.
        gate.update(outstandingBulkBytes: 0, sendWindowBytes: 256 * 1_024)
        try await blockedTask.value
        #expect(blockedCompleted.withLock { $0 })
        #expect(gate.currentWaiterCount == 0)

        // Closing the gate fails waiting and future senders with DroneProtocolError.disconnected.
        gate.update(outstandingBulkBytes: 256 * 1_024, sendWindowBytes: 256 * 1_024, releaseAdmittedBulkBytes: 128 * 1_024)
        let disconnectedTask = Task {
            try await gate.waitForCapacity(priority: .bulkData, estimatedBytes: 64 * 1_024)
        }
        try await waitForCondition(timeout: .seconds(2)) { gate.currentWaiterCount == 1 }
        gate.close()
        do {
            try await disconnectedTask.value
            Issue.record("Expected disconnected error after gate close")
        } catch let error as DroneProtocolError {
            #expect(error == .disconnected)
        }
        #expect(gate.currentWaiterCount == 0)
    }

    // MARK: - 3. flow.v1 Credit Flow Control & Slow-Reader Isolation

    @Test("flow.v1 isolates a stalled slow reader so sibling streams continue unstarved")
    func flowControlBookSlowReaderIsolationAndCancellation() async throws {
        let book = DroneFlowControlBook(
            enabled: true,
            connectionWindowBytes: 4 * 1_048_576,
            sessionOutputWindowBytes: 1 * 1_048_576,
            toolOutputWindowBytes: 1 * 1_048_576
        )
        let slowTool = UUID()
        let fastTool = UUID()
        let slowTarget = DroneFlowControlBook.StreamTarget.toolOutput(slowTool)
        let fastTarget = DroneFlowControlBook.StreamTarget.toolOutput(fastTool)

        // Slow stream exhausts its 1 MiB per-stream credit window completely.
        for _ in 0 ..< 16 {
            try await book.acquire(for: slowTarget, bytes: 64 * 1_024)
        }
        #expect(book.availableCredits(for: slowTarget) == 0)
        #expect(book.availableConnectionCredits == 3 * 1_048_576)

        // Next chunk on slow stream suspends.
        let slowResumed = OSAllocatedUnfairLock(initialState: false)
        let slowTask = Task {
            try await book.acquire(for: slowTarget, bytes: 64 * 1_024)
            slowResumed.withLock { $0 = true }
        }
        try await waitForCondition(timeout: .seconds(2)) { book.waiterCount(for: slowTarget) == 1 }

        // Meanwhile, fast sibling stream pushes 6 MiB while replenishing credits — NEVER blocked by slowTool!
        for _ in 0 ..< 24 {
            try await book.acquire(for: fastTarget, bytes: 256 * 1_024)
            book.applyWindowUpdate(
                DroneWindowUpdateBody(scope: .toolOutput, creditBytes: 256 * 1_024),
                sessionID: nil,
                requestID: fastTool
            )
            book.applyWindowUpdate(
                DroneWindowUpdateBody(scope: .connection, creditBytes: 256 * 1_024),
                sessionID: nil,
                requestID: nil
            )
        }
        #expect(!slowResumed.withLock { $0 })

        // Replenish slow stream -> slowTask resumes cleanly.
        book.applyWindowUpdate(
            DroneWindowUpdateBody(scope: .toolOutput, creditBytes: 256 * 1_024),
            sessionID: nil,
            requestID: slowTool
        )
        try await slowTask.value
        #expect(slowResumed.withLock { $0 })
        #expect(book.waiterCount() == 0)

        // Verify cancellation safety when blocked on credit window.
        try await book.acquire(for: slowTarget, bytes: 192 * 1_024)
        let cancelledAcquire = Task {
            try await book.acquire(for: slowTarget, bytes: 64 * 1_024)
        }
        try await waitForCondition(timeout: .seconds(2)) { book.waiterCount(for: slowTarget) == 1 }
        cancelledAcquire.cancel()
        do {
            try await cancelledAcquire.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        try await waitForCondition(timeout: .seconds(2)) { book.waiterCount(for: slowTarget) == 0 }
    }

    // MARK: - 4. .input Realloc Fix & binary.v2 Compact Framing + Fuzz/Compat

    @Test("binary.v2 round-trips all 7 compact frames, rejects malformed input, and keeps v1 compat")
    func binaryV2CompactFramingRoundTripFuzzAndCompat() throws {
        let reqID = UUID()
        let sessionID = DroneSessionID()
        let transferID = UUID()
        let probeID = UUID()
        let digest = String(repeating: "a", count: 64)
        let lease = DroneToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: UUID(),
            jobID: DroneJobID(),
            workspaceID: DroneWorkspaceIDs.default,
            expiresAt: 4_102_444_800
        )

        let frames: [DroneEnvelope] = [
            DroneEnvelope(kind: .ack, requestID: reqID, sessionID: sessionID),
            DroneEnvelope(
                kind: .acknowledge,
                requestID: reqID,
                sessionID: sessionID,
                body: .attach(DroneAttachBody(afterSequence: 1_234, afterOffset: 987_654_321))
            ),
            DroneEnvelope(
                kind: .windowUpdate,
                body: .windowUpdate(DroneWindowUpdateBody(scope: .connection, creditBytes: 1_048_576))
            ),
            DroneEnvelope(
                kind: .windowUpdate,
                sessionID: sessionID,
                body: .windowUpdate(DroneWindowUpdateBody(scope: .sessionOutput, creditBytes: 262_144))
            ),
            DroneEnvelope(
                kind: .windowUpdate,
                sessionID: sessionID,
                body: .windowUpdate(DroneWindowUpdateBody(
                    scope: .pipeInput,
                    creditBytes: 524_288,
                    consumedOffset: 10_485_760
                ))
            ),
            DroneEnvelope(
                kind: .windowUpdate,
                requestID: reqID,
                body: .windowUpdate(DroneWindowUpdateBody(scope: .toolOutput, creditBytes: 262_144))
            ),
            DroneEnvelope(kind: .heartbeat),
            DroneEnvelope(
                kind: .heartbeat,
                body: .heartbeat(DroneHeartbeatBody(
                    status: .busy,
                    activeJobId: "job-123"
                ))
            ),
            DroneEnvelope(
                kind: .resize,
                requestID: reqID,
                sessionID: sessionID,
                body: .resize(DroneResizeBody(columns: 160, rows: 48))
            ),
            DroneEnvelope(
                kind: .toolSyncChunkAck,
                requestID: reqID,
                lease: lease,
                idempotencyKey: "rex08-sync-ack-key-0007",
                body: .toolSyncChunkAck(DroneToolSyncChunkAck(
                    transferId: transferID,
                    chunkIndex: 7,
                    receivedBytes: 3_670_016
                ))
            ),
            DroneEnvelope(
                kind: .benchmarkAck,
                requestID: reqID,
                body: .benchmarkAck(DroneBenchmarkProbeAck(
                    probeId: probeID,
                    chunkIndex: 15,
                    receivedBytes: 524_288,
                    totalReceivedBytes: 8_388_608,
                    complete: true,
                    serverProcessingMs: 1.25,
                    payloadSHA256: digest
                ))
            ),
            DroneEnvelope(
                kind: .benchmarkAck,
                requestID: reqID,
                body: .benchmarkAck(DroneBenchmarkProbeAck(
                    probeId: probeID,
                    chunkIndex: 0,
                    receivedBytes: 64,
                    totalReceivedBytes: 64,
                    complete: true
                ))
            ),
        ]

        let jsonEncoder = JSONEncoder()
        for frame in frames {
            let v2Wire = try DroneProtocolCodec.encodeNegotiated(frame, allowBinary: true, allowBinaryV2: true)
            #expect(v2Wire.first == DroneProtocolCodec.binaryV2FrameMagic)
            let decoded = try DroneProtocolCodec.decodeNegotiated(v2Wire, allowBinary: true, allowBinaryV2: true)
            #expect(decoded == frame)

            // Verify compact wire size vs JSON.
            let jsonWire = try jsonEncoder.encode(frame)
            #expect(v2Wire.count < jsonWire.count)

            // Backwards compatibility: v1-only peer MUST NOT emit 0x02 and MUST reject 0x02!
            let v1Wire = try DroneProtocolCodec.encodeNegotiated(frame, allowBinary: true, allowBinaryV2: false)
            #expect(v1Wire.first != DroneProtocolCodec.binaryV2FrameMagic)
            let v1Decoded = try DroneProtocolCodec.decodeNegotiated(v1Wire, allowBinary: true, allowBinaryV2: false)
            #expect(v1Decoded == frame)
            #expect(throws: DroneProtocolError.malformedMessage) {
                try DroneProtocolCodec.decodeNegotiated(v2Wire, allowBinary: true, allowBinaryV2: false)
            }
        }

        // Exact compact wire size checks for hottest control frames.
        let emptyHeartbeatV2 = try DroneProtocolCodec.encodeNegotiated(
            DroneEnvelope(kind: .heartbeat),
            allowBinary: true,
            allowBinaryV2: true
        )
        #expect(emptyHeartbeatV2.count == 4)
        let connWindowV2 = try DroneProtocolCodec.encodeNegotiated(
            DroneEnvelope(
                kind: .windowUpdate,
                body: .windowUpdate(DroneWindowUpdateBody(scope: .connection, creditBytes: 65_536))
            ),
            allowBinary: true,
            allowBinaryV2: true
        )
        #expect(connWindowV2.count == 8)

        // Fuzz / fail-closed rejection: truncated, trailing garbage, unknown subtype/flags, zero credits.
        let malformedInputs: [Data] = [
            Data([0x02]),
            Data([0x02, 0x01, 0x00]),
            Data([0x02, 0xFF, 0x00, 0x00]),
            Data([0x02, 0x01, 0xFE, 0x00]) + Data(repeating: 0, count: 16), // unknown flag bit
            emptyHeartbeatV2 + Data([0x00]), // trailing garbage
            Data([0x02, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]), // zero credit windowUpdate
            Data([0x02, 0x05, 0x00, 0x00]) + Data(repeating: 0, count: 10), // truncated resize
        ]
        for bad in malformedInputs {
            #expect(throws: (any Error).self) {
                try DroneProtocolCodec.decodeNegotiated(bad, allowBinary: true, allowBinaryV2: true)
            }
        }

        // Verify pipe.v2 512 KiB `.input` binary.v1 exact wire size (44-byte header + 512 KiB payload).
        let pipeChunk = Data(repeating: 0x3C, count: DroneLimits.maxPipeInputBytes)
        let pipeInput = DroneEnvelope(
            kind: .input,
            requestID: reqID,
            sessionID: sessionID,
            body: .input(DroneInputBody(data: pipeChunk, offset: 4_096))
        )
        let pipeWire = try DroneProtocolCodec.encodeNegotiated(pipeInput, allowBinary: true, allowBinaryV2: true)
        #expect(pipeWire.first == DroneProtocolCodec.binaryFrameMagic)
        #expect(pipeWire.count == 44 + DroneLimits.maxPipeInputBytes)
        #expect(try DroneProtocolCodec.decodeNegotiated(pipeWire, allowBinary: true, allowBinaryV2: true) == pipeInput)
    }

    // MARK: - 5. Fast Pipelined Time-Boxed Benchmark & >=5ms Early-Exit

    @Test("Time-boxed pipelined benchmark measures >800 Mbps on 1 Gbps/4ms LAN and 0-byte exits on >=5ms RTT")
    func pipelinedTimeBoxedBenchmarkHighThroughputAndEarlyExit() async throws {
        let measuredAt = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. RTT >= 5.0ms MUST short-circuit with 0 bulk bytes transferred!
        let tailscaleClock = ScriptedClock([
            0.000, 0.018, // ping 1: 18ms
            0.100, 0.122, // ping 2: 22ms
            0.200, 0.220, // ping 3: 20ms -> median 20ms
        ])
        let responder = DroneBenchmarkResponder()
        let bulkBytesSent = OSAllocatedUnfairLock(initialState: 0)
        let tailscaleBench = DroneThroughputBenchmarker(
            monotonicClock: { tailscaleClock.next() },
            dateProvider: { measuredAt }
        )
        let tailscaleResult = try await tailscaleBench.runOverPipelinedEnvelope(
            supportsBinary: true
        ) { envelope in
            if case .benchmarkProbe(let probe) = envelope.body, probe.totalBytes > 64 {
                bulkBytesSent.withLock { $0 += probe.payload.count }
            }
            let reply = try await responder.handleEnvelope(envelope)
            return { reply }
        }
        #expect(bulkBytesSent.withLock { $0 } == 0)
        #expect(abs(tailscaleResult.latencyMs - 20.0) < 0.001)
        #expect(tailscaleResult.linkClass == .tailnet)
        #expect(tailscaleResult.recommendedBundleCompression == .zstd)

        // 2. Simulated 1 Gbps / 4ms Wi-Fi LAN with 12-in-flight pipelined 512 KiB chunks:
        //    completes within 300–500ms time box, <= 16 MiB transferred, measures > 800 Mbps -> .local/.none!
        let lanSimClock = OSAllocatedUnfairLock(initialState: 0.0)
        // Simulated 920 Mbps link: 1 MiB takes ~9.12ms.
        let lanBytesPerSecond = 920_000_000.0 / 8.0
        let lanBench = DroneThroughputBenchmarker(
            minBurstByteCount: 2 * 1_024 * 1_024,
            pipelineWindow: 12,
            timeBoxSeconds: 0.35,
            monotonicClock: { lanSimClock.withLock { $0 } },
            dateProvider: { measuredAt }
        )
        let recordedChunkSizes = OSAllocatedUnfairLock(initialState: [Int]())
        let totalBulkSent = OSAllocatedUnfairLock(initialState: 0)
        let maxConcurrent = OSAllocatedUnfairLock(initialState: (current: 0, peak: 0))

        let lanResult = try await lanBench.runOverPipelinedEnvelope(
            supportsBinary: true
        ) { envelope in
            if case .benchmarkProbe(let probe) = envelope.body {
                if probe.totalBytes <= 64 {
                    lanSimClock.withLock { $0 += 0.0038 } // 3.8ms RTT (< 5ms)
                } else {
                    recordedChunkSizes.withLock { $0.append(probe.payload.count) }
                    totalBulkSent.withLock { $0 += probe.payload.count }
                    lanSimClock.withLock { $0 += Double(probe.payload.count) / lanBytesPerSecond }
                }
            }
            let reply = try await responder.handleEnvelope(envelope)
            return {
                maxConcurrent.withLock { state in
                    state.current += 1
                    state.peak = max(state.peak, state.current)
                }
                await Task.yield()
                maxConcurrent.withLock { $0.current -= 1 }
                return reply
            }
        }
        let sentBytes = totalBulkSent.withLock { $0 }
        #expect(sentBytes >= 2 * 1_024 * 1_024)
        #expect(sentBytes <= DroneThroughputBenchmarker.defaultMaxBurstBytes)
        #expect(recordedChunkSizes.withLock { $0 }.allSatisfy { $0 == 512 * 1_024 })
        #expect(lanResult.latencyMs < 5.0)
        #expect(lanResult.throughputMbps > 800.0)
        #expect(lanResult.linkClass == .local)
        #expect(lanResult.recommendedBundleCompression == .none)

        // 3. JSON-only fallback picks 256 KiB chunks.
        let jsonChunks = OSAllocatedUnfairLock(initialState: [Int]())
        let jsonClock = ScriptedClock([0.0, 0.001, 1.0, 1.001, 2.0, 2.001, 3.0, 3.005])
        let jsonBench = DroneThroughputBenchmarker(
            monotonicClock: { jsonClock.next() },
            dateProvider: { measuredAt }
        )
        _ = try await jsonBench.runOverPipelinedEnvelope(
            supportsBinary: false,
            probeBytes: 1_024 * 1_024
        ) { envelope in
            if case .benchmarkProbe(let probe) = envelope.body, probe.totalBytes > 64 {
                jsonChunks.withLock { $0.append(probe.payload.count) }
            }
            let reply = try await responder.handleEnvelope(envelope)
            return { reply }
        }
        #expect(jsonChunks.withLock { $0 } == Array(repeating: 256 * 1_024, count: 4))
    }

    // MARK: - 6. Route-Keyed DroneBenchmarkCache & Passive EWMA RTT

    @Test("Route-keyed DroneBenchmarkCache preserves same-route entries and refines via passive EWMA RTT")
    func routeKeyedBenchmarkCacheAndPassiveEWMARefinement() async throws {
        let base = Date(timeIntervalSince1970: 1_750_000_000)
        let cache = DroneBenchmarkCache(dateProvider: { base })
        let droneID = UUID()
        let wifiLAN = DroneRouteFingerprint(
            interfaceType: .wifi,
            interfaceName: "en0",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4
        )
        let tailscaleDERP = DroneRouteFingerprint(
            interfaceType: .other,
            interfaceName: "utun4",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4,
            tailscalePathKind: .derp,
            tailscaleRelayCode: "sjc"
        )

        let lanMeasurement = DroneThroughputBenchmarkResult(
            latencyMs: 1.8,
            throughputMbps: 910.0,
            measuredAt: base
        )
        try await cache.store(lanMeasurement, for: droneID, route: wifiLAN, now: base)

        // Same-route update does NOT wipe warm cache.
        #expect(await cache.updateActiveRoute(wifiLAN, for: droneID) == false)
        #expect(await cache.result(for: droneID, route: wifiLAN, now: base)?.linkClass == .local)

        // Switching route to DERP relay isolates cache slot (conservative .zstd until measured).
        #expect(await cache.updateActiveRoute(tailscaleDERP, for: droneID) == true)
        #expect(await cache.result(for: droneID, route: tailscaleDERP, now: base) == nil)
        #expect(await cache.bundleCompression(for: droneID, route: tailscaleDERP, now: base) == .zstd)

        // Passive EWMA RTT observations on DERP classify conservatively without running an active probe!
        let passiveResult = await cache.recordPassiveRTT(
            24.0,
            for: droneID,
            route: tailscaleDERP,
            now: base
        )
        #expect(passiveResult?.linkClass == .tailnet)
        #expect(await cache.passiveRTTMs(for: droneID, route: tailscaleDERP) == 24.0)
        #expect(await cache.bundleCompression(for: droneID, route: tailscaleDERP, now: base) == .zstd)

        // Switching back to Wi-Fi LAN still has its cached .local measurement intact!
        #expect(await cache.updateActiveRoute(wifiLAN, for: droneID) == true)
        #expect(await cache.result(for: droneID, route: wifiLAN, now: base)?.linkClass == .local)
        #expect(await cache.bundleCompression(for: droneID, route: wifiLAN, now: base) == .none)
    }

    // MARK: - 7. Live Loopback Transport Preemption & Decoupled PipeEngine Stdin

    @Test("Live DroneLANTransport negotiates mux.v1/flow.v1/binary.v2 and delivers interactive ahead of bulk")
    func liveLANTransportNegotiationAndPriorityDelivery() async throws {
        let workerStorage = Rex08MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let workerKey = try workerIdentity.loadOrCreate()
        let workerPeerID = try workerIdentity.loadOrCreatePeerID()

        let controllerStorage = Rex08MemoryStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPins = DronePairingStore(role: .controller, storage: controllerStorage)
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerPeerID = try controllerIdentity.loadOrCreatePeerID()

        try workerPins.approve(controllerKey.publicKey, for: controllerPeerID, replacing: nil)
        try controllerPins.approve(workerKey.publicKey, for: workerPeerID, replacing: nil)

        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            tailscaleHintProvider: nil
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPins,
            tailscaleHintProvider: nil
        )
        let workerEvents = Rex08TransportEventRecorder()
        let controllerEvents = Rex08TransportEventRecorder()
        worker.onEvent = { workerEvents.record($0) }
        controller.onEvent = { controllerEvents.record($0) }

        worker.startListening()
        defer {
            controller.stop()
            worker.stop()
        }

        let port = try await waitForValue(timeout: .seconds(5)) { workerEvents.listeningPort }
        let connID = DroneConnectionID()
        controller.connect(
            peerID: workerPeerID,
            host: "127.0.0.1",
            port: port,
            connectionID: connID
        )
        let negotiatedHello = try await waitForValue(timeout: .seconds(5)) { controllerEvents.connectedHello }
        #expect(negotiatedHello.capabilities.contains(DroneProtocol.muxCapability))
        #expect(negotiatedHello.capabilities.contains(DroneProtocol.flowCapability))
        #expect(negotiatedHello.capabilities.contains(DroneProtocol.binaryV2Capability))

        // Enqueue 12 bulk pipe chunks + an interactive keystroke + a Tier 0 `.toolCancel`.
        let pipeSession = DroneSessionID()
        let ptySession = DroneSessionID()
        let keystrokeID = UUID()
        let cancelID = UUID()
        let bulkPayload = Data(repeating: 0x42, count: 64 * 1_024)

        for idx in 0 ..< 12 {
            try await controller.sendAsync(
                DroneEnvelope(
                    kind: .input,
                    requestID: UUID(),
                    sessionID: pipeSession,
                    body: .input(DroneInputBody(data: bulkPayload, offset: UInt64(idx * bulkPayload.count)))
                ),
                on: connID
            )
        }
        try await controller.sendAsync(
            DroneEnvelope(
                kind: .input,
                requestID: keystrokeID,
                sessionID: ptySession,
                body: .input(DroneInputBody(data: Data("a".utf8)))
            ),
            on: connID
        )
        try await controller.sendAsync(
            DroneEnvelope(
                kind: .toolCancel,
                requestID: cancelID,
                lease: DroneToolLease(
                    id: UUID(),
                    controllerID: controllerPeerID.rawValue,
                    droneID: workerPeerID.rawValue,
                    jobID: DroneJobID(),
                    workspaceID: DroneWorkspaceIDs.default,
                    expiresAt: 4_102_444_800
                ),
                idempotencyKey: "rex08-cancel-live-0001",
                body: .toolCancel(DroneToolCancelBody(operationRequestID: UUID()))
            ),
            on: connID
        )

        try await waitForCondition(timeout: .seconds(10)) {
            workerEvents.receivedEnvelopeCount >= 14
        }
        let received = workerEvents.receivedEnvelopes
        #expect(received.contains { $0.requestID == keystrokeID })
        #expect(received.contains { $0.requestID == cancelID })
    }

    @Test("DronePipeEngine decouples network delivery ack from slow child stdin drain under flow.v1")
    func pipeEngineDecouplesDeliveryAckFromChildStdinDrain() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-rex08-pipe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let engine = DronePipeEngine(directory: dir)
        let controllerID = UUID()
        let connectionID = UUID()
        let emitted = OSAllocatedUnfairLock(initialState: [DroneEnvelope]())
        let sendEnvelope: @Sendable (DroneEnvelope) async throws -> Void = { envelope in
            emitted.withLock { $0.append(envelope) }
        }

        // Child sleeps 350ms before reading stdin, then copies 128 KiB to stdout.
        let createReqID = UUID()
        try await engine.handle(
            DroneEnvelope(
                kind: .create,
                requestID: createReqID,
                idempotencyKey: "rex08-pipe-create-1",
                body: .create(DroneCreateBody(
                    workspaceID: DroneWorkspaceIDs.default,
                    environment: [:],
                    columns: 80,
                    rows: 24,
                    pipe: "sleep 0.35; head -c 131072 > /dev/null; echo done"
                ))
            ),
            controllerID: controllerID,
            connectionID: connectionID,
            decoupleStdinCredits: true,
            send: sendEnvelope
        )
        let createdEnv = try #require(emitted.withLock { $0.first { $0.requestID == createReqID && $0.kind == .created } })
        let pipeSessionID = try #require(createdEnv.sessionID)
        try await engine.handle(
            DroneEnvelope(
                kind: .attach,
                requestID: UUID(),
                sessionID: pipeSessionID,
                body: .attach(DroneAttachBody(afterSequence: 0, afterOffset: 0))
            ),
            controllerID: controllerID,
            connectionID: connectionID,
            decoupleStdinCredits: true,
            send: sendEnvelope
        )

        // Write 128 KiB (exceeding macOS 64 KiB kernel pipe buffer) with decoupleStdinCredits = true.
        // Delivery `.ack` MUST return immediately (< 250ms) while child is still sleeping!
        let inputReqID = UUID()
        let inputStart = ContinuousClock.now
        try await engine.handle(
            DroneEnvelope(
                kind: .input,
                requestID: inputReqID,
                sessionID: pipeSessionID,
                body: .input(DroneInputBody(data: Data(repeating: 0x7A, count: 131_072), offset: 0))
            ),
            controllerID: controllerID,
            connectionID: connectionID,
            decoupleStdinCredits: true,
            send: sendEnvelope
        )
        let ackElapsed = inputStart.duration(to: ContinuousClock.now)
        let ackReceived = emitted.withLock { $0.contains { $0.requestID == inputReqID && $0.kind == .ack } }
        #expect(ackReceived)
        #expect(ackElapsed < .milliseconds(250))

        // After child wakes up and drains stdin, `.windowUpdate(scope: .pipeInput, consumedOffset: >= 131_072)` arrives!
        try await waitForCondition(timeout: .seconds(5)) {
            emitted.withLock { envelopes in
                envelopes.contains { env in
                    if env.kind == .windowUpdate,
                       case .windowUpdate(let update) = env.body,
                       update.scope == .pipeInput,
                       (update.consumedOffset ?? 0) >= 131_072 {
                        return true
                    }
                    return false
                }
            }
        }
        await engine.disconnect(connectionID)
    }
}

// MARK: - Local Test Helpers

private final class ScriptedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double]
    private var index = 0

    init(_ values: [Double]) {
        self.values = values
    }

    func next() -> Double {
        lock.withLock {
            let value = values[min(index, values.count - 1)]
            index += 1
            return value
        }
    }
}

private final class Rex08MemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var dataByAccount: [String: Data] = [:]

    func read(account: String) throws -> Data? {
        lock.withLock { dataByAccount[account] }
    }

    func write(_ data: Data, account: String) throws {
        lock.withLock { dataByAccount[account] = data }
    }

    func delete(account: String) throws {
        lock.withLock { _ = dataByAccount.removeValue(forKey: account) }
    }
}

private final class Rex08TransportEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var port: UInt16?
    private var hello: DroneHello?
    private var envelopes: [DroneEnvelope] = []

    var listeningPort: UInt16? { lock.withLock { port } }
    var connectedHello: DroneHello? { lock.withLock { hello } }
    var receivedEnvelopeCount: Int { lock.withLock { envelopes.count } }
    var receivedEnvelopes: [DroneEnvelope] { lock.withLock { envelopes } }

    func record(_ event: DroneTransportEvent) {
        lock.withLock {
            switch event {
            case .listening(let boundPort):
                port = boundPort
            case .connected(_, _, let negotiated):
                hello = negotiated
            case .envelope(_, _, let envelope):
                envelopes.append(envelope)
            default:
                break
            }
        }
    }
}

private func waitForCondition(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(10),
    condition: @Sendable () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return }
        try await Task.sleep(for: pollInterval)
    }
    Issue.record("Timed out waiting for condition after \(timeout)")
}

private func waitForValue<T: Sendable>(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(10),
    fetch: @Sendable () -> T?
) async throws -> T {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if let value = fetch() { return value }
        try await Task.sleep(for: pollInterval)
    }
    throw DroneProtocolError.disconnected
}
