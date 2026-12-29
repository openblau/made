import XCTest

final class DronePipeEngineTests: XCTestCase {
    private let controller = UUID()
    private var directory = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("drone-pipe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { [directory] in try? FileManager.default.removeItem(at: directory) }
    }

    func testCarriesEveryByteUnchangedAndReportsTheEnd() async throws {
        let engine = DronePipeEngine(directory: directory)
        let peer = Peer(engine, controller)
        let id = try await peer.create("head -c 200000")
        try await peer.attach(id)
        var bytes = Data((0 ..< 200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        bytes[7] = 0
        var offset = 0
        while offset < bytes.count {
            let chunk = bytes[offset ..< min(offset + DroneLimits.maxInputBytes, bytes.count)]
            try await peer.input(Data(chunk), at: UInt64(offset), id)
            offset += chunk.count
        }
        try await wait { peer.isFinished }
        XCTAssertEqual(peer.output, bytes)
    }

    func testWorkspaceReservationSurvivesAnEarlyStdoutClose() async throws {
        let released = expectation(description: "Child exited and released its workspace")
        let engine = DronePipeEngine(directory: directory, release: { _ in released.fulfill() })
        let peer = Peer(engine, controller)
        let id = try await peer.create("exec 1>&-; read -r line")
        try await peer.attach(id)
        try await wait { peer.isFinished }
        let count = await engine.activeCount
        XCTAssertEqual(count, 1)
        try await peer.input(Data("finish\n".utf8), at: 0, id)
        await fulfillment(of: [released], timeout: 8)
    }

    func testHalfCloseWaitsForMissingInputAndSurvivesReplay() async throws {
        let peer = Peer(DronePipeEngine(directory: directory), controller)
        let id = try await peer.create("cat; printf eof")
        try await peer.attach(id)
        try await peer.input(Data(), at: 3, id, deferInputAck: true, final: true)
        await assertThrows { try await peer.input(Data("late".utf8), at: 3, id) }
        try await peer.input(Data("abc".utf8), at: 0, id)
        try await peer.input(Data(), at: 3, id, final: true)
        try await wait { peer.isFinished }
        XCTAssertEqual(peer.output, Data("abceof".utf8))
    }

    func testHalfCloseNegotiatedFrameRoundTrips() throws {
        let eof = DroneEnvelope(kind: .input, requestID: UUID(), sessionID: DroneSessionID(),
                                body: .input(DroneInputBody(data: Data(), offset: 29, isFinal: true)))
        for binary in [false, true] {
            let bytes = try DroneProtocolCodec.encodeNegotiated(eof, allowBinary: binary)
            XCTAssertEqual(try DroneProtocolCodec.decodeNegotiated(bytes, allowBinary: binary), eof)
        }
    }

    func testRunsInTheWorkspaceWithoutInheritedSignalSettings() async throws {
        let engine = DronePipeEngine(directory: directory)
        let peer = Peer(engine, controller)
        try await peer.attach(peer.create("pwd -P; kill -TERM $$; echo survived"))
        try await wait { peer.isFinished }
        let expected = try XCTUnwrap(realpath(directory.path, nil).map { String(cString: $0) })
        XCTAssertEqual(String(decoding: peer.output, as: UTF8.self), expected + "\n")
    }

    func testReconnectingContinuesWithoutLosingOrRepeatingBytes() async throws {
        let engine = DronePipeEngine(directory: directory)
        let first = Peer(engine, controller)
        let id = try await first.create("while read -r line; do echo \"got $line\"; done")
        try await first.attach(id)
        try await first.input(Data("one\n".utf8), at: 0, id)
        try await wait { first.output == Data("got one\n".utf8) }
        await engine.disconnect(first.connection)

        let second = Peer(engine, controller)
        try await second.attach(id, after: first.cursor)
        // The answer to the first copy was lost, so the controller sends it again.
        try await second.input(Data("one\n".utf8), at: 0, id)
        try await second.input(Data("two\n".utf8), at: 4, id)
        try await wait { second.output == Data("got two\n".utf8) }
        await assertThrows { try await second.input(Data("xy".utf8), at: 7, id) }
    }

    func testOrderedIngressCanFillAnInputGapBeforeAcknowledgement() async throws {
        let engine = DronePipeEngine(directory: directory)
        let peer = Peer(engine, controller)
        let id = try await peer.create("head -c 2")
        try await peer.attach(id)
        let queued = expectation(description: "later offset accepted without blocking ingress")
        let first = Task {
            try await peer.input(Data([2]), at: 1, id, deferInputAck: true)
            queued.fulfill()
        }
        await fulfillment(of: [queued], timeout: 2)
        XCTAssertEqual(peer.inputAcks, 0)
        try await peer.input(Data([1]), at: 0, id, deferInputAck: true)
        try await first.value
        try await wait { peer.inputAcks == 2 && peer.isFinished }
        XCTAssertEqual(peer.output, Data([1, 2]))
    }

    func testTakesPiecesInAnyOrderAndHoldsOnlySoMany() async throws {
        var configuration = DronePipeEngine.Configuration()
        configuration.maximumWaitingInputBytes = 3 * DroneLimits.maxPipeInputBytes
        let engine = DronePipeEngine(directory: directory, configuration: configuration)
        let peer = Peer(engine, controller)
        let size = DroneLimits.maxPipeInputBytes
        let id = try await peer.create("head -c \(3 * size)")
        try await peer.attach(id)
        let bytes = Data((0 ..< 3 * size).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 9) })
        try await withThrowingTaskGroup(of: Void.self) { group in
            // The last piece arrives twice, as after a reconnection.
            for index in [2, 1, 2] {
                group.addTask { try await peer.input(Data(bytes[index * size ..< (index + 1) * size]), at: UInt64(index * size), id) }
            }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(peer.output.isEmpty)
            await assertThrows { try await peer.input(Data([1]), at: UInt64(3 * size), id) }
            try await peer.input(Data(bytes[0 ..< size]), at: 0, id)
            try await group.waitForAll()
        }
        try await wait { peer.isFinished }
        XCTAssertEqual(peer.output, bytes)
    }

