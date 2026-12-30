import Foundation
import Synchronization
import Testing

@Suite("VT500 Escape Bypass Resistance & Aho-Corasick Engine")
struct DroneSecretScrubberOverhaulTests {
    @Test func catchesSecretsSplitByNFSequencesDCSOSCAndAllControlStrings() {
        let secret = "sk-vt500-bypass-secret-99887766"
        let scrubber = DroneSecretScrubber(secretValues: [secret])

        var vectors: [(label: String, payload: Data)] = [
            ("3-byte nF charset ESC ( B", Data("tok=sk-vt500-\u{1B}(Bbypass-\u{1B})0secret-\u{1B}%G99887766\n".utf8)),
            ("DCS wrapped body ESC P ... ST", Data("tok=sk-vt500-\u{1B}P+q544e\u{1B}\\bypass-secret-99887766\n".utf8)),
            ("SOS wrapped body ESC X ... ST", Data("tok=sk-vt500-\u{1B}Xsos-body\u{1B}\\bypass-secret-99887766\n".utf8)),
            ("PM wrapped body ESC ^ ... ST", Data("tok=sk-vt500-\u{1B}^pm-body\u{1B}\\bypass-secret-99887766\n".utf8)),
            ("APC wrapped body ESC _ ... ST", Data("tok=sk-vt500-\u{1B}_Gf=32;abc\u{1B}\\bypass-secret-99887766\n".utf8)),
            ("OSC terminated by BEL and ST", Data("tok=sk-vt500-\u{1B}]0;title\u{07}bypass-\u{1B}]8;;https://x\u{1B}\\secret-99887766\n".utf8)),
            ("Fp 2-byte escape ESC 7 / ESC 8", Data("tok=sk-vt500-\u{1B}7bypass-\u{1B}8secret-99887766\n".utf8)),
            ("UTF-8 encoded C1 controls", Data("tok=sk-vt500-\u{9B}31mbypass-\u{90}dcs\u{9C}secret-\u{9D}0;t\u{07}99887766\n".utf8)),
            ("UTF-8 emoji containing 0x9F/0x9C followed by ANSI-split secret", Data("ok 🚀 ✓ sk-vt500-\u{1B}[31mbypass-secret-99887766\u{1B}[0m\n".utf8)),
        ]
        var rawDCS = Data("tok=sk-vt500-".utf8)
        rawDCS.append(0x90)
        rawDCS.append(contentsOf: "dcs-payload".utf8)
        rawDCS.append(0x9C)
        rawDCS.append(contentsOf: "bypass-secret-99887766\n".utf8)
        vectors.append(("8-bit C1 raw DCS 0x90 ... 0x9C", rawDCS))

        var rawCSI = Data("tok=sk-vt500-".utf8)
        rawCSI.append(0x9B)
        rawCSI.append(contentsOf: "38;5;196mbypass-secret-99887766\n".utf8)
        vectors.append(("8-bit C1 raw CSI 0x9B", rawCSI))

        var rawOSC = Data("tok=sk-vt500-".utf8)
        rawOSC.append(0x9D)
        rawOSC.append(contentsOf: "0;window\u{07}bypass-secret-99887766\n".utf8)
        vectors.append(("8-bit C1 raw OSC 0x9D ... BEL", rawOSC))

        var rawPMAPC = Data("tok=sk-vt500-".utf8)
        rawPMAPC.append(0x9E)
        rawPMAPC.append(contentsOf: "pm".utf8)
        rawPMAPC.append(0x9C)
        rawPMAPC.append(contentsOf: "bypass-".utf8)
        rawPMAPC.append(0x9F)
        rawPMAPC.append(contentsOf: "apc".utf8)
        rawPMAPC.append(0x9C)
        rawPMAPC.append(contentsOf: "secret-99887766\n".utf8)
        vectors.append(("8-bit C1 raw PM 0x9E and APC 0x9F", rawPMAPC))

        for vector in vectors {
            let line = Data("safe-before\n".utf8) + vector.payload + Data("safe-after\n".utf8)
            let scrubbed = scrubber.scrubData(line)
            #expect(
                scrubbed == Data("safe-before\nsafe-after\n".utf8),
                "Failed to catch VT500 bypass vector: \(vector.label)"
            )
        }

