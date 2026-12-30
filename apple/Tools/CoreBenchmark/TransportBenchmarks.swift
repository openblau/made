import CryptoKit
import Foundation
import Network

// MARK: - Live Loopback DroneLANTransport, Scrubber & Failover Suite

enum TransportBenchmarks {
    static func run(into recorder: MetricRecorder) async throws {
        measureSecretScrubberUTF8(into: recorder)
        try await measureLoopbackDroneTransport(into: recorder)
    }

    // MARK: - DroneSecretScrubber Clean ASCII vs UTF-8

    private static func measureSecretScrubberUTF8(into recorder: MetricRecorder) {
        let secrets = (0..<8).map {
            "sk-ant-api03-supersecretkeyvalue0000\($0)abcdef1234567890"
        }
        let scrubber = DroneSecretScrubber(secretValues: secrets)
        let ascii64k = PacketFixtures.deterministicText(bytes: 65_536)
        let utf864k = PacketFixtures.deterministicUTF8Text(bytes: 65_536)

        precondition(scrubber.scrubData(ascii64k).count == ascii64k.count)
        precondition(scrubber.scrubData(utf864k).count == utf864k.count)

        let asciiStats = measureSync(warmup: 3, samples: 25, opsPerSample: 5) {
            blackHole(scrubber.scrubData(ascii64k))
        }
        let utf8Stats = measureSync(warmup: 3, samples: 25, opsPerSample: 5) {
            blackHole(scrubber.scrubData(utf864k))
        }
        let ratio = asciiStats.p50Ns > 0 ? utf8Stats.p50Ns / asciiStats.p50Ns : 0

        recorder.record(
            "transport.drone.scrubber_64kb_ascii_us",
            value: asciiStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "transport",
            category: "Drone Secret Scrubber",
            description: "DroneSecretScrubber clean 64 KiB ASCII line scan (8 active secrets)",
            details: asciiStats.details(
                unitScaleNs: 1_000.0,
                extra: [
                    "throughput_mb_s": .double(roundMetric(asciiStats.throughputMBPerSec(bytesPerOp: ascii64k.count))),
                ]
            )
        )
        recorder.record(
            "transport.drone.scrubber_64kb_utf8_us",
            value: utf8Stats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "transport",
            category: "Drone Secret Scrubber",
            description: "DroneSecretScrubber clean 64 KiB UTF-8 scan with 0x80..0x9F continuation bytes (8 active secrets)",
            details: utf8Stats.details(
                unitScaleNs: 1_000.0,
                extra: [
                    "throughput_mb_s": .double(roundMetric(utf8Stats.throughputMBPerSec(bytesPerOp: utf864k.count))),
                ]
            )
        )
        recorder.record(
            "transport.drone.scrubber_utf8_to_ascii_ratio",
            value: ratio,
            unit: "x",
            direction: .lowerIsBetter,
            suite: "transport",
            category: "Drone Secret Scrubber",
            description: "DroneSecretScrubber UTF-8 / ASCII p50 latency ratio (target <= 1.5x, gate <= 1.8x)",
            details: [
                "ascii_p50_us": .double(roundMetric(asciiStats.p50Us)),
                "utf8_p50_us": .double(roundMetric(utf8Stats.p50Us)),
                "ratio": .double(roundMetric(ratio)),
            ]
        )
    }

    // MARK: - Live Loopback DroneLANTransport Suite

    private static func measureLoopbackDroneTransport(into recorder: MetricRecorder) async throws {
        let env = try await LoopbackEnvironment.start()
        defer { env.stop() }

        try await measureHandshakeLatency(env: env, into: recorder)

        let connID = try await env.connectDirect()
        try await measureIdleRTT(env: env, connID: connID, into: recorder)
        try await measureBulkAndTransferThroughput(env: env, connID: connID, into: recorder)
        try await measureLoadedFloodRTT(env: env, connID: connID, into: recorder)
        try await env.disconnectDirect(connID)

        try await measureWindowUpdateAmplification(env: env, into: recorder)
        try await measureCreditStarvedCancel(env: env, into: recorder)
        try await measureReconnectFailover(env: env, into: recorder)
    }

    private static func measureHandshakeLatency(
        env: LoopbackEnvironment,
        into recorder: MetricRecorder
    ) async throws {
        // One warmup handshake establishes any peer capability caches before measuring 10 cycles.
        let warmupID = try await env.connectDirect()
        try await env.disconnectDirect(warmupID)

        var samplesMs: [Double] = []
        samplesMs.reserveCapacity(10)
        for _ in 0..<10 {
            let connID = DroneConnectionID()
            let t0 = nowNanoseconds()
            env.controller.connect(peerID: env.workerPeer, host: "127.0.0.1", port: env.port, connectionID: connID)
            try await env.waitForConnected(connID)
            samplesMs.append(elapsedMilliseconds(since: t0))
            try await env.disconnectDirect(connID)
        }
        samplesMs.sort()
        recorder.record(
            "transport.drone.handshake_noise_ik_ms",
            value: percentile(samplesMs, fraction: 0.50),
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "transport",
            category: "Drone Loopback Handshake",
            description: "Median of 10 live loopback TCP + Noise IK + Hello handshakes",
            details: latencyDetailsMs(samplesMs)
        )
    }