    func testHoldsOnlySoManySmallPieces() async throws {
        var configuration = DronePipeEngine.Configuration()
        configuration.maximumWaitingInputPieces = 2
        let engine = DronePipeEngine(directory: directory, configuration: configuration)
        let peer = Peer(engine, controller)
        let id = try await peer.create("head -c 3")
        try await peer.attach(id)
        let early = [1, 2].map { offset in Task { try await peer.input(Data("\(offset)".utf8), at: UInt64(offset), id) } }
        try await Task.sleep(for: .milliseconds(200))
        await assertThrows { try await peer.input(Data("3".utf8), at: 3, id) }
        try await peer.input(Data("0".utf8), at: 0, id)
        for task in early { try await task.value }
        try await wait { peer.isFinished }
        XCTAssertEqual(peer.output, Data("012".utf8))
    }

    func testAMissingPieceDoesNotHoldRequestsOpenAfterADisconnection() async throws {
        let engine = DronePipeEngine(directory: directory)
        let peer = Peer(engine, controller)
        let id = try await peer.create("cat")
        try await peer.attach(id)
        let early = Task { try await peer.input(Data("later".utf8), at: 5, id) }
        try await Task.sleep(for: .milliseconds(100))
        await engine.disconnect(peer.connection)
        do {
            try await early.value
            XCTFail("Expected disconnected error")
        } catch let error as DroneProtocolError {
            XCTAssertEqual(error, .disconnected)
        }
    }

    func testDeferredInputAckReportsRetryableDisconnectedErrorOnDisconnect() async throws {
        let engine = DronePipeEngine(directory: directory)
        let peer = Peer(engine, controller)
        let id = try await peer.create("cat")
        try await peer.attach(id)
        try await peer.input(Data("later".utf8), at: 5, id, deferInputAck: true)
        try await Task.sleep(for: .milliseconds(50))
        await engine.disconnect(peer.connection)
        try await wait { peer.lastError != nil }
        XCTAssertEqual(peer.lastError, DroneErrorBody(code: "disconnected", retryable: true))
    }

