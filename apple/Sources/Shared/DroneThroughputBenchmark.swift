import CryptoKit
import Foundation

/// Errors raised while running or responding to a drone throughput benchmark (§6).
enum DroneThroughputBenchmarkError: Error, Equatable, Sendable {
    case invalidConfiguration
    case invalidProbe
    case tooManyActiveProbes
    case unexpectedProbeId(expected: UUID, actual: UUID)
    case unexpectedChunkIndex(expected: Int, actual: Int)
    case inconsistentProbeMetadata
    case byteCountMismatch(expected: Int, actual: Int)
    case completionMismatch(expected: Bool, actual: Bool)
    case missingChecksum
    case checksumMismatch(expected: String, actual: String)
    case unexpectedEnvelopeKind(DroneMessageKind)
    case requestIDMismatch
    case remoteError(code: String, retryable: Bool, retryAfterMs: Int?)
    case invalidTiming
}

/// Classifies Pilot-to-Drone link quality and determines git-bundle wire compression (§6).
enum DroneLinkClassifier: Sendable {
    static let localLatencyCeilingMs: Double = 5.0
    static let localThroughputFloorMbps: Double = 500.0
    static let tailnetLatencyCeilingMs: Double = 50.0

    /// Classifies a measured link:
    /// - `local`: `latencyMs < 5.0 && throughputMbps > 500.0`
    /// - `tailnet`: `(latencyMs >= 5.0 && latencyMs <= 50.0) || (latencyMs < 5.0 && throughputMbps <= 500.0)`
    /// - `remote`: `latencyMs > 50.0` (also conservative fallback for negative or non-finite values)
    static func classify(latencyMs: Double, throughputMbps: Double) -> DroneLinkClass {
        guard latencyMs.isFinite, latencyMs >= 0,
              throughputMbps.isFinite, throughputMbps >= 0
        else { return .remote }
        if latencyMs < localLatencyCeilingMs && throughputMbps > localThroughputFloorMbps {
            return .local
        }
        if latencyMs <= tailnetLatencyCeilingMs {
            return .tailnet
        }
        return .remote
    }

    /// Returns git-bundle compression policy for a classified link:
    /// - `.local`: uncompressed (`.none`)
    /// - `.tailnet`, `.remote`: zstd-compressed (`.zstd`) regardless of drone advertisement
    static func bundleCompression(
        for linkClass: DroneLinkClass,
        droneAdvertisedCompression: DroneBundleCompression? = nil
    ) -> DroneBundleCompression {
        _ = droneAdvertisedCompression
        switch linkClass {
        case .local:
            return .none
        case .tailnet, .remote:
            return .zstd
        }
    }

    /// Selects bundle compression from a cached benchmark result, defaulting
    /// conservatively to `.zstd` when no non-expired measurement is available.
    static func bundleCompression(
        for result: DroneThroughputBenchmarkResult?,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date = Date()
    ) -> DroneBundleCompression {
        guard let result, !result.isExpired(now: now) else {
            return .zstd
        }
        return bundleCompression(
            for: result.linkClass,
            droneAdvertisedCompression: droneAdvertisedCompression
        )
    }
}

/// Responder receipt for a single benchmark probe chunk, pairing the wire-level
/// `DroneBenchmarkProbeAck` with the finalized streaming SHA-256 digest on completion.
struct DroneBenchmarkChunkReceipt: Codable, Equatable, Sendable {
    let ack: DroneBenchmarkProbeAck
    let payloadSHA256: String?

    private enum CodingKeys: String, CodingKey {
        case ack
        case payloadSHA256 = "payload_sha256"
    }

    init(ack: DroneBenchmarkProbeAck, payloadSHA256: String? = nil) {
        self.ack = ack
        self.payloadSHA256 = payloadSHA256
    }
}

/// Pilot-side pipelined throughput benchmarker (§6 / DRONE-REX-08).
///
/// Runs a 3-iteration RTT ping probe and immediately short-circuits with 0 bulk
/// bytes when median RTT >= `DroneLinkClassifier.localLatencyCeilingMs` (5.0 ms).
/// On sub-5ms links, streams a 300–500ms time-boxed adaptive burst (2–16 MiB cap)
/// over a bounded 8–16-in-flight sliding window (512 KiB chunks on `binary.v1`,
/// 256 KiB fallback on JSON-only) using pre-allocated immutable chunk buffers
/// (zero CoW churn) with optional SHA-256 verification strictly outside the
/// timed throughput window.
struct DroneThroughputBenchmarker: Sendable {
    static let defaultMinBurstBytes = 2 * 1_024 * 1_024
    static let defaultMaxBurstBytes = 16 * 1_024 * 1_024
    static let defaultProbeByteCount = defaultMaxBurstBytes
    static let defaultBinaryChunkByteCount = 512 * 1_024
    static let defaultJSONChunkByteCount = 256 * 1_024
    static let defaultChunkByteCount = defaultJSONChunkByteCount
    static let defaultPipelineWindow = 12
    static let minPipelineWindow = 1
    static let maxPipelineWindow = 16
    static let defaultTimeBoxSeconds: TimeInterval = 0.4
    static let resultTTLSeconds: TimeInterval = 24 * 60 * 60
    static let defaultPingByteCount = 64
    static let defaultPingIterations = 3
    static let maxPingIterations = 16

