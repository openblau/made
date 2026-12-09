import Foundation

enum FileBenchmarks {
    static func run(into recorder: MetricRecorder, repoRoot: String) async throws {
        try measureFileIndexing(into: recorder, repoRoot: repoRoot)
        measureFuzzySearch(into: recorder)
        try measureFileLoadAndSave(into: recorder)
        await measureAgentOutputRedaction(into: recorder)
        try measureACPAndTranscript(into: recorder)
        try measureDockerHTTPParser(into: recorder)
        try measureAirPlayVideoParser(into: recorder)
        try measureAndroidAnnexB(into: recorder)
        try await measureAgenticUsageLoader(into: recorder)
        measureNotesAuxScanners(into: recorder)
        try await measureLocalServerScanner(into: recorder)
        await measureTerminalRuntimeCache(into: recorder)
        await measureGitAndProcess(into: recorder, repoRoot: repoRoot)
    }

    // MARK: - File & Directory Indexing

    private static func measureFileIndexing(into recorder: MetricRecorder, repoRoot: String) throws {
        // Synthetic 2,000-file non-git tree (exercises FileFinder.walkFilesystem)
        let synthRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("made-bench-tree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: synthRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: synthRoot) }

        let modules = ["Core", "UI", "Network", "Storage", "Crypto", "Browser", "Terminal", "Audio", "Video", "Tests"]
        for modIndex in 0..<modules.count {
            for subIndex in 0..<20 {
                let dir = synthRoot
                    .appendingPathComponent("Sources/\(modules[modIndex])/Feature\(subIndex)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for fileIndex in 0..<10 {
                    let url = dir.appendingPathComponent("Component\(fileIndex).swift")
                    FileManager.default.createFile(atPath: url.path, contents: Data("struct C {}\n".utf8))
                }
            }
        }

        var indexedSynthCount = 0
        let synthStats = measureSync(warmup: 1, samples: 5, opsPerSample: 1, trackAllocations: false) {
            let indexed = FileFinder.buildIndex(root: synthRoot.path)
            indexedSynthCount = indexed.count
            blackHole(indexed)
        }
        recorder.record(
            "files.file_finder.walk_2k_ms",
            value: synthStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "File Indexing",
            description: "FileFinder.buildIndex filesystem walk over 2,000 synthetic files",
            details: synthStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "file_count": .int(indexedSynthCount),
                    "files_per_sec": .double(roundMetric(
                        synthStats.p50Ms > 0 ? Double(indexedSynthCount) / (synthStats.p50Ms / 1_000.0) : 0
                    )),
                ]
            )
        )

