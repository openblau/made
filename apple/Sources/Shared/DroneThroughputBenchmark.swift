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

/// Pilot-side throughput benchmarker (§6).
///
/// Runs a lightweight RTT ping probe followed by a streamed bulk transfer
/// (at most 16 MiB in 256 KiB chunks on JSON-only peers, so each chunk stays inside the
/// 1 MB Noise frame limit even without binary framing), validates echoed byte
/// counts and streaming SHA-256 checksums, and classifies the link.
struct DroneThroughputBenchmarker: Sendable {
    static let defaultProbeByteCount = DroneBenchmarkConstants.defaultTotalBytes
    static let defaultChunkByteCount = 256 * 1_024
    static let resultTTLSeconds: TimeInterval = 24 * 60 * 60
    static let defaultPingByteCount = 64
    static let defaultPingIterations = 3
    static let maxPingIterations = 16

    typealias ReceiptTransport = @Sendable (DroneBenchmarkProbeRequest) async throws -> DroneBenchmarkChunkReceipt
    typealias ProbeTransport = @Sendable (DroneBenchmarkProbeRequest) async throws -> DroneBenchmarkProbeAck
    typealias EnvelopeTransport = @Sendable (DroneEnvelope) async throws -> DroneEnvelope
    typealias PingTransport = @Sendable () async throws -> Void
    typealias MonotonicClock = @Sendable () -> Double
    typealias DateProvider = @Sendable () -> Date

    private static let monotonicAnchor = ContinuousClock.now

    let probeByteCount: Int
    let chunkByteCount: Int
    let pingByteCount: Int
    let pingIterations: Int
    let ttlSeconds: TimeInterval
    private let monotonicClock: MonotonicClock
    private let dateProvider: DateProvider

    init(
        probeByteCount: Int = defaultProbeByteCount,
        chunkByteCount: Int = defaultChunkByteCount,
        pingByteCount: Int = defaultPingByteCount,
        pingIterations: Int = defaultPingIterations,
        ttlSeconds: TimeInterval = resultTTLSeconds,
        monotonicClock: @escaping MonotonicClock = DroneThroughputBenchmarker.monotonicSeconds,
        dateProvider: @escaping DateProvider = Date.init
    ) {
        self.probeByteCount = probeByteCount
        self.chunkByteCount = chunkByteCount
        self.pingByteCount = pingByteCount
        self.pingIterations = pingIterations
        self.ttlSeconds = ttlSeconds
        self.monotonicClock = monotonicClock
        self.dateProvider = dateProvider
    }

    /// Runs the RTT ping probe and streams `probeBytes` across `transport`,
    /// verifying echoed byte counts and (when required or present) SHA-256 checksums.
    func run(
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil,
        requireChecksum: Bool = true,
        ping: PingTransport? = nil,
        transport: @escaping ReceiptTransport
    ) async throws -> DroneThroughputBenchmarkResult {
        let totalBytes = probeBytes ?? probeByteCount
        let effectiveChunkBytes = chunkBytes ?? chunkByteCount
        let totalChunks = try validateConfiguration(
            totalBytes: totalBytes,
            chunkBytes: effectiveChunkBytes
        )

        let latencyMs = try await measureLatencyMs(
            ping: ping,
            requireChecksum: requireChecksum,
            transport: transport
        )

        if latencyMs >= DroneLinkClassifier.localLatencyCeilingMs {
            return try measurement(latencyMs: latencyMs, throughputMbps: 0)
        }
        if probeBytes == nil {
            return try await adaptiveBurst(
                latencyMs: latencyMs, limit: totalBytes, chunkSize: effectiveChunkBytes,
                requireChecksum: requireChecksum, transport: transport
            )
        }

        let probeId = UUID()
        let template = Self.makeTemplateBlock(
            byteCount: min(effectiveChunkBytes, totalBytes),
            seed: probeId
        )

        var hasher = SHA256()
        var totalSentBytes = 0
        let bulkStart = monotonicClock()

        for chunkIndex in 0 ..< totalChunks {
            try Task.checkCancellation()
            let length = min(effectiveChunkBytes, totalBytes - totalSentBytes)
            let payload = Self.makeChunkPayload(
                template: template,
                chunkIndex: chunkIndex,
                length: length
            )
            hasher.update(data: payload)

            let request = DroneBenchmarkProbeRequest(
                probeId: probeId,
                chunkIndex: chunkIndex,
                totalChunks: totalChunks,
                totalBytes: totalBytes,
                payload: payload
            )
            let receipt = try await transport(request)
            totalSentBytes += length

            try validateReceipt(
                receipt,
                expectedProbeId: probeId,
                expectedChunkIndex: chunkIndex,
                expectedChunkBytes: length,
                expectedTotalReceivedBytes: totalSentBytes,
                expectedComplete: request.isFinalChunk
            )

            if request.isFinalChunk {
                let expectedSHA256 = Self.hexDigest(hasher.finalize())
                try validateChecksum(
                    actual: receipt.payloadSHA256,
                    expected: expectedSHA256,
                    required: requireChecksum
                )
            }
        }

        let bulkEnd = monotonicClock()
        let durationSeconds = try Self.elapsedSeconds(from: bulkStart, to: bulkEnd)
        let throughputMbps = durationSeconds > 0
            ? (Double(totalBytes) * 8.0) / (durationSeconds * 1_000_000.0)
            : 0.0
        return try measurement(latencyMs: latencyMs, throughputMbps: throughputMbps)
    }

