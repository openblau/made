import CryptoKit
import Foundation
import os
import Testing
@testable import Pilot

private final class ScriptedMonotonicClock: Sendable {
    private let values: OSAllocatedUnfairLock<[Double]>

    init(_ timestamps: [Double]) {
        self.values = OSAllocatedUnfairLock(initialState: timestamps)
    }

    func next() -> Double {
        values.withLock { queue in
            guard !queue.isEmpty else { return 0 }
            return queue.removeFirst()
        }
    }
}

private final class MutableDateClock: Sendable {
    private let state: OSAllocatedUnfairLock<Date>

    init(_ initial: Date) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    func now() -> Date {
        state.withLock { $0 }
    }

    func set(_ date: Date) {
        state.withLock { $0 = date }
    }
}

private func makeTemporaryTestDirectory(prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - §6 Benchmark & Link Classification

@Suite("§6 Drone throughput benchmark & link classification")
struct DroneThroughputBenchmarkTests {
    @Test("Low-latency high-throughput links classify as local and use uncompressed bundles")
    func localLinkClassUsesUncompressedBundles() {
        let fastSamples: [(latencyMs: Double, throughputMbps: Double)] = [
            (0.0, 500.01),
            (1.2, 920.0),
            (4.99, 500.01),
        ]

        for sample in fastSamples {
            let linkClass = DroneLinkClassifier.classify(
                latencyMs: sample.latencyMs,
                throughputMbps: sample.throughputMbps
            )
            #expect(linkClass == .local)
            #expect(DroneLinkClass.classify(
                latencyMs: sample.latencyMs,
                throughputMbps: sample.throughputMbps
            ) == .local)
            #expect(linkClass.recommendedBundleCompression == .none)
            #expect(DroneLinkClassifier.bundleCompression(for: linkClass) == .none)
            #expect(DroneLinkClassifier.bundleCompression(
                for: linkClass,
                droneAdvertisedCompression: DroneBundleCompression.none
            ) == .none)
            #expect(DroneLinkClassifier.bundleCompression(
                for: linkClass,
                droneAdvertisedCompression: .zstd
            ) == .none)
        }

        // Strict threshold boundaries: latency must be < 5 ms AND throughput must be > 500 Mbps.
        #expect(DroneLinkClassifier.classify(latencyMs: 5.0, throughputMbps: 1_000.0) == .tailnet)
        #expect(DroneLinkClassifier.classify(latencyMs: 4.99, throughputMbps: 500.0) == .tailnet)
        #expect(DroneLinkClassifier.classify(latencyMs: 2.0, throughputMbps: 250.0) == .tailnet)
    }

    @Test(
        "Tailnet links (5-50 ms) always force zstd compression regardless of drone advertisement",
        arguments: [
            (5.0, 950.0),
            (12.5, 400.0),
            (30.0, 1_200.0),
            (50.0, 800.0),
            (2.0, 450.0),
        ]
    )
    func tailnetLinkClassForcesZstdRegardlessOfAdvertisement(
        latencyMs: Double,
        throughputMbps: Double
    ) {
        let measuredAt = Date(timeIntervalSince1970: 1_740_000_000)
        let linkClass = DroneLinkClassifier.classify(
            latencyMs: latencyMs,
            throughputMbps: throughputMbps
        )
        #expect(linkClass == .tailnet)
        #expect(linkClass.recommendedBundleCompression == .zstd)
        #expect(DroneLinkClassifier.bundleCompression(
            for: linkClass,
            droneAdvertisedCompression: DroneBundleCompression.none
        ) == .zstd)
        #expect(DroneLinkClassifier.bundleCompression(
            for: linkClass,
            droneAdvertisedCompression: .zstd
        ) == .zstd)
        #expect(DroneLinkClassifier.bundleCompression(
            for: linkClass,
            droneAdvertisedCompression: nil
        ) == .zstd)

        let result = DroneThroughputBenchmarkResult(
            latencyMs: latencyMs,
            throughputMbps: throughputMbps,
            measuredAt: measuredAt
        )
        #expect(result.linkClass == .tailnet)
        #expect(DroneLinkClassifier.bundleCompression(
            for: result,
            droneAdvertisedCompression: DroneBundleCompression.none,
            now: measuredAt
        ) == .zstd)
    }

    @Test(
        "Remote links (> 50 ms) always force zstd compression regardless of drone advertisement",
        arguments: [
            (50.01, 1_000.0),
            (75.0, 600.0),
            (180.0, 40.0),
            (-1.0, 900.0),
            (Double.nan, 900.0),
            (Double.infinity, 900.0),
        ]
    )
    func remoteLinkClassForcesZstdRegardlessOfAdvertisement(
        latencyMs: Double,
        throughputMbps: Double
    ) {
        let linkClass = DroneLinkClassifier.classify(
            latencyMs: latencyMs,
            throughputMbps: throughputMbps
        )
        #expect(linkClass == .remote)
        #expect(linkClass.recommendedBundleCompression == .zstd)
        #expect(DroneLinkClassifier.bundleCompression(
            for: linkClass,
            droneAdvertisedCompression: DroneBundleCompression.none
        ) == .zstd)
        #expect(DroneLinkClassifier.bundleCompression(
            for: linkClass,
            droneAdvertisedCompression: .zstd
        ) == .zstd)

        if latencyMs.isFinite, latencyMs >= 0 {
            let measuredAt = Date(timeIntervalSince1970: 1_740_000_000)
            let result = DroneThroughputBenchmarkResult(
                latencyMs: latencyMs,
                throughputMbps: throughputMbps,
                measuredAt: measuredAt
            )
            #expect(result.linkClass == .remote)
            #expect(DroneLinkClassifier.bundleCompression(
                for: result,
                droneAdvertisedCompression: DroneBundleCompression.none,
                now: measuredAt
            ) == .zstd)
        }
    }

    @Test("Streaming probe defaults to 16 MB adaptive cap (responder allows up to 64 MB) and verifies SHA-256 round-trip")
    func streamingProbeDefaultSizeAndChecksumRoundTrip() async throws {
        let expectedDefaultSize = 16 * 1_024 * 1_024
        #expect(DroneThroughputBenchmarker.defaultProbeByteCount == expectedDefaultSize)
        #expect(DroneThroughputBenchmarker.defaultMaxBurstBytes == expectedDefaultSize)
        #expect(DroneThroughputBenchmarker().probeByteCount == expectedDefaultSize)
        #expect(DroneBenchmarkConstants.maxTotalBytes == 64 * 1_024 * 1_024)

        let measuredAt = Date(timeIntervalSince1970: 1_740_000_000)
        // 3 ping RTTs: 1.0 ms, 4.0 ms, 2.0 ms -> median 2.0 ms.
        // Bulk 1 MB transfer: 10 ms elapsed -> (1_048_576 * 8) / (0.010 * 1_000_000) = 838.8608 Mbps.
        let clock = ScriptedMonotonicClock([
            0.000, 0.001,
            1.000, 1.004,
            2.000, 2.002,
            10.000, 10.010,
        ])
        let probeBytes = 1_024 * 1_024
        let chunkBytes = 256 * 1_024
        let benchmarker = DroneThroughputBenchmarker(
            monotonicClock: { clock.next() },
            dateProvider: { measuredAt }
        )
        let responder = DroneBenchmarkResponder()
        let capturedBulkChunks = OSAllocatedUnfairLock(initialState: [DroneBenchmarkProbeRequest]())

        let result = try await benchmarker.run(
            probeBytes: probeBytes,
            chunkBytes: chunkBytes,
            requireChecksum: true
        ) { request in
            if request.totalBytes == probeBytes {
                capturedBulkChunks.withLock { $0.append(request) }
            }
            return try await responder.handle(request)
        }

        let expectedMbps = (Double(probeBytes) * 8.0) / (0.010 * 1_000_000.0)
        #expect(abs(result.latencyMs - 2.0) < 0.0001)
        #expect(abs(result.throughputMbps - expectedMbps) < 0.0001)
        #expect(result.linkClass == .local)
        #expect(result.recommendedBundleCompression == .none)
        #expect(result.measuredAt == measuredAt)
        #expect(result.expiresAt == measuredAt.addingTimeInterval(24 * 60 * 60))

        let chunks = capturedBulkChunks.withLock { $0 }
        #expect(chunks.count == 4)
        #expect(chunks.map(\.chunkIndex) == [0, 1, 2, 3])
        #expect(chunks.allSatisfy { $0.totalChunks == 4 && $0.totalBytes == probeBytes })
        let bulkProbeId = try #require(chunks.first?.probeId)

        var independentHasher = SHA256()
        for chunk in chunks {
            independentHasher.update(data: chunk.payload)
        }
        let expectedDigest = DroneThroughputBenchmarker.hexDigest(independentHasher.finalize())
        let responderDigest = await responder.completedSHA256(for: bulkProbeId)
        #expect(responderDigest == expectedDigest)
        #expect(await responder.activeProbeCount == 0)

        // Tampered final checksum must fail verification.
        let tamperedClock = ScriptedMonotonicClock([
            0.0, 0.001,
            1.0, 1.001,
            2.0, 2.001,
            3.0, 3.010,
        ])
        let tamperedBenchmarker = DroneThroughputBenchmarker(
            monotonicClock: { tamperedClock.next() },
            dateProvider: { measuredAt }
        )
        let badDigest = String(repeating: "0", count: 64)
        do {
            _ = try await tamperedBenchmarker.run(
                probeBytes: 64 * 1_024,
                chunkBytes: 32 * 1_024,
                requireChecksum: true
            ) { request in
                let receipt = try await responder.handle(request)
                if request.totalBytes == 64 * 1_024 && request.isFinalChunk {
                    return DroneBenchmarkChunkReceipt(ack: receipt.ack, payloadSHA256: badDigest)
                }
                return receipt
            }
            Issue.record("Expected checksum mismatch error for tampered benchmark digest")
        } catch let error as DroneThroughputBenchmarkError {
            if case .checksumMismatch(_, let actual) = error {
                #expect(actual == badDigest)
            } else {
                Issue.record("Unexpected benchmark error: \(error)")
            }
        }

        // Envelope-level round-trip over .benchmarkProbe / .benchmarkAck.
        let envelopeClock = ScriptedMonotonicClock([
            0.0, 0.020,
            1.0, 1.020,
            2.0, 2.020,
            5.0, 5.040,
        ])
        let envelopeBenchmarker = DroneThroughputBenchmarker(
            monotonicClock: { envelopeClock.next() },
            dateProvider: { measuredAt }
        )
        let envelopeResult = try await envelopeBenchmarker.runOverEnvelope(
            probeBytes: 512 * 1_024,
            chunkBytes: 128 * 1_024
        ) { envelope in
            try await responder.handleEnvelope(envelope)
        }
        #expect(abs(envelopeResult.latencyMs - 20.0) < 0.0001)
        #expect(envelopeResult.linkClass == .tailnet)
        #expect(envelopeResult.recommendedBundleCompression == .zstd)
    }

    @Test("Benchmark cache expires after 24 hours and immediately on reconnect")
    func benchmarkCacheExpiryAndImmediateReconnectInvalidation() async throws {
        let base = Date(timeIntervalSince1970: 1_740_000_000)
        let clock = MutableDateClock(base)
        let cache = DroneBenchmarkCache(dateProvider: { clock.now() })
        let droneA = UUID()
        let droneB = UUID()

        let localResult = DroneThroughputBenchmarkResult(
            latencyMs: 1.5,
            throughputMbps: 850.0,
            measuredAt: base
        )
        #expect(localResult.linkClass == .local)
        #expect(!localResult.isExpired(now: base.addingTimeInterval(24 * 60 * 60 - 1)))
        #expect(localResult.isExpired(now: base.addingTimeInterval(24 * 60 * 60)))

        // Storing a result with a longer expiresAt must still clamp to the 24-hour TTL ceiling.
        let oversizedExpiry = DroneThroughputBenchmarkResult(
            latencyMs: 1.5,
            throughputMbps: 850.0,
            measuredAt: base,
            expiresAt: base.addingTimeInterval(72 * 60 * 60)
        )
        try await cache.store(oversizedExpiry, for: droneA)
        try await cache.store(localResult, for: droneB)

        // Still fresh one second before the 24-hour TTL boundary.
        clock.set(base.addingTimeInterval(24 * 60 * 60 - 1))
        let freshA = await cache.result(for: droneA)
        #expect(freshA?.linkClass == .local)
        #expect(await cache.bundleCompression(for: droneA, droneAdvertisedCompression: DroneBundleCompression.none) == .none)

        let doctorOutput = try #require(
            await cache.formatDoctorOutput(for: droneA, droneAdvertisedCompression: DroneBundleCompression.none)
        )
        #expect(doctorOutput.contains("latency_ms=1.50"))
        #expect(doctorOutput.contains("throughput_mbps=850.00"))
        #expect(doctorOutput.contains("link_class=local"))
        #expect(doctorOutput.contains("bundle_compression=none"))

        // At exactly 24 hours, both results expire and compression falls back conservatively to .zstd.
        clock.set(base.addingTimeInterval(24 * 60 * 60))
        #expect(await cache.result(for: droneA) == nil)
        #expect(await cache.result(for: droneB) == nil)
        #expect(await cache.bundleCompression(for: droneA, droneAdvertisedCompression: DroneBundleCompression.none) == .zstd)

        // Immediate invalidation on reconnect clears only the reconnecting drone.
        let reconnectTime = base.addingTimeInterval(25 * 60 * 60)
        clock.set(reconnectTime)
        let freshMeasurement = DroneThroughputBenchmarkResult(
            latencyMs: 1.0,
            throughputMbps: 950.0,
            measuredAt: reconnectTime
        )
        try await cache.store(freshMeasurement, for: droneA)
        try await cache.store(freshMeasurement, for: droneB)
        try await cache.store(freshMeasurement, for: "mini-string-id")

        clock.set(reconnectTime.addingTimeInterval(1))
        #expect(await cache.result(for: droneA) != nil)
        await cache.invalidateOnReconnect(droneId: droneA)
        await cache.invalidateOnReconnect(droneId: "mini-string-id")

        #expect(await cache.result(for: droneA) == nil)
        #expect(await cache.result(for: "mini-string-id") == nil)
        #expect(await cache.bundleCompression(for: droneA, droneAdvertisedCompression: DroneBundleCompression.none) == .zstd)
        #expect(await cache.result(for: droneB) == freshMeasurement)
        #expect(await cache.bundleCompression(for: droneB, droneAdvertisedCompression: DroneBundleCompression.none) == .none)
    }
}