        var repoFileCount = 0
        let repoStats = measureSync(warmup: 1, samples: 7, opsPerSample: 1, trackAllocations: false) {
            let indexed = FileFinder.buildIndex(root: repoRoot)
            repoFileCount = indexed.count
            blackHole(indexed)
        }
        recorder.record(
            "files.file_finder.git_repo_index_ms",
            value: repoStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "File Indexing",
            description: "FileFinder.buildIndex (git ls-files) on the live made repository",
            details: repoStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "file_count": .int(repoFileCount),
                    "files_per_sec": .double(roundMetric(
                        repoStats.p50Ms > 0 ? Double(repoFileCount) / (repoStats.p50Ms / 1_000.0) : 0
                    )),
                ]
            )
        )

        var repoDirCount = 0
        let dirStats = measureSync(warmup: 1, samples: 5, opsPerSample: 1, trackAllocations: false) {
            let dirs = DirectoryFinder.buildIndex(root: repoRoot)
            repoDirCount = dirs.count
            blackHole(dirs)
        }
        recorder.record(
            "files.directory_finder.repo_walk_ms",
            value: dirStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "File Indexing",
            description: "DirectoryFinder.buildIndex pruned walk over the live made repository",
            details: dirStats.details(
                unitScaleNs: 1_000_000.0,
                extra: ["directory_count": .int(repoDirCount)]
            )
        )
    }

    // MARK: - Fuzzy Matching & FileFinder Filtering

    private static func makeSyntheticFileSpecs(count: Int) -> [(path: String, relativePath: String, name: String)] {
        let prefixes = [
            "apple/Sources/Pilot/AgentChat",
            "apple/Sources/Pilot/Browser",
            "apple/Sources/Pilot/Device/PhoneControl",
            "apple/Sources/Pilot/Docker",
            "apple/Sources/Pilot/Mockups",
            "apple/Sources/Shared/SecureChannel",
            "apple/Sources/Walkie/SecureMessaging",
            "apple/Sources/Copilot/Copilot",
            "apple/Sources/Drone/JobEngine",
            "workers/web/src/components",
            "workers/rendezvous/src",
            "docs/benchmarks",
        ]
        let stems = [
            "FileFinder", "EditorDocumentSession", "FuzzyMatcher", "WorkspaceStore",
            "FrameLinkSecurity", "PeerSyncService", "NoiseIKHandshake", "NotesEditorTextView",
            "AgentTranscript", "ChromiumBrowserView", "DroneWorkerService", "DashboardSnapshot",
        ]
        let exts = ["swift", "ts", "mjs", "astro", "md", "json"]
        var specs: [(path: String, relativePath: String, name: String)] = []
        specs.reserveCapacity(count)
        for index in 0..<count {
            let prefix = prefixes[index % prefixes.count]
            let stem = stems[(index / prefixes.count) % stems.count]
            let ext = exts[(index / (prefixes.count * stems.count)) % exts.count]
            let name = "\(stem)\(index).\(ext)"
            let rel = "\(prefix)/sub\(index % 37)/\(name)"
            specs.append((path: "/repo/\(rel)", relativePath: rel, name: name))
        }
        return specs
    }

    private static func measureFuzzySearch(into recorder: MetricRecorder) {
        let specs200k = makeSyntheticFileSpecs(count: 200_000)
        var items200k: [FileItem] = []
        let buildStats = measureSync(warmup: 1, samples: 5, opsPerSample: 1) {
            var built: [FileItem] = []
            built.reserveCapacity(specs200k.count)
            for spec in specs200k {
                built.append(FileItem(path: spec.path, relativePath: spec.relativePath, name: spec.name))
            }
            items200k = built
            blackHole(built)
        }
        recorder.record(
            "files.file_finder.build_200k_items_ms",
            value: buildStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "File Indexing",
            description: "Constructing 200,000 FileItem instances (NSString path helpers + case folding)",
            details: buildStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "item_count": .int(items200k.count),
                    "items_per_sec": .double(roundMetric(
                        buildStats.p50Ms > 0 ? Double(items200k.count) / (buildStats.p50Ms / 1_000.0) : 0
                    )),
                ]
            )
        )

        let items50k = Array(items200k.prefix(50_000))
        let items10k = Array(items200k.prefix(10_000))

        let scenarios: [(String, [FileItem], String, String, Int)] = [
            ("10k_multi_term", items10k, "pilot editor doc", "FileFinder.filter multi-term query over 10k files", 11),
            ("50k_multi_char", items50k, "fndsw", "FileFinder.filter fuzzy query 'fndsw' over 50k files", 9),
            ("200k_empty_alpha", items200k, "", "FileFinder.filter empty query (top-300 alphabetical) at 200k ceiling", 7),
            ("200k_single_char", items200k, "s", "FileFinder.filter broad 1-char query 's' at 200k ceiling", 5),
            ("200k_multi_char", items200k, "fndsw", "FileFinder.filter fuzzy query 'fndsw' at 200k ceiling", 7),
            ("200k_multi_term", items200k, "pilot editor doc", "FileFinder.filter multi-term query at 200k ceiling", 7),
            ("200k_no_match", items200k, "zzzqqqxxx", "FileFinder.filter fast-reject query 'zzzqqqxxx' over 200k files", 5),
            ("200k_camelcase", items200k, "FFinder", "FileFinder.filter camelCase query 'FFinder' over 200k files", 5),
            ("200k_path_sep", items200k, "pilot/agentchat/red", "FileFinder.filter path-separated query 'pilot/agentchat/red' over 200k files", 5),
        ]

        for (label, items, query, desc, samples) in scenarios {
            var matchCount = 0
            let stats = measureSync(warmup: 1, samples: samples, opsPerSample: 1) {
                let matches = FileFinder.filter(items: items, query: query)
                matchCount = matches.count
                blackHole(matches)
            }
            recorder.record(
                "files.fuzzy_search.\(label)_ms",
                value: stats.p50Ms,
                unit: "ms",
                direction: .lowerIsBetter,
                suite: "files",
                category: "Fuzzy File Search",
                description: desc,
                details: stats.details(
                    unitScaleNs: 1_000_000.0,
                    extra: [
                        "corpus_files": .int(items.count),
                        "returned_matches": .int(matchCount),
                    ]
                )
            )
        }

        let incrementalQueries = ["f", "fi", "fil", "file"]
        var incrementalTotalMatches = 0
        let incrementalStats = measureSync(warmup: 1, samples: 5, opsPerSample: 1) {
            var total = 0
            for query in incrementalQueries {
                let matches = FileFinder.filter(items: items200k, query: query)
                total += matches.count
                blackHole(matches)
            }
            incrementalTotalMatches = total
        }
        recorder.record(
            "files.fuzzy_search.200k_incremental_typing_ms",
            value: incrementalStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Fuzzy File Search",
            description: "FileFinder.filter sequential incremental typing ('f' -> 'fi' -> 'fil' -> 'file') over 200k files",
            details: incrementalStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "corpus_files": .int(items200k.count),
                    "keystrokes": .int(incrementalQueries.count),
                    "total_returned_matches": .int(incrementalTotalMatches),
                ]
            )
        )
    }

    // MARK: - File Read, Binary Sniff, Decode & Atomic Write (EditorDocumentIO Semantics)

    private static func looksBinary(_ data: Data) -> Bool {
        let sample = data.prefix(8_192)
        guard !sample.isEmpty else { return false }
        var controlCount = 0
        for byte in sample {
            if byte == 0x00 { return true }
            if byte < 0x09 || byte == 0x0B || byte == 0x0C || (byte >= 0x0E && byte <= 0x1F) {
                controlCount += 1
            }
        }
        return controlCount * 10 > sample.count * 3
    }

    private static func decodeText(_ data: Data) -> (String, String.Encoding) {
        if let utf8 = String(data: data, encoding: .utf8) {
            return (utf8, .utf8)
        }
        return (String(data: data, encoding: .isoLatin1) ?? "", .isoLatin1)
    }

    private static func measureFileLoadAndSave(into recorder: MetricRecorder) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("made-bench-fileio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let line = "    let payload = try PacketCodec.seal(type: .reliableControl, counter: seq, plaintext: body)\n"
        let lineBytes = Data(line.utf8)

        for (label, targetBytes, samples) in [
            ("1kb", 1_024, 25),
            ("100kb", 102_400, 15),
            ("1mb", 1_048_576, 11),
            ("10mb", 10_000_000, 7),
        ] {
            var content = Data()
            content.reserveCapacity(targetBytes + lineBytes.count)
            while content.count < targetBytes {
                content.append(lineBytes)
            }
            content = content.prefix(targetBytes)
            let url = dir.appendingPathComponent("fixture-\(label).swift")
            try content.write(to: url, options: .atomic)

            let readStats = try measureSync(warmup: 2, samples: samples, opsPerSample: 1) {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let raw = try handle.read(upToCount: 10_000_001) ?? Data()
                guard !looksBinary(raw) else { preconditionFailure("unexpected binary") }
                let (decoded, _) = decodeText(raw)
                if decoded.isEmpty { preconditionFailure("empty decode") }
                blackHole(decoded)
            }
            recorder.record(
                "files.editor_io.load_utf8_\(label)_ms",
                value: readStats.p50Ms,
                unit: "ms",
                direction: .lowerIsBetter,
                suite: "files",
                category: "File Loading & I/O",
                description: "Bounded read + 8 KiB binary sniff + UTF-8 decode for \(label) source file",
                details: readStats.details(
                    unitScaleNs: 1_000_000.0,
                    extra: [
                        "bytes": .int(content.count),
                        "throughput_mb_s": .double(roundMetric(readStats.throughputMBPerSec(bytesPerOp: content.count))),
                    ]
                )
            )

            if targetBytes == 1_048_576 || targetBytes == 10_000_000 {
                let text = String(decoding: content, as: UTF8.self)
                let writeURL = dir.appendingPathComponent("write-\(label).swift")
                let writeStats = try measureSync(warmup: 1, samples: 7, opsPerSample: 1, trackAllocations: false) {
                    let encoded = Data(text.utf8)
                    try encoded.write(to: writeURL, options: .atomic)
                    blackHole(encoded)
                }
                recorder.record(
                    "files.editor_io.atomic_write_\(label)_ms",
                    value: writeStats.p50Ms,
                    unit: "ms",
                    direction: .lowerIsBetter,
                    suite: "files",
                    category: "File Loading & I/O",
                    description: "UTF-8 encode + atomic write for \(label) source file",
                    details: writeStats.details(
                        unitScaleNs: 1_000_000.0,
                        extra: [
                            "bytes": .int(content.count),
                            "throughput_mb_s": .double(roundMetric(writeStats.throughputMBPerSec(bytesPerOp: content.count))),
                        ]
                    )
                )
            }
        }

        // Latin-1 fallback decode (1 MB)
        var latin1 = Data(repeating: 0x41, count: 1_048_576)
        latin1[500] = 0xE9 // invalid UTF-8 byte -> triggers ISO-Latin-1 fallback
        let latinStats = measureSync(warmup: 2, samples: 11, opsPerSample: 1) {
            let (decoded, enc) = decodeText(latin1)
            if enc != .isoLatin1 || decoded.isEmpty { preconditionFailure("unexpected encoding") }
            blackHole(decoded)
        }
        recorder.record(
            "files.editor_io.decode_latin1_fallback_1mb_ms",
            value: latinStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "File Loading & I/O",
            description: "UTF-8 fail + ISO-Latin-1 fallback decode for 1 MiB file",
            details: latinStats.details(
                unitScaleNs: 1_000_000.0,
                extra: ["throughput_mb_s": .double(roundMetric(latinStats.throughputMBPerSec(bytesPerOp: latin1.count)))]
            )
        )
    }

    // MARK: - AgentOutputRedaction

    @MainActor
    private static func runAgentRedactionCacheChurn() -> (stats: TimingStats, finalCount: Int) {
        let keys = (0..<1_000).map { "root/tool-\($0)" }
        let sample = AgentRedaction(text: "clean output line", redacted: false, truncatedLines: 0)
        var finalCount = 0
        let stats = measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            let cache = AgentRedactionCache()
            for key in keys {
                let value = cache.redaction(key: key, revision: 1, variant: "output:200") { sample }
                blackHole(value)
            }
            finalCount = cache.count
            blackHole(cache)
        }
        return (stats, finalCount)
    }

    private static func measureAgentOutputRedaction(into recorder: MetricRecorder) async {
        let cleanLine = "2026-12-08T12:00:00Z INFO Build step compiled 42 Swift units cleanly in 1.24s without warnings.\n"
        let cleanUTF8Line = "2026-12-08T12:00:00Z ✓ Build step ─ compiled 42 units • zero warnings → 🚀 ready in 1.24s\n"
        let falsePositiveLine = "2026-12-08T12:00:00Z INFO tests passed at https://example.com/builds/42 (primary key index rebuilt, status=ok, --format json)\n"
        let secretLine = "export OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH && curl -H \"Authorization: Bearer ghp_1234567890abcdefghijklmnopqrstuvwxyz\"\n"

        func buildText(targetBytes: Int, line: String, secretEvery: Int = 0) -> String {
            var out = ""
            out.reserveCapacity(targetBytes + 256)
            var idx = 0
            while out.utf8.count < targetBytes {
                out.append(secretEvery > 0 && idx.isMultiple(of: secretEvery) ? secretLine : line)
                idx += 1
            }
            return out
        }

        let clean64k = buildText(targetBytes: 65_536, line: cleanLine)
        let cleanUTF864k = buildText(targetBytes: 65_536, line: cleanUTF8Line)
        let falsePositive64k = buildText(targetBytes: 65_536, line: falsePositiveLine)
        let secret64k = buildText(targetBytes: 65_536, line: cleanLine, secretEvery: 4)
        let secret512k = buildText(targetBytes: 524_288, line: cleanLine, secretEvery: 8)

        if redactOutput(cleanUTF864k, maximumLines: nil).redacted {
            preconditionFailure("expected clean UTF-8 fixture to have zero redactions")
        }
        if redactOutput(falsePositive64k, maximumLines: nil).redacted {
            preconditionFailure("expected false-positive hints fixture to have zero redactions")
        }

        let cleanStats = measureSync(warmup: 2, samples: 15, opsPerSample: 5) {
            blackHole(redactOutput(clean64k, maximumLines: nil))
        }
        let cleanUTF8Stats = measureSync(warmup: 1, samples: 9, opsPerSample: 1) {
            blackHole(redactOutput(cleanUTF864k, maximumLines: nil))
        }
        let falsePositiveStats = measureSync(warmup: 1, samples: 9, opsPerSample: 1) {
            blackHole(redactOutput(falsePositive64k, maximumLines: nil))
        }
        let secret64Stats = measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            blackHole(redactOutput(secret64k, maximumLines: nil))
        }
        let secret512Stats = measureSync(warmup: 1, samples: 9, opsPerSample: 1) {
            blackHole(redactOutput(secret512k, maximumLines: nil))
        }
        let proseStats = measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            blackHole(redactProse(secret64k))
        }

        // 500-field nested JSONValue tree (25 nested objects x 20 leaf fields = 500 fields)
        var sections: [String: JSONValue] = [:]
        sections.reserveCapacity(25)
        for group in 0..<25 {
            var fields: [String: JSONValue] = [:]
            fields.reserveCapacity(20)
            for field in 0..<18 {
                switch field % 6 {
                case 0:
                    fields["status_\(field)"] = .string("✓ compiled module \(group)-\(field)")
                case 1:
                    fields["endpoint_\(field)"] = .string("https://example.com/api/v1/service-\(group)/\(field)")
                case 2:
                    fields["count_\(field)"] = .number(Double(group * 100 + field))
                case 3:
                    fields["enabled_\(field)"] = .bool(field.isMultiple(of: 2))
                case 4:
                    fields["command_\(field)"] = .array([
                        .string("curl"),
                        .string("--format"),
                        .string("json"),
                        .string("--token"),
                        .string("ghp_1234567890abcdefghijklmnopqrstuvwxyz"),
                    ])
                default:
                    fields["note_\(field)"] = .string("tests passed for primary key index \(group)")
                }
            }
            fields["api_key"] = .string("sk-proj-abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH")
            fields["db_password"] = .string("super-secret-password-\(group)")
            sections["service_\(group)"] = .object(fields)
        }
        let jsonTree500: JSONValue = .object(sections)
        let jsonStats = measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            let redacted = redactJSON(jsonTree500)
            if !redacted.redacted { preconditionFailure("expected JSON redactions") }
            blackHole(redacted)
        }

        // 1,000 inline lines (clean, UTF-8, multiline/control, bidi, and ~10% secret lines)
        let inlineLines: [String] = (0..<1_000).map { idx in
            switch idx % 10 {
            case 0:
                return "curl -H \"Authorization: Bearer ghp_1234567890abcdefghijklmnopqrstuvwxyz\" https://example.com/\(idx)"
            case 1:
                return "  ✓ Step \(idx) — compiled\t42 files\nwith zero warnings  "
            case 2:
                return "Run build\u{202E} override check for workspace-\(idx)\r\nnext line"
            default:
                return "Read apple/Sources/Pilot/AgentChat/File\(idx).swift (lines 1..200)"
            }
        }
        let inlineStats = measureSync(warmup: 1, samples: 9, opsPerSample: 1) {
            var totalBytes = 0
            for line in inlineLines {
                let redacted = redactInline(line)
                totalBytes &+= redacted.utf8.count
                blackHole(redacted)
            }
            blackHole(totalBytes)
        }

        let (cacheStats, cacheFinalCount) = await runAgentRedactionCacheChurn()

        recorder.record(
            "files.redaction.output_clean_64kb_ms",
            value: cleanStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Agent Redaction",
            description: "redactOutput fast-path on 64 KiB clean log (zero secrets)",
            details: cleanStats.details(
                unitScaleNs: 1_000_000.0,
                extra: ["throughput_mb_s": .double(roundMetric(cleanStats.throughputMBPerSec(bytesPerOp: clean64k.utf8.count)))]
            )
        )
        recorder.record(
            "files.redaction.output_clean_utf8_64kb_ms",
            value: cleanUTF8Stats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Agent Redaction",
            description: "redactOutput on 64 KiB clean UTF-8 CLI output (✓ • ─ → 🚀, exposes ASCII bailout)",
            details: cleanUTF8Stats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "bytes": .int(cleanUTF864k.utf8.count),
                    "throughput_mb_s": .double(roundMetric(cleanUTF8Stats.throughputMBPerSec(bytesPerOp: cleanUTF864k.utf8.count))),
                ]
            )
        )
        recorder.record(
            "files.redaction.output_false_positive_hints_64kb_ms",
            value: falsePositiveStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Agent Redaction",
            description: "redactOutput on 64 KiB clean log with benign hint words ('tests passed', 'https://example.com', 'primary key')",
            details: falsePositiveStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "bytes": .int(falsePositive64k.utf8.count),
                    "throughput_mb_s": .double(roundMetric(falsePositiveStats.throughputMBPerSec(bytesPerOp: falsePositive64k.utf8.count))),
                ]
            )
        )
        recorder.record(
            "files.redaction.output_secrets_64kb_ms",
            value: secret64Stats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Agent Redaction",
            description: "redactOutput on 64 KiB dense-secret output",
            details: secret64Stats.details(
                unitScaleNs: 1_000_000.0,
                extra: ["throughput_mb_s": .double(roundMetric(secret64Stats.throughputMBPerSec(bytesPerOp: secret64k.utf8.count)))]
            )
        )
        recorder.record(
            "files.redaction.output_secrets_512kb_ms",
            value: secret512Stats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Agent Redaction",
            description: "redactOutput on 512 KiB secret-bearing output",
            details: secret512Stats.details(
                unitScaleNs: 1_000_000.0,
                extra: ["throughput_mb_s": .double(roundMetric(secret512Stats.throughputMBPerSec(bytesPerOp: secret512k.utf8.count)))]
            )
        )
        recorder.record(
            "files.redaction.prose_secrets_64kb_ms",
            value: proseStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Agent Redaction",
            description: "redactProse on 64 KiB secret-bearing assistant response",
            details: proseStats.details(
                unitScaleNs: 1_000_000.0,
                extra: ["throughput_mb_s": .double(roundMetric(proseStats.throughputMBPerSec(bytesPerOp: secret64k.utf8.count)))]
            )
        )
        recorder.record(
            "files.redaction.redact_json_500_fields_ms",
            value: jsonStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Agent Redaction",
            description: "redactJSON across a 500-field nested JSONValue tree with secret keys and CLI flag arrays",
            details: jsonStats.details(unitScaleNs: 1_000_000.0, extra: ["fields": .int(500)])
        )
        recorder.record(
            "files.redaction.redact_inline_1000_ms",
            value: inlineStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Agent Redaction",
            description: "redactInline across 1,000 mixed label/tooltip/secret lines",
            details: inlineStats.details(unitScaleNs: 1_000_000.0, extra: ["lines": .int(inlineLines.count)])
        )
        recorder.record(
            "files.redaction.cache_churn_1000_ms",
            value: cacheStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Agent Redaction",
            description: "AgentRedactionCache inserting 1,000 distinct entries past 256-entry capacity (exposes O(N^2) eviction)",
            details: cacheStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "insertions": .int(1_000),
                    "retained_entries": .int(cacheFinalCount),
                ]
            )
        )
    }

    // MARK: - ACP Line Framing, AgentTranscript & AgentTimeline

    private static func measureACPAndTranscript(into recorder: MetricRecorder) throws {
        let singleLine = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"bench","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Streamed assistant token chunk with code and reasoning details.\n"}}}}"# + "\n"
        var ndjson = Data()
        ndjson.reserveCapacity(singleLine.utf8.count * 1_000)
        for _ in 0..<1_000 {
            ndjson.append(contentsOf: singleLine.utf8)
        }
        let chunks = stride(from: 0, to: ndjson.count, by: 4_096).map {
            ndjson.subdata(in: $0..<min($0 + 4_096, ndjson.count))
        }

        let framerStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            var framer = ACPLineFramer(maxLineBytes: 16 * 1_024 * 1_024)
            var count = 0
            for chunk in chunks {
                let lines = try framer.append(chunk)
                count += lines.count
                blackHole(lines)
            }
            if count != 1_000 { preconditionFailure("expected 1000 lines") }
        }
        recorder.record(
            "files.acp.framer_1000_lines_ms",
            value: framerStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "AgentChat Pipeline",
            description: "ACPLineFramer framing 1,000 JSON-RPC lines from 4 KiB stdio chunks",
            details: framerStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "bytes": .int(ndjson.count),
                    "throughput_mb_s": .double(roundMetric(framerStats.throughputMBPerSec(bytesPerOp: ndjson.count))),
                ]
            )
        )

        // Decode 1,000 framed JSON-RPC session/update lines through JSONValue.parse + ACP.parseSessionUpdate
        var framedNotificationLines: [Data] = []
        framedNotificationLines.reserveCapacity(1_000)
        var notificationBytes = 0
        for idx in 0..<1_000 {
            let jsonLine: String
            switch idx % 20 {
            case 0, 1:
                jsonLine = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"bench","update":{"sessionUpdate":"tool_call","toolCallId":"tc-\#(idx)","title":"Read FileFinder.swift","kind":"read","status":"in_progress","locations":[{"path":"apple/Sources/Pilot/FileFinder.swift","line":\#(idx + 1)}],"rawInput":{"file_path":"apple/Sources/Pilot/FileFinder.swift","limit":200}}}}"#
            case 2, 3:
                jsonLine = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"bench","update":{"sessionUpdate":"tool_call_update","toolCallId":"tc-\#(idx - 2)","status":"completed","content":[{"type":"content","content":{"type":"text","text":"struct FileItem { let path: String }"}}],"rawOutput":{"exit_code":0,"lines":142}}}}"#
            case 4:
                jsonLine = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"bench","update":{"sessionUpdate":"usage_update","used":\#(40_000 + idx * 10),"size":200000,"cost":{"amount":0.145,"currency":"USD"}}}}"#
            case 5, 6, 7, 8:
                jsonLine = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"bench","update":{"sessionUpdate":"agent_thought_chunk","messageId":"thought-\#(idx / 20)","content":{"type":"text","text":"Evaluating lock contention and allocation profiles across parser stages."}}}}"#
            default:
                jsonLine = #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"bench","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Streamed assistant token chunk #\#(idx) with code and reasoning details.\n"}}}}"#
            }
            let data = Data(jsonLine.utf8)
            notificationBytes += data.count
            framedNotificationLines.append(data)
        }
        let decodeNotificationsStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            var decodedCount = 0
            for line in framedNotificationLines {
                let message = try JSONValue.parse(line)
                guard message["method"]?.stringValue == ACP.Method.update,
                      let params = message["params"],
                      let notification = ACP.parseSessionUpdate(params) else {
                    preconditionFailure("failed to parse ACP notification")
                }
                decodedCount += 1
                blackHole(notification)
            }
            if decodedCount != 1_000 { preconditionFailure("expected 1000 decoded notifications") }
        }
        recorder.record(
            "files.acp.decode_1000_notifications_ms",
            value: decodeNotificationsStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "AgentChat Pipeline",
            description: "JSONValue.parse + ACP.parseSessionUpdate decoding 1,000 framed JSON-RPC notifications",
            details: decodeNotificationsStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "lines": .int(framedNotificationLines.count),
                    "bytes": .int(notificationBytes),
                    "throughput_mb_s": .double(roundMetric(decodeNotificationsStats.throughputMBPerSec(bytesPerOp: notificationBytes))),
                ]
            )
        )

        // AgentTranscript ingest 1,000 alternating user/agent turns + 1,000 streamed chunks + AgentTimeline.project
        let notifications: [ACPSessionNotification] = (0..<500).flatMap { idx -> [ACPSessionNotification] in
            [
                ACPSessionNotification(sessionID: "root", update: .userMessage("Review module #\(idx)")),
                ACPSessionNotification(sessionID: "root", update: .agentMessage("Analyzed module #\(idx) and found two latency improvements.")),
            ]
        }
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        var builtTranscript = AgentTranscript()
        let ingestStats = measureSync(warmup: 1, samples: 9, opsPerSample: 1) {
            var transcript = AgentTranscript()
            for note in notifications {
                blackHole(transcript.apply(note, rootSessionID: "root", now: now))
            }
            for _ in 0..<500 {
                blackHole(transcript.apply(
                    ACPSessionNotification(sessionID: "root", update: .agentMessage("Additional streamed chunk text. ")),
                    rootSessionID: "root",
                    now: now
                ))
            }
            blackHole(transcript.finishTurn(stopReason: "end_turn", now: now))
            builtTranscript = transcript
            blackHole(transcript)
        }
        let itemCount = builtTranscript.items.count
        let projectStats = measureSync(warmup: 2, samples: 15, opsPerSample: 5) {
            blackHole(AgentTimeline.project(builtTranscript, isTurnRunning: false, acknowledgedSettles: [], now: now))
        }
        recorder.record(
            "files.agent_chat.transcript_1500_updates_ms",
            value: ingestStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "AgentChat Pipeline",
            description: "AgentTranscript ingesting 1,000 turn messages + 500 streamed chunks",
            details: ingestStats.details(unitScaleNs: 1_000_000.0, extra: ["item_count": .int(itemCount)])
        )
        recorder.record(
            "files.agent_chat.timeline_project_1000_items_ms",
            value: projectStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "AgentChat Pipeline",
            description: "AgentTimeline.project folding 1,000+ item transcript into rows",
            details: projectStats.details(unitScaleNs: 1_000_000.0, extra: ["item_count": .int(itemCount)])
        )
    }

    // MARK: - Docker HTTP/1.1 Chunked Parser

    private static func measureDockerHTTPParser(into recorder: MetricRecorder) throws {
        var jsonBody = "["
        for idx in 0..<500 {
            if idx > 0 { jsonBody.append(",") }
            jsonBody.append("""
            {"Id":"\(String(repeating: "a", count: 56))\(String(format: "%08x", idx))","Names":["/service-\(idx)"],"Image":"ghcr.io/openblau/worker:latest","State":"running","Status":"Up 4 hours","Ports":[{"PrivatePort":8080,"PublicPort":\(10_000 + idx),"Type":"tcp"}]}
            """)
        }
        jsonBody.append("]")
        let bodyData = Data(jsonBody.utf8)

        var wire = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        for offset in stride(from: 0, to: bodyData.count, by: 4_096) {
            let slice = bodyData[offset..<min(offset + 4_096, bodyData.count)]
            wire.append(contentsOf: "\(String(slice.count, radix: 16))\r\n".utf8)
            wire.append(slice)
            wire.append(contentsOf: "\r\n".utf8)
        }
        wire.append(contentsOf: "0\r\n\r\n".utf8)

        let reads = stride(from: 0, to: wire.count, by: 8_192).map {
            wire.subdata(in: $0..<min($0 + 8_192, wire.count))
        }
        let stats = try measureSync(warmup: 2, samples: 15, opsPerSample: 5) {
            var parser = DockerHTTPResponseParser()
            var decoded = Data()
            decoded.reserveCapacity(bodyData.count)
            for read in reads {
                decoded.append(try parser.consume(read))
            }
            if !parser.isBodyComplete || decoded.count != bodyData.count {
                preconditionFailure("incomplete docker response")
            }
            blackHole(decoded)
        }
        recorder.record(
            "files.docker.http_chunked_500_containers_ms",
            value: stats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Docker Engine Parser",
            description: "DockerHTTPResponseParser parsing 500-container chunked HTTP/1.1 response",
            details: stats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "body_bytes": .int(bodyData.count),
                    "throughput_mb_s": .double(roundMetric(stats.throughputMBPerSec(bytesPerOp: bodyData.count))),
                ]
            )
        )

        var decodeJSON = "["
        decodeJSON.reserveCapacity(262_144)
        let states = ["running", "running", "running", "exited", "paused"]
        for idx in 0..<500 {
            if idx > 0 { decodeJSON.append(",") }
            let state = states[idx % states.count]
            decodeJSON.append("""
            {"Id":"\(String(repeating: "a", count: 56))\(String(format: "%08x", idx))","Names":["/service-\(idx)"],"Image":"ghcr.io/openblau/worker:latest","Command":"/bin/sh -c 'node dist/server.js --port 8080'","Created":1765000000,"State":"\(state)","Status":"Up 4 hours","Ports":[{"PrivatePort":8080,"PublicPort":\(10_000 + idx),"Type":"tcp"},{"PrivatePort":8080,"PublicPort":\(10_000 + idx),"Type":"tcp"},{"PrivatePort":9090,"Type":"tcp"}],"Labels":{"com.docker.compose.project":"openblau-stack","com.docker.compose.service":"service-\(idx)"}}
            """)
        }
        decodeJSON.append("]")
        let decodeBodyData = Data(decodeJSON.utf8)
        let decoder = JSONDecoder()
        var decodedContainerCount = 0
        let decodeStats = try measureSync(warmup: 2, samples: 15, opsPerSample: 1) {
            let containers = try decoder.decode([DockerContainerSummary].self, from: decodeBodyData)
            decodedContainerCount = containers.count
            if decodedContainerCount != 500 { preconditionFailure("expected 500 docker containers") }
            blackHole(containers)
        }
        recorder.record(
            "files.docker.decode_500_containers_ms",
            value: decodeStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Docker Engine Parser",
            description: "JSONDecoder decoding 500 DockerContainerSummary entries (with port dedup + UntrustedText sanitization)",
            details: decodeStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "body_bytes": .int(decodeBodyData.count),
                    "containers": .int(decodedContainerCount),
                    "throughput_mb_s": .double(roundMetric(decodeStats.throughputMBPerSec(bytesPerOp: decodeBodyData.count))),
                ]
            )
        )
    }

    // MARK: - AirPlay Pipe Protocol & H.264 Annex-B -> AVCC

    private static func makeH264EmulationSafePayload(count: Int, seed: UInt64) -> Data {
        var bytes = [UInt8](deterministicBytes(count: count, seed: seed))
        var zeroRun = 0
        for index in bytes.indices {
            if bytes[index] == 0 {
                if zeroRun >= 2 {
                    bytes[index] = 0x03
                    zeroRun = 0
                } else {
                    zeroRun += 1
                }
            } else {
                if zeroRun >= 2, bytes[index] <= 0x03 {
                    bytes[index] = 0x04
                }
                zeroRun = 0
            }
        }
        return Data(bytes)
    }

    private static func measureAirPlayVideoParser(into recorder: MetricRecorder) throws {
        // Build 60 synthetic 1080p keyframe/inter-frame H.264 Annex-B packets (32 KiB each = ~1.92 MiB)
        var sps = Data([0, 0, 0, 1, 0x67, 0x64, 0x00, 0x28])
        sps.append(deterministicBytes(count: 24, seed: 1))
        var pps = Data([0, 0, 0, 1, 0x68, 0xEE, 0x3C, 0x80])
        pps.append(deterministicBytes(count: 8, seed: 2))
        var idr = Data([0, 0, 0, 1, 0x65, 0x88, 0x84])
        idr.append(deterministicBytes(count: 32_768, seed: 3))
        var framePayload = Data()
        framePayload.append(sps)
        framePayload.append(pps)
        framePayload.append(idr)

        var pipeStream = Data()
        pipeStream.reserveCapacity((framePayload.count + 5) * 60)
        for _ in 0..<60 {
            var lengthBE = UInt32(framePayload.count + 1).bigEndian
            withUnsafeBytes(of: &lengthBE) { pipeStream.append(contentsOf: $0) }
            pipeStream.append(AirPlayPacket.Kind.video.rawValue)
            pipeStream.append(framePayload)
        }
        let pipeReads = stride(from: 0, to: pipeStream.count, by: 65_536).map {
            pipeStream.subdata(in: $0..<min($0 + 65_536, pipeStream.count))
        }

        let stats = try measureSync(warmup: 2, samples: 11, opsPerSample: 1) {
            var decoder = AirPlayPacketDecoder()
            var units = 0
            for read in pipeReads {
                let packets = try decoder.append(read)
                for packet in packets where packet.kind == .video {
                    let au = try AirPlayH264AccessUnit(packet.payload)
                    if !au.sample.isEmpty { units += 1 }
                    blackHole(au)
                }
            }
            if units != 60 { preconditionFailure("expected 60 access units") }
        }
        recorder.record(
            "files.airplay.decode_60_h264_frames_ms",
            value: stats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Video Stream Parsing",
            description: "AirPlayPacketDecoder + AirPlayH264AccessUnit Annex-B->AVCC across 60 x 32 KiB frames",
            details: stats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "total_bytes": .int(pipeStream.count),
                    "us_per_frame": .double(roundMetric(stats.p50Us / 60.0)),
                    "throughput_mb_s": .double(roundMetric(stats.throughputMBPerSec(bytesPerOp: pipeStream.count))),
                ]
            )
        )

        // Realistic 1s GOP at 60 fps: 1 SPS+PPS+IDR (64 KiB) + 59 P-frames (12 KiB)
        var gopSPS = Data([0, 0, 0, 1, 0x67, 0x64, 0x00, 0x28])
        gopSPS.append(makeH264EmulationSafePayload(count: 24, seed: 101))
        var gopPPS = Data([0, 0, 0, 1, 0x68, 0xEE, 0x3C, 0x80])
        gopPPS.append(makeH264EmulationSafePayload(count: 8, seed: 102))
        var gopIDR = Data([0, 0, 0, 1, 0x65, 0x88, 0x84])
        gopIDR.append(makeH264EmulationSafePayload(count: 65_536, seed: 103))
        var idrFrame = Data()
        idrFrame.append(gopSPS)
        idrFrame.append(gopPPS)
        idrFrame.append(gopIDR)

        var gopStream = Data()
        gopStream.reserveCapacity(idrFrame.count + 5 + 59 * (12_288 + 12))
        do {
            var lengthBE = UInt32(idrFrame.count + 1).bigEndian
            withUnsafeBytes(of: &lengthBE) { gopStream.append(contentsOf: $0) }
            gopStream.append(AirPlayPacket.Kind.video.rawValue)
            gopStream.append(idrFrame)
        }
        for frameIdx in 0..<59 {
            var pFrame = Data([0, 0, 0, 1, 0x41, 0x9A, 0x24])
            pFrame.append(makeH264EmulationSafePayload(count: 12_288, seed: 200 + UInt64(frameIdx)))
            var lengthBE = UInt32(pFrame.count + 1).bigEndian
            withUnsafeBytes(of: &lengthBE) { gopStream.append(contentsOf: $0) }
            gopStream.append(AirPlayPacket.Kind.video.rawValue)
            gopStream.append(pFrame)
        }
        let gopReads = stride(from: 0, to: gopStream.count, by: 65_536).map {
            gopStream.subdata(in: $0..<min($0 + 65_536, gopStream.count))
        }

        let gopStats = try measureSync(warmup: 2, samples: 11, opsPerSample: 1) {
            var decoder = AirPlayPacketDecoder()
            var units = 0
            var keyframes = 0
            for read in gopReads {
                let packets = try decoder.append(read)
                for packet in packets where packet.kind == .video {
                    let au = try AirPlayH264AccessUnit(packet.payload)
                    if !au.sample.isEmpty { units += 1 }
                    if au.isKeyframe { keyframes += 1 }
                    blackHole(au)
                }
            }
            if units != 60 || keyframes != 1 {
                preconditionFailure("expected 60 GOP access units with 1 keyframe")
            }
        }
        recorder.record(
            "files.airplay.decode_1idr_59p_frames_ms",
            value: gopStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Video Stream Parsing",
            description: "AirPlayPacketDecoder + AirPlayH264AccessUnit over realistic 60fps GOP (1 SPS+PPS+64 KiB IDR + 59 x 12 KiB P-frames)",
            details: gopStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "total_bytes": .int(gopStream.count),
                    "us_per_frame": .double(roundMetric(gopStats.p50Us / 60.0)),
                    "throughput_mb_s": .double(roundMetric(gopStats.throughputMBPerSec(bytesPerOp: gopStream.count))),
                ]
            )
        )
    }

    // MARK: - Android H.264 Annex-B Assembler

    private static func measureAndroidAnnexB(into recorder: MetricRecorder) throws {
        let instances = 8
        var input = Data([0, 0, 0, 1, 0x65, 0x80])
        input.append(Data(repeating: 0x55, count: 262_144))
        let totalBytes = instances * input.count

        for (label, chunkSize) in [("1kb", 1_024), ("4kb", 4_096), ("64kb", 65_536)] {
            let chunks = stride(from: 0, to: input.count, by: chunkSize).map {
                input.subdata(in: $0..<min($0 + chunkSize, input.count))
            }
            let stats = try measureSync(warmup: 2, samples: 9, opsPerSample: 1) {
                var events = 0
                for _ in 0..<instances {
                    var assembler = H264AnnexBAssembler()
                    for chunk in chunks {
                        let fed = try assembler.feed(chunk)
                        events += fed.count
                        blackHole(fed)
                    }
                    let trailing = try assembler.flushTrailing()
                    events += trailing.count
                    blackHole(trailing)
                }
                if events == 0 { preconditionFailure("expected events") }
                blackHole(events)
            }
            recorder.record(
                "files.android_annexb.8x256kb_\(label)_chunks_ms",
                value: stats.p50Ms,
                unit: "ms",
                direction: .lowerIsBetter,
                suite: "files",
                category: "Video Stream Parsing",
                description: "H264AnnexBAssembler 8 x 256 KiB IDR access units fed in \(label) chunks",
                details: stats.details(
                    unitScaleNs: 1_000_000.0,
                    extra: [
                        "total_bytes": .int(totalBytes),
                        "throughput_mb_s": .double(roundMetric(stats.throughputMBPerSec(bytesPerOp: totalBytes))),
                    ]
                )
            )
        }
    }

    // MARK: - AgenticUsageLoader (65,536-Record Multi-Provider JSONL Corpus)

    private static func measureAgenticUsageLoader(into recorder: MetricRecorder) async throws {
        let recordsPerProvider = 16_384
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("made-bench-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let corpusSpec: [(AgenticProvider, String, (Int) -> String)] = [
            (.claude, "history.jsonl", { serial in
                #"{"type":"assistant","requestId":"req_\#(serial)","timestamp":"2026-08-14T10:00:00.000Z","message":{"id":"msg_\#(serial)","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":40}}}"#
            }),
            (.codex, "rollout.jsonl", { serial in
                #"{"type":"token_usage_record","timestamp":"2026-08-14T02:34:35.653Z","payload":{"model":"gpt-6.1-sol","response_id":"response-\#(serial)","usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":10}}}"#
            }),
            (.grok, "updates.jsonl", { serial in
                #"{"timestamp":1784526657,"method":"_x.ai/session/update","params":{"sessionId":"s\#(serial)","update":{"sessionUpdate":"turn_completed","usage":{"inputTokens":100,"outputTokens":10,"totalTokens":110,"cachedReadTokens":20}}}}"#
            }),
            (.kimi, "wire.jsonl", { _ in
                #"{"type":"usage.record","model":"kimi-code/k3","usage":{"inputOther":100,"output":10,"inputCacheRead":20},"usageScope":"turn","time":1786115071956}"#
            }),
        ]

        var sources: [AgenticUsageLoader.Source] = []
        var totalBytes = 0
        var kimiFile = root
        for (provider, fileName, lineBuilder) in corpusSpec {
            let dir = root.appendingPathComponent(provider.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent(fileName)
            let text = (0..<recordsPerProvider).map(lineBuilder).joined(separator: "\n") + "\n"
            let data = Data(text.utf8)
            try data.write(to: fileURL)
            totalBytes += data.count
            sources.append(.init(provider: provider, rootDirectory: dir))
            if provider == .kimi { kimiFile = fileURL }
        }

        var loadedRecords = 0
        let coldStats = try await measureAsync(warmup: 1, samples: 5) {
            let loader = AgenticUsageLoader(sources: sources)
            let result = try await loader.load()
            loadedRecords = result.records.count
            blackHole(result)
        }
        recorder.record(
            "files.agentic_usage.cold_load_65k_ms",
            value: coldStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Usage Log Loading",
            description: "AgenticUsageLoader cold load across 4 providers / 65,536 JSONL records",
            details: coldStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "corpus_bytes": .int(totalBytes),
                    "records": .int(loadedRecords),
                    "throughput_mb_s": .double(roundMetric(coldStats.throughputMBPerSec(bytesPerOp: totalBytes))),
                ]
            )
        )

        // Persisted disk cache save & cold restore on the 65k corpus (before kimiFile is mutated by append tests)
        let persistedDir = root.appendingPathComponent("persisted-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: persistedDir, withIntermediateDirectories: true)
        let restoreCacheURL = persistedDir.appendingPathComponent("restore-cache.json")
        do {
            let seedLoader = AgenticUsageLoader(sources: sources, cacheURL: restoreCacheURL)
            let seeded = try await seedLoader.load()
            if seeded.records.count != loadedRecords { preconditionFailure("unexpected seed record count") }
            await seedLoader.flushCacheWrites()
        }
        let restoreCacheBytes = ((try? FileManager.default.attributesOfItem(atPath: restoreCacheURL.path)[.size]) as? Int) ?? 0
        if restoreCacheBytes == 0 { preconditionFailure("persisted restore cache not written") }

        let restoreStats = try await measureAsync(warmup: 1, samples: 5) {
            let loader = AgenticUsageLoader(sources: sources, cacheURL: restoreCacheURL)
            let result = try await loader.load()
            if result.records.count != loadedRecords || result.parsedByteCount != 0 {
                preconditionFailure("expected persisted cache restore with zero re-parsed bytes")
            }
            blackHole(result)
        }
        recorder.record(
            "files.agentic_usage.persisted_cache_restore_65k_ms",
            value: restoreStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Usage Log Loading",
            description: "AgenticUsageLoader cold persisted cache restore from disk across 65,536 records (zero JSONL re-parse)",
            details: restoreStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "cache_bytes": .int(restoreCacheBytes),
                    "records": .int(loadedRecords),
                    "throughput_mb_s": .double(roundMetric(restoreStats.throughputMBPerSec(bytesPerOp: restoreCacheBytes))),
                ]
            )
        )

        // Measure real cacheURL save on 65k records: prime nextSaveAllowedAt (5m debounce),
        // dirty cache via tiny 3-byte marker file in beforeEach, then time flushCacheWrites() only.
        let markerDir = root.appendingPathComponent("marker-source", isDirectory: true)
        try FileManager.default.createDirectory(at: markerDir, withIntermediateDirectories: true)
        let markerFile = markerDir.appendingPathComponent("marker.jsonl")
        try Data("{}\n".utf8).write(to: markerFile)
        let saveSources = sources + [.init(provider: .claude, rootDirectory: markerDir)]
        let saveCacheURL = persistedDir.appendingPathComponent("save-cache.json")
        try FileManager.default.copyItem(at: restoreCacheURL, to: saveCacheURL)
        let saveLoader = AgenticUsageLoader(sources: saveSources, cacheURL: saveCacheURL)
        _ = try await saveLoader.load()
        await saveLoader.flushCacheWrites()
        var markerTimestamp = Date(timeIntervalSince1970: 1_765_000_100)
        let saveStats = try await measureAsync(
            warmup: 1,
            samples: 5,
            beforeEach: {
                try? FileManager.default.removeItem(at: saveCacheURL)
                markerTimestamp = markerTimestamp.addingTimeInterval(10)
                try FileManager.default.setAttributes(
                    [.modificationDate: markerTimestamp],
                    ofItemAtPath: markerFile.path
                )
                let prep = try await saveLoader.load()
                if prep.changed { preconditionFailure("expected marker-only metadata refresh") }
                if FileManager.default.fileExists(atPath: saveCacheURL.path) {
                    preconditionFailure("save task wrote before flushCacheWrites")
                }
            }
        ) {
            await saveLoader.flushCacheWrites()
        }
        let savedCacheBytes = ((try? FileManager.default.attributesOfItem(atPath: saveCacheURL.path)[.size]) as? Int) ?? 0
        if savedCacheBytes == 0 { preconditionFailure("persisted save cache not written") }
        recorder.record(
            "files.agentic_usage.persisted_cache_save_65k_ms",
            value: saveStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Usage Log Loading",
            description: "AgenticUsageLoader persisted cache JSON encode + atomic disk write for 65,536 records",
            details: saveStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "cache_bytes": .int(savedCacheBytes),
                    "records": .int(loadedRecords),
                    "throughput_mb_s": .double(roundMetric(saveStats.throughputMBPerSec(bytesPerOp: savedCacheBytes))),
                ]
            )
        )

        let warmLoader = AgenticUsageLoader(sources: sources)
        _ = try await warmLoader.load()
        let unchangedStats = try await measureAsync(warmup: 1, samples: 7) {
            let result = try await warmLoader.load()
            if result.changed || result.parsedByteCount != 0 {
                preconditionFailure("expected unchanged refresh")
            }
            blackHole(result)
        }
        recorder.record(
            "files.agentic_usage.unchanged_refresh_ms",
            value: unchangedStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Usage Log Loading",
            description: "AgenticUsageLoader warm unchanged refresh (inode/mtime stat fast path)",
            details: unchangedStats.details(unitScaleNs: 1_000_000.0)
        )

        let appendLine = Data((#"{"type":"usage.record","model":"kimi-code/k3","usage":{"inputOther":100,"output":10,"inputCacheRead":20},"usageScope":"turn","time":1786115079999}"# + "\n").utf8)
        let appendStats = try await measureAsync(
            warmup: 1,
            samples: 5,
            beforeEach: {
                let handle = try FileHandle(forWritingTo: kimiFile)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: appendLine)
            }
        ) {
            let result = try await warmLoader.load()
            if result.parsedByteCount != appendLine.count {
                preconditionFailure("expected incremental append parse")
            }
            blackHole(result)
        }
        recorder.record(
            "files.agentic_usage.incremental_append_ms",
            value: appendStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Usage Log Loading",
            description: "AgenticUsageLoader 1-record incremental JSONL append refresh (append in beforeEach)",
            details: appendStats.details(unitScaleNs: 1_000_000.0, extra: ["appended_bytes": .int(appendLine.count)])
        )

        // Realistic 500-file directory fan-out across Claude (200), Codex (150), Gemini Antigravity (75), Gemini CLI (75)
        let fanoutRoot = root.appendingPathComponent("fanout-500", isDirectory: true)
        let claudeRoot = fanoutRoot.appendingPathComponent("claude/projects", isDirectory: true)
        let codexRoot = fanoutRoot.appendingPathComponent("codex/sessions", isDirectory: true)
        let agyRoot = fanoutRoot.appendingPathComponent("gemini/antigravity-cli/brain", isDirectory: true)
        let geminiCLIRoot = fanoutRoot.appendingPathComponent("gemini/tmp", isDirectory: true)

        var fanoutBytes = 0
        let recordsPerFanoutFile = 20
        for fileIdx in 0..<200 {
            let dir = claudeRoot.appendingPathComponent("project-\(fileIdx / 10)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("session-\(fileIdx).jsonl")
            let text = (0..<recordsPerFanoutFile).map { recIdx in
                #"{"type":"assistant","requestId":"req_\#(fileIdx)_\#(recIdx)","timestamp":"2026-08-14T10:00:00.000Z","message":{"id":"msg_\#(fileIdx)_\#(recIdx)","model":"claude-opus-5","usage":{"input_tokens":10,"cache_read_input_tokens":1000,"output_tokens":40}}}"#
            }.joined(separator: "\n") + "\n"
            let data = Data(text.utf8)
            try data.write(to: url)
            fanoutBytes += data.count
        }
        for fileIdx in 0..<150 {
            let day = String(format: "%02d", (fileIdx % 15) + 1)
            let dir = codexRoot.appendingPathComponent("2026/08/\(day)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("rollout-\(fileIdx).jsonl")
            let text = (0..<recordsPerFanoutFile).map { recIdx in
                #"{"type":"token_usage_record","timestamp":"2026-08-14T02:34:35.653Z","payload":{"model":"gpt-6.1-sol","response_id":"resp-\#(fileIdx)-\#(recIdx)","usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":10}}}"#
            }.joined(separator: "\n") + "\n"
            let data = Data(text.utf8)
            try data.write(to: url)
            fanoutBytes += data.count
        }
        for fileIdx in 0..<75 {
            let dir = agyRoot
                .appendingPathComponent("conv-\(fileIdx)/.system_generated/logs", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("transcript.jsonl")
            let text = (0..<recordsPerFanoutFile).map { recIdx in
                #"{"type":"PLANNER_RESPONSE","model":"gemini-4-neon-high","step_index":\#(recIdx),"created_at":"2026-08-14T11:00:00.000Z","input_tokens":120,"cache_read_tokens":400,"output_tokens":35}"#
            }.joined(separator: "\n") + "\n"
            let data = Data(text.utf8)
            try data.write(to: url)
            fanoutBytes += data.count
        }
        for fileIdx in 0..<75 {
            let dir = geminiCLIRoot.appendingPathComponent("hash-\(fileIdx / 5)/chats", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("chat-\(fileIdx).jsonl")
            let text = (0..<recordsPerFanoutFile).map { recIdx in
                #"{"type":"gemini","id":"gem-\#(fileIdx)-\#(recIdx)","model":"models/gemini-3.8-flash","timestamp":"2026-08-14T12:00:00.000Z","tokens":{"input":200,"cached":80,"output":45,"thoughts":15,"tool":10}}"#
            }.joined(separator: "\n") + "\n"
            let data = Data(text.utf8)
            try data.write(to: url)
            fanoutBytes += data.count
        }

        let fanoutSources: [AgenticUsageLoader.Source] = [
            .init(provider: .claude, rootDirectory: claudeRoot),
            .init(provider: .codex, rootDirectory: codexRoot),
            .init(provider: .gemini, rootDirectory: agyRoot, childFilePath: ".system_generated/logs/transcript.jsonl"),
            .init(provider: .gemini, rootDirectory: geminiCLIRoot, requiredAncestor: "chats"),
        ]

        var fanoutFiles = 0
        var fanoutRecords = 0
        let fanoutColdStats = try await measureAsync(warmup: 1, samples: 5) {
            let loader = AgenticUsageLoader(sources: fanoutSources)
            let result = try await loader.load()
            fanoutFiles = result.fileCount
            fanoutRecords = result.records.count
            if fanoutFiles != 500 || fanoutRecords != 500 * recordsPerFanoutFile {
                preconditionFailure("expected 500 fan-out files and \(500 * recordsPerFanoutFile) records, got \(fanoutFiles)/\(fanoutRecords)")
            }
            blackHole(result)
        }
        recorder.record(
            "files.agentic_usage.cold_load_500_files_ms",
            value: fanoutColdStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Usage Log Loading",
            description: "AgenticUsageLoader cold load across 500 files (Claude + Codex + Gemini Antigravity + Gemini CLI)",
            details: fanoutColdStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "file_count": .int(fanoutFiles),
                    "records": .int(fanoutRecords),
                    "corpus_bytes": .int(fanoutBytes),
                ]
            )
        )

        let fanoutWarmLoader = AgenticUsageLoader(sources: fanoutSources)
        _ = try await fanoutWarmLoader.load()
        let fanoutUnchangedStats = try await measureAsync(warmup: 1, samples: 7) {
            let result = try await fanoutWarmLoader.load()
            if result.changed || result.parsedByteCount != 0 || result.fileCount != 500 {
                preconditionFailure("expected unchanged 500-file refresh")
            }
            blackHole(result)
        }
        recorder.record(
            "files.agentic_usage.unchanged_refresh_500_files_ms",
            value: fanoutUnchangedStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Usage Log Loading",
            description: "AgenticUsageLoader warm unchanged refresh across 500 files (discovery + stat + symlink resolution)",
            details: fanoutUnchangedStats.details(
                unitScaleNs: 1_000_000.0,
                extra: ["file_count": .int(500)]
            )
        )

        // GeminiUsageLog 16,384 mixed Antigravity + Gemini CLI records (+ realistic non-usage noise lines)
        var geminiLines: [String] = []
        geminiLines.reserveCapacity(20_480)
        for idx in 0..<8_192 {
            let agyModel = idx.isMultiple(of: 3) ? "claude-opus-4-6-medium" : "gemini-4-neon-high"
            geminiLines.append(#"{"type":"PLANNER_RESPONSE","model":"\#(agyModel)","step_index":\#(idx),"created_at":"2026-08-14T11:00:00.000Z","input_tokens":180,"cache_read_tokens":640,"output_tokens":55}"#)
            geminiLines.append(#"{"type":"gemini","id":"gem-msg-\#(idx)","model":"models/gemini-3.8-flash","timestamp":"2026-08-14T12:00:00.000Z","tokens":{"input":320,"cached":120,"output":75,"thoughts":25,"tool":12}}"#)
            if idx.isMultiple(of: 2) {
                geminiLines.append(#"{"type":"USER_INPUT","step_index":\#(idx),"text":"Inspect benchmark latency breakdown across parsers."}"#)
            }
        }
        let geminiData = Data((geminiLines.joined(separator: "\n") + "\n").utf8)
        var geminiRecordCount = 0
        let geminiStats = measureSync(warmup: 1, samples: 5, opsPerSample: 1) {
            let records = AgenticUsageLoader.parse(data: geminiData, provider: .gemini, scope: "conv-bench")
            geminiRecordCount = records.count
            if geminiRecordCount != 16_384 {
                preconditionFailure("expected 16,384 Gemini records, got \(geminiRecordCount)")
            }
            blackHole(records)
        }
        recorder.record(
            "files.agentic_usage.gemini_parse_16k_ms",
            value: geminiStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Usage Log Loading",
            description: "GeminiUsageLog parsing 16,384 mixed Antigravity + Gemini CLI JSONL records",
            details: geminiStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "corpus_bytes": .int(geminiData.count),
                    "records": .int(geminiRecordCount),
                    "throughput_mb_s": .double(roundMetric(geminiStats.throughputMBPerSec(bytesPerOp: geminiData.count))),
                ]
            )
        )
    }

    // MARK: - Notes Aux Scanners (ColorChip & MarkdownImage)

    private static func measureNotesAuxScanners(into recorder: MetricRecorder) {
        var note = ""
        note.reserveCapacity(120_000)
        for idx in 0..<120 {
            note.append("""
            ## Section \(idx)
            Brand accent `#2563eb`, status `#16a34a`, warning `#f59e0b`, danger `#dc2626`.
            ![Preview \(idx)](https://example.com/assets/screenshot-\(idx).png)
            Regular markdown prose discussing layout metrics and packet overhead across platforms.

            """)
        }
        let chipStats = measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            blackHole(ColorChip.matches(in: note))
        }
        let imgStats = measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            blackHole(MarkdownImage.matches(in: note))
        }

        // NSString-bridged UTF-16 String with 120 fenced code blocks (reproduces Notes NSTextStorage.string 27-33 ms cliff)
        var fencedNote = ""
        fencedNote.reserveCapacity(90_000)
        for idx in 0..<120 {
            fencedNote.append("""
            ## Section \(idx) — Architecture Notes
            Brand accent `#2563eb`, status `#16a34a`, inline `let count = \(idx)`.
            ![Preview \(idx)](https://example.com/assets/screenshot-\(idx).png)
            ```swift
            // Fenced code sample \(idx) with ![ignored](https://example.com/ignored-\(idx).png)
            let token\(idx) = "`inline-inside-fence`"
            ```
            Regular markdown prose discussing layout metrics, keystroke styling budgets, and packet overhead across platforms while tracking incremental document updates during live note editing sessions.

            """)
        }
        let utf16 = Array(fencedNote.utf16)
        let bridgedFencedNote = NSString(characters: utf16, length: utf16.count) as String
        let isBridgedForeign = bridgedFencedNote.utf8.withContiguousStorageIfAvailable { _ in false } ?? true
        var bridgedMatchCount = 0
        let bridgedImgStats = measureSync(warmup: 1, samples: 7, opsPerSample: 1) {
            let matches = MarkdownImage.matches(in: bridgedFencedNote)
            bridgedMatchCount = matches.count
            if bridgedMatchCount != 120 {
                preconditionFailure("expected 120 markdown images outside fences, got \(bridgedMatchCount)")
            }
            blackHole(matches)
        }

        recorder.record(
            "files.notes.color_chip_scan_120sec_ms",
            value: chipStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Notes Scanning",
            description: "ColorChip.matches scan over 120-section markdown note",
            details: chipStats.details(unitScaleNs: 1_000_000.0, extra: ["note_bytes": .int(note.utf8.count)])
        )
        recorder.record(
            "files.notes.markdown_image_scan_120sec_ms",
            value: imgStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Notes Scanning",
            description: "MarkdownImage.matches scan over 120-section markdown note",
            details: imgStats.details(unitScaleNs: 1_000_000.0, extra: ["note_bytes": .int(note.utf8.count)])
        )
        recorder.record(
            "files.notes.markdown_image_bridged_fenced_120sec_ms",
            value: bridgedImgStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Notes Scanning",
            description: "MarkdownImage.matches on NSString-bridged UTF-16 String with 120 fenced code blocks",
            details: bridgedImgStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "note_bytes": .int(fencedNote.utf8.count),
                    "fenced_blocks": .int(120),
                    "matches": .int(bridgedMatchCount),
                    "is_bridged_foreign": .bool(isBridgedForeign),
                ]
            )
        )
    }

    // MARK: - LocalServerScanner (500-Directory Monorepo Tree)

    private static func measureLocalServerScanner(into recorder: MetricRecorder) async throws {
        let monoRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("made-bench-localservers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: monoRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: monoRoot) }

        let groups = ["apps", "packages", "workers", "services", "libs", "tools", "examples", "demos", "templates", "internal"]
        let subdirs = ["src", "tests", "config", "scripts"]
        var dirCount = 1
        for (groupIdx, group) in groups.enumerated() {
            let groupDir = monoRoot.appendingPathComponent(group, isDirectory: true)
            try FileManager.default.createDirectory(at: groupDir, withIntermediateDirectories: true)
            dirCount += 1
            for projIdx in 0..<10 {
                let globalIdx = groupIdx * 10 + projIdx
                let projDir = groupDir.appendingPathComponent("proj-\(projIdx)", isDirectory: true)
                try FileManager.default.createDirectory(at: projDir, withIntermediateDirectories: true)
                dirCount += 1

                for sub in subdirs {
                    let subDir = projDir.appendingPathComponent(sub, isDirectory: true)
                    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
                    dirCount += 1
                }
                if globalIdx.isMultiple(of: 5) {
                    let ignored = projDir.appendingPathComponent("node_modules/pkg", isDirectory: true)
                    try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: true)
                    let dist = projDir.appendingPathComponent("dist", isDirectory: true)
                    try FileManager.default.createDirectory(at: dist, withIntermediateDirectories: true)
                }

                let pkgURL = projDir.appendingPathComponent("package.json")
                switch globalIdx % 10 {
                case 0:
                    let pkg = #"{"name":"@blau/app-\#(globalIdx)","scripts":{"dev":"next dev --port \#(3100 + globalIdx)"}}"#
                    try Data(pkg.utf8).write(to: pkgURL)
                case 1:
                    let pkg = #"{"name":"@blau/vite-\#(globalIdx)","scripts":{"dev":"bun run start","start":"vite"},"devDependencies":{"vite":"^6.0.0"}}"#
                    try Data(pkg.utf8).write(to: pkgURL)
                case 2:
                    let pkg = #"{"name":"@blau/worker-\#(globalIdx)","scripts":{"dev":"wrangler dev"}}"#
                    try Data(pkg.utf8).write(to: pkgURL)
                    let wrangler = """
                    {
                      // local dev port
                      "name": "worker-\(globalIdx)",
                      "dev": { "port": \(8700 + globalIdx) }
                    }
                    """
                    try Data(wrangler.utf8).write(to: projDir.appendingPathComponent("wrangler.jsonc"))
                case 3:
                    let env = "NODE_ENV=development\nPORT=\(4100 + globalIdx)\n"
                    try Data(env.utf8).write(to: projDir.appendingPathComponent(".env.local"))
                default:
                    let pkg = #"{"name":"@blau/lib-\#(globalIdx)","scripts":{"test":"vitest run"}}"#
                    try Data(pkg.utf8).write(to: pkgURL)
                }
            }
        }

        var discoveredCount = 0
        let scanStats = await measureAsync(warmup: 1, samples: 7) {
            let servers = await LocalServerScanner.scan(rootPath: monoRoot.path)
            discoveredCount = servers.count
            if discoveredCount != 40 {
                preconditionFailure("expected 40 discovered local servers, got \(discoveredCount)")
            }
            blackHole(servers)
        }
        recorder.record(
            "files.local_server_scanner.monorepo_scan_ms",
            value: scanStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Workspace Scanning",
            description: "LocalServerScanner.scan across synthetic 500-directory monorepo tree (package.json, wrangler.jsonc, .env)",
            details: scanStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "directories": .int(dirCount),
                    "discovered_servers": .int(discoveredCount),
                ]
            )
        )
    }

    // MARK: - TerminalRuntimeCache (Hit / Miss / Eviction Throughput)

    private static func measureTerminalRuntimeCache(into recorder: MetricRecorder) async {
        let hotKeys = (0..<512).map { "hot-\($0)" }
        let missKeys = (0..<500).map { "miss-\($0)" }
        let cachePoolCount = 20
        let caches = (0..<cachePoolCount).map { _ in
            TerminalRuntimeCache<String>(clock: { 100.0 }) { session in
                "cwd:/workspace/\(session)"
            }
        }
        for cache in caches {
            for key in hotKeys {
                blackHole(cache.snapshot(for: key))
            }
        }
        for cache in caches {
            while hotKeys.contains(where: { cache.snapshot(for: $0) == nil }) {
                try? await Task.sleep(for: .milliseconds(1))
            }
        }

        var runIndex = 0
        var hitCount = 0
        var missCount = 0
        let stats = measureSync(warmup: 2, samples: 15, opsPerSample: 1, trackAllocations: true, minSampleDurationNs: 0) {
            let cache = caches[runIndex % cachePoolCount]
            runIndex += 1
            var hits = 0
            var misses = 0
            for step in 0..<10_000 {
                if step % 20 == 19 {
                    let value = cache.snapshot(for: missKeys[step / 20])
                    if value != nil { hits += 1 } else { misses += 1 }
                    blackHole(value)
                } else {
                    let value = cache.snapshot(for: hotKeys[step & 511])
                    if value != nil { hits += 1 } else { misses += 1 }
                    blackHole(value)
                }
            }
            hitCount = hits
            missCount = misses
        }
        recorder.record(
            "files.terminal_cache.10k_snapshots_us",
            value: stats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Terminal Runtime Cache",
            description: "TerminalRuntimeCache 10,000 snapshot() calls (9,500 hot hits + 500 cold misses/evictions past 512-entry cap)",
            details: stats.details(
                unitScaleNs: 1_000.0,
                extra: [
                    "snapshots": .int(10_000),
                    "hits": .int(hitCount),
                    "misses": .int(missCount),
                ]
            )
        )
    }

    // MARK: - GitStatus & ProcessRunner

    private static func measureGitAndProcess(into recorder: MetricRecorder, repoRoot: String) async {
        let localVolStats = measureSync(warmup: 2, samples: 25, opsPerSample: 20) {
            blackHole(GitStatus.isOnLocalVolume(path: repoRoot))
        }
        let rootStats = measureSync(warmup: 2, samples: 25, opsPerSample: 50) {
            blackHole(GitStatus.findWorkTreeRoot(from: repoRoot + "/apple/Sources/Pilot"))
        }
        let branchStats = await measureAsync(warmup: 1, samples: 7) {
            blackHole(await GitStatus.currentBranch(directory: repoRoot))
        }
        var resolvedBranch = ""
        let branchRepeatStats = await measureAsync(warmup: 1, samples: 5) {
            for _ in 0..<20 {
                let branch = await GitStatus.currentBranch(directory: repoRoot)
                if let branch { resolvedBranch = branch }
                blackHole(branch)
            }
        }
        let dirtyStats = await measureAsync(warmup: 1, samples: 5) {
            blackHole(await GitStatus.isDirty(directory: repoRoot))
        }
        let procStats = await measureAsync(warmup: 1, samples: 11) {
            blackHole(try? await ProcessRunner.run(ProcessInvocation(executableURL: URL(fileURLWithPath: "/usr/bin/true"))))
        }

        recorder.record(
            "files.git.is_on_local_volume_us",
            value: localVolStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Git & Subprocess",
            description: "GitStatus.isOnLocalVolume(path:) mount-table check latency",
            details: localVolStats.details(unitScaleNs: 1_000.0)
        )
        recorder.record(
            "files.git.find_worktree_root_us",
            value: rootStats.p50Us,
            unit: "us",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Git & Subprocess",
            description: "GitStatus.findWorkTreeRoot walking up 3 directory levels",
            details: rootStats.details(unitScaleNs: 1_000.0)
        )
        recorder.record(
            "files.git.current_branch_ms",
            value: branchStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Git & Subprocess",
            description: "GitStatus.currentBranch on live made repository",
            details: branchStats.details(unitScaleNs: 1_000_000.0)
        )
        recorder.record(
            "files.git.current_branch_repeat_20_ms",
            value: branchRepeatStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Git & Subprocess",
            description: "20 repeated GitStatus.currentBranch calls on the same live made repository",
            details: branchRepeatStats.details(
                unitScaleNs: 1_000_000.0,
                extra: [
                    "calls": .int(20),
                    "ms_per_call": .double(roundMetric(branchRepeatStats.p50Ms / 20.0)),
                    "branch": .string(resolvedBranch),
                ]
            )
        )
        recorder.record(
            "files.git.is_dirty_ms",
            value: dirtyStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Git & Subprocess",
            description: "GitStatus.isDirty (git status --porcelain) on live made repository",
            details: dirtyStats.details(unitScaleNs: 1_000_000.0)
        )
        recorder.record(
            "files.process_runner.spawn_true_ms",
            value: procStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Git & Subprocess",
            description: "ProcessRunner.run(/usr/bin/true) baseline subprocess spawn+drain latency",
            details: procStats.details(unitScaleNs: 1_000_000.0)
        )
    }
}