    /// Independent one-chunk probes can complete in any order on both legacy and multiplexed peers.
    private func adaptiveBurst(
        latencyMs: Double, limit: Int, chunkSize: Int, requireChecksum: Bool,
        transport: @escaping ReceiptTransport
    ) async throws -> DroneThroughputBenchmarkResult {
        let size = min(limit, chunkSize)
        let block = Self.makeTemplateBlock(byteCount: size, seed: UUID())
        let digest = Self.hexDigest(SHA256.hash(data: block))
        let start = monotonicClock()
        let chunks = max(1, limit / size)
        let window = min(8, chunks)
        let bytes = try await withThrowingTaskGroup(of: Int.self) { group in
            func enqueue() {
                group.addTask {
                    try Task.checkCancellation()
                    let id = UUID()
                    let request = DroneBenchmarkProbeRequest(
                        probeId: id, chunkIndex: 0, totalChunks: 1, totalBytes: size, payload: block
                    )
                    let receipt = try await transport(request)
                    try validateReceipt(
                        receipt, expectedProbeId: id, expectedChunkIndex: 0, expectedChunkBytes: size,
                        expectedTotalReceivedBytes: size, expectedComplete: true
                    )
                    try validateChecksum(actual: receipt.payloadSHA256, expected: digest, required: requireChecksum)
                    return size
                }
            }
            for _ in 0..<window { enqueue() }
            var issued = window
            var received = 0
            while let count = try await group.next() {
                received += count
                if issued < chunks && monotonicClock() - start < 0.350 {
                    enqueue()
                    issued += 1
                }
            }
            return received
        }
        let elapsed = try Self.elapsedSeconds(from: start, to: monotonicClock())
        return try measurement(latencyMs: latencyMs, throughputMbps: elapsed > 0 ? Double(bytes) * 8e-6 / elapsed : 0)
    }