        // Safe lines containing UTF-8 emojis (0x9F/0x9C continuation bytes) and escapes stay untouched.
        let safeLine = Data("status 🚀 ✓ \u{1B}[32mgreen\u{1B}[0m \u{1B}(Bdone\r\n".utf8)
        #expect(scrubber.scrubData(safeLine) == safeLine)
    }

    @Test func catchesBackspaceAndCarriageReturnOverwriteBypassVectors() {
        let secret = "sk-overwrite-secret-123456"
        let scrubber = DroneSecretScrubber(secretValues: [secret])

        let vectors: [(label: String, payload: String)] = [
            ("single BS overwrite", "sk-overwrX\u{08}ite-secret-123456\n"),
            ("multi BS overwrite", "sk-overwXXXX\u{08}\u{08}\u{08}\u{08}rite-secret-123456\n"),
            ("UTF-8 char overwritten by BS", "é\u{08}sk-overwrite-secret-123456\n"),
            ("ANSI split secret then partially erased by BS", "sk-\u{1B}[31moverwrite-secret-123456\u{1B}[0m\u{08}\u{08}XX\n"),
            ("CR full overwrite", "decoy-padding-prefix\rsk-overwrite-secret-123456\n"),
            ("CR partial splice assembly", "XXXXXXXXXXXX-secret-123456\rsk-overwrite\n"),
            ("ANSI split secret then overwritten by CR decoy", "sk-\u{1B}[0moverwrite-secret-123456\rXXXXXXXXXXXXXXXXXXXXXXXXXX\n"),
            ("combined BS + CR + nF + DCS", "zzzzzzzzzzzz-secret-123456\rsk-\u{1B}(BoverwX\u{08}r\u{1B}Pdcs\u{1B}\\ite\n"),
        ]

        for vector in vectors {
            let input = "keep-1\n\(vector.payload)keep-2\n"
            let scrubbed = scrubber.scrubText(input)
            #expect(scrubbed == "keep-1\nkeep-2\n", "Failed to catch BS/CR vector: \(vector.label)")
        }
    }

    @Test func streamingEvictSafePrefixCatchesLongANSISequencesAcross64KiBBoundary() {
        let secret = "sk-64k-boundary-secret-ABCDEF"
        let scrubber = DroneSecretScrubber(secretValues: [secret], includeEncodedVariants: false)
        var streaming = scrubber.makeStreamingScrubber(maxLineBufferBytes: 64 * 1_024)

        // >64 KiB line where a 240-byte SGR/OSC sequence splits the secret across the 64 KiB eviction boundary.
        let longPrefix = String(repeating: "a", count: 65_500)
        let longSGR = "\u{1B}[" + Array(repeating: "38;2;255;128;0", count: 16).joined(separator: ";") + "m"
        let longOSC = "\u{1B}]0;" + String(repeating: "t", count: 200) + "\u{07}"
        #expect(longSGR.utf8.count > 200 && longOSC.utf8.count > 200)

        let chunk1 = Data("\(longPrefix)sk-64k-boundary-\(longSGR.prefix(120))".utf8)
        let chunk2 = Data("\(longSGR.dropFirst(120))\(longOSC)secret-ABCDEF trailing\nsafe-after\n".utf8)

        let out1 = streaming.scrub(chunk1)
        let out2 = streaming.scrub(chunk2)
        let out3 = streaming.finish()
        let combined = String(decoding: out1 + out2 + out3, as: UTF8.self)

        #expect(!combined.contains(secret))
        #expect(!combined.contains("sk-64k-boundary-"))
        #expect(!combined.contains("trailing"))
        #expect(combined.hasSuffix("safe-after\n"))
        #expect(streaming.strippedLineCount == 1)

        // Extreme adversarial >64 KiB single unbroken OSC body splitting a secret.
        var extreme = scrubber.makeStreamingScrubber(maxLineBufferBytes: 4_096)
        let hugeOSCBody = String(repeating: "z", count: 12_000)
        let e1 = extreme.scrub(Data("prefix-sk-64k-boundary-\u{1B}]0;\(hugeOSCBody)".utf8))
        let e2 = extreme.scrub(Data("\u{07}secret-ABCDEF\nok-after-huge-osc\n".utf8))
        let e3 = extreme.finish()
        let extremeCombined = String(decoding: e1 + e2 + e3, as: UTF8.self)
        #expect(!extremeCombined.contains(secret))
        #expect(!extremeCombined.contains("secret-ABCDEF"))
        #expect(extremeCombined.hasSuffix("ok-after-huge-osc\n"))
        #expect(extreme.strippedLineCount == 1)
    }

    @Test func ahoCorasickScalesSinglePassAcrossManyPatternsAndOverlaps() {
        // Overlapping patterns + PEM multiline key + 80 distinct secrets (~1,000+ compiled patterns).
        var secrets = [
            "secret-core",
            "prefix-secret-core-suffix",
            "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQ\nLineTwoSecretBodyXYZ9876543210\n-----END PRIVATE KEY-----",
        ]
        for index in 0 ..< 80 {
            secrets.append("sk-multi-pattern-token-\(String(format: "%04d", index))-Zx9/a+b=c")
        }
        let scrubber = DroneSecretScrubber(secretValues: secrets)
        #expect(scrubber.patternCount > 500)

        // Verify overlapping and PEM lines match cleanly.
        #expect(scrubber.containsSecret(in: "nested secret-core here"))
        #expect(scrubber.containsSecret(in: "pem body LineTwoSecretBodyXYZ9876543210 end"))
        #expect(scrubber.containsSecret(in: "last sk-multi-pattern-token-0079-Zx9/a+b=c"))
        #expect(!scrubber.containsSecret(in: "completely benign log line without credentials"))

        // Single-pass O(N) throughput over 512 KiB clean payload with 500+ active patterns.
        let cleanLine = Data("2026-12-25T18:00:00Z [info] compiling swift module target worker step ok\n".utf8)
        var payload = Data(capacity: 512 * 1_024)
        while payload.count < 512 * 1_024 { payload.append(cleanLine) }

        let clock = ContinuousClock()
        let elapsed = clock.measure {
            let result = scrubber.scrubData(payload)
            #expect(result.count == payload.count)
        }
        // Single-pass O(N) on 512 KiB should finish well under 2 seconds even on debug builds.
        #expect(elapsed < .seconds(2))

        // Combining multiple scrubbers produces one unified automaton catching every secret.
        let combined = DroneSecretScrubber.combining([
            DroneSecretScrubber(secretValues: ["sk-alpha-1111"]),
            DroneSecretScrubber(secretValues: ["sk-beta-2222"]),
            DroneSecretScrubber(secretValues: ["sk-gamma-3333"]),
        ])
        let multiInput = "ok1\nA=sk-alpha-1111\nok2\nB=sk-beta-2222\nC=sk-gamma-3333\nok3\n"
        #expect(combined.scrubText(multiInput) == "ok1\nok2\nok3\n")
    }

    @Test func utf8ContinuationBytesStayOnZeroAllocationFastPathWhileC1ControlsTriggerCanonicalization() {
        let secret = "sk-utf8-c1-secret-77665544"
        let automaton = DroneAhoCorasickAutomaton(patterns: [Array(secret.utf8)])

        // Valid multi-byte UTF-8 containing 0x80...0x9F continuation bytes (✓, ─, │, 🚀, café, ©, 日本語).
        let cleanUTF8 = Data("✓ ─── │ 🚀 café naïve © ° 日本語 status ok\r\n".utf8)
        let cleanResult = cleanUTF8.withUnsafeBytes {
            automaton.scanRawAndDetectControls($0, start: 0, length: $0.count)
        }
        #expect(!cleanResult.matched)
        #expect(!cleanResult.needsCanonicalization, "Valid UTF-8 continuation bytes must NOT trigger VT500 canonicalization")

        // Standalone raw 8-bit C1 CSI (0x9B) and other raw C1 controls MUST trigger canonicalization.
        for c1Byte: UInt8 in [0x80, 0x90, 0x9B, 0x9D, 0x9E, 0x9F] {
            var rawC1 = Data("prefix ".utf8)
            rawC1.append(c1Byte)
            rawC1.append(contentsOf: "31mtext\n".utf8)
            let scan = rawC1.withUnsafeBytes {
                automaton.scanRawAndDetectControls($0, start: 0, length: $0.count)
            }
            #expect(scan.needsCanonicalization, "Standalone 8-bit C1 byte 0x\(String(c1Byte, radix: 16)) must trigger canonicalization")
        }

        // UTF-8 encoded C1 controls (0xC2 0x80..0x9F, e.g. U+009B CSI) MUST also trigger canonicalization!
        for scalar in [UnicodeScalar(0x90)!, UnicodeScalar(0x9B)!, UnicodeScalar(0x9D)!] {
            let utf8C1 = Data("prefix \(scalar)31mtext\n".utf8)
            let scan = utf8C1.withUnsafeBytes {
                automaton.scanRawAndDetectControls($0, start: 0, length: $0.count)
            }
            #expect(scan.needsCanonicalization, "UTF-8 encoded C1 U+\(String(scalar.value, radix: 16)) must trigger canonicalization")
        }

        // End-to-end: raw 0x9B C1 CSI secret split is caught, while 64 KiB clean UTF-8 stays fast & untouched.
        let scrubber = DroneSecretScrubber(secretValues: [secret])
        var splitC1 = Data("ok\nsk-utf8-c1-".utf8)
        splitC1.append(0x9B)
        splitC1.append(contentsOf: "31msecret-77665544\nafter\n".utf8)
        #expect(scrubber.scrubData(splitC1) == Data("ok\nafter\n".utf8))

        let lineUTF8 = Data("✓ ─────── │ 🚀 building swift target cleanly café\n".utf8)
        var payload64K = Data(capacity: 64 * 1_024)
        while payload64K.count < 64 * 1_024 { payload64K.append(lineUTF8) }
        #expect(scrubber.scrubData(payload64K) == payload64K)
    }

    @Test func prefixSafeIdleFlushReleasesSafePromptsHoldsSecretPrefixesAndCatchesCrossFlushBSOverwrite() {
        let secret = "sk-prompt-secret-445566"
        let scrubber = DroneSecretScrubber(secretValues: [secret], includeEncodedVariants: false)
        var streaming = scrubber.makeStreamingScrubber()

        // 1. Clean interactive shell prompt flushes immediately on idle.
        #expect(streaming.scrub(Data("user@host % ".utf8)).isEmpty)
        #expect(streaming.flushIdleSafePartial() == Data("user@host % ".utf8))
        #expect(streaming.flushIdleSafePartial().isEmpty)

        // 2. Colored prompt ending in SGR reset (ground VT500 state, visible ends with ' ') flushes cleanly.
        let coloredPrompt = Data("✓ main % \u{1B}[0m".utf8)
        #expect(streaming.scrub(coloredPrompt).isEmpty)
        #expect(streaming.flushIdleSafePartial() == coloredPrompt)

        // 3. Active secret prefix MUST be held (automaton state != 0).
        #expect(streaming.scrub(Data("tok=sk-prompt-".utf8)).isEmpty)
        #expect(streaming.flushIdleSafePartial().isEmpty)
        #expect(streaming.scrub(Data("secret-445566\nsafe-after\n".utf8)) == Data("safe-after\n".utf8))

        // 4. ANSI-split active secret prefix MUST also be held!
        #expect(streaming.scrub(Data("tok=sk-prompt-\u{1B}[31m".utf8)).isEmpty)
        #expect(streaming.flushIdleSafePartial().isEmpty)
        #expect(streaming.scrub(Data("secret-445566\nok-ansi\n".utf8)) == Data("ok-ansi\n".utf8))

        // 5. Incomplete escape sequence MUST be held.
        #expect(streaming.scrub(Data("prompt \u{1B}[3".utf8)).isEmpty)
        #expect(streaming.flushIdleSafePartial().isEmpty)
        #expect(streaming.scrub(Data("2m ok\n".utf8)) == Data("prompt \u{1B}[32m ok\n".utf8))

        // 6. Cross-flush BS overwrite assembly MUST still be caught via carriedVisiblePrefix!
        #expect(streaming.scrub(Data("sk-prompt-secX".utf8)).isEmpty)
        #expect(streaming.flushIdleSafePartial() == Data("sk-prompt-secX".utf8))
        let tail = streaming.scrub(Data("\u{08}ret-445566\nclean-final\n".utf8))
        #expect(!String(decoding: tail, as: UTF8.self).contains("445566"))
        #expect(tail == Data("clean-final\n".utf8))
    }
}

