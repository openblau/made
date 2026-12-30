import Foundation
import XCTest
@testable import Pilot

final class AirPlayReceiverTests: XCTestCase {
    private func message(_ kind: UInt8, _ payload: [UInt8] = []) -> Data {
        let length = UInt32(payload.count + 1)
        return Data([UInt8(length >> 24), UInt8((length >> 16) & 255),
                     UInt8((length >> 8) & 255), UInt8(length & 255), kind] + payload)
    }

    func testEverySplitInHeaderAndPINIsReassembled() throws {
        let bytes = message(2, Array("0123".utf8))
        for split in 0...bytes.count {
            var decoder = AirPlayPacketDecoder()
            let first = try decoder.append(bytes.prefix(split))
            let second = try decoder.append(bytes.suffix(bytes.count - split))
            XCTAssertEqual(first + second, [AirPlayPacket(kind: .pin, payload: Data("0123".utf8))])
            try decoder.finish()
        }
    }

    func testMultiplePacketsAndByteAtATimeDelivery() throws {
        let bytes = message(1) + message(2, Array("9999".utf8)) + message(5)
        var decoder = AirPlayPacketDecoder()
        var packets: [AirPlayPacket] = []
        for byte in bytes { packets += try decoder.append(Data([byte])) }
        XCTAssertEqual(packets.map(\.kind), [.ready, .pin, .heartbeat])
        try decoder.finish()
    }

    func testRejectsInvalidLengthsKindsAndPINs() {
        let invalid = [Data([0, 0, 0, 0]), Data([255, 255, 255, 255]),
                       message(99), message(1, [0]), message(2, [48, 48]),
                       message(2, Array("abcd".utf8)), message(3), message(7), message(7, [0, 0, 0]),
                       message(7, [0, 0, 0, 0, 0])]
        for bytes in invalid {
            var decoder = AirPlayPacketDecoder()
            XCTAssertThrowsError(try decoder.append(bytes))
        }
    }

    func testTruncatedMessageAtEOFIsRejected() throws {
        var decoder = AirPlayPacketDecoder()
        XCTAssertTrue(try decoder.append(Data([0, 0, 0, 20, 3, 1])).isEmpty)
        XCTAssertThrowsError(try decoder.finish())
    }

    func testDiscoveryErrorSurvivesFragmentation() throws {
        let bytes = message(7, [255, 254, 255, 221]) // DNSService registration not permitted (-65571).
        for split in 0...bytes.count {
            var decoder = AirPlayPacketDecoder()
            let packets = try decoder.append(bytes.prefix(split)) + decoder.append(bytes.suffix(bytes.count - split))
            XCTAssertEqual(packets, [AirPlayPacket(kind: .discoveryFailure, payload: Data([255, 254, 255, 221]))])
            try decoder.finish()
        }
    }

    func testDiscoveryDenialIsReportedBeforeChildExitWithoutHanging() async {
        let worker = shell("printf '\\000\\000\\000\\005\\007\\377\\376\\377\\335'; sleep 2")
        await assertFinishes(worker)
        guard case .failed(let reason) = worker.snapshot else { return XCTFail("Expected discovery denial") }
        XCTAssertTrue(reason.contains("service registration"), reason)
        XCTAssertTrue(reason.contains("-65571"), reason)
    }

    func testLocalNetworkDenialExplainsHowToGrantAccess() async {
        let worker = shell("printf '\\000\\000\\000\\005\\007\\377\\376\\377\\336'; exit 69")
        await assertFinishes(worker)
        guard case .failed(let reason) = worker.snapshot else { return XCTFail("Expected permission denial") }
        XCTAssertTrue(reason.contains("Privacy & Security > Local Network"), reason)
    }

    func testStaleBonjourMetadataReportsRegistrationError() async {
        let worker = shell("printf '\\000\\000\\000\\005\\007\\377\\376\\377\\355'; exit 69")
        await assertFinishes(worker)
        guard case .failed(let reason) = worker.snapshot else { return XCTFail("Expected metadata rejection") }
        XCTAssertTrue(reason.contains("service registration"), reason)
        XCTAssertTrue(reason.contains("-65555"), reason)
    }

