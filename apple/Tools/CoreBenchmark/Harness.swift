import Compression
import Darwin
import Foundation

// MARK: - Allocation Counter

typealias BenchmarkMallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

enum AllocationTracker {
    private static let allocateFlag: UInt32 = 2
    private static let deallocateFlag: UInt32 = 4
    private static let hasZoneFlag: UInt32 = 8

    nonisolated(unsafe) private static var allocations = 0
    nonisolated(unsafe) private static var bytes = 0
    nonisolated(unsafe) private static var trackedThread: pthread_t?

    private static let logger: BenchmarkMallocLogger = { type, arg1, arg2, arg3, _, _ in
        guard type & allocateFlag != 0 else { return }
        guard let targetThread = trackedThread, pthread_equal(pthread_self(), targetThread) != 0 else { return }
        allocations += 1
        let hasZone = type & hasZoneFlag != 0
        if type & deallocateFlag != 0 {
            bytes += Int(hasZone ? arg3 : arg2)
        } else {
            bytes += Int(hasZone ? arg2 : arg1)
        }
    }

    nonisolated(unsafe) private static let slot: UnsafeMutablePointer<BenchmarkMallocLogger?>? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else {
            return nil
        }
        return symbol.assumingMemoryBound(to: BenchmarkMallocLogger?.self)
    }()

    static var isAvailable: Bool { slot != nil }

    static func measure<T>(_ body: () throws -> T) rethrows -> (result: T, allocations: Int, allocatedBytes: Int) {
        let targetThread = pthread_self()
        trackedThread = targetThread
        allocations = 0
        bytes = 0
        slot?.pointee = logger
        defer {
            slot?.pointee = nil
            trackedThread = nil
        }
        let value = try body()
        slot?.pointee = nil
        return (value, allocations, bytes)
    }
}

// MARK: - Optimizer Barrier

public nonisolated(unsafe) var benchmarkBlackHoleSink: UInt8 = 0

@inline(never)
func blackHole<T>(_ value: T) {
    withExtendedLifetime(value) {
        withUnsafePointer(to: value) { pointer in
            let size = MemoryLayout<T>.size
            if size > 0 {
                let bytes = UnsafeRawBufferPointer(start: pointer, count: size)
                var acc = benchmarkBlackHoleSink
                for byte in bytes {
                    acc ^= byte
                }
                benchmarkBlackHoleSink = acc
            } else {
                benchmarkBlackHoleSink &+= UInt8(truncatingIfNeeded: UInt(bitPattern: pointer))
            }
        }
    }
}

// MARK: - Uniform Metric Schema

enum MetricDirection: String, Encodable {
    case lowerIsBetter = "lower_is_better"
    case higherIsBetter = "higher_is_better"
}

enum AnyJSONValue: Encodable {
    case int(Int)
    case double(Double)
    case bool(Bool)
    case string(String)
    case array([AnyJSONValue])
    case object([String: AnyJSONValue])

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

struct MetricEntry: Encodable {
    let value: Double
    let unit: String
    let direction: MetricDirection
    let suite: String
    let category: String
    let description: String
    let details: [String: AnyJSONValue]?
}

struct CoreBenchmarkReport: Encodable {
    let version: Int
    let suites: [String]
    let allocationTrackingAvailable: Bool
    let metrics: [String: MetricEntry]
}

// MARK: - Timing & Compression Utilities

struct TimingStats {
    let p50Ns: Double
    let p95Ns: Double
    let p99Ns: Double
    let meanNs: Double
    let minNs: Double
    let maxNs: Double
    let cpuMeanNs: Double
    let allocationsPerOp: Double
    let allocatedBytesPerOp: Double
    let sampleCount: Int
    let opsPerSample: Int

    var p50Us: Double { p50Ns / 1_000.0 }
    var p95Us: Double { p95Ns / 1_000.0 }
    var p99Us: Double { p99Ns / 1_000.0 }
    var p50Ms: Double { p50Ns / 1_000_000.0 }
    var p95Ms: Double { p95Ns / 1_000_000.0 }
    var p99Ms: Double { p99Ns / 1_000_000.0 }
    var meanMs: Double { meanNs / 1_000_000.0 }
    var cpuMeanMs: Double { cpuMeanNs / 1_000_000.0 }
    var opsPerSecond: Double { p50Ns > 0 ? 1_000_000_000.0 / p50Ns : 0 }

    func throughputMBPerSec(bytesPerOp: Int) -> Double {
        guard p50Ns > 0 else { return 0 }
        return (Double(bytesPerOp) / 1_048_576.0) / (p50Ns / 1_000_000_000.0)
    }