// MARK: - §7 & Smoke #8 / #9 Fleet Scheduler

@Suite("§7 Drone fleet scheduler & Smoke #8 / #9")
struct DroneFleetSchedulerTests {
    private func makeNode(
        id: UUID = UUID(),
        hostname: String,
        status: DroneMachineStatus = .idle,
        activeJobId: String? = nil,
        latencyMs: Double? = nil,
        throughputMbps: Double? = nil,
        heartbeatAt: Date,
        supportedHarnesses: Set<String> = [],
        hasAgentGrant: Bool = false,
        estimatedRemainingSeconds: TimeInterval? = nil
    ) -> DroneFleetNodeSnapshot {
        let benchmark: DroneThroughputBenchmarkResult?
        if let latencyMs, let throughputMbps {
            benchmark = DroneThroughputBenchmarkResult(
                latencyMs: latencyMs,
                throughputMbps: throughputMbps,
                measuredAt: heartbeatAt
            )
        } else {
            benchmark = nil
        }
        return DroneFleetNodeSnapshot(
            droneId: id,
            hostname: hostname,
            status: status,
            activeJobId: activeJobId,
            benchmark: benchmark,
            lastHeartbeatAt: heartbeatAt,
            supportedHarnesses: supportedHarnesses,
            hasAgentGrant: hasAgentGrant,
            estimatedRemainingSeconds: estimatedRemainingSeconds
        )
    }