    func testOversizedReadAndMessageFloodAreRejected() {
        var decoder = AirPlayPacketDecoder()
        XCTAssertThrowsError(try decoder.append(Data(repeating: 0, count: 65_537)))
        decoder = AirPlayPacketDecoder()
        let flood = (0..<1025).reduce(into: Data()) { result, _ in result.append(message(5)) }
        XCTAssertThrowsError(try decoder.append(flood))
    }

    func testH264ConvertsBothStartCodeLengthsAndExtractsConfiguration() throws {
        let packet = try AirPlayH264AccessUnit(Data([
            0, 0, 0, 1, 0x67, 42, 0, 0, 1, 0x68, 23,
            0, 0, 0, 1, 0x65, 99, 0, 0, 1, 0x61, 88
        ]))
        XCTAssertEqual(packet.parameterSets, [Data([0x67, 42]), Data([0x68, 23])])
        XCTAssertEqual(packet.sample, Data([0, 0, 0, 2, 0x65, 99, 0, 0, 0, 2, 0x61, 88]))
        XCTAssertTrue(packet.isKeyframe)
    }

    func testH264InterframeIsNotKeyframe() throws {
        let packet = try AirPlayH264AccessUnit(Data([0, 0, 1, 0x61, 7]))
        XCTAssertFalse(packet.isKeyframe)
        XCTAssertTrue(packet.parameterSets.isEmpty)
    }

    func testH264RejectsEmptyMissingAndInvalidNALHeaders() {
        for bytes: [UInt8] in [[], [0, 1, 2], [0, 0, 1], [0, 0, 1, 0xFF], [0, 0, 1, 0, 0, 1, 0x65]] {
            XCTAssertThrowsError(try AirPlayH264AccessUnit(Data(bytes)))
        }
    }

    func testWatchdogBoundsStartupHeartbeatPartialPacketAndPairing() {
        var watchdog = AirPlayWatchdog(started: 10, lastHeartbeat: 10)
        XCTAssertNil(watchdog.failure(at: 19))
        XCTAssertNotNil(watchdog.failure(at: 21))
        watchdog.ready = true
        watchdog.lastHeartbeat = 20
        XCTAssertNil(watchdog.failure(at: 24))
        XCTAssertNotNil(watchdog.failure(at: 26))
        watchdog.lastHeartbeat = 1000
        watchdog.partialMessageSince = 990
        XCTAssertNotNil(watchdog.failure(at: 1000))
        watchdog.partialMessageSince = nil
        watchdog.pairingSince = 900
        XCTAssertNotNil(watchdog.failure(at: 1000))
        watchdog.pairingSince = nil
        XCTAssertNil(watchdog.failure(at: 1000), "A healthy idle listener must not time out")
        watchdog.lastPeerActivity = 969
        XCTAssertNotNil(watchdog.failure(at: 1000), "A live helper must not hide a stalled device")
        watchdog.lastPeerActivity = 990
        XCTAssertNil(watchdog.failure(at: 1000), "Device feedback keeps a static screen connected")
    }

    func testMissingExecutableFailsWithoutHanging() async {
        let worker = AirPlayReceiverWorker()
        worker.run(executable: URL(fileURLWithPath: "/nonexistent/cockpit-receiver"), arguments: [], consume: { _ in false })
        await assertFinishes(worker)
        guard case .failed = worker.snapshot else { return XCTFail("Expected launch failure") }
    }

    func testCancellationTerminatesChildIgnoringSIGTERM() async {
        let worker = shell("trap '' TERM; printf '\\000\\000\\000\\001\\001'; while :; do sleep 1; done")
        await waitForReady(worker)
        worker.cancel()
        await assertFinishes(worker)
        XCTAssertEqual(worker.snapshot, .stopped)
    }

    func testInheritedPipeDoesNotKeepWorkerAliveAfterChildExit() async {
        // Descendant outlives the shell and keeps stdout open; EOF is not a deadline.
        let worker = shell("sleep 2 & exit 0")
        await assertFinishes(worker, timeout: 1)
        guard case .failed = worker.snapshot else { return XCTFail("Expected unexpected exit") }
    }

    func testMalformedHelperOutputFailsWithoutWaitingForExit() async {
        let worker = shell("printf '\\377\\377\\377\\377'; sleep 2")
        await assertFinishes(worker)
        guard case .failed = worker.snapshot else { return XCTFail("Expected invalid protocol failure") }
    }