    func details(unitScaleNs: Double, extra: [String: AnyJSONValue] = [:]) -> [String: AnyJSONValue] {
        var map: [String: AnyJSONValue] = [
            "p50": .double(roundMetric(p50Ns / unitScaleNs)),
            "p95": .double(roundMetric(p95Ns / unitScaleNs)),
            "p99": .double(roundMetric(p99Ns / unitScaleNs)),
            "mean": .double(roundMetric(meanNs / unitScaleNs)),
            "min": .double(roundMetric(minNs / unitScaleNs)),
            "max": .double(roundMetric(maxNs / unitScaleNs)),
            "cpu_mean": .double(roundMetric(cpuMeanNs / unitScaleNs)),
            "ops_per_sec": .double(roundMetric(opsPerSecond)),
            "allocations_per_op": .double(roundMetric(allocationsPerOp)),
            "allocated_bytes_per_op": .double(roundMetric(allocatedBytesPerOp)),
            "samples": .int(sampleCount),
            "ops_per_sample": .int(opsPerSample),
        ]
        for (key, value) in extra {
            map[key] = value
        }
        return map
    }
}

func roundMetric(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return (value * 10_000.0).rounded() / 10_000.0
}

func percentile(_ sorted: [Double], fraction: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let position = Double(sorted.count - 1) * fraction
    let lower = Int(position)
    let upper = min(lower + 1, sorted.count - 1)
    return sorted[lower] + (sorted[upper] - sorted[lower]) * (position - Double(lower))
}

func measureSync(
    warmup: Int = 3,
    samples: Int = 15,
    opsPerSample: Int = 1,
    trackAllocations: Bool = true,
    minSampleDurationNs: UInt64 = 1_500_000,
    _ work: () throws -> Void
) rethrows -> TimingStats {
    let baseOps = max(1, opsPerSample)
    var effectiveOps = baseOps
    var lastWarmupNs: UInt64 = 0
    for _ in 0..<warmup {
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<baseOps { try work() }
        let end = DispatchTime.now().uptimeNanoseconds
        lastWarmupNs = end >= start ? end - start : 0
    }

    let maxEffectiveOps = max(baseOps, 200_000)
    let fastThresholdNs: UInt64 = 200_000
    if warmup > 0,
       minSampleDurationNs > 0,
       lastWarmupNs < min(fastThresholdNs, minSampleDurationNs),
       effectiveOps < maxEffectiveOps {
        var probeNs = lastWarmupNs
        let targetFloorNs = max(UInt64(1), (minSampleDurationNs * 2) / 3)
        var attempts = 0
        while probeNs < targetFloorNs, effectiveOps < maxEffectiveOps, attempts < 8 {
            attempts += 1
            let multiplier: Int
            if probeNs == 0 {
                multiplier = 16
            } else {
                let raw = (minSampleDurationNs + probeNs - 1) / probeNs
                multiplier = Int(min(UInt64(maxEffectiveOps), max(UInt64(2), raw)))
            }
            let (product, overflow) = effectiveOps.multipliedReportingOverflow(by: multiplier)
            let scaled = overflow ? maxEffectiveOps : min(maxEffectiveOps, product)
            effectiveOps = min(maxEffectiveOps, max(effectiveOps + 1, scaled))
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<effectiveOps { try work() }
            let end = DispatchTime.now().uptimeNanoseconds
            probeNs = end >= start ? end - start : 0
        }
    }

    var allocsPerOp = 0.0
    var bytesPerOp = 0.0
    if trackAllocations, AllocationTracker.isAvailable {
        let tracked = try AllocationTracker.measure {
            for _ in 0..<effectiveOps { try work() }
        }
        allocsPerOp = Double(tracked.allocations) / Double(effectiveOps)
        bytesPerOp = Double(tracked.allocatedBytes) / Double(effectiveOps)
    }

    var wallPerOp: [Double] = []
    wallPerOp.reserveCapacity(samples)
    var cpuTotal = 0.0
    for _ in 0..<samples {
        let wallStart = DispatchTime.now().uptimeNanoseconds
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for _ in 0..<effectiveOps {
            try work()
        }
        let cpuEnd = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let wallEnd = DispatchTime.now().uptimeNanoseconds
        let cpuElapsed = cpuEnd >= cpuStart ? cpuEnd - cpuStart : 0
        let wallElapsed = wallEnd >= wallStart ? wallEnd - wallStart : 0
        wallPerOp.append(Double(wallElapsed) / Double(effectiveOps))
        cpuTotal += Double(cpuElapsed) / Double(effectiveOps)
    }
    wallPerOp.sort()
    let sum = wallPerOp.reduce(0, +)
    return TimingStats(
        p50Ns: percentile(wallPerOp, fraction: 0.50),
        p95Ns: percentile(wallPerOp, fraction: 0.95),
        p99Ns: percentile(wallPerOp, fraction: 0.99),
        meanNs: sum / Double(wallPerOp.count),
        minNs: wallPerOp.first ?? 0,
        maxNs: wallPerOp.last ?? 0,
        cpuMeanNs: cpuTotal / Double(wallPerOp.count),
        allocationsPerOp: allocsPerOp,
        allocatedBytesPerOp: bytesPerOp,
        sampleCount: samples,
        opsPerSample: effectiveOps
    )
}

private func processCPUTimeNanoseconds() -> UInt64 {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
    let userNs = UInt64(max(0, usage.ru_utime.tv_sec)) &* 1_000_000_000
        &+ UInt64(max(0, usage.ru_utime.tv_usec)) &* 1_000
    let systemNs = UInt64(max(0, usage.ru_stime.tv_sec)) &* 1_000_000_000
        &+ UInt64(max(0, usage.ru_stime.tv_usec)) &* 1_000
    return userNs &+ systemNs
}

func measureAsync(
    warmup: Int = 1,
    samples: Int = 7,
    beforeEach: (() async throws -> Void)? = nil,
    _ work: () async throws -> Void
) async rethrows -> TimingStats {
    for _ in 0..<warmup {
        try await beforeEach?()
        try await work()
    }
    var wallSamples: [Double] = []
    wallSamples.reserveCapacity(samples)
    var cpuTotal = 0.0
    for _ in 0..<samples {
        try await beforeEach?()
        let cpuStart = processCPUTimeNanoseconds()
        let wallStart = DispatchTime.now().uptimeNanoseconds
        try await work()
        let wallEnd = DispatchTime.now().uptimeNanoseconds
        let cpuEnd = processCPUTimeNanoseconds()
        let wallElapsed = wallEnd >= wallStart ? wallEnd - wallStart : 0
        let cpuElapsed = cpuEnd >= cpuStart ? cpuEnd - cpuStart : 0
        wallSamples.append(Double(wallElapsed))
        cpuTotal += Double(cpuElapsed)
    }
    wallSamples.sort()
    let sum = wallSamples.reduce(0, +)
    return TimingStats(
        p50Ns: percentile(wallSamples, fraction: 0.50),
        p95Ns: percentile(wallSamples, fraction: 0.95),
        p99Ns: percentile(wallSamples, fraction: 0.99),
        meanNs: sum / Double(wallSamples.count),
        minNs: wallSamples.first ?? 0,
        maxNs: wallSamples.last ?? 0,
        cpuMeanNs: cpuTotal / Double(wallSamples.count),
        allocationsPerOp: 0,
        allocatedBytesPerOp: 0,
        sampleCount: samples,
        opsPerSample: 1
    )
}

/// Raw DEFLATE/zlib compressed byte size to measure compression headroom on wire payloads.
func zlibCompressedSize(_ data: Data) -> Int {
    guard !data.isEmpty else { return 0 }
    let capacity = max(64, data.count + (data.count / 8) + 64)
    var destination = [UInt8](repeating: 0, count: capacity)
    let encodedCount = data.withUnsafeBytes { rawBuffer -> Int in
        guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return 0 }
        return compression_encode_buffer(
            &destination,
            capacity,
            base,
            data.count,
            nil,
            COMPRESSION_ZLIB
        )
    }
    return encodedCount > 0 ? encodedCount : data.count
}