@Suite("Pre-Buffer Cursor Safety, Generation-Swap Drain & Agent Delta Scrubbing")
struct DroneTerminalScrubberIntegrationTests {
    /// Models Pilot's `DroneTerminalResumeState.ingestLocked` cursor contiguity check.
    private struct ResumeCursorVerifier {
        private(set) var cursor = DroneTerminalCursor.zero
        private(set) var droppedChunks = 0
        private(set) var received = Data()

        mutating func ingest(_ output: DroneOutputBody) -> Bool {
            guard output.sequence == cursor.sequence, output.offset == cursor.offset else {
                droppedChunks += 1
                return false
            }
            cursor = DroneTerminalCursor(output: output)
            received.append(output.data)
            return true
        }
    }

    private struct RegistryTransform: DroneTerminalOutputTransforming, DroneTerminalIdleFlushable {
        let streaming: DroneActiveStreamingScrubber
        var hasPendingData: Bool { streaming.hasPendingData }
        func transform(_ data: Data) -> Data { streaming.scrub(data) }
        func refreshPolicy() -> Data { streaming.refreshPolicy() }
        func transformResyncSnapshot(_ data: Data) -> Data { streaming.scrubResyncSnapshot(data) }
        func flushIdleSafePartial() -> Data { streaming.flushIdleSafePartial() }
        func finish() -> Data { streaming.finish() }
    }