    typealias ReceiptTransport = @Sendable (DroneBenchmarkProbeRequest) async throws -> DroneBenchmarkChunkReceipt
    typealias PipelinedReceiptTransport = @Sendable (DroneBenchmarkProbeRequest) async throws -> (
        @Sendable () async throws -> DroneBenchmarkChunkReceipt
    )
    typealias ProbeTransport = @Sendable (DroneBenchmarkProbeRequest) async throws -> DroneBenchmarkProbeAck
    typealias EnvelopeTransport = @Sendable (DroneEnvelope) async throws -> DroneEnvelope
    typealias PipelinedEnvelopeTransport = @Sendable (DroneEnvelope) async throws -> (
        @Sendable () async throws -> DroneEnvelope
    )
    typealias PingTransport = @Sendable () async throws -> Void
    typealias MonotonicClock = @Sendable () -> Double
    typealias DateProvider = @Sendable () -> Date

    private static let monotonicAnchor = ContinuousClock.now

    let probeByteCount: Int
    let minBurstByteCount: Int
    let chunkByteCount: Int
    let pipelineWindow: Int
    let timeBoxSeconds: TimeInterval
    let shortCircuitOnHighLatency: Bool
    let pingByteCount: Int
    let pingIterations: Int
    let ttlSeconds: TimeInterval
    private let monotonicClock: MonotonicClock
    private let dateProvider: DateProvider

    init(
        probeByteCount: Int = defaultProbeByteCount,
        minBurstByteCount: Int = defaultMinBurstBytes,
        chunkByteCount: Int = defaultChunkByteCount,
        pipelineWindow: Int = defaultPipelineWindow,
        timeBoxSeconds: TimeInterval = defaultTimeBoxSeconds,
        shortCircuitOnHighLatency: Bool = true,
        pingByteCount: Int = defaultPingByteCount,
        pingIterations: Int = defaultPingIterations,
        ttlSeconds: TimeInterval = resultTTLSeconds,
        monotonicClock: @escaping MonotonicClock = DroneThroughputBenchmarker.monotonicSeconds,
        dateProvider: @escaping DateProvider = Date.init
    ) {
        self.probeByteCount = probeByteCount
        self.minBurstByteCount = minBurstByteCount
        self.chunkByteCount = chunkByteCount
        self.pipelineWindow = pipelineWindow
        self.timeBoxSeconds = timeBoxSeconds
        self.shortCircuitOnHighLatency = shortCircuitOnHighLatency
        self.pingByteCount = pingByteCount
        self.pingIterations = pingIterations
        self.ttlSeconds = ttlSeconds
        self.monotonicClock = monotonicClock
        self.dateProvider = dateProvider
    }

    static func recommendedChunkBytes(supportsBinary: Bool) -> Int {
        supportsBinary ? defaultBinaryChunkByteCount : defaultJSONChunkByteCount
    }

    /// Runs the RTT ping probe and (when RTT < 5.0ms or short-circuit disabled)
    /// streams pipelined chunks across `transport`, verifying echoed byte counts
    /// and (outside the timed loop) streaming SHA-256 checksums.
    func run(
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil,
        requireChecksum: Bool = true,
        pipelineWindow: Int? = nil,
        shortCircuitOnHighLatency: Bool? = nil,
        ping: PingTransport? = nil,
        transport: @escaping ReceiptTransport
    ) async throws -> DroneThroughputBenchmarkResult {
        try await runCore(
            explicitProbeBytes: probeBytes,
            chunkBytes: chunkBytes,
            requireChecksum: requireChecksum,
            pipelineWindow: pipelineWindow,
            shortCircuitOnHighLatency: shortCircuitOnHighLatency,
            ping: ping,
            sendPing: transport,
            executeWave: { wave in
                try await executeWaveWithClosure(wave, transport: transport)
            }
        )
    }

    /// Runs the pipelined benchmark over an explicit two-phase transport whose
    /// `submit` step sends chunks in strict sequential order (`0, 1, 2, ...`)
    /// while up to `pipelineWindow` (8–16) reply waiters run concurrently.
    func runPipelined(
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil,
        requireChecksum: Bool = true,
        pipelineWindow: Int? = nil,
        shortCircuitOnHighLatency: Bool? = nil,
        ping: PingTransport? = nil,
        submit: @escaping PipelinedReceiptTransport
    ) async throws -> DroneThroughputBenchmarkResult {
        try await runCore(
            explicitProbeBytes: probeBytes,
            chunkBytes: chunkBytes,
            requireChecksum: requireChecksum,
            pipelineWindow: pipelineWindow,
            shortCircuitOnHighLatency: shortCircuitOnHighLatency,
            ping: ping,
            sendPing: { request in
                let waiter = try await submit(request)
                return try await waiter()
            },
            executeWave: { wave in
                try await executeWavePipelined(wave, submit: submit)
            }
        )
    }

    /// Runs the benchmark over a wire-level `DroneBenchmarkProbeAck` transport closure.
    func runWithAck(
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil,
        requireChecksum: Bool = true,
        pipelineWindow: Int? = nil,
        shortCircuitOnHighLatency: Bool? = nil,
        ping: PingTransport? = nil,
        transport: @escaping ProbeTransport
    ) async throws -> DroneThroughputBenchmarkResult {
        try await run(
            probeBytes: probeBytes,
            chunkBytes: chunkBytes,
            requireChecksum: requireChecksum,
            pipelineWindow: pipelineWindow,
            shortCircuitOnHighLatency: shortCircuitOnHighLatency,
            ping: ping
        ) { request in
            let ack = try await transport(request)
            return DroneBenchmarkChunkReceipt(ack: ack, payloadSHA256: ack.payloadSHA256)
        }
    }