    func testStopsReadingAProgramWhoseOutputIsNotUsed() async throws {
        var configuration = DronePipeEngine.Configuration()
        configuration.maximumUnacknowledgedBytes = 256 * 1_024
        let engine = DronePipeEngine(directory: directory, configuration: configuration)
        let peer = Peer(engine, controller)
        let id = try await peer.create("head -c 3000000 /dev/zero; echo end")
        peer.acknowledges = false
        try await peer.attach(id)
        try await wait { peer.output.count >= 256 * 1_024 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertLessThanOrEqual(peer.output.count, 256 * 1_024 + DroneLimits.maxOutputChunkBytes)
        peer.acknowledges = true
        try await peer.acknowledge(id)
        try await wait { peer.isFinished }
        XCTAssertEqual(peer.output.count, 3_000_004)
    }

    func testOnlyItsControllerCanUseAPipe() async throws {
        let engine = DronePipeEngine(directory: directory)
        let owner = Peer(engine, controller)
        let id = try await owner.create("cat")
        let stranger = Peer(engine, UUID())
        await assertThrows { try await stranger.attach(id) }
        await assertThrows { try await stranger.input(Data("x".utf8), at: 0, id) }
        await assertThrows { try await stranger.close(id) }
        try await owner.attach(id)
        try await owner.input(Data("ok".utf8), at: 0, id)
        try await wait { owner.output == Data("ok".utf8) }
    }

    func testClosingEndsTheProgramAndWhatItStarted() async throws {
        let engine = DronePipeEngine(directory: directory)
        let peer = Peer(engine, controller)
        let id = try await peer.create("sleep 300 & echo $!; trap '' TERM; while :; do sleep 1; done")
        try await peer.attach(id)
        try await wait { peer.output.last == 10 }
        let child = try XCTUnwrap(pid_t(String(decoding: peer.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(child, 0), 0)
        try await peer.close(id)
        try await wait { kill(child, 0) != 0 }
        await assertThrows { try await peer.attach(id) }
    }

    func testAnAbandonedProgramExpiresAndSessionsAreLimited() async throws {
        var configuration = DronePipeEngine.Configuration()
        configuration.orphanLifetime = .milliseconds(300)
        configuration.maximumSessionsPerController = 1
        let engine = DronePipeEngine(directory: directory, configuration: configuration)
        let peer = Peer(engine, controller)
        let id = try await peer.create("cat")
        try await peer.attach(id)
        await assertThrows { _ = try await peer.create("cat") }
        try await Task.sleep(for: .milliseconds(500))
        try await peer.input(Data("attached".utf8), at: 0, id)
        await engine.disconnect(peer.connection)
        try await Task.sleep(for: .milliseconds(600))
        await assertThrows { try await peer.attach(id, after: peer.cursor) }
        _ = try await peer.create("cat")
        await engine.closeAll()
    }

    func testShortCommandExitsFastWithout500msReapSleep() async throws {
        let released = expectation(description: "Short pipe command reaped via EVFILT_PROC without 500ms sleep")
        let engine = DronePipeEngine(directory: directory, release: { _ in released.fulfill() })
        let peer = Peer(engine, controller)
        let started = ContinuousClock.now
        let id = try await peer.create("printf fast-ok")
        try await peer.attach(id)
        try await wait { peer.isFinished }
        await fulfillment(of: [released], timeout: 2)
        let elapsed = ContinuousClock.now - started
        XCTAssertEqual(peer.output, Data("fast-ok".utf8))
        XCTAssertLessThan(elapsed, .milliseconds(450), "DronePipeProcess should reap via EVFILT_PROC without 500ms sleep (took \(elapsed))")
    }

    func testValidatesPipeMessages() throws {
        func create(_ pipe: String, environment: [String: String] = [:], harness: String? = nil) -> DroneCreateBody {
            DroneCreateBody(workspaceID: DroneWorkspaceIDs.default, environment: environment, columns: 80, rows: 24,
                            harness: harness, pipe: pipe)
        }
        XCTAssertNoThrow(try DroneAuthorization.validateCreateFields(create("cat")))
        for invalid in [create(""), create("a\0b"), create(String(repeating: "x", count: 70_000)),
                        create("cat", environment: ["LANG": "C"]), create("cat", harness: "claude-code")] {
            XCTAssertThrowsError(try DroneAuthorization.validateCreateFields(invalid))
        }
    }

    private func assertThrows(_ body: () async throws -> Void, line: UInt = #line) async {
        do { try await body(); XCTFail("Expected an error", line: line) } catch {}
    }

    private func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0 ..< 500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out", line: line)
        throw CancellationError()
    }
}

/// One controller connection to the engine.
private final class Peer: @unchecked Sendable {
    let connection = UUID()
    private let engine: DronePipeEngine
    private let controller: UUID
    private let lock = NSLock()
    private var received = Data()
    private var ackCount = 0
    private var errorBody: DroneErrorBody?
    var inputAcks: Int { lock.withLock { ackCount } }
    var lastError: DroneErrorBody? { lock.withLock { errorBody } }
    private var last = DroneTerminalCursor.zero
    private var finished = false
    private var createdID: DroneSessionID?
    private var acknowledging = true

    init(_ engine: DronePipeEngine, _ controller: UUID) {
        self.engine = engine
        self.controller = controller
    }

    var output: Data { lock.withLock { received } }
    var cursor: DroneTerminalCursor { lock.withLock { last } }
    var isFinished: Bool { lock.withLock { finished } }
    var acknowledges: Bool {
        get { lock.withLock { acknowledging } }
        set { lock.withLock { acknowledging = newValue } }
    }

    func create(_ command: String) async throws -> DroneSessionID {
        try await handle(DroneEnvelope(
            kind: .create, requestID: UUID(), idempotencyKey: "pipe-\(UUID().uuidString)",
            body: .create(DroneCreateBody(workspaceID: DroneWorkspaceIDs.default, environment: [:], columns: 80, rows: 24, pipe: command))
        ))
        return try XCTUnwrap(lock.withLock { createdID })
    }

    func attach(_ id: DroneSessionID, after cursor: DroneTerminalCursor = .zero) async throws {
        lock.withLock { last = cursor }
        try await handle(DroneEnvelope(kind: .attach, requestID: UUID(), sessionID: id, body: .attach(cursor.attachBody)))
    }

    func input(_ data: Data, at offset: UInt64, _ id: DroneSessionID, deferInputAck: Bool = false, final: Bool = false) async throws {
        try await handle(DroneEnvelope(kind: .input, requestID: UUID(), sessionID: id, body: .input(DroneInputBody(data: data, offset: offset, isFinal: final ? true : nil))), deferInputAck: deferInputAck)
    }

    func acknowledge(_ id: DroneSessionID) async throws {
        try await handle(DroneEnvelope(kind: .acknowledge, requestID: UUID(), sessionID: id, body: .attach(cursor.attachBody)))
    }

    func close(_ id: DroneSessionID) async throws {
        try await handle(DroneEnvelope(kind: .close, requestID: UUID(), sessionID: id))
    }

    private func handle(_ envelope: DroneEnvelope, deferInputAck: Bool = false) async throws {
        // Over the wire, as a real Drone receives it.
        let decoded = try DroneProtocolCodec.decode(DroneProtocolCodec.encode(envelope))
        try await engine.handle(decoded, controllerID: controller, connectionID: connection, deferInputAck: deferInputAck) { [self] reply in
            try reply.validate()
            if reply.kind == .ack { lock.withLock { ackCount += 1 } }
            if reply.kind == .created { lock.withLock { createdID = reply.sessionID } }
            if case .error(let body) = reply.body { lock.withLock { errorBody = body } }
            guard case .output(let chunk) = reply.body, let id = reply.sessionID else { return }
            lock.withLock {
                XCTAssertEqual(chunk.offset, last.offset)
                received.append(chunk.data)
                last = DroneTerminalCursor(output: chunk)
                finished = chunk.isFinal
            }
            if acknowledges { Task { try? await self.acknowledge(id) } }
        }
    }
}