    @Test("Scheduler filters strictly to fresh idle nodes and never schedules on busy, syncing, or draining")
    func filtersStrictlyToIdleNodes() throws {
        let now = Date(timeIntervalSince1970: 1_740_000_000)
        let busyNode = makeNode(
            hostname: "busy-local.lan",
            status: .busy,
            activeJobId: "job-running",
            latencyMs: 1.0,
            throughputMbps: 1_000.0,
            heartbeatAt: now
        )
        let syncingNode = makeNode(
            hostname: "syncing-local.lan",
            status: .syncing,
            latencyMs: 1.0,
            throughputMbps: 1_000.0,
            heartbeatAt: now
        )
        let drainingNode = makeNode(
            hostname: "draining-local.lan",
            status: .draining,
            latencyMs: 1.0,
            throughputMbps: 1_000.0,
            heartbeatAt: now
        )
        let staleIdleNode = makeNode(
            hostname: "stale-local.lan",
            status: .idle,
            latencyMs: 1.0,
            throughputMbps: 1_000.0,
            heartbeatAt: now.addingTimeInterval(-(DroneProtocol.heartbeatTimeoutSeconds + 1))
        )
        let healthyIdleNode = makeNode(
            hostname: "idle-remote.ts.net",
            status: .idle,
            latencyMs: 80.0,
            throughputMbps: 50.0,
            heartbeatAt: now
        )

        let scheduler = try DroneFleetScheduler(
            initialNodes: [busyNode, syncingNode, drainingNode, staleIdleNode, healthyIdleNode]
        )

        let eligible = scheduler.eligibleIdleNodes(now: now)
        #expect(eligible.map(\.droneId) == [healthyIdleNode.droneId])

        let first = try scheduler.schedule(DroneFleetWorkRequest(workspaceId: "ws-1"), now: now)
        #expect(first == .assign(
            droneId: healthyIdleNode.droneId,
            hostname: healthyIdleNode.hostname,
            compression: .zstd
        ))

        // With the lone idle node now reserved (.syncing), subsequent work queues rather than hitting busy/syncing/draining.
        let second = try scheduler.schedule(DroneFleetWorkRequest(workspaceId: "ws-2"), now: now)
        guard case .queued(let position, let eta) = second else {
            Issue.record("Expected second request to queue, got \(second)")
            return
        }
        #expect(position == 1)
        #expect((eta ?? 0) > 0)
    }

    @Test("Scheduler ranks local over tailnet over remote and higher throughput within same link class")
    func prefersLinkClassThenThroughputAndRespectsCapabilities() throws {
        let now = Date(timeIntervalSince1970: 1_740_000_000)
        let localFast = makeNode(
            hostname: "mini-local-fast.lan",
            latencyMs: 2.0,
            throughputMbps: 950.0,
            heartbeatAt: now,
            supportedHarnesses: ["claude-code"],
            hasAgentGrant: true
        )
        let localSlow = makeNode(
            hostname: "mini-local-slow.lan",
            latencyMs: 1.0,
            throughputMbps: 600.0,
            heartbeatAt: now,
            supportedHarnesses: ["claude-code"],
            hasAgentGrant: true
        )
        let tailnetFast = makeNode(
            hostname: "mini-tailnet-fast.tailnet.ts.net",
            latencyMs: 25.0,
            throughputMbps: 420.0,
            heartbeatAt: now,
            supportedHarnesses: ["claude-code", "codex"],
            hasAgentGrant: true
        )
        let tailnetSlow = makeNode(
            hostname: "mini-tailnet-slow.tailnet.ts.net",
            latencyMs: 10.0,
            throughputMbps: 180.0,
            heartbeatAt: now,
            supportedHarnesses: ["claude-code"],
            hasAgentGrant: false
        )
        let remoteFast = makeNode(
            hostname: "mini-remote-fast.example.net",
            latencyMs: 90.0,
            throughputMbps: 980.0,
            heartbeatAt: now,
            supportedHarnesses: ["claude-code"],
            hasAgentGrant: true
        )
        let unbenchmarked = makeNode(
            hostname: "mini-unbenchmarked.lan",
            heartbeatAt: now,
            supportedHarnesses: ["claude-code"],
            hasAgentGrant: true
        )

        let scheduler = try DroneFleetScheduler(
            initialNodes: [unbenchmarked, remoteFast, tailnetSlow, localSlow, tailnetFast, localFast]
        )

        let ranked = scheduler.rankedNodes(now: now).map(\.droneId)
        #expect(ranked == [
            localFast.droneId,
            localSlow.droneId,
            tailnetFast.droneId,
            tailnetSlow.droneId,
            remoteFast.droneId,
            unbenchmarked.droneId,
        ])

        // Smoke #8 capability filter: a request needing codex + agent grant routes directly to tailnetFast.
        let codexDecision = try scheduler.schedule(
            DroneFleetWorkRequest(
                workspaceId: "ws-codex",
                requiredHarness: "codex",
                requiresAgentGrant: true
            ),
            now: now
        )
        #expect(codexDecision == .assign(
            droneId: tailnetFast.droneId,
            hostname: tailnetFast.hostname,
            compression: .zstd
        ))

        // Remaining idle nodes assign strictly in preference order with link-derived compression.
        let expectedOrder: [(DroneFleetNodeSnapshot, DroneBundleCompression)] = [
            (localFast, .none),
            (localSlow, .none),
            (tailnetSlow, .zstd),
            (remoteFast, .zstd),
            (unbenchmarked, .zstd),
        ]
        for (index, expected) in expectedOrder.enumerated() {
            let decision = try scheduler.schedule(
                DroneFleetWorkRequest(workspaceId: "ws-rank-\(index)"),
                now: now
            )
            #expect(decision == .assign(
                droneId: expected.0.droneId,
                hostname: expected.0.hostname,
                compression: expected.1
            ))
        }

        // Invalidating a local benchmark on reconnect drops it below fresh tailnet and forces .zstd.
        scheduler.releaseReservation(droneId: localFast.droneId, status: .idle, now: now)
        scheduler.releaseReservation(droneId: tailnetFast.droneId, status: .idle, now: now)
        scheduler.invalidateBenchmark(droneId: localFast.droneId)
        let afterReconnect = try scheduler.schedule(
            DroneFleetWorkRequest(workspaceId: "ws-after-reconnect"),
            now: now
        )
        #expect(afterReconnect == .assign(
            droneId: tailnetFast.droneId,
            hostname: tailnetFast.hostname,
            compression: .zstd
        ))
        let fallbackLocal = try scheduler.schedule(
            DroneFleetWorkRequest(workspaceId: "ws-unbenchmarked-now"),
            now: now
        )
        #expect(fallbackLocal == .assign(
            droneId: localFast.droneId,
            hostname: localFast.hostname,
            compression: .zstd
        ))
    }

    @Test("When all nodes are busy, scheduler queues jobs with positive multi-server ETA estimates")
    func queuesJobsWithPositiveETAWhenAllNodesBusy() throws {
        let now = Date(timeIntervalSince1970: 1_740_000_000)
        let busy1 = makeNode(
            hostname: "mini-1.lan",
            status: .busy,
            activeJobId: "job-1",
            latencyMs: 1.0,
            throughputMbps: 900.0,
            heartbeatAt: now,
            estimatedRemainingSeconds: 20
        )
        let busy2 = makeNode(
            hostname: "mini-2.tailnet.ts.net",
            status: .busy,
            activeJobId: "job-2",
            latencyMs: 18.0,
            throughputMbps: 300.0,
            heartbeatAt: now,
            estimatedRemainingSeconds: 45
        )
        let scheduler = try DroneFleetScheduler(initialNodes: [busy1, busy2])
        scheduler.recordJobCompletion(durationSeconds: 30)
        #expect(scheduler.averageJobDurationSeconds == 30)

        let req1 = DroneFleetWorkRequest(workspaceId: "ws-q1", estimatedDurationSeconds: 30)
        let req2 = DroneFleetWorkRequest(workspaceId: "ws-q2", estimatedDurationSeconds: 30)
        let req3 = DroneFleetWorkRequest(workspaceId: "ws-q3", estimatedDurationSeconds: 30)
        let urgent = DroneFleetWorkRequest(
            workspaceId: "ws-urgent",
            priority: 10,
            estimatedDurationSeconds: 15
        )

        #expect(try scheduler.schedule(req1, now: now) == .queued(position: 1, estimatedWaitSeconds: 20))
        #expect(try scheduler.schedule(req2, now: now) == .queued(position: 2, estimatedWaitSeconds: 45))
        #expect(try scheduler.schedule(req3, now: now) == .queued(position: 3, estimatedWaitSeconds: 50))
        #expect(try scheduler.schedule(urgent, now: now) == .queued(position: 1, estimatedWaitSeconds: 20))
        #expect(scheduler.queueCount == 4)

        // When mini-1 transitions to idle, highest-priority queued request dequeues onto it.
        try scheduler.updateHeartbeat(
            droneId: busy1.droneId,
            heartbeat: DroneHeartbeatBody(status: .idle),
            at: now.addingTimeInterval(5)
        )
        let dequeued = try #require(scheduler.nextAssignableWork(now: now.addingTimeInterval(5)))
        #expect(dequeued.request == urgent)
        #expect(dequeued.droneId == busy1.droneId)
        #expect(dequeued.compression == .none)
        #expect(scheduler.queueCount == 3)
    }

    @Test("Smoke #9: draining a drone mid-fleet immediately redirects queued and new jobs to remaining idle nodes")
    func smokeTest9DrainRedirectsQueuedAndNewJobsImmediately() throws {
        let now = Date(timeIntervalSince1970: 1_740_000_000)
        let miniLocal = makeNode(
            hostname: "mini-1.lan",
            latencyMs: 1.2,
            throughputMbps: 950.0,
            heartbeatAt: now
        )
        let miniTailnetA = makeNode(
            hostname: "mini-2.tailnet.ts.net",
            latencyMs: 16.0,
            throughputMbps: 350.0,
            heartbeatAt: now
        )
        let miniTailnetB = makeNode(
            hostname: "mini-3.tailnet.ts.net",
            latencyMs: 22.0,
            throughputMbps: 180.0,
            heartbeatAt: now
        )

        let scheduler = try DroneFleetScheduler(
            initialNodes: [miniLocal, miniTailnetA, miniTailnetB]
        )

        // Dispatch initial job onto highest-ranked local node.
        let initialJob = DroneFleetWorkRequest(workspaceId: "ws-initial")
        let initialDecision = try scheduler.schedule(initialJob, now: now)
        #expect(initialDecision == .assign(
            droneId: miniLocal.droneId,
            hostname: miniLocal.hostname,
            compression: .none
        ))

        // Mid-fleet `drone drain` on mini-1 immediately redirects the interrupted job to idle mini-2.
        let rebalance = try scheduler.rebalanceAfterDrain(
            drainingDroneId: miniLocal.droneId,
            interruptedRequests: [initialJob],
            now: now
        )
        #expect(rebalance.drainingDroneId == miniLocal.droneId)
        #expect(scheduler.node(for: miniLocal.droneId)?.status == .draining)
        #expect(rebalance.reassigned == [
            DroneFleetAssignment(
                request: initialJob,
                droneId: miniTailnetA.droneId,
                hostname: miniTailnetA.hostname,
                compression: .zstd
            ),
        ])
        #expect(rebalance.stillQueued.isEmpty)

        // New job submitted after drain routes straight to remaining idle mini-3, never mini-1.
        let newJob = DroneFleetWorkRequest(workspaceId: "ws-new-after-drain")
        let newDecision = try scheduler.schedule(newJob, now: now)
        #expect(newDecision == .assign(
            droneId: miniTailnetB.droneId,
            hostname: miniTailnetB.hostname,
            compression: .zstd
        ))

        // Now all non-draining nodes are occupied; queue two jobs and verify drain redirects queued work.
        let queued1 = DroneFleetWorkRequest(workspaceId: "ws-queued-1", estimatedDurationSeconds: 25)
        let queued2 = DroneFleetWorkRequest(workspaceId: "ws-queued-2", estimatedDurationSeconds: 25)
        guard case .queued(let pos1, let eta1) = try scheduler.schedule(queued1, now: now),
              case .queued(let pos2, let eta2) = try scheduler.schedule(queued2, now: now)
        else {
            Issue.record("Expected queued decisions when all remaining nodes are occupied")
            return
        }
        #expect(pos1 == 1 && (eta1 ?? 0) > 0)
        #expect(pos2 == 2 && (eta2 ?? 0) > 0)

        // mini-3 finishes and becomes idle while mini-2 enters draining.
        try scheduler.updateHeartbeat(
            droneId: miniTailnetB.droneId,
            heartbeat: DroneHeartbeatBody(status: .idle),
            at: now.addingTimeInterval(2)
        )
        let secondDrain = try scheduler.rebalanceAfterDrain(
            drainingDroneId: miniTailnetA.droneId,
            now: now.addingTimeInterval(2)
        )
        #expect(scheduler.node(for: miniTailnetA.droneId)?.status == .draining)
        #expect(secondDrain.reassigned == [
            DroneFleetAssignment(
                request: queued1,
                droneId: miniTailnetB.droneId,
                hostname: miniTailnetB.hostname,
                compression: .zstd
            ),
        ])
        // queued2 remains queued with ETA computed solely from mini-3 (draining mini-1 & mini-2 excluded).
        #expect(secondDrain.stillQueued.count == 1)
        #expect(secondDrain.stillQueued[0].request == queued2)
        #expect(secondDrain.stillQueued[0].position == 1)
        #expect(secondDrain.stillQueued[0].estimatedWaitSeconds == 25)

        // Draining the last active node leaves zero future capacity (ETA becomes nil).
        let finalDrain = try scheduler.rebalanceAfterDrain(
            drainingDroneId: miniTailnetB.droneId,
            now: now.addingTimeInterval(3)
        )
        #expect(finalDrain.reassigned.isEmpty)
        #expect(finalDrain.stillQueued.count == 1)
        #expect(finalDrain.stillQueued[0].estimatedWaitSeconds == nil)
    }
}