    @Test(arguments: [
        DroneSecretScrubber.Mode.stripLine,
        DroneSecretScrubber.Mode.replaceLine(placeholder: "[X]"),
        DroneSecretScrubber.Mode.replaceLine(placeholder: String(repeating: "R", count: 140)),
    ])
    func preBufferScrubbingPreservesContiguousCursorsAndAcknowledgeUnderLengthMutations(
        mode: DroneSecretScrubber.Mode
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-prebuf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let secret = "sk-cursor-secret-0123456789"
        let registry = DroneActiveSecretScrubberRegistry()
        registry.register(DroneSecretScrubber(secretValues: [secret], mode: mode), for: "job-1")

        let workspaceID = UUID()
        let pairingID = UUID()
        let connectionID = UUID()
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("state", isDirectory: true),
            tmuxExecutable: "/usr/bin/true",
            tmuxSocketName: "prebuf-\(UUID().uuidString.prefix(12))",
            outputTransformFactory: { _ in RegistryTransform(streaming: registry.makeStreamingSession()) }
        )

        let created = try await engine.createSimulatedSession(
            workspaceID: workspaceID,
            pairingID: pairingID
        )
        _ = try await engine.attach(created.sessionID, pairingID: pairingID, connectionID: connectionID, after: .zero)

        var verifier = ResumeCursorVerifier()

