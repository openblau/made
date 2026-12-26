import Foundation
import Testing

struct DroneProgramStatusTests {
    private func report(_ payload: String) -> Data { Data(("\u{1b}]" + payload + "\u{1b}\\").utf8) }

    @Test func statusSurvivesEverySplitWithFilteredText() {
        let message = Data("masked\u{202e}word".utf8).base64EncodedString()
        let raw = report("7501;state=working:app=build") + report("7501;state=blocked:id=lint:kind=question:msg=" + message)
        for split in 0...raw.count {
            var parser = DroneOSCInterceptor()
            let scrub: (String) -> String = { $0.replacingOccurrences(of: "masked", with: "***") }
            _ = parser.consume(Data(raw.prefix(split)), scrub: scrub)
            _ = parser.consume(Data(raw.dropFirst(split)), scrub: scrub)
            #expect(parser.snapshot.last?.app == "build")
            #expect(parser.snapshot.last?.message == "***word")
            #expect(DroneProgramStatusSnapshot(revision: parser.revision, records: parser.snapshot).aggregate == .blocked)
        }
    }

    @Test func displayFilterSeparatesPrivateRecordsFromOtherVTSequences() {
        let publicBytes = report("0;build")
        let raw = Data("head".utf8) + publicBytes + report("7501;state=blocked:msg=c2VjcmV0") + Data("tail".utf8)
        for split in 0...raw.count {
            var interceptor = DroneOSCInterceptor()
            let filtered = interceptor.displayBytes(raw.prefix(split)) + interceptor.displayBytes(raw.dropFirst(split))
            #expect(filtered == Data("head".utf8) + publicBytes + Data("tail".utf8))
        }
    }

    @Test func lifecycleAndCapabilityRepliesAreBounded() {
        var parser = DroneOSCInterceptor()
        let scrub: (String) -> String = { $0 }
        for body in ["7501;state=working:app=test", "7501;state=done:id=a/b", "7501;state=working:id=a", "7501;state=done:id=/"] {
            _ = parser.consume(report(body), scrub: scrub)
        }
        #expect(parser.snapshot.count == 3)
        _ = parser.consume(report("9;4;2;10"), scrub: scrub)
        #expect(parser.snapshot.first?.state == .working)
        _ = parser.consume(report("133;A"), scrub: scrub)
        #expect(parser.snapshot.map(\.id) == ["a/b"])
        let queries = (0..<12).reduce(into: Data()) { data, _ in data.append(report("7501;?")) }
        #expect(parser.consume(queries, scrub: scrub) == 8)
        _ = parser.consume(Data("\u{1b}c".utf8), scrub: scrub)
        #expect(!parser.ignoreOSC9_4Mapping && parser.snapshot.isEmpty)
    }

    @Test func capAndControlViolationsDiscardEntireReport() {
        var parser = DroneOSCInterceptor()
        _ = parser.consume(report("7501;state=working:msg=Cg=="), scrub: { $0 })
        _ = parser.consume(report("7501;state=working:title=" + String(repeating: "Q", count: 4096)), scrub: { $0 })
        #expect(parser.snapshot.isEmpty)
        for id in 0...256 { _ = parser.consume(report("7501;state=working:id=child" + String(id)), scrub: { $0 }) }
        #expect(parser.snapshot.count == 256)
        #expect(parser.snapshot.first?.id == "child1")
    }
}