    private static func measureIdleRTT(
        env: LoopbackEnvironment,
        connID: DroneConnectionID,
        into recorder: MetricRecorder
    ) async throws {
        let session = DroneSessionID()
        let keystroke = Data("a".utf8)

        // Warmup 5 round trips
        for _ in 0..<5 {
            let req = UUID()
            let waiter = env.harness.registerReply(req)
            env.controller.send(
                DroneEnvelope(kind: .input, requestID: req, sessionID: session, body: .input(DroneInputBody(data: keystroke))),
                on: connID
            )
            _ = await waiter.wait()
        }

        var inputSamples: [Double] = []
        inputSamples.reserveCapacity(50)
        for _ in 0..<50 {
            let req = UUID()
            let waiter = env.harness.registerReply(req)
            let t0 = nowNanoseconds()
            env.controller.send(
                DroneEnvelope(kind: .input, requestID: req, sessionID: session, body: .input(DroneInputBody(data: keystroke))),
                on: connID
            )
            _ = await waiter.wait()
            inputSamples.append(elapsedMilliseconds(since: t0))
        }
        inputSamples.sort()
        recordRTTPair(
            p50Key: "transport.drone.rtt_input_idle_p50_ms",
            p95Key: "transport.drone.rtt_input_idle_p95_ms",
            category: "Drone Loopback Latency",
            label: "Idle Tier-1 interactive .input -> .ack RTT",
            samplesMs: inputSamples,
            into: recorder
        )

        var execSamples: [Double] = []
        execSamples.reserveCapacity(50)
        for _ in 0..<50 {
            let req = UUID()
            let waiter = env.harness.registerReply(req)
            let t0 = nowNanoseconds()
            env.controller.send(
                DroneEnvelope(
                    kind: .execInput,
                    requestID: req,
                    sessionID: session,
                    body: .exec(.input(DroneExecInputBody(data: keystroke, offset: nil, isFinal: false)))
                ),
                on: connID
            )
            _ = await waiter.wait()
            execSamples.append(elapsedMilliseconds(since: t0))
        }
        execSamples.sort()
        recordRTTPair(
            p50Key: "transport.drone.rtt_exec_input_idle_p50_ms",
            p95Key: "transport.drone.rtt_exec_input_idle_p95_ms",
            category: "Drone Loopback Latency",
            label: "Idle Tier-1 warm .execInput -> .ack RTT",
            samplesMs: execSamples,
            into: recorder
        )
    }