        // Feed chunks whose redaction strictly shrinks (stripLine / "[X]") or expands (140-byte placeholder) the byte length.
        try await engine.ingestPreBufferOutput(Data("alpha-1\nleak=".utf8), sessionID: created.sessionID, pairingID: pairingID)
        try await engine.ingestPreBufferOutput(Data("\(secret)\nbeta-2\n".utf8), sessionID: created.sessionID, pairingID: pairingID)
        try await engine.ingestPreBufferOutput(Data("second-\(secret)\r\ngamma-3\n".utf8), sessionID: created.sessionID, pairingID: pairingID)

        let page = try await engine.readOutput(created.sessionID, pairingID: pairingID, connectionID: connectionID, maximumChunks: 64)
        #expect(!page.chunks.isEmpty)

        var lastChunkCursor = verifier.cursor
        for chunk in page.chunks {
            let ingested = verifier.ingest(chunk)
            #expect(ingested, "Chunk sequence/offset desynced after length-changing redaction")
            lastChunkCursor = DroneTerminalCursor(output: chunk)
            try await engine.acknowledge(lastChunkCursor, sessionID: created.sessionID, pairingID: pairingID, connectionID: connectionID)
        }
        #expect(verifier.droppedChunks == 0)

        let outputText = String(decoding: verifier.received, as: UTF8.self)
        #expect(!outputText.contains(secret))
        #expect(outputText.contains("alpha-1\n"))
        #expect(outputText.contains("beta-2\n"))
        #expect(outputText.contains("gamma-3\n"))

