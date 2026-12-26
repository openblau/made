import CryptoKit
import Foundation
import XCTest

final class DroneProgramResumeTests: XCTestCase {
    private let owner = DroneResumeOwner(pid: 77, uid: 501, startSeconds: 100, startMicroseconds: 481)
    private let now: Int64 = 1_800_000_000
    private let token = "local-fixture-token"
    private func report(_ fields: String, token: String? = nil) -> [UInt8] {
        let hash = SHA256.hash(data: Data((fields + ":" + (token ?? self.token)).utf8))
        let digest = hash.map { String(format: "%02x", $0) }.joined()
        return Array((fields + ":mac=" + digest).utf8)
    }

    func testAuthenticationFreshnessAndOwnershipPrecedeRejection() throws {
        var verifier = try XCTUnwrap(DroneProgramResumeVerifier(token: token))
        let argv = Data("codex".utf8).base64EncodedString()
        let normal = "pid=77:time=\(now):argv=\(argv),"
        let valid = verifier.inspect(report(normal)[...], now: now) { _ in self.owner }
        XCTAssertEqual(valid, .command(owner, argv: ["codex", ""], cwd: nil))
        for invalid in [report(normal, token: "other-pty"), report("pid=77:time=\(now - 1):argv=?"), report("pid=77:time=\(now + 61):clear=1")] {
            XCTAssertEqual(verifier.inspect(invalid[...], now: now) { _ in self.owner }, .ignored)
        }
        let malformed = report("pid=77:time=\(now):argv=YQ=:cwd=Lw==")
        XCTAssertEqual(verifier.inspect(malformed[...], now: now) { _ in nil }, .ignored)
        XCTAssertEqual(verifier.inspect(malformed[...], now: now) { _ in self.owner }, .rejected(owner))
        let misplaced = report("pid=77:time=\(now + 1):mac=unexpected:clear=1")
        XCTAssertEqual(verifier.inspect(misplaced[...], now: now) { _ in self.owner }, .ignored)
        let clear = report("pid=77:time=\(now):clear=1")
        XCTAssertEqual(verifier.inspect(clear[...], now: now) { _ in self.owner }, .clear(owner))
        let newerMalformed = report("pid=77:time=\(now + 1):argv=!")
        XCTAssertEqual(verifier.inspect(newerMalformed[...], now: now) { _ in self.owner }, .rejected(owner))
        XCTAssertEqual(verifier.inspect(report(normal)[...], now: now) { _ in self.owner }, .ignored)
    }

    func testPolicyReconstructsOnlyAllowedArgumentsAndStripsDroppedValues() throws {
        let directory = FileManager.default.temporaryDirectory.path
        let session = UUID().uuidString
        let policy = DroneResumePolicy(rules: ["agent": .init(command: ["resume", "<uuid>"], flags: [
            "--model": .init(action: .keep, values: ["<name>"]), "--legacy": .init(action: .drop, values: ["<id>"]),
            "--dangerously-skip-permissions": .init(action: .drop), "--script": .init(action: .refuse)
        ], except: ["exec"])])
        try policy.validate()
        let allowed = ["agent", "resume", session]
        XCTAssertEqual(try policy.reconstruct(argv: allowed + ["--legacy", "old", "--model", "sonnet", "--dangerously-skip-permissions"],
                                              directory: directory, workspace: directory), allowed + ["--model", "sonnet"])
        let kept = allowed + ["--model", "sonnet"]
        XCTAssertNoThrow(try policy.verifyLaunch(arguments: ["--model", "sonnet"], report: kept, directory: directory, workspace: directory))
        XCTAssertThrowsError(try policy.verifyLaunch(arguments: [], report: kept, directory: directory, workspace: directory))
        XCTAssertThrowsError(try policy.verifyLaunch(arguments: ["exec"], report: allowed, directory: directory, workspace: directory))
        for (tail, reason) in [(["exec"], DroneResumeTrustReason.wordExcepted), (["--model", "../secret"], .flagValue),
                               (["--script"], .flagNotListed), (["--unknown"], .flagNotListed), (["anything"], .extraArgument)] {
            XCTAssertThrowsError(try policy.reconstruct(argv: allowed + tail, directory: directory, workspace: directory)) {
                XCTAssertEqual($0 as? DroneResumeTrustReason, reason)
            }
        }
        XCTAssertThrowsError(try DroneResumePolicy(defaultsEnabled: false).reconstruct(argv: ["codex", "resume", session],
                                                                                        directory: directory, workspace: directory))
    }

    func testMetadataIsRemovedAtEveryChunkBoundary() {
        let payload = report("pid=77:time=\(now):clear=1")
        let frame = Data("before\u{1b}]7577;".utf8) + Data(payload) + Data("\u{1b}\\after".utf8)
        for split in 0...frame.count {
            var parser = DroneOSCInterceptor()
            var reports: [[UInt8]] = []
            var output = Data()
            for chunk in [Data(frame.prefix(split)), Data(frame.dropFirst(split))] {
                _ = parser.consume(chunk, resume: { reports.append(Array($0)) }, scrub: { $0 })
                output += parser.displayBytes(chunk)
            }
            XCTAssertEqual(reports, [payload])
            XCTAssertEqual(output, Data("beforeafter".utf8))
        }
    }
}