    private static func measureBulkAndTransferThroughput(
        env: LoopbackEnvironment,
        connID: DroneConnectionID,
        into recorder: MetricRecorder
    ) async throws {
        let block256k = deterministicBytes(count: 262_144, seed: 0xBEEF_1234)
        let windowSize = 8

        // 32 MiB pipelined bulk (128 x 256 KiB .benchmarkProbe, 8-in-flight)
        let bulkChunks = 128
        let tBulk = nowNanoseconds()
        try await runSlidingWindow(totalCount: bulkChunks, concurrency: windowSize) { _ in
            let req = UUID()
            let probe = DroneBenchmarkProbeRequest(
                probeId: UUID(),
                chunkIndex: 0,
                totalChunks: 1,
                totalBytes: block256k.count,
                payload: block256k
            )
            let waiter = env.harness.registerReply(req)
            env.controller.send(
                DroneEnvelope(kind: .benchmarkProbe, requestID: req, body: .benchmarkProbe(probe)),
                on: connID
            )
            _ = await waiter.wait()
        }
        let bulkSec = elapsedSeconds(since: tBulk)
        let bulkMBs = 32.0 / max(bulkSec, 1e-6)
        recorder.record(
            "transport.drone.bulk_32mib_mbps",
            value: bulkMBs,
            unit: "MB/s",
            direction: .higherIsBetter,
            suite: "transport",
            category: "Drone Loopback Throughput",
            description: "Live loopback 32 MiB pipelined bulk throughput (8-in-flight 256 KiB, mux+flow)",
            details: [
                "total_bytes": .int(32 * 1_048_576),
                "elapsed_ms": .double(roundMetric(bulkSec * 1_000.0)),
                "throughput_mb_s": .double(roundMetric(bulkMBs)),
                "throughput_mbps": .double(roundMetric(bulkMBs * 8.0)),
                "in_flight_window": .int(windowSize),
            ]
        )

        // 16 MiB pipelined upload (64 x 256 KiB .transferChunk on one stream, 8-in-flight)
        let transferChunks = 64
        let uploadID = UUID()
        let tUp = nowNanoseconds()
        try await runSlidingWindow(totalCount: transferChunks, concurrency: windowSize) { idx in
            let req = UUID()
            let waiter = env.harness.registerReply(req)
            env.controller.send(
                DroneEnvelope(
                    kind: .transferChunk,
                    requestID: req,
                    body: .transfer(.chunk(id: uploadID, offset: Int64(idx * 262_144), data: block256k))
                ),
                on: connID
            )
            _ = await waiter.wait()
        }
        let upSec = elapsedSeconds(since: tUp)
        let upMBs = 16.0 / max(upSec, 1e-6)
        recorder.record(
            "transport.drone.upload_pipelined_16mib_mbps",
            value: upMBs,
            unit: "MB/s",
            direction: .higherIsBetter,
            suite: "transport",
            category: "Drone Loopback Throughput",
            description: "Live loopback 16 MiB pipelined .transferChunk upload (8-in-flight 256 KiB random)",
            details: [
                "total_bytes": .int(16 * 1_048_576),
                "elapsed_ms": .double(roundMetric(upSec * 1_000.0)),
                "throughput_mb_s": .double(roundMetric(upMBs)),
                "throughput_mbps": .double(roundMetric(upMBs * 8.0)),
                "in_flight_window": .int(windowSize),
            ]
        )

        // 16 MiB pipelined download (64 x 256 KiB transfer.v2 binary .readData, 8-in-flight)
        let tDown = nowNanoseconds()
        try await runSlidingWindow(totalCount: transferChunks, concurrency: windowSize) { idx in
            let req = UUID()
            let waiter = env.harness.registerReply(req)
            env.controller.send(
                DroneEnvelope(
                    kind: .transferOpen,
                    requestID: req,
                    body: .transfer(.read(
                        workspace: nil,
                        relativePath: "bench.bin",
                        offset: Int64(idx * 262_144),
                        maxBytes: 262_144
                    ))
                ),
                on: connID
            )
            _ = await waiter.wait()
        }
        let downSec = elapsedSeconds(since: tDown)
        let downMBs = 16.0 / max(downSec, 1e-6)
        recorder.record(
            "transport.drone.download_pipelined_16mib_mbps",
            value: downMBs,
            unit: "MB/s",
            direction: .higherIsBetter,
            suite: "transport",
            category: "Drone Loopback Throughput",
            description: "Live loopback 16 MiB pipelined transfer.v2 binary .readData download (8-in-flight 256 KiB random)",
            details: [
                "total_bytes": .int(16 * 1_048_576),
                "elapsed_ms": .double(roundMetric(downSec * 1_000.0)),
                "throughput_mb_s": .double(roundMetric(downMBs)),
                "throughput_mbps": .double(roundMetric(downMBs * 8.0)),
                "in_flight_window": .int(windowSize),
            ]
        )
    }

    private static func measureLoadedFloodRTT(
        env: LoopbackEnvironment,
        connID: DroneConnectionID,
        into recorder: MetricRecorder
    ) async throws {
        let block256k = deterministicBytes(count: 262_144, seed: 0xFACE_B00C)
        let session = DroneSessionID()
        let keystroke = Data("a".utf8)

        let inputLoaded = try await measureProbesUnderTransferFlood(
            env: env,
            connID: connID,
            floodBlock: block256k,
            probeCount: 40
        ) { req in
            DroneEnvelope(kind: .input, requestID: req, sessionID: session, body: .input(DroneInputBody(data: keystroke)))
        }
        recordRTTPair(
            p50Key: "transport.drone.rtt_input_under_bulk_flood_p50_ms",
            p95Key: "transport.drone.rtt_input_under_bulk_flood_p95_ms",
            category: "Drone Loopback Latency",
            label: "Interactive .input -> .ack RTT under 8-in-flight 256 KiB .transferChunk flood",
            samplesMs: inputLoaded,
            into: recorder
        )

        let execLoaded = try await measureProbesUnderTransferFlood(
            env: env,
            connID: connID,
            floodBlock: block256k,
            probeCount: 40
        ) { req in
            DroneEnvelope(
                kind: .execInput,
                requestID: req,
                sessionID: session,
                body: .exec(.input(DroneExecInputBody(data: keystroke, offset: nil, isFinal: false)))
            )
        }
        recordRTTPair(
            p50Key: "transport.drone.rtt_exec_input_under_bulk_flood_p50_ms",
            p95Key: "transport.drone.rtt_exec_input_under_bulk_flood_p95_ms",
            category: "Drone Loopback Latency",
            label: "Warm .execInput -> .ack RTT under 8-in-flight 256 KiB .transferChunk flood",
            samplesMs: execLoaded,
            into: recorder
        )
    }