        // Detaching and reattaching at the final cursor succeeds with zero outputGap.
        try await engine.detach(created.sessionID, pairingID: pairingID, connectionID: connectionID)
        let reattached = try await engine.attach(
            created.sessionID,
            pairingID: pairingID,
            connectionID: UUID(),
            after: lastChunkCursor
        )
        #expect(reattached.cursor == lastChunkCursor)
        try await engine.close(created.sessionID, pairingID: pairingID)
        await engine.shutdown()
    }

    @Test func generationSwapDrainsBufferedPartialLinesWithZeroSilentLossAndFailClosedOnSecrets() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-genswap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let secretA = "sk-job-alpha-secret-111111"
        let secretB = "sk-job-bravo-secret-222222"
        let registry = DroneActiveSecretScrubberRegistry()
        registry.register(DroneSecretScrubber(secretValues: [secretA]), for: "job-a")

        let workspaceID = UUID()
        let pairingID = UUID()
        let connectionID = UUID()
        let engine = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("state", isDirectory: true),
            tmuxExecutable: "/usr/bin/true",
            tmuxSocketName: "genswap-\(UUID().uuidString.prefix(12))",
            outputTransformFactory: { _ in RegistryTransform(streaming: registry.makeStreamingSession()) }
        )

        let created = try await engine.createSimulatedSession(
            workspaceID: workspaceID,
            pairingID: pairingID
        )
        _ = try await engine.attach(created.sessionID, pairingID: pairingID, connectionID: connectionID, after: .zero)

        // 1. Buffer an incomplete safe partial line while job-a is active.
        try await engine.ingestPreBufferOutput(Data("prompt> partial-line".utf8), sessionID: created.sessionID, pairingID: pairingID)

        // 2. Start unrelated job-b (generation bump) and refresh transforms — partial line must NOT be dropped.
        registry.register(DroneSecretScrubber(secretValues: [secretB]), for: "job-b")
        await engine.refreshOutputTransforms()

        // 3. Complete the line -> full text arrives intact!
        try await engine.ingestPreBufferOutput(Data("-completed\n".utf8), sessionID: created.sessionID, pairingID: pairingID)
        let page1 = try await engine.readOutput(created.sessionID, pairingID: pairingID, connectionID: connectionID)
        let text1 = String(decoding: page1.chunks.reduce(into: Data()) { $0.append($1.data) }, as: UTF8.self)
        #expect(text1.contains("prompt> partial-line-completed\n"))

        // 4. Buffer an interactive prompt without newline, then stop all jobs -> safe prompt flushes immediately!
        try await engine.ingestPreBufferOutput(Data("user@mini % ".utf8), sessionID: created.sessionID, pairingID: pairingID)
        registry.remove(for: "job-a")
        registry.remove(for: "job-b")
        await engine.refreshOutputTransforms()
        let page2 = try await engine.readOutput(created.sessionID, pairingID: pairingID, connectionID: connectionID)
        let text2 = String(decoding: page2.chunks.reduce(into: Data()) { $0.append($1.data) }, as: UTF8.self)
        #expect(text2.contains("user@mini % "))

        // 5. Fail-closed: if a buffered partial line already contains an active secret when its job stops,
        // draining must suppress it rather than leaking it.
        registry.register(DroneSecretScrubber(secretValues: [secretA]), for: "job-c")
        await engine.refreshOutputTransforms()
        try await engine.ingestPreBufferOutput(Data("unterminated=\(secretA)".utf8), sessionID: created.sessionID, pairingID: pairingID)
        registry.remove(for: "job-c")
        await engine.refreshOutputTransforms()
        try await engine.ingestPreBufferOutput(Data("-tail\nsafe-final\n".utf8), sessionID: created.sessionID, pairingID: pairingID)
        let page3 = try await engine.readOutput(created.sessionID, pairingID: pairingID, connectionID: connectionID)
        let text3 = String(decoding: page3.chunks.reduce(into: Data()) { $0.append($1.data) }, as: UTF8.self)
        #expect(!text3.contains(secretA))
        #expect(!text3.contains("-tail"))
        #expect(text3.contains("safe-final\n"))

        try await engine.close(created.sessionID, pairingID: pairingID)
        await engine.shutdown()
    }

    @Test func terminalEngineUnscopedPromptHasZeroHoldAndScopedSecretSessionFlushesIdlePromptIn25ms() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-prompt-flush-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)

        let workspaceID = UUID()
        let pairingID = UUID()
        let connectionID = UUID()

        // 1. Unscoped terminal engine (no global outputTransformFactory) delivers prompts with 0 ms hold.
        let unscoped = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("state-unscoped", isDirectory: true),
            tmuxExecutable: "/usr/bin/true"
        )
        let plainSession = try await unscoped.createSimulatedSession(workspaceID: workspaceID, pairingID: pairingID)
        _ = try await unscoped.attach(plainSession.sessionID, pairingID: pairingID, connectionID: connectionID, after: .zero)
        try await unscoped.ingestPreBufferOutput(Data("user@mini % ".utf8), sessionID: plainSession.sessionID, pairingID: pairingID)
        let immediatePage = try await unscoped.readOutput(plainSession.sessionID, pairingID: pairingID, connectionID: connectionID)
        let immediateText = String(decoding: immediatePage.chunks.reduce(into: Data()) { $0.append($1.data) }, as: UTF8.self)
        #expect(immediateText == "user@mini % ")
        await unscoped.shutdown()

        // 2. Scoped secret-bearing terminal flushes safe idle prompt within 25 ms while still redacting secrets.
        let secret = "sk-idle-flush-secret-889900"
        let registry = DroneActiveSecretScrubberRegistry()
        registry.register(DroneSecretScrubber(secretValues: [secret], includeEncodedVariants: false), for: "secret-job")
        let scoped = try DroneTerminalEngine(
            workspaces: [workspaceID: workspace],
            stateDirectory: root.appendingPathComponent("state-scoped", isDirectory: true),
            tmuxExecutable: "/usr/bin/true",
            outputTransformFactory: { _ in RegistryTransform(streaming: registry.makeStreamingSession()) }
        )
        let secretSession = try await scoped.createSimulatedSession(workspaceID: workspaceID, pairingID: pairingID)
        _ = try await scoped.attach(secretSession.sessionID, pairingID: pairingID, connectionID: connectionID, after: .zero)
        try await scoped.ingestPreBufferOutput(Data("agent> ".utf8), sessionID: secretSession.sessionID, pairingID: pairingID)

        // Wait up to 500 ms for the 25 ms idle flush timer to deliver the prompt without any newline.
        var promptReceived = ""
        let deadline = ContinuousClock.now + .milliseconds(500)
        while ContinuousClock.now < deadline {
            let page = try await scoped.readOutput(secretSession.sessionID, pairingID: pairingID, connectionID: connectionID)
            promptReceived += String(decoding: page.chunks.reduce(into: Data()) { $0.append($1.data) }, as: UTF8.self)
            if promptReceived.contains("agent> ") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(promptReceived == "agent> ")

        // Secret line following the flushed prompt is still stripped completely.
        try await scoped.ingestPreBufferOutput(Data("leak=\(secret)\ndone\n".utf8), sessionID: secretSession.sessionID, pairingID: pairingID)
        let afterPage = try await scoped.readOutput(secretSession.sessionID, pairingID: pairingID, connectionID: connectionID)
        let afterText = String(decoding: afterPage.chunks.reduce(into: Data()) { $0.append($1.data) }, as: UTF8.self)
        #expect(!afterText.contains(secret))
        #expect(afterText == "done\n")
        await scoped.shutdown()
    }

    @Test func agentSessionManagerScrubsOnlyNewlyAppendedScrollbackDeltasOnce() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-delta-scrub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let binDir = sandbox.appendingPathComponent("bin", isDirectory: true)
        let workDir = sandbox.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let harnessURL = binDir.appendingPathComponent("claude")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: harnessURL)
        try DroneFileSystem.setMode(0o755, for: harnessURL)

        let secret = "sk-agent-delta-secret-55443322"
        let scrubber = DroneSecretScrubber(secretValues: [secret])
        let scrubbedByteCounts = Mutex<[Int]>([])

        let tmuxStub = GrowingCaptureTmuxStub()
        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let quotaGate = try DroneAgentQuotaGate()
        let manager = try DroneAgentSessionManager(
            registry: registry,
            quotaGate: quotaGate,
            tmux: tmuxStub,
            outputScrubber: { data in
                scrubbedByteCounts.withLock { $0.append(data.count) }
                return scrubber.scrubData(data)
            }
        )

        let controllerID = UUID()
        let grant = DroneAgentGrantContext(controllerID: controllerID, grantedPermissions: .agent, expiresAt: nil)
        let request = DroneAgentLaunchRequest(
            jobId: "delta-scrub-job",
            workspaceId: "ws-delta",
            workingDirectory: workDir,
            harnessName: "claude-code",
            templateVariables: ["prompt": "test"]
        )
        _ = try await manager.launch(request, grant: grant)

        // Tick 1: large initial capture (64 KiB + secret line).
        let bigBlock = String(repeating: "log-line-0123456789abcdef0123456789abcdef\n", count: 1_500)
        let tick1Capture = "\(bigBlock)secret=\(secret)\nphase1-end\n"
        tmuxStub.setCapture(Data(tick1Capture.utf8), isRunning: true)

        let r1 = try await manager.refreshAndReadScrollback(
            jobId: "delta-scrub-job",
            controllerID: controllerID,
            grant: grant,
            afterByteOffset: 0,
            maxBytes: 128 * 1_024
        )
        let r1Text = String(decoding: r1.chunk.data, as: UTF8.self)
        #expect(r1Text.contains("phase1-end\n") && !r1Text.contains(secret))

        // Tick 2: identical capture (no new bytes) -> scrubber must NOT be invoked at all!
        let r2 = try await manager.refreshAndReadScrollback(
            jobId: "delta-scrub-job",
            controllerID: controllerID,
            grant: grant,
            afterByteOffset: r1.chunk.nextByteOffset
        )
        #expect(r2.chunk.data.isEmpty)

        // Tick 3: append a small 80-byte delta containing another secret line + safe footer.
        let delta3 = "leak2=\(secret)\nphase2-complete\n"
        tmuxStub.setCapture(Data((tick1Capture + delta3).utf8), isRunning: false)

        let r3 = try await manager.refreshAndReadScrollback(
            jobId: "delta-scrub-job",
            controllerID: controllerID,
            grant: grant,
            afterByteOffset: r1.chunk.nextByteOffset
        )
        let r3Text = String(decoding: r3.chunk.data, as: UTF8.self)
        #expect(r3Text == "phase2-complete\n")
        #expect(r3.chunk.isFinal)

        // Verify scrubber ran ONLY twice (Tick 1 initial + Tick 3 small delta), NEVER re-scrubbing the 64 KiB history.
        let counts = scrubbedByteCounts.withLock { $0 }
        #expect(counts.count == 2)
        #expect(counts[0] == tick1Capture.utf8.count)
        #expect(counts[1] == delta3.utf8.count)
    }
}