// MARK: - §9 Atomic Worktree Registry

@Suite("§9 Atomic worktree registry (worktrees.json)")
struct DroneWorktreeRegistryTests {
    private let tipAlpha = "1111111111111111111111111111111111111111"
    private let tipBeta = "2222222222222222222222222222222222222222"
    private let tipGamma = "3333333333333333333333333333333333333333"

    @Test("Atomic sync and create writes survive simulated crash and recover exact records")
    func atomicWritesSurviveSimulatedCrash() async throws {
        let dir = try makeTemporaryTestDirectory(prefix: "drone-worktree-registry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("worktrees.json")

        let t1 = Date(timeIntervalSince1970: 1_740_000_100)
        let t2 = Date(timeIntervalSince1970: 1_740_000_200)
        let t3 = Date(timeIntervalSince1970: 1_740_000_300)
        let t4 = Date(timeIntervalSince1970: 1_740_000_400)
        let clock = MutableDateClock(t1)

        let writer = DroneWorktreeRegistry(fileURL: fileURL, now: { clock.now() })
        let syncedAlpha = try await writer.recordSync(
            workspaceId: "ws-alpha",
            droneHostname: "mini-1.local",
            tip: tipAlpha
        )
        #expect(syncedAlpha.activeJobId == nil)
        #expect(syncedAlpha.updatedAt == t1)

        clock.set(t2)
        let createdAlpha = try await writer.recordJobCreate(
            workspaceId: "ws-alpha",
            jobId: "job-alpha-1"
        )
        #expect(createdAlpha.droneHostname == "mini-1.local")
        #expect(createdAlpha.lastSyncedTip == tipAlpha)
        #expect(createdAlpha.activeJobId == "job-alpha-1")
        #expect(createdAlpha.updatedAt == t2)

        _ = try await writer.recordSync(
            workspaceId: "ws-beta",
            droneHostname: "mini-2.tailnet.ts.net",
            tip: tipBeta
        )

        clock.set(t3)
        let createdGamma = try await writer.recordJobCreate(
            workspaceId: "ws-gamma",
            jobId: "job-gamma-9",
            droneHostname: "mini-2.tailnet.ts.net",
            lastSyncedTip: tipGamma
        )
        #expect(createdGamma.updatedAt == t3)

        // Verify atomic file permissions (0o600) and zero leftover temp files.
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let permissions = try #require(attributes[.posixPermissions] as? Int)
        #expect((permissions & 0o777) == 0o600)
        let dirContents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(dirContents == ["worktrees.json"])

        // Simulated Pilot crash: instantiate a brand-new registry reading solely from disk.
        let recoveredRegistry = DroneWorktreeRegistry(fileURL: fileURL, now: { clock.now() })
        let recoveryMap = try await recoveredRegistry.loadRecoveryMap()
        #expect(recoveryMap.count == 3)

        let alpha = try #require(recoveryMap["ws-alpha"])
        #expect(alpha.workspaceId == "ws-alpha")
        #expect(alpha.droneHostname == "mini-1.local")
        #expect(alpha.lastSyncedTip == tipAlpha)
        #expect(alpha.activeJobId == "job-alpha-1")
        #expect(alpha.updatedAt == t2)

        let beta = try #require(recoveryMap["ws-beta"])
        #expect(beta.workspaceId == "ws-beta")
        #expect(beta.droneHostname == "mini-2.tailnet.ts.net")
        #expect(beta.lastSyncedTip == tipBeta)
        #expect(beta.activeJobId == nil)
        #expect(beta.updatedAt == t2)

        let gamma = try #require(recoveryMap["ws-gamma"])
        #expect(gamma.workspaceId == "ws-gamma")
        #expect(gamma.droneHostname == "mini-2.tailnet.ts.net")
        #expect(gamma.lastSyncedTip == tipGamma)
        #expect(gamma.activeJobId == "job-gamma-9")
        #expect(gamma.updatedAt == t3)

        // Active job completion updates disk atomically and rejects mismatched job IDs.
        do {
            _ = try await recoveredRegistry.recordJobComplete(
                workspaceId: "ws-alpha",
                jobId: "wrong-job-id"
            )
            Issue.record("Expected mismatchedJobId error")
        } catch let error as DroneWorktreeRegistryError {
            #expect(error == .mismatchedJobId(expected: "job-alpha-1", actual: "wrong-job-id"))
        }

        clock.set(t4)
        let completedAlpha = try await recoveredRegistry.recordJobComplete(
            workspaceId: "ws-alpha",
            jobId: "job-alpha-1"
        )
        #expect(completedAlpha.activeJobId == nil)
        #expect(completedAlpha.updatedAt == t4)

        let postRestart = DroneWorktreeRegistry(fileURL: fileURL)
        let reloadedAlpha = try #require(try await postRestart.record(for: "ws-alpha"))
        #expect(reloadedAlpha.activeJobId == nil)
        #expect(reloadedAlpha.updatedAt == t4)
    }

    @Test("Fleet-wide status view includes all tracked workspaces in summary, table, and JSON")
    func fleetWideStatusViewIncludesAllTrackedWorkspaces() async throws {
        let dir = try makeTemporaryTestDirectory(prefix: "drone-worktree-status")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("worktrees.json")

        let t1 = Date(timeIntervalSince1970: 1_740_010_000)
        let t2 = Date(timeIntervalSince1970: 1_740_010_120)
        let clock = MutableDateClock(t1)
        let registry = DroneWorktreeRegistry(fileURL: fileURL, now: { clock.now() })

        _ = try await registry.recordSync(
            workspaceId: "ws-alpha",
            droneHostname: "mini-1.local",
            tip: tipAlpha
        )
        _ = try await registry.recordJobCreate(
            workspaceId: "ws-alpha",
            jobId: "job-1"
        )
        _ = try await registry.recordSync(
            workspaceId: "ws-beta",
            droneHostname: "mini-2.tailnet.ts.net",
            tip: tipBeta
        )
        clock.set(t2)
        _ = try await registry.recordJobCreate(
            workspaceId: "ws-gamma",
            jobId: "job-2",
            droneHostname: "mini-2.tailnet.ts.net",
            lastSyncedTip: tipGamma
        )

        let summary = try await registry.fleetStatusSummary()
        #expect(summary.totalWorktrees == 3)
        #expect(summary.activeJobCount == 2)
        #expect(summary.worktrees.map(\.workspaceId) == ["ws-alpha", "ws-beta", "ws-gamma"])
        #expect(summary.drones.count == 2)

        #expect(summary.drones[0].droneHostname == "mini-1.local")
        #expect(summary.drones[0].worktreeCount == 1)
        #expect(summary.drones[0].activeJobCount == 1)
        #expect(summary.drones[0].activeJobIds == ["job-1"])
        #expect(summary.drones[0].workspaceIds == ["ws-alpha"])

        #expect(summary.drones[1].droneHostname == "mini-2.tailnet.ts.net")
        #expect(summary.drones[1].worktreeCount == 2)
        #expect(summary.drones[1].activeJobCount == 1)
        #expect(summary.drones[1].activeJobIds == ["job-2"])
        #expect(summary.drones[1].workspaceIds == ["ws-beta", "ws-gamma"])
        #expect(summary.drones[1].lastUpdatedAt == t2)

        let table = try await registry.fleetStatusTable()
        #expect(table.contains("WORKSPACE"))
        #expect(table.contains("ws-alpha"))
        #expect(table.contains("ws-beta"))
        #expect(table.contains("ws-gamma"))
        #expect(table.contains("mini-1.local"))
        #expect(table.contains("mini-2.tailnet.ts.net"))
        #expect(table.contains("job-1"))
        #expect(table.contains("job-2"))
        #expect(table.contains(String(tipAlpha.prefix(12))))
        #expect(table.contains("Fleet: 3 worktrees across 2 drones (2 active jobs)"))

        let json = try await registry.fleetStatusJSON(prettyPrinted: false)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(DroneFleetWorktreeStatusSummary.self, from: Data(json.utf8))
        #expect(decoded == summary)
    }

    @Test("Missing, corrupted, and unsupported-version registry files behave safely")
    func missingAndCorruptedRegistryHandling() async throws {
        let dir = try makeTemporaryTestDirectory(prefix: "drone-worktree-errors")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("worktrees.json")

        let emptyRegistry = DroneWorktreeRegistry(fileURL: fileURL)
        #expect(try await emptyRegistry.loadRecoveryMap().isEmpty)
        #expect(try await emptyRegistry.fleetStatusTable() == "No synced worktrees registered.")

        try Data("not-valid-json".utf8).write(to: fileURL)
        let corruptedRegistry = DroneWorktreeRegistry(fileURL: fileURL)
        do {
            _ = try await corruptedRegistry.loadRecoveryMap()
            Issue.record("Expected corruptedRegistry error")
        } catch let error as DroneWorktreeRegistryError {
            #expect(error == .corruptedRegistry)
        }

        let futureVersionJSON = #"{"schema_version":99,"worktrees":{}}"#
        try Data(futureVersionJSON.utf8).write(to: fileURL)
        let futureRegistry = DroneWorktreeRegistry(fileURL: fileURL)
        do {
            _ = try await futureRegistry.loadRecoveryMap()
            Issue.record("Expected unsupportedSchemaVersion error")
        } catch let error as DroneWorktreeRegistryError {
            #expect(error == .unsupportedSchemaVersion(99))
        }
    }
}

// MARK: - §10 Tailscale Integration

@Suite("§10 Tailscale integration & dynamic pairing host list")
struct DroneTailscaleResolverTests {
    @Test("Validates and classifies Tailscale IPv4 range (100.64.0.0/10) vs LAN and disallowed addresses")
    func validatesTailscaleIPv4Range() throws {
        let tailscaleAddresses = [
            "100.64.0.0",
            "100.64.0.1",
            "100.88.42.17",
            "100.127.255.254",
            "100.127.255.255",
        ]
        for address in tailscaleAddresses {
            let resolved = try DroneTailscaleResolver.resolve(address)
            #expect(resolved.host == address)
            #expect(resolved.port == DroneTailscaleResolver.defaultPort)
            #expect(resolved.addressKind == .tailscaleIPv4)
            #expect(resolved.addressKind.isTailscale)
            #expect(resolved.addressKind.usesNoiseTCPTransport)
            #expect(DroneTailscaleResolver.isTailscaleIPv4(address))
            #expect(resolved.droneEndpoint == .hostPort(host: address, port: 9_443))
        }

        let nonTailscaleIPv4 = [
            "100.63.255.255",
            "100.128.0.0",
            "192.168.1.20",
            "10.0.0.5",
            "127.0.0.1",
        ]
        for address in nonTailscaleIPv4 {
            let resolved = try DroneTailscaleResolver.resolve("\(address):7443")
            #expect(resolved.host == address)
            #expect(resolved.port == 7_443)
            #expect(resolved.addressKind == .lanHost)
            #expect(!resolved.addressKind.isTailscale)
            #expect(!DroneTailscaleResolver.isTailscaleIPv4(address))
        }

        for disallowed in ["0.0.0.0", "255.255.255.255", "224.0.0.251"] {
            #expect(throws: DroneTailscaleResolverError.disallowedAddress(disallowed)) {
                _ = try DroneTailscaleResolver.resolve(disallowed)
            }
        }