    private static func measureProbesUnderTransferFlood(
        env: LoopbackEnvironment,
        connID: DroneConnectionID,
        floodBlock: Data,
        probeCount: Int,
        makeProbe: @Sendable (UUID) -> DroneEnvelope
    ) async throws -> [Double] {
        let stopFlag = LockedFlag(false)
        let floodTask = Task {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<8 {
                    group.addTask {
                        while !stopFlag.get() {
                            let req = UUID()
                            let waiter = env.harness.registerReply(req)
                            env.controller.send(
                                DroneEnvelope(
                                    kind: .transferChunk,
                                    requestID: req,
                                    body: .transfer(.chunk(id: req, offset: 0, data: floodBlock))
                                ),
                                on: connID
                            )
                            _ = await waiter.wait()
                        }
                    }
                }
                try await group.waitForAll()
            }
        }
        try await Task.sleep(for: .milliseconds(25))

        var samplesMs: [Double] = []
        samplesMs.reserveCapacity(probeCount)
        for _ in 0..<probeCount {
            let req = UUID()
            let waiter = env.harness.registerReply(req)
            let t0 = nowNanoseconds()
            env.controller.send(makeProbe(req), on: connID)
            _ = await waiter.wait()
            samplesMs.append(elapsedMilliseconds(since: t0))
            try await Task.sleep(for: .milliseconds(4))
        }