private final class GrowingCaptureTmuxStub: DroneAgentTmuxControlling {
    private struct State: Sendable {
        var capture = Data()
        var isRunning = true
    }

    private let state = Mutex(State())

    func setCapture(_ data: Data, isRunning: Bool) {
        state.withLock {
            $0.capture = data
            $0.isRunning = isRunning
        }
    }

    func launchDetached(
        target _: DroneAgentTmuxTarget,
        command _: DroneResolvedAgentCommand,
        workingDirectory _: String,
        columns _: UInt16,
        rows _: UInt16,
        environment _: [String: String],
        historyLimit _: Int
    ) throws {}

    func paneStatus(target _: DroneAgentTmuxTarget, environment _: [String: String]) throws -> DroneAgentTmuxPaneStatus {
        let running = state.withLock { $0.isRunning }
        return DroneAgentTmuxPaneStatus(isRunning: running, exitCode: running ? nil : 0, panePID: 1234, currentCommand: "claude")
    }

    func captureScrollback(
        target _: DroneAgentTmuxTarget,
        environment _: [String: String],
        preserveEscapeSequences _: Bool,
        outputLimit: Int
    ) throws -> Data {
        state.withLock { Data($0.capture.prefix(outputLimit)) }
    }

    func sendInput(_: Data, target _: DroneAgentTmuxTarget, environment _: [String: String]) throws {}
    func interrupt(target _: DroneAgentTmuxTarget, environment _: [String: String]) throws {}
    func terminate(target _: DroneAgentTmuxTarget, environment _: [String: String]) throws {}
}
