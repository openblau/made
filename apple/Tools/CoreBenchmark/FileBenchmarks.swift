import Foundation

enum FileBenchmarks {
    static func run(into recorder: MetricRecorder, repoRoot: String) async throws {
        try measureFileIndexing(into: recorder, repoRoot: repoRoot)
        measureFuzzySearch(into: recorder)
        try measureFileLoadAndSave(into: recorder)
        measureAgentOutputRedaction(into: recorder)
        try measureACPAndTranscript(into: recorder)
        try measureDockerHTTPParser(into: recorder)
        try measureAirPlayVideoParser(into: recorder)
        try measureAndroidAnnexB(into: recorder)
        try await measureAgenticUsageLoader(into: recorder)
        measureNotesAuxScanners(into: recorder)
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
            indexedSynthCount = FileFinder.buildIndex(root: synthRoot.path).count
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
            repoFileCount = FileFinder.buildIndex(root: repoRoot).count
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
            repoDirCount = DirectoryFinder.buildIndex(root: repoRoot).count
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

    private static func makeSyntheticFileItems(count: Int) -> [FileItem] {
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
        var items: [FileItem] = []
        items.reserveCapacity(count)
        for index in 0..<count {
            let prefix = prefixes[index % prefixes.count]
            let stem = stems[(index / prefixes.count) % stems.count]
            let ext = exts[(index / (prefixes.count * stems.count)) % exts.count]
            let name = "\(stem)\(index).\(ext)"
            let rel = "\(prefix)/sub\(index % 37)/\(name)"
            items.append(FileItem(path: "/repo/\(rel)", relativePath: rel, name: name))
        }
        return items
    }

    private static func measureFuzzySearch(into recorder: MetricRecorder) {
        let items200k = makeSyntheticFileItems(count: 200_000)
        let items50k = Array(items200k.prefix(50_000))
        let items10k = Array(items200k.prefix(10_000))

        let scenarios: [(String, [FileItem], String, String, Int)] = [
            ("10k_multi_term", items10k, "pilot editor doc", "FileFinder.filter multi-term query over 10k files", 11),
            ("50k_multi_char", items50k, "fndsw", "FileFinder.filter fuzzy query 'fndsw' over 50k files", 9),
            ("200k_empty_alpha", items200k, "", "FileFinder.filter empty query (top-300 alphabetical) at 200k ceiling", 7),
            ("200k_single_char", items200k, "s", "FileFinder.filter broad 1-char query 's' at 200k ceiling", 5),
            ("200k_multi_char", items200k, "fndsw", "FileFinder.filter fuzzy query 'fndsw' at 200k ceiling", 7),
            ("200k_multi_term", items200k, "pilot editor doc", "FileFinder.filter multi-term query at 200k ceiling", 7),
        ]

        for (label, items, query, desc, samples) in scenarios {
            var matchCount = 0
            let stats = measureSync(warmup: 1, samples: samples, opsPerSample: 1) {
                matchCount = FileFinder.filter(items: items, query: query).count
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

    private static func measureAgentOutputRedaction(into recorder: MetricRecorder) {
        let cleanLine = "2026-12-08T12:00:00Z INFO Build step compiled 42 Swift units cleanly in 1.24s without warnings.\n"
        let secretLine = "export OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH && curl -H \"Authorization: Bearer ghp_1234567890abcdefghijklmnopqrstuvwxyz\"\n"

        func buildText(targetBytes: Int, secretEvery: Int) -> String {
            var out = ""
            out.reserveCapacity(targetBytes + 256)
            var idx = 0
            while out.utf8.count < targetBytes {
                out.append(secretEvery > 0 && idx.isMultiple(of: secretEvery) ? secretLine : cleanLine)
                idx += 1
            }
            return out
        }

        let clean64k = buildText(targetBytes: 65_536, secretEvery: 0)
        let secret64k = buildText(targetBytes: 65_536, secretEvery: 4)
        let secret512k = buildText(targetBytes: 524_288, secretEvery: 8)

        let cleanStats = measureSync(warmup: 2, samples: 15, opsPerSample: 5) {
            _ = redactOutput(clean64k, maximumLines: nil)
        }
        let secret64Stats = measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            _ = redactOutput(secret64k, maximumLines: nil)
        }
        let secret512Stats = measureSync(warmup: 1, samples: 9, opsPerSample: 1) {
            _ = redactOutput(secret512k, maximumLines: nil)
        }
        let proseStats = measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            _ = redactProse(secret64k)
        }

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
                count += try framer.append(chunk).count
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
                transcript.apply(note, rootSessionID: "root", now: now)
            }
            for _ in 0..<500 {
                transcript.apply(
                    ACPSessionNotification(sessionID: "root", update: .agentMessage("Additional streamed chunk text. ")),
                    rootSessionID: "root",
                    now: now
                )
            }
            transcript.finishTurn(stopReason: "end_turn", now: now)
            builtTranscript = transcript
        }
        let itemCount = builtTranscript.items.count
        let projectStats = measureSync(warmup: 2, samples: 15, opsPerSample: 5) {
            _ = AgentTimeline.project(builtTranscript, isTurnRunning: false, acknowledgedSettles: [], now: now)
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
    }

    // MARK: - AirPlay Pipe Protocol & H.264 Annex-B -> AVCC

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
                        events += try assembler.feed(chunk).count
                    }
                    events += try assembler.flushTrailing().count
                }
                if events == 0 { preconditionFailure("expected events") }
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

        let warmLoader = AgenticUsageLoader(sources: sources)
        _ = try await warmLoader.load()
        let unchangedStats = try await measureAsync(warmup: 1, samples: 7) {
            let result = try await warmLoader.load()
            if result.changed || result.parsedByteCount != 0 {
                preconditionFailure("expected unchanged refresh")
            }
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
        let appendStats = try await measureAsync(warmup: 1, samples: 5) {
            let handle = try FileHandle(forWritingTo: kimiFile)
            try handle.seekToEnd()
            try handle.write(contentsOf: appendLine)
            try handle.close()
            let result = try await warmLoader.load()
            if result.parsedByteCount != appendLine.count {
                preconditionFailure("expected incremental append parse")
            }
        }
        recorder.record(
            "files.agentic_usage.incremental_append_ms",
            value: appendStats.p50Ms,
            unit: "ms",
            direction: .lowerIsBetter,
            suite: "files",
            category: "Usage Log Loading",
            description: "AgenticUsageLoader 1-record incremental JSONL append refresh",
            details: appendStats.details(unitScaleNs: 1_000_000.0, extra: ["appended_bytes": .int(appendLine.count)])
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
            _ = ColorChip.matches(in: note)
        }
        let imgStats = measureSync(warmup: 2, samples: 15, opsPerSample: 2) {
            _ = MarkdownImage.matches(in: note)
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
    }

    // MARK: - GitStatus & ProcessRunner

    private static func measureGitAndProcess(into recorder: MetricRecorder, repoRoot: String) async {
        let localVolStats = measureSync(warmup: 2, samples: 25, opsPerSample: 20) {
            _ = GitStatus.isOnLocalVolume(path: repoRoot)
        }
        let rootStats = measureSync(warmup: 2, samples: 25, opsPerSample: 50) {
            _ = GitStatus.findWorkTreeRoot(from: repoRoot + "/apple/Sources/Pilot")
        }
        let branchStats = await measureAsync(warmup: 1, samples: 7) {
            _ = await GitStatus.currentBranch(directory: repoRoot)
        }
        let dirtyStats = await measureAsync(warmup: 1, samples: 5) {
            _ = await GitStatus.isDirty(directory: repoRoot)
        }
        let procStats = await measureAsync(warmup: 1, samples: 11) {
            _ = try? await ProcessRunner.run(ProcessInvocation(executableURL: URL(fileURLWithPath: "/usr/bin/true")))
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