        stopFlag.set(true)
        _ = try? await floodTask.value
        samplesMs.sort()
        return samplesMs
    }

    private static func measureWindowUpdateAmplification(
        env: LoopbackEnvironment,
        into recorder: MetricRecorder
    ) async throws {
        let proxy = try LoopbackMeterProxy(targetPort: env.port)
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        let connID = DroneConnectionID()
        env.controller.connect(peerID: env.workerPeer, host: "127.0.0.1", port: proxyPort, connectionID: connID)
        try await env.waitForConnected(connID)
        try await Task.sleep(for: .milliseconds(40))
        proxy.resetCounters()

        let chunkCount = 100
        let session = DroneSessionID()
        let smallChunk = Data(repeating: 0x41, count: 128)
        let beforeOut = env.harness.controllerOutputCount
        guard let workerConn = env.harness.workerConnectionID else {
            throw TransportBenchError.missingConnection
        }
        for seq in 1...chunkCount {
            env.worker.send(
                DroneEnvelope(
                    kind: .output,
                    sessionID: session,
                    body: .output(DroneOutputBody(
                        sequence: UInt64(seq),
                        offset: UInt64((seq - 1) * 128),
                        data: smallChunk,
                        isFinal: false
                    ))
                ),
                on: workerConn
            )
        }
        try await waitUntil(timeoutSeconds: 5) {
            env.harness.controllerOutputCount - beforeOut == chunkCount
        }
        // Allow the 40 ms credit coalescer window to fire and flush back to the worker.
        try await Task.sleep(for: .milliseconds(80))

        let stats = proxy.snapshot()
        try await env.disconnectDirect(connID)

        let amplificationPct = Double(stats.c2wRecords) / Double(chunkCount) * 100.0
        precondition(stats.c2wRecords >= 1, "Expected at least 1 coalesced .windowUpdate return frame")

        recorder.record(
            "transport.drone.window_update_amplification_pct",
            value: amplificationPct,
            unit: "%",
            direction: .lowerIsBetter,
            suite: "transport",
            category: "Drone Flow Control",
            description: "Encrypted .windowUpdate return frames as % of 100 x 128 B .output chunks (baseline 100%, gate <= 10%)",
            details: [
                "output_chunks": .int(chunkCount),
                "w2c_records": .int(stats.w2cRecords),
                "w2c_bytes": .int(stats.w2cBytes),
                "c2w_window_update_records": .int(stats.c2wRecords),
                "c2w_bytes": .int(stats.c2wBytes),
            ]
        )
    }

    private static func measureCreditStarvedCancel(
        env: LoopbackEnvironment,
        into recorder: MetricRecorder
    ) async throws {
        // Hold inbound credits on the worker so controller's 2 MiB stream window saturates.
        env.worker.consumerReturnsCredit = true
        defer { env.worker.consumerReturnsCredit = false }

        let connID = try await env.connectDirect()
        let pipeSession = DroneSessionID()
        let pipeChunk = deterministicBytes(count: 262_144, seed: 0xC0DE_5678)
        let baselinePipeInputs = env.harness.workerPipeInputCount

        // Exhaust the 2 MiB per-stream credit limit (8 x 256 KiB).
        for idx in 0..<8 {
            env.controller.send(
                DroneEnvelope(
                    kind: .input,
                    requestID: UUID(),
                    sessionID: pipeSession,
                    body: .input(DroneInputBody(data: pipeChunk, offset: UInt64(idx * 262_144), isFinal: nil))
                ),
                on: connID
            )
        }
        try await waitUntil(timeoutSeconds: 5) {
            env.harness.workerPipeInputCount - baselinePipeInputs == 8
        }

        // Queue 2 more pipe chunks on the same credit-starved stream so they block in waitingSends.
        for idx in 8..<10 {
            env.controller.send(
                DroneEnvelope(
                    kind: .input,
                    requestID: UUID(),
                    sessionID: pipeSession,
                    body: .input(DroneInputBody(data: pipeChunk, offset: UInt64(idx * 262_144), isFinal: nil))
                ),
                on: connID
            )
        }
        try await Task.sleep(for: .milliseconds(10))
        let blockedBeforeCancel = env.harness.workerPipeInputCount - baselinePipeInputs
        precondition(blockedBeforeCancel == 8, "Expected 2 extra pipe chunks to stay credit-blocked")

        // Tier-0 .cancel on the SAME starved stream must bypass waitingSends immediately.
        var samplesMs: [Double] = []
        samplesMs.reserveCapacity(10)
        for _ in 0..<10 {
            let req = UUID()
            let waiter = env.harness.registerReply(req)
            let t0 = nowNanoseconds()
            env.controller.send(
                DroneEnvelope(kind: .cancel, requestID: req, sessionID: pipeSession, body: .empty),
                on: connID
            )
            let reply = await waiter.wait()
            precondition(reply.kind == .cancelled, "Expected .cancelled reply for credit-starved .cancel")
            samplesMs.append(elapsedMilliseconds(since: t0))
        }
        precondition(
            env.harness.workerPipeInputCount - baselinePipeInputs == 8,
            "Credit-blocked pipe chunks must remain blocked while .cancel bypasses them"
        )
        try await env.disconnectDirect(connID)

        samplesMs.sort()
        recorder.record(
            "transport.drone.credit_starved_cancel_ms",
            value: percentile(samplesMs, fraction: 0.50),
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "transport",
            category: "Drone Flow Control",
            description: "Control .cancel -> .cancelled bypass RTT on a credit-starved 2 MiB pipe stream",
            details: latencyDetailsMs(samplesMs, extra: [
                "starved_stream_bytes": .int(2 * 1_048_576),
                "blocked_chunks_queued": .int(2),
            ])
        )
    }

    private static func measureReconnectFailover(
        env: LoopbackEnvironment,
        into recorder: MetricRecorder
    ) async throws {
        let proxy = try LoopbackMeterProxy(targetPort: env.port)
        let proxyPort = try await proxy.start()
        defer { proxy.stop() }

        var samplesMs: [Double] = []
        samplesMs.reserveCapacity(5)

        // 1 warmup + 5 measured live drop -> reconnect -> authenticated .heartbeat echo recoveries
        for iteration in 0..<6 {
            let droppedID = DroneConnectionID()
            env.controller.connect(peerID: env.workerPeer, host: "127.0.0.1", port: proxyPort, connectionID: droppedID)
            try await env.waitForConnected(droppedID)

            let disconnectWaiter = env.harness.registerDisconnect(droppedID)
            let t0 = nowNanoseconds()
            proxy.severActiveSockets()
            await disconnectWaiter.wait()

            let recoveredID = DroneConnectionID()
            env.controller.connect(peerID: env.workerPeer, host: "127.0.0.1", port: env.port, connectionID: recoveredID)
            try await env.waitForConnected(recoveredID)

            let tsAtConnect = env.controller.lastValidRecordTimestamp(for: recoveredID) ?? .now
            env.controller.send(DroneEnvelope(kind: .heartbeat, requestID: UUID(), body: .empty), on: recoveredID)
            try await waitUntil(timeoutSeconds: 5, pollMicroseconds: 200) {
                guard let latest = env.controller.lastValidRecordTimestamp(for: recoveredID) else { return false }
                return latest > tsAtConnect
            }

            let recoveryMs = elapsedMilliseconds(since: t0)
            if iteration > 0 {
                samplesMs.append(recoveryMs)
            }
            try await env.disconnectDirect(recoveredID)
        }

        samplesMs.sort()
        recorder.record(
            "transport.drone.reconnect_failover_loopback_ms",
            value: percentile(samplesMs, fraction: 0.50),
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "transport",
            category: "Drone Failover Recovery",
            description: "Live loopback TCP drop -> reconnect -> authenticated .heartbeat echo recovery latency",
            details: latencyDetailsMs(samplesMs)
        )
    }

    // MARK: - Helpers

    private static func recordRTTPair(
        p50Key: String,
        p95Key: String,
        category: String,
        label: String,
        samplesMs: [Double],
        into recorder: MetricRecorder
    ) {
        let details = latencyDetailsMs(samplesMs)
        recorder.record(
            p50Key,
            value: percentile(samplesMs, fraction: 0.50),
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "transport",
            category: category,
            description: "\(label) (p50)",
            details: details
        )
        recorder.record(
            p95Key,
            value: percentile(samplesMs, fraction: 0.95),
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "transport",
            category: category,
            description: "\(label) (p95)",
            details: details
        )
    }

    private static func latencyDetailsMs(
        _ sortedMs: [Double],
        extra: [String: AnyJSONValue] = [:]
    ) -> [String: AnyJSONValue] {
        let mean = sortedMs.isEmpty ? 0 : sortedMs.reduce(0, +) / Double(sortedMs.count)
        var map: [String: AnyJSONValue] = [
            "p50": .double(roundMetric(percentile(sortedMs, fraction: 0.50))),
            "p95": .double(roundMetric(percentile(sortedMs, fraction: 0.95))),
            "p99": .double(roundMetric(percentile(sortedMs, fraction: 0.99))),
            "mean": .double(roundMetric(mean)),
            "min": .double(roundMetric(sortedMs.first ?? 0)),
            "max": .double(roundMetric(sortedMs.last ?? 0)),
            "samples": .int(sortedMs.count),
        ]
        for (key, value) in extra {
            map[key] = value
        }
        return map
    }

    private static func runSlidingWindow(
        totalCount: Int,
        concurrency: Int,
        operation: @escaping @Sendable (Int) async throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var issued = 0
            let initial = min(totalCount, concurrency)
            for _ in 0..<initial {
                let index = issued
                issued += 1
                group.addTask { try await operation(index) }
            }
            while try await group.next() != nil {
                if issued < totalCount {
                    let index = issued
                    issued += 1
                    group.addTask { try await operation(index) }
                }
            }
        }
    }

    private static func nowNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    private static func elapsedMilliseconds(since start: UInt64) -> Double {
        let end = DispatchTime.now().uptimeNanoseconds
        let delta = end >= start ? end - start : 0
        return Double(delta) / 1_000_000.0
    }

    private static func elapsedSeconds(since start: UInt64) -> Double {
        let end = DispatchTime.now().uptimeNanoseconds
        let delta = end >= start ? end - start : 0
        return Double(delta) / 1_000_000_000.0
    }

    private static func waitUntil(
        timeoutSeconds: Int,
        pollMicroseconds: Int = 500,
        predicate: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while !predicate() {
            if ContinuousClock.now >= deadline {
                throw TransportBenchError.timedOut
            }
            try await Task.sleep(for: .microseconds(pollMicroseconds))
        }
    }
}

