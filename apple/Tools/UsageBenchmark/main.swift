// Standalone multi-provider AgenticUsageLoader benchmark (GitHub issue #267).
//
// Compiled by apple/bin/benchmark-agentic-usage-baseline.sh with either the
// current incremental loader or the pre-incremental 4f9997c baseline so cold
// load, unchanged refresh, small 1-record append, and cooperative cancellation
// are measured on the identical 65,536-record four-provider corpus.

import Darwin
import Foundation

private let recordsPerProvider = 16_384

private struct Sample: Codable {
    let iteration: Int
    let elapsedMilliseconds: Double
    let cpuMilliseconds: Double
    let parsedByteCount: Int?
    let recordCount: Int?
    let didCancel: Bool?
}

private struct WorkloadSummary: Codable {
    let workload: String
    let medianWallMs: Double
    let p95WallMs: Double
    let medianCpuMs: Double
    let p95CpuMs: Double
    let samples: [Sample]
}

private struct Report: Codable {
    let label: String
    let sourceRoot: String
    let incrementalAPI: Bool
    let recordsPerProvider: Int
    let recordCount: Int
    let corpusByteCount: Int
    let bytesPerProvider: [String: Int]
    let workloads: [WorkloadSummary]
}

private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var signaled = false

    func signal() {
        lock.lock()
        let cont = continuation
        continuation = nil
        signaled = true
        lock.unlock()
        cont?.resume()
    }

    func wait() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if signaled {
                lock.unlock()
                cont.resume()
            } else {
                continuation = cont
                lock.unlock()
            }
        }
    }
}

private func processCPUMilliseconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    let user = Double(usage.ru_utime.tv_sec) * 1_000 + Double(usage.ru_utime.tv_usec) / 1_000
    let system = Double(usage.ru_stime.tv_sec) * 1_000 + Double(usage.ru_stime.tv_usec) / 1_000
    return user + system
}

private func percentile(_ values: [Double], p: Double) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return 0 }
    if p == 0.5 {
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
    let rank = max(1, Int((Double(sorted.count) * p).rounded(.up)))
    return sorted[min(rank - 1, sorted.count - 1)]
}

private func summarize(_ workload: String, samples: [Sample]) -> WorkloadSummary {
    let walls = samples.map(\.elapsedMilliseconds)
    let cpus = samples.map(\.cpuMilliseconds)
    return WorkloadSummary(
        workload: workload,
        medianWallMs: percentile(walls, p: 0.5),
        p95WallMs: percentile(walls, p: 0.95),
        medianCpuMs: percentile(cpus, p: 0.5),
        p95CpuMs: percentile(cpus, p: 0.95),
        samples: samples
    )
}

private func claudeLine(_ serial: Int) -> String {
    """
    {"type":"assistant","requestId":"req_\(serial)","timestamp":"2026-08-14T10:00:00.000Z","message":{"id":"msg_\(serial)","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":40}}}
    """
}

private func codexContextLine() -> String {
    """
    {"timestamp":"2026-08-14T02:34:00.000Z","ordinal":0,"type":"turn_context","payload":{"turn_id":"t0","model":"gpt-6.1-sol"}}
    """
}

private func codexLine(_ serial: Int) -> String {
    let totalInput = (serial + 1) * 120
    let totalCached = (serial + 1) * 20
    let totalOutput = (serial + 1) * 10
    return """
    {"timestamp":"2026-08-14T02:34:35.653Z","ordinal":\(serial + 1),"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(totalInput),"cached_input_tokens":\(totalCached),"cache_write_input_tokens":0,"output_tokens":\(totalOutput),"reasoning_output_tokens":0},"last_token_usage":{"input_tokens":120,"cached_input_tokens":20,"cache_write_input_tokens":0,"output_tokens":10,"reasoning_output_tokens":0}}}}
    """
}

private func grokLine(_ serial: Int) -> String {
    """
    {"timestamp":1784526657,"method":"_x.ai/session/update","params":{"sessionId":"s\(serial)","update":{"sessionUpdate":"turn_completed","usage":{"inputTokens":100,"outputTokens":10,"totalTokens":110,"cachedReadTokens":20}}}}
    """
}

private func kimiLine(_ serial: Int) -> String {
    """
    {"type":"usage.record","model":"kimi-code/k3","usage":{"inputOther":100,"output":10,"inputCacheRead":20},"usageScope":"turn","time":1786115071956}
    """
}

