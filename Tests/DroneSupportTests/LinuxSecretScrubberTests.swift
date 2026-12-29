import DroneSupport
import Foundation
import Testing

@Suite("Linux O(N) Aho-Corasick Secret Scrubber (#562)")
struct LinuxSecretScrubberTests {

    @Test("Scrubs ASCII multi-secret lines while preserving clean lines and CRLF/LF endings")
    func asciiMultiSecretScrubbing() {
        let scrubber = DroneLinuxSecretScrubber(
            secretValues: ["sk-live-alpha-1111", "ghp_betaToken2222", "aws_gamma_secret_3333"],
            mode: .replaceLine(placeholder: "[REDACTED]")
        )
        let input = "step 1: ok\nleaked sk-live-alpha-1111 here\r\nstep 2: clean\nkey=ghp_betaToken2222\nfinal clean"
        let scrubbed = scrubber.scrubText(input)
        #expect(scrubbed == "step 1: ok\n[REDACTED]\r\nstep 2: clean\n[REDACTED]\nfinal clean")

        let stripScrubber = DroneLinuxSecretScrubber(
            secretValues: ["sk-live-alpha-1111"],
            mode: .stripLine
        )
        #expect(stripScrubber.scrubText("keep-1\nsecret sk-live-alpha-1111\nkeep-2\n") == "keep-1\nkeep-2\n")
    }

    @Test("Respects UTF-8 continuation bytes without false VT500 canonicalization triggers")
    func utf8ContinuationBytesNoFalseVT500Trigger() {
        let scrubber = DroneLinuxSecretScrubber(secretValues: ["sk-prod-secret-9999"])

        // ✓ = E2 9C 93 (contains 0x9C which is C1 ST if misparsed!)
        // 🚀 = F0 9F 9A 80 (contains 0x9F, 0x9A, 0x80 — all in 0x80...0x9F!)
        // © = C2 A9 (0xC2 prefix followed by printable Latin-1, NOT C1!)
        let utf8CleanLines = [
            "✓ Build succeeded 🚀 日本語テスト © 2026\n",
            "status: ✓ café résumé naïve\r\n",
            "🚀 deploying release v2.0 — done!\n",
        ]
        for line in utf8CleanLines {
            let lineData = Data(line.utf8)
            #expect(!scrubber.requiresVT500Canonicalization(for: lineData), "False VT500 trigger on valid UTF-8: \(line)")
            #expect(scrubber.scrubText(line) == line)
        }

        // Real UTF-8 C1 control (U+009B = C2 9B) MUST still trigger VT500 canonicalization!
        let utf8C1Line = Data([0x61, 0xC2, 0x9B, 0x33, 0x31, 0x6D, 0x0A]) // a + UTF8-CSI + 31m + \n
        #expect(scrubber.requiresVT500Canonicalization(for: utf8C1Line))

        // UTF-8 emoji + secret on same line scrubs that line while leaving neighbor UTF-8 untouched
        let mixed = "✓ clean 🚀\n🚀 token=sk-prod-secret-9999 ✓\n日本語 OK\n"
        #expect(scrubber.scrubText(mixed) == "✓ clean 🚀\n[REDACTED]\n日本語 OK\n")
    }

    @Test("Detects and scrubs ANSI/ECMA-48 escape-split, OSC-split, BS-overwritten, CR-overwritten, and encoded secrets")
    func ansiSplitOverwriteAndEncodedSecrets() {
        let secret = "sk-live-supersecret-42"
        let scrubber = DroneLinuxSecretScrubber(secretValues: [secret])

        // ANSI CSI SGR color split right through the middle of the secret
        let csiSplit = "out: sk-live-\u{1B}[31msuper\u{1B}[0msecret-42\n"
        #expect(scrubber.scrubText(csiSplit) == "[REDACTED]\n")

        // OSC title sequence injected inside the secret
        let oscSplit = "sk-live\u{1B}]0;title\u{07}-supersecret-42\n"
        #expect(scrubber.scrubText(oscSplit) == "[REDACTED]\n")

        // 8-bit CSI (0x9B) split
        var c1Split = Data("sk-live-".utf8)
        c1Split.append(contentsOf: [0x9B, 0x31, 0x6D]) // 8-bit CSI 1m
        c1Split.append(contentsOf: "supersecret-42\n".utf8)
        #expect(String(decoding: scrubber.scrubData(c1Split), as: UTF8.self) == "[REDACTED]\n")

        // Backspace overwrite evasion: "sk-live-superX\bsecret-42"
        let bsEvasion = "sk-live-superX\u{08}secret-42\n"
        #expect(scrubber.scrubText(bsEvasion) == "[REDACTED]\n")

        // Carriage-return overwrite evasion
        let crEvasion = "innocent-prefix-placeholder\rsk-live-supersecret-42\n"
        #expect(scrubber.scrubText(crEvasion) == "[REDACTED]\n")

        // Base64 & hex encoded variants
        let b64 = Data(secret.utf8).base64EncodedString()
        #expect(scrubber.scrubText("encoded=\(b64)\n") == "[REDACTED]\n")
        let hex = Data(secret.utf8).map { String(format: "%02x", $0) }.joined()
        #expect(scrubber.scrubText("hex=\(hex)\n") == "[REDACTED]\n")
    }

    @Test("Scales O(N) across many patterns and large output")
    func linearScalingWithManyPatterns() {
        let secrets = (0 ..< 256).map { "secret-token-value-\(String(format: "%04d", $0))-xyz" }
        let scrubber = DroneLinuxSecretScrubber(secretValues: secrets, includeEncodedVariants: false)

        var lines: [String] = []
        lines.reserveCapacity(1_000)
        for i in 0 ..< 1_000 {
            if i == 500 {
                lines.append("leaked \(secrets[199]) on line 500\n")
            } else {
                lines.append("log line \(i): compiling module ✓ 🚀 status=ok elapsed=12ms\n")
            }
        }
        let payload = Data(lines.joined().utf8)
        let started = ContinuousClock.now
        let scrubbed = scrubber.scrubData(payload)
        let elapsed = started.duration(to: .now)

        let text = String(decoding: scrubbed, as: UTF8.self)
        #expect(!text.contains(secrets[199]))
        #expect(text.contains("[REDACTED]\n"))
        #expect(text.contains("log line 0:"))
        #expect(text.contains("log line 999:"))
        #expect(elapsed < .seconds(2))
    }
}