// MARK: - Loopback Infrastructure

private enum TransportBenchError: Error {
    case timedOut
    case missingConnection
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) { self.value = value }

    func get() -> Bool { lock.withLock { value } }
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
}

private final class InMemoryPairingStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private final class ReplyWaiter<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    private var continuation: CheckedContinuation<Value, Never>?

    func resolve(_ resolved: Value) {
        let pending: CheckedContinuation<Value, Never>? = lock.withLock {
            guard value == nil else { return nil }
            value = resolved
            let cont = continuation
            continuation = nil
            return cont
        }
        pending?.resume(returning: resolved)
    }

    func wait() async -> Value {
        await withCheckedContinuation { cont in
            let ready: Value? = lock.withLock {
                if let value { return value }
                continuation = cont
                return nil
            }
            if let ready { cont.resume(returning: ready) }
        }
    }
}

private final class LoopbackEnvironment: @unchecked Sendable {
    let worker: DroneLANTransport
    let controller: DroneLANTransport
    let harness: LoopbackTransportHarness
    let workerPeer: DronePeerID
    let port: UInt16

    private init(
        worker: DroneLANTransport,
        controller: DroneLANTransport,
        harness: LoopbackTransportHarness,
        workerPeer: DronePeerID,
        port: UInt16
    ) {
        self.worker = worker
        self.controller = controller
        self.harness = harness
        self.workerPeer = workerPeer
        self.port = port
    }