    /// Runs the benchmark directly over `.benchmarkProbe` / `.benchmarkAck` `DroneEnvelope`s.
    func runOverEnvelope(
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil,
        supportsBinary: Bool? = nil,
        requireChecksum: Bool = true,
        pipelineWindow: Int? = nil,
        shortCircuitOnHighLatency: Bool? = nil,
        ping: PingTransport? = nil,
        transport: @escaping EnvelopeTransport
    ) async throws -> DroneThroughputBenchmarkResult {
        let effectiveChunkBytes = chunkBytes ?? supportsBinary.map(Self.recommendedChunkBytes(supportsBinary:))
        return try await runWithAck(
            probeBytes: probeBytes,
            chunkBytes: effectiveChunkBytes,
            requireChecksum: requireChecksum,
            pipelineWindow: pipelineWindow,
            shortCircuitOnHighLatency: shortCircuitOnHighLatency,
            ping: ping
        ) { probe in
            let requestID = UUID()
            let requestEnvelope = DroneEnvelope(
                kind: .benchmarkProbe,
                requestID: requestID,
                body: .benchmarkProbe(probe)
            )
            try requestEnvelope.validate()
            let responseEnvelope = try await transport(requestEnvelope)
            return try Self.extractBenchmarkAck(responseEnvelope, expectedRequestID: requestID)
        }
    }

    /// Runs the pipelined benchmark over ordered-send `.benchmarkProbe` / `.benchmarkAck`
    /// envelopes (selecting 512 KiB chunks on `binary.v1`, 256 KiB fallback on JSON-only).
    func runOverPipelinedEnvelope(
        supportsBinary: Bool,
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil,
        requireChecksum: Bool = true,
        pipelineWindow: Int? = nil,
        shortCircuitOnHighLatency: Bool? = nil,
        ping: PingTransport? = nil,
        submit: @escaping PipelinedEnvelopeTransport
    ) async throws -> DroneThroughputBenchmarkResult {
        let effectiveChunkBytes = chunkBytes ?? Self.recommendedChunkBytes(supportsBinary: supportsBinary)
        return try await runPipelined(
            probeBytes: probeBytes,
            chunkBytes: effectiveChunkBytes,
            requireChecksum: requireChecksum,
            pipelineWindow: pipelineWindow,
            shortCircuitOnHighLatency: shortCircuitOnHighLatency,
            ping: ping
        ) { probe in
            let requestID = UUID()
            let requestEnvelope = DroneEnvelope(
                kind: .benchmarkProbe,
                requestID: requestID,
                body: .benchmarkProbe(probe)
            )
            try requestEnvelope.validate()
            let awaitResponse = try await submit(requestEnvelope)
            return {
                let responseEnvelope = try await awaitResponse()
                let ack = try Self.extractBenchmarkAck(responseEnvelope, expectedRequestID: requestID)
                return DroneBenchmarkChunkReceipt(ack: ack, payloadSHA256: ack.payloadSHA256)
            }
        }
    }

