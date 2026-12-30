import Foundation

@main
enum CoreBenchmarkCLI {
    static func main() async {
        do {
            let args = CommandLine.arguments
            var suiteArg = "all"
            var outputPath: String?
            var repoRoot = FileManager.default.currentDirectoryPath

            var index = 1
            while index < args.count {
                switch args[index] {
                case "--suite":
                    index += 1
                    if index < args.count { suiteArg = args[index] }
                case "--output":
                    index += 1
                    if index < args.count { outputPath = args[index] }
                case "--repo-root":
                    index += 1
                    if index < args.count { repoRoot = args[index] }
                default:
                    break
                }
                index += 1
            }

            let requested: [String] = suiteArg == "all"
                ? ["packets", "protocols", "files", "transport"]
                : suiteArg.split(separator: ",").map(String.init)

            let recorder = MetricRecorder()
            for suite in requested {
                switch suite {
                case "packets":
                    try PacketBenchmarks.run(into: recorder)
                case "protocols":
                    try ProtocolBenchmarks.run(into: recorder)
                case "files":
                    try await FileBenchmarks.run(into: recorder, repoRoot: repoRoot)
                case "transport":
                    try await TransportBenchmarks.run(into: recorder)
                default:
                    fputs("Unknown CoreBenchmark suite: \(suite)\n", stderr)
                    exit(2)
                }
            }

            let report = CoreBenchmarkReport(
                version: 1,
                suites: requested,
                allocationTrackingAvailable: AllocationTracker.isAvailable,
                metrics: recorder.metrics
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            if let outputPath {
                let url = URL(fileURLWithPath: outputPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: url, options: .atomic)
            } else {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            }
        } catch {
            fputs("CoreBenchmark failed: \(error)\n", stderr)
            exit(1)
        }
    }
}