    static func start() async throws -> LoopbackEnvironment {
        let workerStore = InMemoryPairingStorage()
        let controllerStore = InMemoryPairingStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStore)
        let workerPins = DronePairingStore(role: .worker, storage: workerStore)
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStore)
        let controllerPins = DronePairingStore(role: .controller, storage: controllerStore)

        let workerKey = try workerIdentity.loadOrCreate()
        let controllerKey = try controllerIdentity.loadOrCreate()
        let workerPeer = try workerIdentity.loadOrCreatePeerID()
        let controllerPeer = try controllerIdentity.loadOrCreatePeerID()
        try controllerPins.approve(workerKey.publicKey, for: workerPeer, replacing: nil)
        try workerPins.approve(controllerKey.publicKey, for: controllerPeer, replacing: nil)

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
        let harness = LoopbackTransportHarness(worker: worker)
        worker.onEvent = { harness.handleWorkerEvent($0) }
        controller.onEvent = { harness.handleControllerEvent($0) }

        worker.startListening()
        let port = await harness.waitForListeningPort()
        return LoopbackEnvironment(
            worker: worker,
            controller: controller,
            harness: harness,
            workerPeer: workerPeer,
            port: port
        )
    }

    func connectDirect() async throws -> DroneConnectionID {
        let connID = DroneConnectionID()
        controller.connect(peerID: workerPeer, host: "127.0.0.1", port: port, connectionID: connID)
        try await waitForConnected(connID)
        return connID
    }

    func waitForConnected(_ connID: DroneConnectionID) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(harness.controllerConnectionID == connID && harness.workerConnectionID != nil) {
            if ContinuousClock.now >= deadline {
                throw TransportBenchError.timedOut
            }
            try await Task.sleep(for: .microseconds(250))
        }
    }

    func disconnectDirect(_ connID: DroneConnectionID) async throws {
        controller.disconnect(connID)
        let deadline = ContinuousClock.now + .seconds(10)
        while harness.controllerConnectionID != nil || harness.workerConnectionID != nil {
            if ContinuousClock.now >= deadline {
                throw TransportBenchError.timedOut
            }
            try await Task.sleep(for: .microseconds(250))
        }
    }

    func stop() {
        controller.stop()
        worker.stop()
    }
}

private final class LoopbackTransportHarness: @unchecked Sendable {
    private let lock = NSLock()
    private unowned let worker: DroneLANTransport
    private let dummyReadBlock = deterministicBytes(count: 262_144, seed: 0xDEAD_BEEF)

    private var portWaiter = ReplyWaiter<UInt16>()
    private var workerConn: DroneConnectionID?
    private var controllerConn: DroneConnectionID?
    private var outputCount = 0
    private var pipeInputCount = 0
    private var replyWaiters: [UUID: ReplyWaiter<DroneEnvelope>] = [:]
    private var disconnectWaiters: [DroneConnectionID: ReplyWaiter<Void>] = [:]

    var workerConnectionID: DroneConnectionID? { lock.withLock { workerConn } }
    var controllerConnectionID: DroneConnectionID? { lock.withLock { controllerConn } }
    var controllerOutputCount: Int { lock.withLock { outputCount } }
    var workerPipeInputCount: Int { lock.withLock { pipeInputCount } }

    init(worker: DroneLANTransport) {
        self.worker = worker
    }

    func waitForListeningPort() async -> UInt16 {
        await portWaiter.wait()
    }

    func registerReply(_ requestID: UUID) -> ReplyWaiter<DroneEnvelope> {
        let waiter = ReplyWaiter<DroneEnvelope>()
        lock.withLock { replyWaiters[requestID] = waiter }
        return waiter
    }

    func registerDisconnect(_ connID: DroneConnectionID) -> ReplyWaiter<Void> {
        let waiter = ReplyWaiter<Void>()
        lock.withLock { disconnectWaiters[connID] = waiter }
        return waiter
    }

    func handleWorkerEvent(_ event: DroneTransportEvent) {
        switch event {
        case .listening(let port):
            portWaiter.resolve(port)
        case .connected(let id, _, _):
            lock.withLock { workerConn = id }
        case .disconnected(let id, _):
            lock.withLock {
                if workerConn == id { workerConn = nil }
            }
        case .envelope(let id, _, let env):
            handleWorkerEnvelope(env, on: id)
        default:
            break
        }
    }

    private func handleWorkerEnvelope(_ env: DroneEnvelope, on id: DroneConnectionID) {
        switch env.kind {
        case .input:
            if case .input(let body) = env.body, body.offset != nil {
                lock.withLock { pipeInputCount += 1 }
            } else if let req = env.requestID {
                worker.send(DroneEnvelope(kind: .ack, requestID: req, sessionID: env.sessionID, body: .empty), on: id)
            }
        case .execInput:
            if let req = env.requestID {
                worker.send(DroneEnvelope(kind: .ack, requestID: req, sessionID: env.sessionID, body: .empty), on: id)
            }
        case .cancel:
            if let req = env.requestID {
                worker.send(DroneEnvelope(kind: .cancelled, requestID: req, sessionID: env.sessionID, body: .empty), on: id)
            }
        case .benchmarkProbe:
            if let req = env.requestID, case .benchmarkProbe(let probe) = env.body {
                let ack = DroneBenchmarkProbeAck(
                    probeId: probe.probeId,
                    chunkIndex: probe.chunkIndex,
                    receivedBytes: probe.payload.count,
                    totalReceivedBytes: probe.payload.count,
                    complete: true,
                    serverProcessingMs: 0,
                    payloadSHA256: nil
                )
                worker.send(DroneEnvelope(kind: .benchmarkAck, requestID: req, body: .benchmarkAck(ack)), on: id)
            }
        case .transferChunk:
            if let req = env.requestID, case .transfer(.chunk(let tid, let off, let data)) = env.body {
                worker.send(
                    DroneEnvelope(
                        kind: .transferAck,
                        requestID: req,
                        body: .transfer(.ack(id: tid, offset: off + Int64(data.count), path: nil))
                    ),
                    on: id
                )
            }
        case .transferOpen:
            if let req = env.requestID, case .transfer(.read(_, _, let off, _)) = env.body {
                worker.send(
                    DroneEnvelope(
                        kind: .transferAck,
                        requestID: req,
                        body: .transfer(.readData(offset: off, data: dummyReadBlock, eof: false))
                    ),
                    on: id
                )
            }
        default:
            break
        }
    }