    static func monotonicSeconds() -> Double {
        let duration = monotonicAnchor.duration(to: ContinuousClock.now)
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    static func hexDigest(_ digest: SHA256.Digest) -> String {
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in digest {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func isValidSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    // MARK: - Core Wave Runner

    private struct WavePlan: Sendable {
        let probeId: UUID
        let totalBytes: Int
        let chunkBytes: Int
        let totalChunks: Int
        let pipelineWindow: Int
        let fullChunk: Data
        let tailChunk: Data?

        func payload(for chunkIndex: Int) -> Data {
            if chunkIndex == totalChunks - 1, let tailChunk {
                return tailChunk
            }
            return fullChunk
        }

        func expectedChunkLength(for chunkIndex: Int) -> Int {
            if chunkIndex == totalChunks - 1, let tailChunk {
                return tailChunk.count
            }
            return fullChunk.count
        }

        func expectedTotalReceived(through chunkIndex: Int) -> Int {
            let fullCount = chunkIndex
            return fullCount * fullChunk.count + expectedChunkLength(for: chunkIndex)
        }

        func computeExpectedSHA256() -> String {
            var hasher = SHA256()
            let fullCount = tailChunk == nil ? totalChunks : (totalChunks - 1)
            for _ in 0 ..< fullCount {
                hasher.update(data: fullChunk)
            }
            if let tailChunk {
                hasher.update(data: tailChunk)
            }
            return DroneThroughputBenchmarker.hexDigest(hasher.finalize())
        }
    }

    private func runCore(
        explicitProbeBytes: Int?,
        chunkBytes: Int?,
        requireChecksum: Bool,
        pipelineWindow explicitWindow: Int?,
        shortCircuitOnHighLatency explicitShortCircuit: Bool?,
        ping: PingTransport?,
        sendPing: ReceiptTransport,
        executeWave: (WavePlan) async throws -> DroneBenchmarkChunkReceipt
    ) async throws -> DroneThroughputBenchmarkResult {
        let maxTotalBytes = explicitProbeBytes ?? probeByteCount
        let effectiveChunkBytes = chunkBytes ?? chunkByteCount
        let effectiveWindow = explicitWindow ?? pipelineWindow
        let effectiveShortCircuit = explicitShortCircuit ?? shortCircuitOnHighLatency
        _ = try validateConfiguration(
            totalBytes: maxTotalBytes,
            chunkBytes: effectiveChunkBytes,
            pipelineWindow: effectiveWindow
        )

        let latencyMs = try await measureLatencyMs(
            ping: ping,
            requireChecksum: requireChecksum,
            transport: sendPing
        )

        // Short-circuit with 0 bulk bytes when RTT >= 5.0ms: classification is already
        // decisively `.tailnet` or `.remote` (`.zstd`), avoiding 10–50s stalls and
        // metered/DERP bandwidth waste.
        if effectiveShortCircuit, latencyMs >= DroneLinkClassifier.localLatencyCeilingMs {
            let measuredAt = dateProvider()
            let result = DroneThroughputBenchmarkResult(
                latencyMs: latencyMs,
                throughputMbps: 0,
                linkClass: DroneLinkClassifier.classify(latencyMs: latencyMs, throughputMbps: 0),
                measuredAt: measuredAt,
                expiresAt: measuredAt.addingTimeInterval(ttlSeconds)
            )
            try result.validate()
            return result
        }

        // Fixed explicit probe size (single pipelined wave, deterministic 2 clock reads).
        if let explicitProbeBytes {
            let wave = try makeWavePlan(
                totalBytes: explicitProbeBytes,
                chunkBytes: effectiveChunkBytes,
                pipelineWindow: effectiveWindow
            )
            let bulkStart = monotonicClock()
            let finalReceipt = try await executeWave(wave)
            let bulkEnd = monotonicClock()
            let durationSeconds = try Self.elapsedSeconds(from: bulkStart, to: bulkEnd)

            // Verify checksum strictly OUTSIDE the timed throughput loop.
            if requireChecksum || finalReceipt.payloadSHA256 != nil {
                try validateChecksum(
                    actual: finalReceipt.payloadSHA256,
                    expected: wave.computeExpectedSHA256(),
                    required: requireChecksum
                )
            }
            return try finalizeResult(
                latencyMs: latencyMs,
                totalBytes: explicitProbeBytes,
                durationSeconds: durationSeconds
            )
        }

        // Time-boxed adaptive pipelined burst (300–500ms, 2–16 MiB cap).
        let effectiveMinBytes = min(max(effectiveChunkBytes, minBurstByteCount), maxTotalBytes)
        let targetDuration = max(0.05, timeBoxSeconds)
        var totalTransferred = 0
        var totalElapsed = 0.0
        var nextWaveBytes = Self.alignWaveBytes(
            effectiveMinBytes,
            chunkBytes: effectiveChunkBytes,
            maxBytes: maxTotalBytes
        )

        while totalTransferred < maxTotalBytes {
            try Task.checkCancellation()
            let remaining = maxTotalBytes - totalTransferred
            let waveBytes = min(nextWaveBytes, remaining)
            let wave = try makeWavePlan(
                totalBytes: waveBytes,
                chunkBytes: effectiveChunkBytes,
                pipelineWindow: effectiveWindow
            )

            let waveStart = monotonicClock()
            let finalReceipt = try await executeWave(wave)
            let waveEnd = monotonicClock()
            let waveElapsed = try Self.elapsedSeconds(from: waveStart, to: waveEnd)

            // Checksum verification runs strictly outside the timed wave interval.
            if requireChecksum || finalReceipt.payloadSHA256 != nil {
                try validateChecksum(
                    actual: finalReceipt.payloadSHA256,
                    expected: wave.computeExpectedSHA256(),
                    required: requireChecksum
                )
            }

            totalTransferred += waveBytes
            totalElapsed += waveElapsed

            if totalTransferred >= maxTotalBytes || totalElapsed >= targetDuration {
                break
            }
            let remainingTime = targetDuration - totalElapsed
            let bytesPerSecond = waveElapsed > 0
                ? Double(waveBytes) / waveElapsed
                : Double(maxTotalBytes) / targetDuration
            let projectedBytes = Int((bytesPerSecond * remainingTime).rounded(.up))
            let maxStepBytes = min(8 * 1_024 * 1_024, maxTotalBytes - totalTransferred)
            let clampedNext = max(effectiveMinBytes, min(projectedBytes, maxStepBytes))
            nextWaveBytes = Self.alignWaveBytes(
                clampedNext,
                chunkBytes: effectiveChunkBytes,
                maxBytes: maxTotalBytes - totalTransferred
            )
        }

        return try finalizeResult(
            latencyMs: latencyMs,
            totalBytes: totalTransferred,
            durationSeconds: totalElapsed
        )
    }

    private func executeWavePipelined(
        _ wave: WavePlan,
        submit: @escaping PipelinedReceiptTransport
    ) async throws -> DroneBenchmarkChunkReceipt {
        let maxInFlight = min(wave.pipelineWindow, wave.totalChunks)
        return try await withThrowingTaskGroup(of: (Int, DroneBenchmarkChunkReceipt).self) { group in
            var nextChunk = 0
            var completedCount = 0
            var finalReceipt: DroneBenchmarkChunkReceipt?

            func submitNext() async throws {
                let index = nextChunk
                nextChunk += 1
                let request = DroneBenchmarkProbeRequest(
                    probeId: wave.probeId,
                    chunkIndex: index,
                    totalChunks: wave.totalChunks,
                    totalBytes: wave.totalBytes,
                    payload: wave.payload(for: index)
                )
                let awaitReceipt = try await submit(request)
                group.addTask {
                    let receipt = try await awaitReceipt()
                    return (index, receipt)
                }
            }

            for _ in 0 ..< maxInFlight {
                try Task.checkCancellation()
                try await submitNext()
            }

            while let (chunkIndex, receipt) = try await group.next() {
                try validateReceipt(
                    receipt,
                    expectedProbeId: wave.probeId,
                    expectedChunkIndex: chunkIndex,
                    expectedChunkBytes: wave.expectedChunkLength(for: chunkIndex),
                    expectedTotalReceivedBytes: wave.expectedTotalReceived(through: chunkIndex),
                    expectedComplete: chunkIndex == wave.totalChunks - 1
                )
                completedCount += 1
                if chunkIndex == wave.totalChunks - 1 {
                    finalReceipt = receipt
                }
                if nextChunk < wave.totalChunks {
                    try Task.checkCancellation()
                    try await submitNext()
                }
            }

            guard completedCount == wave.totalChunks, let finalReceipt else {
                throw DroneThroughputBenchmarkError.completionMismatch(expected: true, actual: false)
            }
            return finalReceipt
        }
    }

    private func executeWaveWithClosure(
        _ wave: WavePlan,
        transport: @escaping ReceiptTransport
    ) async throws -> DroneBenchmarkChunkReceipt {
        let maxInFlight = min(wave.pipelineWindow, wave.totalChunks)
        if maxInFlight <= 1 {
            var finalReceipt: DroneBenchmarkChunkReceipt?
            for index in 0 ..< wave.totalChunks {
                try Task.checkCancellation()
                let request = DroneBenchmarkProbeRequest(
                    probeId: wave.probeId,
                    chunkIndex: index,
                    totalChunks: wave.totalChunks,
                    totalBytes: wave.totalBytes,
                    payload: wave.payload(for: index)
                )
                let receipt = try await transport(request)
                try validateReceipt(
                    receipt,
                    expectedProbeId: wave.probeId,
                    expectedChunkIndex: index,
                    expectedChunkBytes: wave.expectedChunkLength(for: index),
                    expectedTotalReceivedBytes: wave.expectedTotalReceived(through: index),
                    expectedComplete: index == wave.totalChunks - 1
                )
                if index == wave.totalChunks - 1 { finalReceipt = receipt }
            }
            guard let finalReceipt else {
                throw DroneThroughputBenchmarkError.completionMismatch(expected: true, actual: false)
            }
            return finalReceipt
        }

        return try await withThrowingTaskGroup(of: (Int, DroneBenchmarkChunkReceipt).self) { group in
            var nextChunk = 0
            var completedCount = 0
            var finalReceipt: DroneBenchmarkChunkReceipt?

            func enqueueNext() {
                let index = nextChunk
                nextChunk += 1
                let request = DroneBenchmarkProbeRequest(
                    probeId: wave.probeId,
                    chunkIndex: index,
                    totalChunks: wave.totalChunks,
                    totalBytes: wave.totalBytes,
                    payload: wave.payload(for: index)
                )
                group.addImmediateTask {
                    let receipt = try await transport(request)
                    return (index, receipt)
                }
            }

            for _ in 0 ..< maxInFlight {
                try Task.checkCancellation()
                enqueueNext()
            }

            while let (chunkIndex, receipt) = try await group.next() {
                try validateReceipt(
                    receipt,
                    expectedProbeId: wave.probeId,
                    expectedChunkIndex: chunkIndex,
                    expectedChunkBytes: wave.expectedChunkLength(for: chunkIndex),
                    expectedTotalReceivedBytes: wave.expectedTotalReceived(through: chunkIndex),
                    expectedComplete: chunkIndex == wave.totalChunks - 1
                )
                completedCount += 1
                if chunkIndex == wave.totalChunks - 1 {
                    finalReceipt = receipt
                }
                if nextChunk < wave.totalChunks {
                    try Task.checkCancellation()
                    enqueueNext()
                }
            }

            guard completedCount == wave.totalChunks, let finalReceipt else {
                throw DroneThroughputBenchmarkError.completionMismatch(expected: true, actual: false)
            }
            return finalReceipt
        }
    }

    private func makeWavePlan(
        totalBytes: Int,
        chunkBytes: Int,
        pipelineWindow: Int
    ) throws -> WavePlan {
        let totalChunks = try DroneBenchmarkProbeRequest.chunkCount(
            totalBytes: totalBytes,
            chunkBytes: chunkBytes
        )
        let probeId = UUID()
        let fullLength = min(chunkBytes, totalBytes)
        let fullChunk = Self.makeTemplateBlock(byteCount: fullLength, seed: probeId)
        let remainder = totalBytes % fullLength
        let tailChunk: Data? = (remainder > 0 && totalChunks > 1) ? Data(fullChunk.prefix(remainder)) : nil
        return WavePlan(
            probeId: probeId,
            totalBytes: totalBytes,
            chunkBytes: fullLength,
            totalChunks: totalChunks,
            pipelineWindow: pipelineWindow,
            fullChunk: fullChunk,
            tailChunk: tailChunk
        )
    }

    private func finalizeResult(
        latencyMs: Double,
        totalBytes: Int,
        durationSeconds: Double
    ) throws -> DroneThroughputBenchmarkResult {
        let throughputMbps = durationSeconds > 0
            ? (Double(totalBytes) * 8.0) / (durationSeconds * 1_000_000.0)
            : 0.0
        let linkClass = DroneLinkClassifier.classify(
            latencyMs: latencyMs,
            throughputMbps: throughputMbps
        )
        let measuredAt = dateProvider()
        let result = DroneThroughputBenchmarkResult(
            latencyMs: latencyMs,
            throughputMbps: throughputMbps,
            linkClass: linkClass,
            measuredAt: measuredAt,
            expiresAt: measuredAt.addingTimeInterval(ttlSeconds)
        )
        try result.validate()
        return result
    }

    private static func extractBenchmarkAck(
        _ responseEnvelope: DroneEnvelope,
        expectedRequestID: UUID
    ) throws -> DroneBenchmarkProbeAck {
        try responseEnvelope.validate()
        if responseEnvelope.kind == .error {
            guard responseEnvelope.requestID == expectedRequestID,
                  case .error(let errorBody) = responseEnvelope.body
            else { throw DroneThroughputBenchmarkError.requestIDMismatch }
            throw DroneThroughputBenchmarkError.remoteError(
                code: errorBody.code,
                retryable: errorBody.retryable,
                retryAfterMs: errorBody.retryAfterMs
            )
        }
        guard responseEnvelope.kind == .benchmarkAck else {
            throw DroneThroughputBenchmarkError.unexpectedEnvelopeKind(responseEnvelope.kind)
        }
        guard responseEnvelope.requestID == expectedRequestID,
              case .benchmarkAck(let ack) = responseEnvelope.body
        else { throw DroneThroughputBenchmarkError.requestIDMismatch }
        return ack
    }

    private static func alignWaveBytes(_ requested: Int, chunkBytes: Int, maxBytes: Int) -> Int {
        guard chunkBytes > 0 else { return min(requested, maxBytes) }
        let clamped = min(max(1, requested), maxBytes)
        if clamped == maxBytes { return clamped }
        let chunks = max(1, (clamped + chunkBytes - 1) / chunkBytes)
        return min(chunks * chunkBytes, maxBytes)
    }

    private func validateConfiguration(
        totalBytes: Int,
        chunkBytes: Int,
        pipelineWindow: Int
    ) throws -> Int {
        guard (1 ... DroneBenchmarkConstants.maxTotalBytes).contains(totalBytes),
              (1 ... DroneBenchmarkConstants.maxChunkBytes).contains(chunkBytes),
              (Self.minPipelineWindow ... Self.maxPipelineWindow).contains(pipelineWindow),
              (1 ... DroneBenchmarkConstants.maxChunkBytes).contains(pingByteCount),
              (1 ... Self.maxPingIterations).contains(pingIterations),
              timeBoxSeconds.isFinite, timeBoxSeconds > 0,
              ttlSeconds.isFinite, ttlSeconds > 0
        else { throw DroneThroughputBenchmarkError.invalidConfiguration }
        do {
            return try DroneBenchmarkProbeRequest.chunkCount(
                totalBytes: totalBytes,
                chunkBytes: chunkBytes
            )
        } catch {
            throw DroneThroughputBenchmarkError.invalidConfiguration
        }
    }

    private func measureLatencyMs(
        ping: PingTransport?,
        requireChecksum: Bool,
        transport: ReceiptTransport
    ) async throws -> Double {
        var samplesMs: [Double] = []
        samplesMs.reserveCapacity(pingIterations)
        for _ in 0 ..< pingIterations {
            try Task.checkCancellation()
            if let ping {
                let start = monotonicClock()
                try await ping()
                let end = monotonicClock()
                let elapsed = try Self.elapsedSeconds(from: start, to: end)
                samplesMs.append(elapsed * 1_000.0)
                continue
            }

            let pingId = UUID()
            let payload = Self.makeTemplateBlock(byteCount: pingByteCount, seed: pingId)
            let request = DroneBenchmarkProbeRequest(
                probeId: pingId,
                chunkIndex: 0,
                totalChunks: 1,
                totalBytes: pingByteCount,
                payload: payload
            )
            let start = monotonicClock()
            let receipt = try await transport(request)
            let end = monotonicClock()
            let elapsed = try Self.elapsedSeconds(from: start, to: end)

            try validateReceipt(
                receipt,
                expectedProbeId: pingId,
                expectedChunkIndex: 0,
                expectedChunkBytes: pingByteCount,
                expectedTotalReceivedBytes: pingByteCount,
                expectedComplete: true
            )
            if requireChecksum || receipt.payloadSHA256 != nil {
                let expectedSHA256 = Self.hexDigest(SHA256.hash(data: payload))
                try validateChecksum(
                    actual: receipt.payloadSHA256,
                    expected: expectedSHA256,
                    required: requireChecksum
                )
            }
            samplesMs.append(elapsed * 1_000.0)
        }
        return Self.median(samplesMs)
    }

    private func validateReceipt(
        _ receipt: DroneBenchmarkChunkReceipt,
        expectedProbeId: UUID,
        expectedChunkIndex: Int,
        expectedChunkBytes: Int,
        expectedTotalReceivedBytes: Int,
        expectedComplete: Bool
    ) throws {
        try DroneToolValidation.validate(benchmarkAck: receipt.ack)
        guard receipt.ack.probeId == expectedProbeId else {
            throw DroneThroughputBenchmarkError.unexpectedProbeId(
                expected: expectedProbeId,
                actual: receipt.ack.probeId
            )
        }
        guard receipt.ack.chunkIndex == expectedChunkIndex else {
            throw DroneThroughputBenchmarkError.unexpectedChunkIndex(
                expected: expectedChunkIndex,
                actual: receipt.ack.chunkIndex
            )
        }
        guard receipt.ack.receivedBytes == expectedChunkBytes else {
            throw DroneThroughputBenchmarkError.byteCountMismatch(
                expected: expectedChunkBytes,
                actual: receipt.ack.receivedBytes
            )
        }
        guard receipt.ack.totalReceivedBytes == expectedTotalReceivedBytes else {
            throw DroneThroughputBenchmarkError.byteCountMismatch(
                expected: expectedTotalReceivedBytes,
                actual: receipt.ack.totalReceivedBytes
            )
        }
        guard receipt.ack.complete == expectedComplete else {
            throw DroneThroughputBenchmarkError.completionMismatch(
                expected: expectedComplete,
                actual: receipt.ack.complete
            )
        }
    }

    private func validateChecksum(
        actual: String?,
        expected: String,
        required: Bool
    ) throws {
        guard let actual else {
            if required {
                throw DroneThroughputBenchmarkError.missingChecksum
            }
            return
        }
        guard Self.isValidSHA256Hex(actual) else {
            throw DroneThroughputBenchmarkError.checksumMismatch(
                expected: expected,
                actual: actual
            )
        }
        let normalized = actual.lowercased()
        guard normalized == expected else {
            throw DroneThroughputBenchmarkError.checksumMismatch(
                expected: expected,
                actual: normalized
            )
        }
    }

    private static func elapsedSeconds(from start: Double, to end: Double) throws -> Double {
        guard start.isFinite, end.isFinite, end >= start else {
            throw DroneThroughputBenchmarkError.invalidTiming
        }
        return end - start
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }

    private static func makeTemplateBlock(byteCount: Int, seed probeId: UUID) -> Data {
        var state = seedValue(from: probeId)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(byteCount)
        var remaining = byteCount
        while remaining >= 8 {
            var word = nextSplitMix64(&state)
            for _ in 0 ..< 8 {
                bytes.append(UInt8(truncatingIfNeeded: word))
                word >>= 8
            }
            remaining -= 8
        }
        if remaining > 0 {
            var word = nextSplitMix64(&state)
            for _ in 0 ..< remaining {
                bytes.append(UInt8(truncatingIfNeeded: word))
                word >>= 8
            }
        }
        return Data(bytes)
    }

    private static func seedValue(from probeId: UUID) -> UInt64 {
        let bytes = probeId.uuid
        let hi = (UInt64(bytes.0) << 56) | (UInt64(bytes.1) << 48)
            | (UInt64(bytes.2) << 40) | (UInt64(bytes.3) << 32)
            | (UInt64(bytes.4) << 24) | (UInt64(bytes.5) << 16)
            | (UInt64(bytes.6) << 8) | UInt64(bytes.7)
        let lo = (UInt64(bytes.8) << 56) | (UInt64(bytes.9) << 48)
            | (UInt64(bytes.10) << 40) | (UInt64(bytes.11) << 32)
            | (UInt64(bytes.12) << 24) | (UInt64(bytes.13) << 16)
            | (UInt64(bytes.14) << 8) | UInt64(bytes.15)
        return hi ^ lo
    }

    private static func nextSplitMix64(_ state: inout UInt64) -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

/// Drone-side streaming benchmark responder (§6).
///
/// Drains incoming probe chunks incrementally into a `CryptoKit.SHA256` hasher
/// without buffering the full 64 MB payload in memory, enforces strict chunk
/// ordering and byte-count bounds against untrusted peers, and returns an ack
/// receipt immediately.
actor DroneBenchmarkResponder {
    static let defaultMaxActiveProbes = 8
    static let defaultProbeIdleTimeoutSeconds: TimeInterval = 60
    static let maxRetainedDigests = 16

    private struct ActiveProbe {
        let totalChunks: Int
        let totalBytes: Int
        var nextChunkIndex: Int
        var totalReceivedBytes: Int
        var hasher: SHA256
        let startedAt: Double
        var lastUpdatedAt: Double
    }

    private let maxActiveProbes: Int
    private let probeIdleTimeoutSeconds: TimeInterval
    private let monotonicClock: DroneThroughputBenchmarker.MonotonicClock
    private var activeProbes: [UUID: ActiveProbe] = [:]
    private var completedDigests: [UUID: String] = [:]
    private var completedDigestOrder: [UUID] = []

    init(
        maxActiveProbes: Int = defaultMaxActiveProbes,
        probeIdleTimeoutSeconds: TimeInterval = defaultProbeIdleTimeoutSeconds,
        monotonicClock: @escaping DroneThroughputBenchmarker.MonotonicClock = DroneThroughputBenchmarker.monotonicSeconds
    ) {
        self.maxActiveProbes = max(1, min(maxActiveProbes, 64))
        self.probeIdleTimeoutSeconds = probeIdleTimeoutSeconds.isFinite && probeIdleTimeoutSeconds > 0
            ? probeIdleTimeoutSeconds
            : Self.defaultProbeIdleTimeoutSeconds
        self.monotonicClock = monotonicClock
    }

    var activeProbeCount: Int {
        activeProbes.count
    }

    func completedSHA256(for probeId: UUID) -> String? {
        completedDigests[probeId]
    }

    func cancelProbe(_ probeId: UUID) {
        activeProbes.removeValue(forKey: probeId)
    }

    func reset() {
        activeProbes.removeAll()
        completedDigests.removeAll()
        completedDigestOrder.removeAll()
    }

    @discardableResult
    func pruneExpiredProbes() -> Int {
        pruneExpiredProbes(at: monotonicClock())
    }

    /// Processes a single benchmark probe chunk using constant memory per probe.
    /// When `expectedSHA256` is supplied on the final chunk, verifies the streamed
    /// digest before returning the completion receipt.
    func handle(
        _ probe: DroneBenchmarkProbeRequest,
        expectedSHA256: String? = nil
    ) throws -> DroneBenchmarkChunkReceipt {
        let chunkStart = monotonicClock()
        try DroneToolValidation.validate(benchmarkProbe: probe)
        if let expectedSHA256 {
            guard DroneThroughputBenchmarker.isValidSHA256Hex(expectedSHA256) else {
                throw DroneThroughputBenchmarkError.invalidProbe
            }
        }
        pruneExpiredProbes(at: chunkStart)

        var state = try resolveValidatedState(for: probe, now: chunkStart)
        state.hasher.update(data: probe.payload)
        state.totalReceivedBytes += probe.payload.count
        state.nextChunkIndex += 1
        state.lastUpdatedAt = chunkStart

        if probe.isFinalChunk {
            activeProbes.removeValue(forKey: probe.probeId)
            let digestHex = DroneThroughputBenchmarker.hexDigest(state.hasher.finalize())
            if let expectedSHA256 {
                let normalizedExpected = expectedSHA256.lowercased()
                guard normalizedExpected == digestHex else {
                    throw DroneThroughputBenchmarkError.checksumMismatch(
                        expected: normalizedExpected,
                        actual: digestHex
                    )
                }
            }
            recordCompletedDigest(digestHex, for: probe.probeId)
            let processingMs = Self.clampedMilliseconds(from: state.startedAt, to: monotonicClock())
            let ack = DroneBenchmarkProbeAck(
                probeId: probe.probeId,
                chunkIndex: probe.chunkIndex,
                receivedBytes: probe.payload.count,
                totalReceivedBytes: state.totalReceivedBytes,
                complete: true,
                serverProcessingMs: processingMs,
                payloadSHA256: digestHex
            )
            return DroneBenchmarkChunkReceipt(ack: ack, payloadSHA256: digestHex)
        }

        activeProbes[probe.probeId] = state
        let processingMs = Self.clampedMilliseconds(from: chunkStart, to: monotonicClock())
        let ack = DroneBenchmarkProbeAck(
            probeId: probe.probeId,
            chunkIndex: probe.chunkIndex,
            receivedBytes: probe.payload.count,
            totalReceivedBytes: state.totalReceivedBytes,
            complete: false,
            serverProcessingMs: processingMs
        )
        return DroneBenchmarkChunkReceipt(ack: ack, payloadSHA256: nil)
    }

    /// Wire convenience returning `DroneBenchmarkProbeAck` directly.
    func handleProbe(
        _ probe: DroneBenchmarkProbeRequest,
        expectedSHA256: String? = nil
    ) throws -> DroneBenchmarkProbeAck {
        try handle(probe, expectedSHA256: expectedSHA256).ack
    }

    /// Validates an incoming `.benchmarkProbe` envelope and returns the corresponding `.benchmarkAck`.
    func handleEnvelope(_ envelope: DroneEnvelope) throws -> DroneEnvelope {
        try envelope.validate()
        guard envelope.kind == .benchmarkProbe,
              let requestID = envelope.requestID,
              case .benchmarkProbe(let probe) = envelope.body
        else { throw DroneThroughputBenchmarkError.unexpectedEnvelopeKind(envelope.kind) }
        let receipt = try handle(probe)
        return DroneEnvelope(
            kind: .benchmarkAck,
            requestID: requestID,
            body: .benchmarkAck(receipt.ack)
        )
    }

    private func resolveValidatedState(
        for probe: DroneBenchmarkProbeRequest,
        now: Double
    ) throws -> ActiveProbe {
        if let existing = activeProbes[probe.probeId] {
            guard probe.totalChunks == existing.totalChunks,
                  probe.totalBytes == existing.totalBytes
            else { throw DroneThroughputBenchmarkError.inconsistentProbeMetadata }
            guard probe.chunkIndex == existing.nextChunkIndex else {
                throw DroneThroughputBenchmarkError.unexpectedChunkIndex(
                    expected: existing.nextChunkIndex,
                    actual: probe.chunkIndex
                )
            }
            let (newTotal, overflow) = existing.totalReceivedBytes.addingReportingOverflow(probe.payload.count)
            guard !overflow else {
                throw DroneThroughputBenchmarkError.byteCountMismatch(
                    expected: existing.totalBytes,
                    actual: Int.max
                )
            }
            try Self.validateCumulativeBytes(
                newTotal: newTotal,
                totalBytes: existing.totalBytes,
                chunkIndex: probe.chunkIndex,
                totalChunks: existing.totalChunks
            )
            return existing
        }

        guard probe.chunkIndex == 0 else {
            throw DroneThroughputBenchmarkError.unexpectedChunkIndex(
                expected: 0,
                actual: probe.chunkIndex
            )
        }
        guard activeProbes.count < maxActiveProbes else {
            throw DroneThroughputBenchmarkError.tooManyActiveProbes
        }
        try Self.validateCumulativeBytes(
            newTotal: probe.payload.count,
            totalBytes: probe.totalBytes,
            chunkIndex: 0,
            totalChunks: probe.totalChunks
        )
        return ActiveProbe(
            totalChunks: probe.totalChunks,
            totalBytes: probe.totalBytes,
            nextChunkIndex: 0,
            totalReceivedBytes: 0,
            hasher: SHA256(),
            startedAt: now,
            lastUpdatedAt: now
        )
    }

    private static func validateCumulativeBytes(
        newTotal: Int,
        totalBytes: Int,
        chunkIndex: Int,
        totalChunks: Int
    ) throws {
        let remainingChunks = totalChunks - 1 - chunkIndex
        if remainingChunks == 0 {
            guard newTotal == totalBytes else {
                throw DroneThroughputBenchmarkError.byteCountMismatch(
                    expected: totalBytes,
                    actual: newTotal
                )
            }
            return
        }
        guard newTotal <= totalBytes - remainingChunks else {
            throw DroneThroughputBenchmarkError.byteCountMismatch(
                expected: totalBytes,
                actual: newTotal
            )
        }
        let remainingBytes = totalBytes - newTotal
        let (maxRemainingCapacity, overflow) = remainingChunks.multipliedReportingOverflow(
            by: DroneBenchmarkConstants.maxChunkBytes
        )
        if !overflow, remainingBytes > maxRemainingCapacity {
            throw DroneThroughputBenchmarkError.byteCountMismatch(
                expected: totalBytes,
                actual: newTotal
            )
        }
    }

    @discardableResult
    private func pruneExpiredProbes(at now: Double) -> Int {
        guard now.isFinite else { return 0 }
        let expiredKeys = activeProbes.compactMap { id, probe -> UUID? in
            let age = now - probe.lastUpdatedAt
            return (!age.isFinite || age >= probeIdleTimeoutSeconds) ? id : nil
        }
        for key in expiredKeys {
            activeProbes.removeValue(forKey: key)
        }
        return expiredKeys.count
    }

    private func recordCompletedDigest(_ digestHex: String, for probeId: UUID) {
        if completedDigests[probeId] != nil {
            completedDigestOrder.removeAll { $0 == probeId }
        }
        completedDigests[probeId] = digestHex
        completedDigestOrder.append(probeId)
        while completedDigestOrder.count > Self.maxRetainedDigests {
            let evicted = completedDigestOrder.removeFirst()
            completedDigests.removeValue(forKey: evicted)
        }
    }

    private static func clampedMilliseconds(from start: Double, to end: Double) -> Double {
        guard start.isFinite, end.isFinite, end >= start else { return 0 }
        return (end - start) * 1_000.0
    }
}