    func testMainActorRemainsResponsiveWhileReceiverIsStalled() async {
        let worker = shell("trap '' TERM; while :; do sleep 1; done")
        let event = expectation(description: "UI queue remains responsive")
        DispatchQueue.main.async { event.fulfill() }
        await fulfillment(of: [event], timeout: 1)
        worker.cancel()
        await assertFinishes(worker)
    }

    func testZeroCopyVisitorMatchesArrayDecoderAcrossFragmentedReads() throws {
        let payload = [UInt8](repeating: 0x5A, count: 128)
        let bytes = message(1) + message(2, Array("4242".utf8)) + message(3, payload) + message(5)
        var arrayDecoder = AirPlayPacketDecoder()
        var visitorDecoder = AirPlayPacketDecoder()
        var expected: [AirPlayPacket] = []
        var visited: [AirPlayPacket] = []

        var offset = 0
        while offset < bytes.count {
            let end = min(offset + 7, bytes.count)
            let chunk = bytes.subdata(in: offset..<end)
            expected += try arrayDecoder.append(chunk)
            try chunk.withUnsafeBytes { raw in
                _ = try visitorDecoder.append(raw) { kind, slice in
                    visited.append(AirPlayPacket(kind: kind, payload: slice.isEmpty ? Data() : Data(slice)))
                    return true
                }
            }
            offset = end
        }
        try arrayDecoder.finish()
        try visitorDecoder.finish()
        XCTAssertEqual(visited, expected)
    }

    func testTerminateProcessIsNonBlockingAndEscalatesToSIGKILL() async throws {
        // 1. Cooperating child exits via kernel event notification without waiting out gracePeriod.
        let fast = Process()
        let fastReadyPipe = Pipe()
        fast.executableURL = URL(fileURLWithPath: "/bin/sh")
        fast.arguments = ["-c", "printf R; exec sleep 30"]
        fast.standardOutput = fastReadyPipe
        fast.standardError = FileHandle.nullDevice
        try fast.run()
        try fastReadyPipe.fileHandleForWriting.close()
        _ = try fastReadyPipe.fileHandleForReading.read(upToCount: 1)

        let fastExited = expectation(description: "SIGTERM child notifies immediately")
        let fastStart = ContinuousClock.now
        AirPlayReceiverWorker.terminateProcess(fast, gracePeriod: .seconds(2)) {
            fastExited.fulfill()
        }
        XCTAssertLessThan(fastStart.duration(to: .now), .milliseconds(50), "terminateProcess must not block caller")
        await fulfillment(of: [fastExited], timeout: 1)
        XCTAssertLessThan(fastStart.duration(to: .now), .seconds(1), "Event-driven exit must not wait out gracePeriod")

        // 2. Child ignoring SIGTERM does not block caller and gets SIGKILLed after gracePeriod.
        let stubborn = Process()
        let stubbornReadyPipe = Pipe()
        stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Print one byte AFTER installing the SIGTERM trap so SIGTERM is guaranteed to be ignored.
        stubborn.arguments = ["-c", "trap '' TERM; printf R; while :; do sleep 1; done"]
        stubborn.standardOutput = stubbornReadyPipe
        stubborn.standardError = FileHandle.nullDevice
        try stubborn.run()
        try stubbornReadyPipe.fileHandleForWriting.close()
        let readyByte = try stubbornReadyPipe.fileHandleForReading.read(upToCount: 1)
        XCTAssertEqual(readyByte, Data("R".utf8))

        let stubbornExited = expectation(description: "Stubborn child is SIGKILLed at deadline")
        let stubbornStart = ContinuousClock.now
        AirPlayReceiverWorker.terminateProcess(stubborn, gracePeriod: .milliseconds(150)) {
            stubbornExited.fulfill()
        }
        XCTAssertLessThan(stubbornStart.duration(to: .now), .milliseconds(50), "terminateProcess must return immediately without usleep")
        await fulfillment(of: [stubbornExited], timeout: 1.5)
        XCTAssertGreaterThanOrEqual(
            stubbornStart.duration(to: .now),
            .milliseconds(120),
            "Stubborn child ignoring SIGTERM should stay alive until SIGKILL deadline"
        )

        let reapDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while stubborn.isRunning, ContinuousClock.now < reapDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(stubborn.isRunning, "Stubborn child must be killed after bounded deadline")
    }