final class MetricRecorder {
    private(set) var metrics: [String: MetricEntry] = [:]

    func record(
        _ key: String,
        value: Double,
        unit: String,
        direction: MetricDirection = .lowerIsBetter,
        suite: String,
        category: String,
        description: String,
        details: [String: AnyJSONValue]? = nil
    ) {
        metrics[key] = MetricEntry(
            value: roundMetric(value),
            unit: unit,
            direction: direction,
            suite: suite,
            category: category,
            description: description,
            details: details
        )
    }

    func recordWirePacket(
        _ key: String,
        category: String,
        description: String,
        payloadBytes: Int,
        serializedBytes: Int,
        wireBytes: Int,
        zlibPayloadBytes: Int? = nil,
        extra: [String: AnyJSONValue] = [:]
    ) {
        let overheadBytes = max(0, wireBytes - payloadBytes)
        let overheadPct = payloadBytes > 0 ? (Double(overheadBytes) / Double(payloadBytes)) * 100.0 : 0
        var details: [String: AnyJSONValue] = [
            "payload_bytes": .int(payloadBytes),
            "serialized_bytes": .int(serializedBytes),
            "wire_bytes": .int(wireBytes),
            "overhead_bytes": .int(overheadBytes),
            "overhead_pct": .double(roundMetric(overheadPct)),
        ]
        if let zlibPayloadBytes {
            let savingsPct = serializedBytes > 0
                ? (1.0 - Double(zlibPayloadBytes) / Double(serializedBytes)) * 100.0
                : 0
            details["zlib_bytes"] = .int(zlibPayloadBytes)
            details["zlib_savings_pct"] = .double(roundMetric(savingsPct))
        }
        for (itemKey, itemValue) in extra {
            details[itemKey] = itemValue
        }
        record(
            key,
            value: Double(wireBytes),
            unit: "bytes",
            direction: .lowerIsBetter,
            suite: "packets",
            category: category,
            description: description,
            details: details
        )
    }
}

/// Deterministic pseudo-random byte generator for repeatable corpus & payload sizing.
func deterministicBytes(count: Int, seed: UInt64 = 0x5EED_CAFE) -> Data {
    var state = seed
    var bytes = [UInt8](repeating: 0, count: count)
    for index in 0..<count {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        bytes[index] = UInt8(truncatingIfNeeded: state >> 56)
    }
    return Data(bytes)
}