    func handleControllerEvent(_ event: DroneTransportEvent) {
        switch event {
        case .connected(let id, _, _):
            lock.withLock { controllerConn = id }
        case .disconnected(let id, _):
            let disconnectWaiter: ReplyWaiter<Void>? = lock.withLock {
                if controllerConn == id { controllerConn = nil }
                return disconnectWaiters.removeValue(forKey: id)
            }
            disconnectWaiter?.resolve(())
        case .envelope(_, _, let env):
            if env.kind == .output {
                lock.withLock { outputCount += 1 }
            }
            if let req = env.requestID {
                let waiter = lock.withLock { replyWaiters.removeValue(forKey: req) }
                waiter?.resolve(env)
            }
        default:
            break
        }
    }
}

private final class LoopbackMeterProxy: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.blau.bench.wire-meter")
    private let lock = NSLock()
    private let listener: NWListener
    private var sockets: [NWConnection] = []
    private var c2wDecoder = DroneWire.StreamDecoder()
    private var w2cDecoder = DroneWire.StreamDecoder()
    private var c2wRecords = 0
    private var c2wBytes = 0
    private var w2cRecords = 0
    private var w2cBytes = 0

    init(targetPort: UInt16) throws {
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        listener = try NWListener(using: params, on: .any)
        listener.newConnectionHandler = { [weak self] clientConn in
            guard let self else {
                clientConn.cancel()
                return
            }
            let serverConn = NWConnection(
                host: "127.0.0.1",
                port: NWEndpoint.Port(rawValue: targetPort)!,
                using: params
            )
            self.lock.withLock {
                self.sockets.append(contentsOf: [clientConn, serverConn])
            }
            clientConn.start(queue: self.queue)
            serverConn.start(queue: self.queue)
            self.pump(from: clientConn, to: serverConn, isC2W: true)
            self.pump(from: serverConn, to: clientConn, isC2W: false)
        }
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { [self] state in
                if case .ready = state, let port = listener.port?.rawValue, port != 0 {
                    listener.stateUpdateHandler = nil
                    cont.resume(returning: port)
                } else if case .failed(let error) = state {
                    listener.stateUpdateHandler = nil
                    cont.resume(throwing: error)
                }
            }
            listener.start(queue: queue)
        }
    }

    func resetCounters() {
        lock.withLock {
            c2wRecords = 0
            c2wBytes = 0
            w2cRecords = 0
            w2cBytes = 0
        }
    }

    func snapshot() -> (c2wRecords: Int, c2wBytes: Int, w2cRecords: Int, w2cBytes: Int) {
        lock.withLock { (c2wRecords, c2wBytes, w2cRecords, w2cBytes) }
    }

    func severActiveSockets() {
        let active = lock.withLock { () -> [NWConnection] in
            let current = sockets
            sockets.removeAll(keepingCapacity: true)
            return current
        }
        queue.async {
            for socket in active {
                socket.cancel()
            }
        }
    }

    private func pump(from src: NWConnection, to dst: NWConnection, isC2W: Bool) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, eof, err in
            guard let self, let data, !data.isEmpty, err == nil else {
                dst.cancel()
                return
            }
            self.lock.withLock {
                if isC2W {
                    self.c2wBytes += data.count
                    if case .success(let records) = self.c2wDecoder.append(data) {
                        self.c2wRecords += records.count
                    }
                } else {
                    self.w2cBytes += data.count
                    if case .success(let records) = self.w2cDecoder.append(data) {
                        self.w2cRecords += records.count
                    }
                }
            }
            dst.send(content: data, completion: .contentProcessed { sendErr in
                if eof || sendErr != nil {
                    dst.cancel()
                } else {
                    self.pump(from: src, to: dst, isC2W: isC2W)
                }
            })
        }
    }

    func stop() {
        let active = lock.withLock { () -> [NWConnection] in
            let current = sockets
            sockets.removeAll()
            return current
        }
        queue.sync {
            listener.cancel()
            for socket in active {
                socket.cancel()
            }
        }
    }
}