private struct Corpus: Sendable {
    let root: URL
    let sources: [AgenticUsageLoader.Source]
    let kimiFile: URL
    let recordCount: Int
    let byteCount: Int
    let bytesPerProvider: [String: Int]
}

private func makeCorpus() throws -> Corpus {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("agentic-baseline-bench-\(UUID().uuidString)", isDirectory: true)
    let files: [(AgenticProvider, String, [String])] = [
        (.claude, "history.jsonl", (0..<recordsPerProvider).map(claudeLine)),
        (.codex, "rollout.jsonl", [codexContextLine()] + (0..<recordsPerProvider).map(codexLine)),
        (.grok, "updates.jsonl", (0..<recordsPerProvider).map(grokLine)),
        (.kimi, "wire.jsonl", (0..<recordsPerProvider).map(kimiLine)),
    ]
    var sources: [AgenticUsageLoader.Source] = []
    var bytesPerProvider: [String: Int] = [:]
    var kimiFile = root
    for (provider, name, lines) in files {
        let dir = root.appendingPathComponent(provider.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        try data.write(to: url)
        sources.append(.init(provider: provider, rootDirectory: dir))
        bytesPerProvider[provider.rawValue] = data.count
        if provider == .kimi { kimiFile = url }
    }
    return Corpus(
        root: root,
        sources: sources,
        kimiFile: kimiFile,
        recordCount: recordsPerProvider * files.count,
        byteCount: bytesPerProvider.values.reduce(0, +),
        bytesPerProvider: bytesPerProvider
    )
}

@main
struct UsageBenchmarkMain {
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let label = args.first ?? "current"
        let iterations = args.count > 1 ? (Int(args[1]) ?? 5) : 5
        let outputPath = args.count > 2 ? args[2] : nil
        let sourceRoot = ProcessInfo.processInfo.environment["MADE_USAGE_BENCH_SOURCE_ROOT"] ?? "unknown"

        let corpus = try makeCorpus()
        defer { try? FileManager.default.removeItem(at: corpus.root) }

        #if USAGE_LOADER_INCREMENTAL
        let isIncremental = true
        #else
        let isIncremental = false
        #endif

        // Warm-up load
        _ = try await AgenticUsageLoader(sources: corpus.sources).load()

        // 1. Cold load
        var coldSamples: [Sample] = []
        for i in 1...iterations {
            let start = ProcessInfo.processInfo.systemUptime
            let cpuStart = processCPUMilliseconds()
            let result = try await AgenticUsageLoader(sources: corpus.sources).load()
            let cpuMs = max(0, processCPUMilliseconds() - cpuStart)
            let wallMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
            precondition(result.records.count == corpus.recordCount, "cold load count mismatch")
            #if USAGE_LOADER_INCREMENTAL
            let parsed: Int? = result.parsedByteCount
            #else
            let parsed: Int? = corpus.byteCount
            #endif
            coldSamples.append(Sample(
                iteration: i,
                elapsedMilliseconds: wallMs,
                cpuMilliseconds: cpuMs,
                parsedByteCount: parsed,
                recordCount: result.records.count,
                didCancel: nil
            ))
        }

        // 2. Unchanged refresh
        let refreshLoader = AgenticUsageLoader(sources: corpus.sources)
        _ = try await refreshLoader.load()
        var unchangedSamples: [Sample] = []
        for i in 1...iterations {
            let start = ProcessInfo.processInfo.systemUptime
            let cpuStart = processCPUMilliseconds()
            let result = try await refreshLoader.load()
            let cpuMs = max(0, processCPUMilliseconds() - cpuStart)
            let wallMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
            precondition(result.records.count == corpus.recordCount, "unchanged refresh count mismatch")
            #if USAGE_LOADER_INCREMENTAL
            precondition(!result.changed && result.parsedByteCount == 0, "expected unchanged refresh")
            let parsed: Int? = result.parsedByteCount
            #else
            let parsed: Int? = 0
            #endif
            unchangedSamples.append(Sample(
                iteration: i,
                elapsedMilliseconds: wallMs,
                cpuMilliseconds: cpuMs,
                parsedByteCount: parsed,
                recordCount: result.records.count,
                didCancel: nil
            ))
        }

        // 3. Small 1-record append
        let appendLoader = AgenticUsageLoader(sources: corpus.sources)
        _ = try await appendLoader.load()
        var appendSamples: [Sample] = []
        let kimiInitialBytes = corpus.bytesPerProvider["kimi"] ?? 0
        var cumulativeAppended = 0
        for i in 1...iterations {
            let appended = Data((kimiLine(recordsPerProvider + i - 1) + "\n").utf8)
            let handle = try FileHandle(forWritingTo: corpus.kimiFile)
            try handle.seekToEnd()
            try handle.write(contentsOf: appended)
            try handle.close()
            cumulativeAppended += appended.count

            let start = ProcessInfo.processInfo.systemUptime
            let cpuStart = processCPUMilliseconds()
            let result = try await appendLoader.load()
            let cpuMs = max(0, processCPUMilliseconds() - cpuStart)
            let wallMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
            precondition(result.records.count == corpus.recordCount + i, "append count mismatch")
            #if USAGE_LOADER_INCREMENTAL
            precondition(result.parsedByteCount == appended.count, "expected incremental append bytes")
            let parsed: Int? = result.parsedByteCount
            #else
            let parsed: Int? = kimiInitialBytes + cumulativeAppended
            #endif
            appendSamples.append(Sample(
                iteration: i,
                elapsedMilliseconds: wallMs,
                cpuMilliseconds: cpuMs,
                parsedByteCount: parsed,
                recordCount: result.records.count,
                didCancel: nil
            ))
        }

        // Reset Kimi file to original corpus size before cancellation workload.
        let resetLines = (0..<recordsPerProvider).map(kimiLine).joined(separator: "\n") + "\n"
        try Data(resetLines.utf8).write(to: corpus.kimiFile)

        // 4. Cooperative cancellation
        var cancelSamples: [Sample] = []
        for i in 1...iterations {
            let cancelLoader = AgenticUsageLoader(sources: corpus.sources)
            let gate = Gate()
            let task = Task {
                try await cancelLoader.load { scanned, _ in
                    if scanned == 0 { gate.signal() }
                }
            }
            await gate.wait()
            let start = ProcessInfo.processInfo.systemUptime
            let cpuStart = processCPUMilliseconds()
            task.cancel()
            let didCancel: Bool
            do {
                _ = try await task.value
                didCancel = false
            } catch is CancellationError {
                didCancel = true
            }
            let cpuMs = max(0, processCPUMilliseconds() - cpuStart)
            let wallMs = (ProcessInfo.processInfo.systemUptime - start) * 1_000
            let recovered = try await cancelLoader.load()
            precondition(recovered.records.count == corpus.recordCount, "recovery count mismatch")
            cancelSamples.append(Sample(
                iteration: i,
                elapsedMilliseconds: wallMs,
                cpuMilliseconds: cpuMs,
                parsedByteCount: nil,
                recordCount: recovered.records.count,
                didCancel: didCancel
            ))
        }

        let summaries = [
            summarize("cold-load", samples: coldSamples),
            summarize("unchanged-refresh", samples: unchangedSamples),
            summarize("small-append", samples: appendSamples),
            summarize("cancellation", samples: cancelSamples),
        ]

        print("AgenticUsageLoader benchmark — \(label) (incremental=\(isIncremental), records=\(corpus.recordCount), bytes=\(corpus.byteCount))")
        for s in summaries {
            let parsed = s.samples.first?.parsedByteCount.map { "parsed=\($0) B" } ?? "cancelled=\(s.samples.filter { $0.didCancel == true }.count)/\(s.samples.count)"
            print(String(
                format: "  %-18s wall median %8.3f ms (p95 %8.3f)  cpu median %8.3f ms (p95 %8.3f)  %@",
                (s.workload as NSString).utf8String!,
                s.medianWallMs, s.p95WallMs, s.medianCpuMs, s.p95CpuMs, parsed
            ))
        }

        if let outputPath {
            let report = Report(
                label: label,
                sourceRoot: sourceRoot,
                incrementalAPI: isIncremental,
                recordsPerProvider: recordsPerProvider,
                recordCount: corpus.recordCount,
                corpusByteCount: corpus.byteCount,
                bytesPerProvider: corpus.bytesPerProvider,
                workloads: summaries
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            let url = URL(fileURLWithPath: outputPath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
    }
}