        for invalid in ["100.64.0.256", "100.064.0.1", "100.64.0.999", "2130706433"] {
            #expect(throws: DroneTailscaleResolverError.invalidHost(invalid)) {
                _ = try DroneTailscaleResolver.resolve(invalid)
            }
        }
    }

    @Test("Validates and classifies Tailscale IPv6 range (fd7a:115c:a1e0::/48)")
    func validatesTailscaleIPv6Range() throws {
        let bare = try DroneTailscaleResolver.resolve("fd7a:115c:a1e0::1")
        #expect(bare.host == "fd7a:115c:a1e0::1")
        #expect(bare.port == 9_443)
        #expect(bare.addressKind == .tailscaleIPv6)
        #expect(bare.addressKind.isTailscale)
        #expect(bare.displayText == "[fd7a:115c:a1e0::1]:9443")
        #expect(DroneTailscaleResolver.isTailscaleIPv6("fd7a:115c:a1e0::1"))

        let bracketed = try DroneTailscaleResolver.resolve("[FD7A:115C:A1E0:ab12:4843:cd96:6258:b240]:8443")
        #expect(bracketed.host == "fd7a:115c:a1e0:ab12:4843:cd96:6258:b240")
        #expect(bracketed.port == 8_443)
        #expect(bracketed.addressKind == .tailscaleIPv6)
        #expect(bracketed.droneEndpoint == .hostPort(
            host: "fd7a:115c:a1e0:ab12:4843:cd96:6258:b240",
            port: 8_443
        ))

        for nonTailscaleIPv6 in ["fd7a:115c:a1e1::1", "fe80::1", "::1", "2001:db8::1"] {
            let resolved = try DroneTailscaleResolver.resolve(nonTailscaleIPv6)
            #expect(resolved.addressKind == .lanHost)
            #expect(!DroneTailscaleResolver.isTailscaleIPv6(nonTailscaleIPv6))
        }

        for disallowed in ["::", "ff02::1", "::ffff:0.0.0.0"] {
            #expect(throws: DroneTailscaleResolverError.disallowedAddress(disallowed)) {
                _ = try DroneTailscaleResolver.resolve(disallowed)
            }
        }

        #expect(throws: DroneTailscaleResolverError.invalidHost("fd7a:115c:a1e0::1%en0")) {
            _ = try DroneTailscaleResolver.resolve("fd7a:115c:a1e0::1%en0")
        }
    }

    @Test("Validates and normalizes MagicDNS hostnames and unifies Noise TCP transport requests")
    func validatesMagicDNSHostnames() throws {
        let fqdn = try DroneTailscaleResolver.resolve("MINI-2.Tailnet.TS.NET.:9500")
        #expect(fqdn.host == "mini-2.tailnet.ts.net")
        #expect(fqdn.port == 9_500)
        #expect(fqdn.addressKind == .magicDNS)
        #expect(fqdn.addressKind.isTailscale)
        #expect(DroneTailscaleResolver.isMagicDNSHostname("mini-2.tailnet.ts.net"))

        let legacy = try DroneTailscaleResolver.resolve("mini-2.team.beta.tailscale.net")
        #expect(legacy.addressKind == .magicDNS)

        let expanded = try DroneTailscaleResolver.resolve(
            "mini-2",
            tailnetDomain: "tailnet.ts.net"
        )
        #expect(expanded.host == "mini-2.tailnet.ts.net")
        #expect(expanded.addressKind == .magicDNS)

        for lanHost in ["localhost", "mini-2.local", "build.corp.example"] {
            let resolved = try DroneTailscaleResolver.resolve(lanHost)
            #expect(resolved.addressKind == .lanHost)
            #expect(!DroneTailscaleResolver.isMagicDNSHostname(lanHost))
        }

        let droneID = UUID()
        let request = try DroneTailscaleResolver.makeTransportRequest(
            for: "mini-2.tailnet.ts.net:9443",
            droneID: droneID
        )
        #expect(request.droneID == droneID)
        #expect(request.endpoint == .hostPort(host: "mini-2.tailnet.ts.net", port: 9_443))
    }

    @Test("Dynamic pairing host list starts with zero hardcoded IPs and persists dynamically across restarts")
    func dynamicPairingHostListZeroHardcodedIPsAndPersistence() async throws {
        // Fresh in-memory resolver must contain zero hardcoded hosts or IPs.
        let ephemeral = DroneTailscaleResolver()
        #expect(await ephemeral.hosts.isEmpty)
        #expect(await ephemeral.entries.isEmpty)
        #expect(await ephemeral.droneEndpoints().isEmpty)
        #expect(await ephemeral.tailnetDomain == nil)

        let dir = try makeTemporaryTestDirectory(prefix: "drone-tailscale-hosts")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storageURL = dir.appendingPathComponent("tailscale-hosts.json")

        let fixedTime = Date(timeIntervalSince1970: 1_740_020_000)
        let resolver = DroneTailscaleResolver(storageURL: storageURL, now: { fixedTime })
        #expect(try await resolver.loadSavedHosts().isEmpty)

        // Reject non-MagicDNS tailnet domain, accept valid ts.net domain.
        do {
            try await resolver.setTailnetDomain("example.com")
            Issue.record("Expected invalidTailnetDomain error")
        } catch let error as DroneTailscaleResolverError {
            #expect(error == .invalidTailnetDomain("example.com"))
        }
        try await resolver.setTailnetDomain("tailnet.ts.net")

        let ipv4 = try await resolver.addHost("100.64.10.20", displayName: "Studio Mini")
        let ipv6 = try await resolver.addHost("[fd7a:115c:a1e0::7]:9444", displayName: "Rack Mini")
        let magic = try await resolver.addHost("mini-2", displayName: "Office Mini")
        #expect(ipv4.addressKind == .tailscaleIPv4)
        #expect(ipv6.addressKind == .tailscaleIPv6)
        #expect(magic.host == "mini-2.tailnet.ts.net")
        #expect(magic.addressKind == .magicDNS)

        // Adding the same endpoint updates its display name without duplicating the host entry.
        _ = try await resolver.addHost("100.64.10.20:9443", displayName: "Studio Mini Updated")
        #expect(await resolver.hosts.count == 3)
        #expect(await resolver.entries.first { $0.endpoint == ipv4 }?.displayName == "Studio Mini Updated")
        #expect(try await resolver.containsHost("mini-2"))
        #expect(await resolver.hosts(ofKind: .tailscaleIPv4) == [ipv4])
        #expect(await resolver.hosts(ofKind: .tailscaleIPv6) == [ipv6])
        #expect(await resolver.hosts(ofKind: .magicDNS) == [magic])

        // Restart recovery: fresh instance loads the exact dynamic host list from disk.
        let reloaded = DroneTailscaleResolver(storageURL: storageURL)
        let loadedHosts = try await reloaded.loadSavedHosts()
        #expect(await reloaded.tailnetDomain == "tailnet.ts.net")
        #expect(loadedHosts == [ipv4, ipv6, magic])
        #expect(await reloaded.droneEndpoints() == [
            .hostPort(host: "100.64.10.20", port: 9_443),
            .hostPort(host: "fd7a:115c:a1e0::7", port: 9_444),
            .hostPort(host: "mini-2.tailnet.ts.net", port: 9_443),
        ])

        // Removal persists across reloads.
        #expect(try await reloaded.removeHost("100.64.10.20"))
        #expect(try await !reloaded.removeHost("100.64.10.20"))
        let afterRemove = DroneTailscaleResolver(storageURL: storageURL)
        #expect(try await afterRemove.loadSavedHosts() == [ipv6, magic])

        // Enforce host list capacity bound and invalid port rejection.
        let bounded = DroneTailscaleResolver(maxHosts: 1)
        _ = try await bounded.addHost("100.64.0.1")
        do {
            _ = try await bounded.addHost("100.64.0.2")
            Issue.record("Expected hostListFull error")
        } catch let error as DroneTailscaleResolverError {
            #expect(error == .hostListFull(limit: 1))
        }

        do {
            _ = try await bounded.addHost("100.64.0.3:9443", port: 9_444)
            Issue.record("Expected invalidPort error on conflicting explicit and override ports")
        } catch let error as DroneTailscaleResolverError {
            #expect(error == .invalidPort)
        }
    }
}