    private func measurement(latencyMs: Double, throughputMbps: Double) throws -> DroneThroughputBenchmarkResult {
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

    /// Runs the benchmark over a wire-level `DroneBenchmarkProbeAck` transport closure.
    func runWithAck(
        probeBytes: Int? = nil,
        chunkBytes: Int? = nil,
        requireChecksum: Bool = true,
        ping: PingTransport? = nil,
        transport: @escaping ProbeTransport
    ) async throws -> DroneThroughputBenchmarkResult {
        try await run(
            probeBytes: probeBytes,
            chunkBytes: chunkBytes,
            requireChecksum: requireChecksum,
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
        ping: PingTransport? = nil,
        transport: @escaping EnvelopeTransport
    ) async throws -> DroneThroughputBenchmarkResult {
        try await runWithAck(
            probeBytes: probeBytes,
            chunkBytes: chunkBytes,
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
            try responseEnvelope.validate()
            if responseEnvelope.kind == .error {
                guard responseEnvelope.requestID == requestID,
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
            guard responseEnvelope.requestID == requestID,
                  case .benchmarkAck(let ack) = responseEnvelope.body
            else { throw DroneThroughputBenchmarkError.requestIDMismatch }
            return ack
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

    private func validateConfiguration(totalBytes: Int, chunkBytes: Int) throws -> Int {
        guard (1 ... DroneBenchmarkConstants.maxTotalBytes).contains(totalBytes),
              (1 ... DroneBenchmarkConstants.maxChunkBytes).contains(chunkBytes),
              (1 ... DroneBenchmarkConstants.maxChunkBytes).contains(pingByteCount),
              (1 ... Self.maxPingIterations).contains(pingIterations),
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
            let expectedSHA256 = Self.hexDigest(SHA256.hash(data: payload))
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
            try validateChecksum(
                actual: receipt.payloadSHA256,
                expected: expectedSHA256,
                required: requireChecksum
            )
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

    private static func makeChunkPayload(
        template: Data,
        chunkIndex: Int,
        length: Int
    ) -> Data {
        var payload = length == template.count ? template : Data(template.prefix(length))
        let indexValue = UInt64(chunkIndex)
        let base = payload.startIndex
        let stampCount = min(length, 8)
        for idx in 0 ..< stampCount {
            let shift = idx * 8
            payload[base + idx] ^= UInt8(truncatingIfNeeded: indexValue >> shift)
        }
        return payload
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

/// Per-drone throughput benchmark cache with 24-hour TTL and immediate
/// reconnect invalidation (§6).
actor DroneBenchmarkCache {
    static let resultTTLSeconds: TimeInterval = DroneThroughputBenchmarker.resultTTLSeconds
    static let defaultMaxEntries = 128

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    let ttlSeconds: TimeInterval
    let maxEntries: Int
    private let dateProvider: DroneThroughputBenchmarker.DateProvider
    private var entries: [String: DroneThroughputBenchmarkResult] = [:]

    init(
        ttlSeconds: TimeInterval = resultTTLSeconds,
        maxEntries: Int = defaultMaxEntries,
        dateProvider: @escaping DroneThroughputBenchmarker.DateProvider = Date.init
    ) {
        self.ttlSeconds = ttlSeconds.isFinite && ttlSeconds > 0 ? ttlSeconds : Self.resultTTLSeconds
        self.maxEntries = max(1, min(maxEntries, 1_024))
        self.dateProvider = dateProvider
    }

    /// Stores a validated benchmark result for `droneId`, enforcing the 24-hour TTL ceiling.
    func store(
        _ result: DroneThroughputBenchmarkResult,
        for droneId: String,
        now: Date? = nil
    ) throws {
        try Self.validateDroneId(droneId)
        try result.validate()

        let referenceNow = now ?? dateProvider()
        let maxExpiry = result.measuredAt.addingTimeInterval(ttlSeconds)
        let effectiveExpiry = min(result.expiresAt, maxExpiry)
        let normalized = DroneThroughputBenchmarkResult(
            latencyMs: result.latencyMs,
            throughputMbps: result.throughputMbps,
            linkClass: result.linkClass,
            measuredAt: result.measuredAt,
            expiresAt: effectiveExpiry
        )

        guard referenceNow < effectiveExpiry else {
            entries.removeValue(forKey: droneId)
            return
        }

        if entries[droneId] == nil && entries.count >= maxEntries {
            pruneExpired(now: referenceNow)
            if entries.count >= maxEntries, let oldestKey = oldestEntryKey() {
                entries.removeValue(forKey: oldestKey)
            }
        }
        entries[droneId] = normalized
    }

    func store(
        _ result: DroneThroughputBenchmarkResult,
        for droneId: UUID,
        now: Date? = nil
    ) throws {
        try store(result, for: droneId.uuidString, now: now)
    }

    /// Returns the cached benchmark result if present and not expired (`now < expiresAt`).
    func result(for droneId: String, now: Date? = nil) -> DroneThroughputBenchmarkResult? {
        guard let entry = entries[droneId] else { return nil }
        let referenceNow = now ?? dateProvider()
        if isExpired(entry, now: referenceNow) {
            entries.removeValue(forKey: droneId)
            return nil
        }
        return entry
    }

    func result(for droneId: UUID, now: Date? = nil) -> DroneThroughputBenchmarkResult? {
        result(for: droneId.uuidString, now: now)
    }

    /// Immediately expires cached benchmark data for `droneId` when a connection drops or reconnects.
    func invalidateOnReconnect(droneId: String) {
        entries.removeValue(forKey: droneId)
    }

    func invalidateOnReconnect(droneId: UUID) {
        let prefix = droneId.uuidString + ":"
        entries = entries.filter { $0.key != droneId.uuidString && !$0.key.hasPrefix(prefix) }
    }

    func invalidateAll() {
        entries.removeAll()
    }

    @discardableResult
    func pruneExpired(now: Date? = nil) -> Int {
        let referenceNow = now ?? dateProvider()
        let expiredKeys = entries.compactMap { key, entry -> String? in
            isExpired(entry, now: referenceNow) ? key : nil
        }
        for key in expiredKeys {
            entries.removeValue(forKey: key)
        }
        return expiredKeys.count
    }

    func validResults(now: Date? = nil) -> [String: DroneThroughputBenchmarkResult] {
        pruneExpired(now: now)
        return entries
    }

    func count(now: Date? = nil) -> Int {
        pruneExpired(now: now)
        return entries.count
    }

    /// Best-effort bulk hydration (for example from `state/benchmark.json`),
    /// silently skipping invalid or already-expired entries.
    func load(_ snapshot: [String: DroneThroughputBenchmarkResult], now: Date? = nil) {
        let referenceNow = now ?? dateProvider()
        for droneId in snapshot.keys.sorted() {
            guard let result = snapshot[droneId] else { continue }
            try? store(result, for: droneId, now: referenceNow)
        }
    }

    /// Resolves git-bundle compression for `droneId` using the cached link classification,
    /// defaulting to `.zstd` when unmeasured or expired.
    func bundleCompression(
        for droneId: String,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date? = nil
    ) -> DroneBundleCompression {
        let referenceNow = now ?? dateProvider()
        return DroneLinkClassifier.bundleCompression(
            for: result(for: droneId, now: referenceNow),
            droneAdvertisedCompression: droneAdvertisedCompression,
            now: referenceNow
        )
    }

    func bundleCompression(
        for droneId: UUID,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date? = nil
    ) -> DroneBundleCompression {
        bundleCompression(
            for: droneId.uuidString,
            droneAdvertisedCompression: droneAdvertisedCompression,
            now: now
        )
    }

    /// Formats cached benchmark output for `drone doctor --bench`, or returns `nil`
    /// when `droneId` has no non-expired measurement.
    func formatDoctorOutput(
        for droneId: String,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date? = nil
    ) -> String? {
        guard let cached = result(for: droneId, now: now) else { return nil }
        return Self.formatDoctorOutput(
            for: cached,
            droneId: droneId,
            droneAdvertisedCompression: droneAdvertisedCompression
        )
    }

    func formatDoctorOutput(
        for droneId: UUID,
        droneAdvertisedCompression: DroneBundleCompression? = nil,
        now: Date? = nil
    ) -> String? {
        formatDoctorOutput(
            for: droneId.uuidString,
            droneAdvertisedCompression: droneAdvertisedCompression,
            now: now
        )
    }

    /// Formats a benchmark result for `drone doctor --bench` using the CLI's
    /// `key=value` convention (`latency_ms`, `throughput_mbps`, `link_class`, `bundle_compression`).
    nonisolated static func formatDoctorOutput(
        for result: DroneThroughputBenchmarkResult,
        droneId: String? = nil,
        droneAdvertisedCompression: DroneBundleCompression? = nil
    ) -> String {
        let compression = DroneLinkClassifier.bundleCompression(
            for: result.linkClass,
            droneAdvertisedCompression: droneAdvertisedCompression
        )
        var lines: [String] = []
        if let droneId {
            let sanitized = sanitizeLabel(droneId)
            if !sanitized.isEmpty {
                lines.append("drone=\(sanitized)")
            }
        }
        lines.append("latency_ms=\(formatDecimal(result.latencyMs))")
        lines.append("throughput_mbps=\(formatDecimal(result.throughputMbps))")
        lines.append("link_class=\(result.linkClass.rawValue)")
        lines.append("bundle_compression=\(compression.rawValue)")
        return lines.joined(separator: "\n")
    }

    private func isExpired(_ result: DroneThroughputBenchmarkResult, now: Date) -> Bool {
        let maxExpiry = result.measuredAt.addingTimeInterval(ttlSeconds)
        let effectiveExpiry = min(result.expiresAt, maxExpiry)
        return now >= effectiveExpiry
    }

    private func oldestEntryKey() -> String? {
        entries.min { lhs, rhs in
            if lhs.value.measuredAt != rhs.value.measuredAt {
                return lhs.value.measuredAt < rhs.value.measuredAt
            }
            return lhs.key < rhs.key
        }?.key
    }

    private static func validateDroneId(_ droneId: String) throws {
        guard !droneId.isEmpty,
              droneId.utf8.count <= 253,
              !droneId.utf8.contains(0),
              !droneId.contains(where: { $0.isNewline })
        else { throw DroneProtocolError.invalidIdentifier }
    }

    private nonisolated static func formatDecimal(_ value: Double) -> String {
        let safeValue = value.isFinite && value >= 0 ? value : 0
        return String(format: "%.2f", locale: posixLocale, safeValue)
    }

    private nonisolated static func sanitizeLabel(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
    }
}