    private func shell(_ script: String) -> AirPlayReceiverWorker {
        let worker = AirPlayReceiverWorker()
        worker.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], consume: { _ in false })
        return worker
    }

    private func waitForReady(_ worker: AirPlayReceiverWorker) async {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while worker.snapshot == .starting, ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(worker.snapshot, .waiting)
    }

    private func assertFinishes(_ worker: AirPlayReceiverWorker, timeout: TimeInterval = 2) async {
        defer { worker.cancel() }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !worker.isFinished, ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(worker.isFinished, "Receiver must finish within a bounded deadline")
    }
}

/// The wireless stage's full/compact switch. The pane width passed in is the
/// width offered to the stage; a narrow pane used to read back the clipped
/// full layout's overflow width, which never fell below the floor.
final class WirelessInstructionsLayoutTests: XCTestCase {
    private let narrow = WirelessInstructionsLayout.narrowMargin
    private let wide = WirelessInstructionsLayout.wideMargin

    func testNarrowPaneBelowTheWordFloorIsCompact() {
        // "Start Sharing" plus the narrow margins is about 126pt wide.
        XCTAssertEqual(
            WirelessInstructionsLayout.resolve(paneWidth: 73, probeWidth: 126, receiverNameWidth: 0),
            .compact
        )
    }

    func testEveryPaneNarrowerThanTheFloorIsCompactWhateverTheState() {
        // Probe widths stand in for the starting, waiting, pairing, failed,
        // and stopped layouts; the decision depends only on the floor.
        for probe in [72.0, 96, 126, 158, 210] {
            for receiverName in [0.0, 40, 90] {
                let floor = WirelessInstructionsLayout.wordFloor(probeWidth: probe, receiverNameWidth: receiverName)
                for pane in stride(from: 0.0, to: floor, by: 0.5) {
                    XCTAssertEqual(
                        WirelessInstructionsLayout.resolve(paneWidth: pane, probeWidth: probe, receiverNameWidth: receiverName),
                        .compact, "pane \(pane) floor \(floor)"
                    )
                }
                XCTAssertNotEqual(
                    WirelessInstructionsLayout.resolve(paneWidth: floor, probeWidth: probe, receiverNameWidth: receiverName),
                    .compact
                )
            }
        }
    }

    func testReceiverNameAtHalfSizeSetsTheFloorWhenWider() {
        XCTAssertEqual(WirelessInstructionsLayout.wordFloor(probeWidth: 100, receiverNameWidth: 120), 120 + 2 * narrow)
        XCTAssertEqual(
            WirelessInstructionsLayout.resolve(paneWidth: 130, probeWidth: 100, receiverNameWidth: 120),
            .compact
        )
    }

    func testMarginWidensOnlyWhenTheWordsStillFitInsideIt() {
        XCTAssertEqual(
            WirelessInstructionsLayout.resolve(paneWidth: 130, probeWidth: 126, receiverNameWidth: 0),
            .full(margin: narrow)
        )
        XCTAssertEqual(
            WirelessInstructionsLayout.resolve(paneWidth: 239, probeWidth: 126, receiverNameWidth: 0),
            .full(margin: narrow)
        )
        XCTAssertEqual(
            WirelessInstructionsLayout.resolve(paneWidth: 240, probeWidth: 126, receiverNameWidth: 0),
            .full(margin: wide)
        )
        let floor = 220.0
        let needed = floor + 2 * (wide - narrow)
        XCTAssertEqual(
            WirelessInstructionsLayout.resolve(paneWidth: needed - 1, probeWidth: floor, receiverNameWidth: 0),
            .full(margin: narrow)
        )
        XCTAssertEqual(
            WirelessInstructionsLayout.resolve(paneWidth: needed, probeWidth: floor, receiverNameWidth: 0),
            .full(margin: wide)
        )
    }

    func testUnmeasuredFloorKeepsTheFullLayout() {
        XCTAssertEqual(
            WirelessInstructionsLayout.resolve(paneWidth: 320, probeWidth: 0, receiverNameWidth: 0),
            .full(margin: wide)
        )
    }
}
