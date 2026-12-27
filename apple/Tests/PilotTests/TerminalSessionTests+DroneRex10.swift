import AppKit
import Darwin
import XCTest
@testable import Pilot

// Kept beside `TerminalSessionTests.swift` so both files stay well below the
// SwiftLint `file_length` / `type_body_length` limits while running in the
// `unit-pilot-workspaces` shard (`-only-testing:PilotTests/TerminalSessionTests`).
extension TerminalSessionTests {
    func testPilotRemotePTYHelperDirectLaunchRawModeAndDrainCoupledBackpressureOver32MiB() async throws {
        let helperURL = try XCTUnwrap(
            DroneSurfaceTransport.resolveHelperURL(),
            "PilotRemotePTYHelper must be embedded at Pilot.app/Contents/Helpers/PilotRemotePTYHelper"
        )
        let transport = try DroneSurfaceTransport(
            helperURL: helperURL,
            highWaterBytes: 64 * 1_024,
            lowWaterBytes: 32 * 1_024
        )
        defer { transport.close() }

        XCTAssertTrue(transport.launchSpec.command.hasPrefix("direct:"))
        XCTAssertFalse(transport.launchSpec.command.contains("/bin/sh"))
        XCTAssertFalse(transport.launchSpec.command.contains("stty"))
        XCTAssertFalse(transport.launchSpec.command.contains("/usr/bin/nc"))
        XCTAssertEqual(
            transport.launchSpec.environment.first(where: { $0.key == DroneSurfaceTransport.socketEnvironmentKey })?.value,
            transport.path
        )

        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        XCTAssertEqual(openpty(&masterFD, &slaveFD, nil, nil, nil), 0)
        defer {
            if masterFD >= 0 { _ = Darwin.close(masterFD) }
            if slaveFD >= 0 { _ = Darwin.close(slaveFD) }
        }
        _ = fcntl(masterFD, F_SETFD, FD_CLOEXEC)

        let helperProcess = Process()
        helperProcess.executableURL = helperURL
        var env = ProcessInfo.processInfo.environment
        for item in transport.launchSpec.environment {
            env[item.key] = item.value
        }
        helperProcess.environment = env
        let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
        helperProcess.standardInput = slaveHandle
        helperProcess.standardOutput = slaveHandle
        helperProcess.standardError = FileHandle.nullDevice
        try helperProcess.run()
        defer {
            if helperProcess.isRunning {
                helperProcess.terminate()
                helperProcess.waitUntilExit()
            }
        }
        _ = Darwin.close(slaveFD)
        slaveFD = -1

        // Single-connection admission unlinks the socket directory immediately.
        let unlinkDeadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: transport.path), ContinuousClock.now < unlinkDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: transport.path))

        // Verify in-process raw termios: Ctrl-C (0x03), Ctrl-D (0x04), CR, LF, and binary
        // bytes cross from PTY master through PilotRemotePTYHelper to `inputStream` intact.
        let rawProbe = Data([0x03, 0x04, 0x0D, 0x0A, 0x00, 0x7F, 0xFF, 0x41])
        let inputCollector = Rex10DataCollector()
        let readerTask = Task.detached {
            for await chunk in transport.inputStream {
                inputCollector.append(chunk)
                if inputCollector.count >= rawProbe.count { break }
            }
        }
        defer { readerTask.cancel() }

        let probeWritten = rawProbe.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.write(masterFD, base, rawProbe.count)
        }
        XCTAssertEqual(probeWritten, rawProbe.count)
        let probeDeadline = ContinuousClock.now + .seconds(5)
        while inputCollector.count < rawProbe.count, ContinuousClock.now < probeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(inputCollector.snapshot(), rawProbe)

        // Drain-coupled backpressure & >32 MiB continuous PTY output without disconnect.
        let ackTracker = Rex10AckTracker()
        transport.setDrainHandler { cursor in
            ackTracker.record(cursor)
        }

        // Phase 1: Pause reading from masterFD and fill past high-water mark (64 KiB).
        let block = Data(repeating: 0x4B, count: 32 * 1_024)
        var seq: UInt64 = 0
        var offset: UInt64 = 0
        for _ in 0 ..< 48 {
            let nextCursor = DroneTerminalCursor(sequence: seq + 1, offset: offset + UInt64(block.count))
            transport.enqueueOutput(block, cursor: nextCursor)
            seq += 1
            offset += UInt64(block.count)
            if transport.isBackpressured { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let bpDeadline = ContinuousClock.now + .seconds(3)
        while !transport.isBackpressured, ContinuousClock.now < bpDeadline {
            let nextCursor = DroneTerminalCursor(sequence: seq + 1, offset: offset + UInt64(block.count))
            transport.enqueueOutput(block, cursor: nextCursor)
            seq += 1
            offset += UInt64(block.count)
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(transport.isBackpressured, "Paused reader must assert drain-coupled backpressure")
        XCTAssertFalse(transport.isClosed, "Backpressure must NEVER trigger fatal Display disconnected")
        let ackBeforeResume = ackTracker.latest?.offset ?? 0
        XCTAssertLessThan(ackBeforeResume, offset, "ACK cursor must pause upstream while backpressured")

        // Phase 2: Start draining PTY master and stream >32 MiB total (33 MiB) cleanly.
        let targetTotalBytes = 33 * 1_048_576
        let remainingBlocks = (targetTotalBytes - Int(offset)) / block.count
        let expectedTotalBytes = Int(offset) + remainingBlocks * block.count

        let drainMasterFD = masterFD
        let ptyReader = Task.detached(priority: .userInitiated) { () -> (bytes: Int, valid: Bool) in
            var buf = [UInt8](repeating: 0, count: 65_536)
            var total = 0
            var allValid = true
            let deadline = ContinuousClock.now + .seconds(20)
            while total < expectedTotalBytes, ContinuousClock.now < deadline {
                let n = Darwin.read(drainMasterFD, &buf, buf.count)
                if n > 0 {
                    for idx in 0 ..< n where buf[idx] != 0x4B {
                        allValid = false
                        break
                    }
                    total += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
            return (total, allValid)
        }

        let producer = Task.detached(priority: .userInitiated) { [initialSeq = seq, initialOffset = offset] in
            var localSeq = initialSeq
            var localOffset = initialOffset
            for _ in 0 ..< remainingBlocks {
                while transport.isBackpressured && !transport.isClosed {
                    try? await Task.sleep(for: .milliseconds(1))
                }
                if transport.isClosed { break }
                let cursor = DroneTerminalCursor(sequence: localSeq + 1, offset: localOffset + UInt64(block.count))
                transport.enqueueOutput(block, cursor: cursor)
                localSeq += 1
                localOffset += UInt64(block.count)
            }
        }

        await producer.value
        let result = await ptyReader.value
        XCTAssertEqual(result.bytes, expectedTotalBytes)
        XCTAssertTrue(result.valid)
        XCTAssertFalse(transport.isClosed, "Draining >32 MiB must never disconnect")

        let finalAckDeadline = ContinuousClock.now + .seconds(5)
        while (ackTracker.latest?.offset ?? 0) < UInt64(expectedTotalBytes), ContinuousClock.now < finalAckDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(ackTracker.latest?.offset, UInt64(expectedTotalBytes))

        transport.close()
        let exitDeadline = ContinuousClock.now + .seconds(5)
        while helperProcess.isRunning, ContinuousClock.now < exitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(helperProcess.isRunning, "PilotRemotePTYHelper should exit cleanly after transport close")
    }

    func testRemoteInputDeduplicatorSessionSendFastPathAndSkippedRingBuffer() async throws {
        // 1. Focus & intra-cell SGR mouse-motion deduplicator.
        var dedup = DroneRemoteInputDeduplicator()
        XCTAssertEqual(dedup.filter(Data("\u{1B}[I".utf8)), Data("\u{1B}[I".utf8))
        XCTAssertTrue(dedup.filter(Data("\u{1B}[I".utf8)).isEmpty)
        XCTAssertEqual(dedup.filter(Data("\u{1B}[O".utf8)), Data("\u{1B}[O".utf8))
        XCTAssertTrue(dedup.filter(Data("\u{1B}[O".utf8)).isEmpty)
        XCTAssertEqual(dedup.filter(Data("\u{1B}[<35;10;5M".utf8)), Data("\u{1B}[<35;10;5M".utf8))
        XCTAssertTrue(dedup.filter(Data("\u{1B}[<35;10;5M".utf8)).isEmpty)
        // Moving to adjacent cell passes immediately.
        XCTAssertEqual(dedup.filter(Data("\u{1B}[<35;11;5M".utf8)), Data("\u{1B}[<35;11;5M".utf8))
        // Button press, release, and scroll wheel are NEVER suppressed.
        XCTAssertEqual(dedup.filter(Data("\u{1B}[<0;11;5M".utf8)), Data("\u{1B}[<0;11;5M".utf8))
        XCTAssertEqual(dedup.filter(Data("\u{1B}[<0;11;5m".utf8)), Data("\u{1B}[<0;11;5m".utf8))
        XCTAssertEqual(dedup.filter(Data("\u{1B}[<64;11;5M".utf8)), Data("\u{1B}[<64;11;5M".utf8))
        XCTAssertEqual(dedup.filter(Data("ls\r".utf8)), Data("ls\r".utf8))

        // 2. DroneTerminalSession.send fast-path + skipped 256 KiB ring when Ghostty attached.
        let droneID = UUID()
        let remoteID = UUID()
        let client = Rex10FakeDroneClient(droneID: droneID, remoteID: remoteID, supportsTerminalV2: true)
        let identity = TerminalSessionIdentity(
            paneID: UUID(),
            ownership: TerminalDestination.drone(droneID: droneID).ownership,
            generation: 1
        )
        let session = DroneTerminalSession(identity: identity, remoteSessionID: remoteID, client: client)
        let rawCollector = Rex10DataCollector()
        session.setSurfaceRawOutputHandler(
            { data, _ in rawCollector.append(data) },
            skipsFallbackBuffer: true,
            drainCoupled: true
        )
        _ = try await session.restore(workingDirectory: nil)
        XCTAssertEqual(client.attachCount, 1)

        // 10 rapid keystroke sends hit fast path with zero additional restore/attach calls.
        for idx in 0 ..< 10 {
            let sent = await session.send(.bytes(Data("k\(idx)".utf8)))
            XCTAssertTrue(sent)
        }
        XCTAssertEqual(client.attachCount, 1)
        XCTAssertEqual(client.sendCount, 10)

        // 512 KiB ingested into surface-attached resume state stores 0 bytes in fallback ring.
        let chunk = Data(repeating: 0x61, count: 64 * 1_024)
        for seq in 0 ..< 8 {
            client.emit(chunk, sequence: UInt64(seq), offset: UInt64(seq * chunk.count))
        }
        XCTAssertEqual(session.resumeState.storedByteCount, 0)
        XCTAssertEqual(session.resumeState.cursor, DroneTerminalCursor(sequence: 8, offset: UInt64(8 * chunk.count)))
        XCTAssertEqual(rawCollector.count, 8 * chunk.count)
    }

    func testZeroDropAttachOrderingExactGeometryV2NoOpResizeAnd1RTTResync() async throws {
        let droneID = UUID()
        let remoteID = UUID()
        let expectedSize = DroneResizeBody(columns: 112, rows: 34, xpixel: 896, ypixel: 544)
        let client = Rex10FakeDroneClient(droneID: droneID, remoteID: remoteID, supportsTerminalV2: true)
        client.earlyPromptOnAttach = Data("PROMPT$ ".utf8)
        client.attachedResponse = DroneAttachedBody(
            cursor: DroneAttachedBody.Cursor(sequence: 0, offset: 0),
            didResync: false,
            droppedBytes: 0,
            columns: expectedSize.columns,
            rows: expectedSize.rows,
            xpixel: expectedSize.xpixel,
            ypixel: expectedSize.ypixel
        )

        let provider = TerminalSessionProvider { _ in client }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: droneID))
        let presentation = DroneTerminalPresentation(pane: pane, provider: provider)
        defer { presentation.stop() }

        let received = Rex10DataCollector()
        let bindOrder = Rex10EventLog()
        presentation.initialTerminalSizeProvider = { expectedSize }
        presentation.onBind = { isV2 in
            bindOrder.append("bind:v2=\(isV2)")
        }
        presentation.onSurfaceOutput = { data, _ in
            received.append(data)
        }
        client.onAttachStarted = {
            bindOrder.append("attach")
        }

        presentation.start()
        let deadline = ContinuousClock.now + .seconds(3)
        while !presentation.isConnected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(presentation.isConnected)
        XCTAssertTrue(presentation.supportsTerminalV2)
        // Handler + onBind registered BEFORE `.attach`, capturing early prompt bytes with zero drops.
        XCTAssertEqual(bindOrder.snapshot(), ["bind:v2=true", "attach"])
        XCTAssertEqual(String(decoding: received.snapshot(), as: UTF8.self), "PROMPT$ ")
        // Exact initial geometry propagated directly on create (zero 80x24 reflow).
        XCTAssertEqual(client.lastCreateInitialSize, expectedSize)
        XCTAssertEqual(presentation.lastKnownRemoteSize, expectedSize)
        XCTAssertTrue(client.resizes.isEmpty)

        // Verify 1-RTT resyncIfGapped aligns cursor cleanly without a separate `.resync` RPC.
        let resyncClient = Rex10FakeDroneClient(droneID: droneID, remoteID: remoteID, supportsTerminalV2: true)
        resyncClient.attachedResponse = DroneAttachedBody(
            cursor: DroneAttachedBody.Cursor(sequence: 40, offset: 4_096),
            didResync: true,
            droppedBytes: 2_048,
            columns: 112,
            rows: 34,
            xpixel: 896,
            ypixel: 544
        )
        resyncClient.earlyPromptOnAttach = Data("VT_SNAPSHOT".utf8)
        let resyncIdentity = TerminalSessionIdentity(
            paneID: UUID(),
            ownership: TerminalDestination.drone(droneID: droneID).ownership,
            generation: 2
        )
        let resyncSession = DroneTerminalSession(
            identity: resyncIdentity,
            remoteSessionID: remoteID,
            client: resyncClient
        )
        let resyncOutput = Rex10DataCollector()
        resyncSession.setSurfaceRawOutputHandler(
            { data, _ in resyncOutput.append(data) },
            skipsFallbackBuffer: true,
            drainCoupled: true
        )
        _ = try await resyncSession.restore(workingDirectory: nil, initialSize: expectedSize)
        XCTAssertEqual(resyncClient.resyncCount, 0, "1-RTT resyncIfGapped must not send a 2nd-RTT .resync RPC")
        XCTAssertEqual(resyncClient.lastAttachResyncIfGapped, true)
        XCTAssertEqual(String(decoding: resyncOutput.snapshot(), as: UTF8.self), "VT_SNAPSHOT")
        XCTAssertEqual(
            resyncSession.resumeState.cursor,
            DroneTerminalCursor(sequence: 41, offset: 4_096 + UInt64("VT_SNAPSHOT".utf8.count))
        )
    }

    func testIssue324HardeningNotificationsCWDSharedCacheDropGuardAndToolbarPolling() async throws {
        // 1. Background-thread notifications never trip MainActor.assumeIsolated traps.
        let droneID = UUID()
        let remoteID = UUID()
        let client = Rex10FakeDroneClient(droneID: droneID, remoteID: remoteID, supportsTerminalV2: true)
        client.remoteDirectory = "/srv/remote-drone-repo"
        let provider = TerminalSessionProvider { _ in client }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: droneID, remoteSessionID: remoteID))
        let presentation = DroneTerminalPresentation(pane: pane, provider: provider)
        let paneController = TerminalPaneViewController(pane: pane)
        _ = paneController.view
        defer {
            presentation.stop()
            paneController.closePane()
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                NotificationCenter.default.post(name: .droneTerminalClientDidChange, object: droneID)
                NotificationCenter.default.post(name: .terminalDestinationDidChange, object: pane.id)
                continuation.resume()
            }
        }
        try await Task.sleep(for: .milliseconds(30))

        // 2. Local vs remote working directory isolation.
        let workspace = Workspace(name: "RemoteIsolation")
        workspace.rootPath = "/tmp/local-project"
        workspace.panes = [pane]
        pane.workspace = workspace
        workspace.selectedPaneID = pane.id
        workspace.frontmostTerminalPaneID = pane.id

        pane.setCurrentDirectory("/srv/remote-drone-repo")
        XCTAssertTrue(pane.currentDirectory.isEmpty, "Remote pane must never populate local Pane.currentDirectory")
        workspace.syncDefaultRootPathIfNeeded(using: pane)
        XCTAssertEqual(workspace.rootPath, "/tmp/local-project", "Remote pane must never mutate Workspace.rootPath")

        let session = try XCTUnwrap(provider.session(for: pane) as? DroneTerminalSession)
        _ = try await session.restore(workingDirectory: nil)
        XCTAssertNil(session.localWorkingDirectorySnapshot())
        XCTAssertNil(pane.localWorkingDirectory())
        _ = session.remoteWorkingDirectorySnapshot()
        let cwdDeadline = ContinuousClock.now + .seconds(2)
        while session.remoteWorkingDirectorySnapshot() != "/srv/remote-drone-repo", ContinuousClock.now < cwdDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.remoteWorkingDirectorySnapshot(), "/srv/remote-drone-repo")
        XCTAssertNil(session.localWorkingDirectorySnapshot())

        // 3. Shared per-Drone TerminalRuntimeCache across sessions targeting same Drone.
        let paneB = Pane(kind: .terminal, terminalDestination: .drone(droneID: droneID, remoteSessionID: UUID()))
        let otherDroneID = UUID()
        let otherClient = Rex10FakeDroneClient(droneID: otherDroneID, remoteID: UUID(), supportsTerminalV2: true)
        let sessionB = try XCTUnwrap(provider.session(for: paneB) as? DroneTerminalSession)
        let otherSession = DroneTerminalSession(
            identity: TerminalSessionIdentity(
                paneID: UUID(),
                ownership: TerminalDestination.drone(droneID: otherDroneID).ownership,
                generation: 1
            ),
            remoteSessionID: nil,
            client: otherClient
        )
        XCTAssertTrue(session.directoryCache === sessionB.directoryCache)
        XCTAssertFalse(session.directoryCache === otherSession.directoryCache)
        otherSession.retire()

        // 4. TerminalDropText guards `rendersRemote` surfaces against local Mac path pasting.
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let localFile = URL(fileURLWithPath: "/Users/test/Desktop/secret photo.png")
        pb.clearContents()
        pb.writeObjects([localFile as NSURL])
        XCTAssertEqual(
            TerminalDropText.resolveDrop(from: pb, rendersRemote: true, hasUploadHandler: false),
            .reject
        )
        XCTAssertEqual(
            TerminalDropText.resolveDrop(from: pb, rendersRemote: true, hasUploadHandler: true),
            .uploadFiles([localFile])
        )
        XCTAssertEqual(
            TerminalDropText.resolveDrop(from: pb, rendersRemote: false, hasUploadHandler: false),
            .pasteText("/Users/test/Desktop/secret\\ photo.png")
        )
        pb.clearContents()
        pb.setString("echo hello", forType: .string)
        XCTAssertEqual(
            TerminalDropText.resolveDrop(from: pb, rendersRemote: true, hasUploadHandler: false),
            .pasteText("echo hello")
        )

        // 5. TerminalFastCommandToolbarActions gates `.activity` polling on `isAppActive`.
        var appActive = false
        let pollingClient = Rex10FakeDroneClient(droneID: droneID, remoteID: remoteID, supportsTerminalV2: true)
        let pollPane = Pane(kind: .terminal, terminalDestination: .drone(droneID: droneID, remoteSessionID: remoteID))
        TerminalSessionProvider.shared.configure { id in id == droneID ? pollingClient : nil }
        defer {
            TerminalSessionProvider.shared.invalidate(paneID: pollPane.id, session: pollPane.terminalSession)
            TerminalSessionProvider.shared.configure { _ in nil }
        }
        let actions = TerminalFastCommandToolbarActions(pane: pollPane, isAppActive: { appActive })
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 80),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }
        hostWindow.contentView?.addSubview(actions)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(pollingClient.activityPollCount, 0, "Inactive app must send zero .activity polls")

        appActive = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        let pollDeadline = ContinuousClock.now + .seconds(2)
        while pollingClient.activityPollCount == 0, ContinuousClock.now < pollDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThanOrEqual(pollingClient.activityPollCount, 1)
    }
}

private final class Rex10EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    func append(_ value: String) { lock.withLock { entries.append(value) } }
    func snapshot() -> [String] { lock.withLock { entries } }
}

private final class Rex10DataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    var count: Int { lock.withLock { storage.count } }
    func append(_ data: Data) { lock.withLock { storage.append(data) } }
    func snapshot() -> Data { lock.withLock { storage } }
}

private final class Rex10AckTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var cursor: DroneTerminalCursor?
    var latest: DroneTerminalCursor? { lock.withLock { cursor } }
    func record(_ next: DroneTerminalCursor) { lock.withLock { cursor = next } }
}

private final class Rex10FakeDroneClient: DroneTerminalClient, @unchecked Sendable {
    let droneID: UUID
    let supportsTerminalV2: Bool
    private let remoteID: UUID
    private let lock = NSLock()
    private var outputHandler: (@Sendable (DroneOutputBody) -> Bool)?
    private var onAttachedHandler: (@Sendable (DroneAttachedBody) -> Void)?
    private var storedCreateCount = 0
    private var storedAttachCount = 0
    private var storedResyncCount = 0
    private var storedSendCount = 0
    private var storedActivityPollCount = 0
    private var storedResizes: [DroneResizeBody] = []
    private var storedLastCreateInitialSize: DroneResizeBody?
    private var storedLastAttachResyncIfGapped: Bool?
    var earlyPromptOnAttach: Data?
    var attachedResponse: DroneAttachedBody?
    var remoteDirectory: String?
    var onAttachStarted: (@Sendable () -> Void)?

    var createCount: Int { lock.withLock { storedCreateCount } }
    var attachCount: Int { lock.withLock { storedAttachCount } }
    var resyncCount: Int { lock.withLock { storedResyncCount } }
    var sendCount: Int { lock.withLock { storedSendCount } }
    var activityPollCount: Int { lock.withLock { storedActivityPollCount } }
    var resizes: [DroneResizeBody] { lock.withLock { storedResizes } }
    var lastCreateInitialSize: DroneResizeBody? { lock.withLock { storedLastCreateInitialSize } }
    var lastAttachResyncIfGapped: Bool? { lock.withLock { storedLastAttachResyncIfGapped } }

    init(droneID: UUID, remoteID: UUID, supportsTerminalV2: Bool) {
        self.droneID = droneID
        self.remoteID = remoteID
        self.supportsTerminalV2 = supportsTerminalV2
    }

    func createTerminal(workingDirectory: String?, generation: UInt64, requestID: UUID) async throws -> UUID {
        try await createTerminal(workingDirectory: workingDirectory, generation: generation, requestID: requestID, initialSize: nil)
    }

    func createTerminal(
        workingDirectory: String?,
        generation: UInt64,
        requestID: UUID,
        initialSize: DroneResizeBody?
    ) async throws -> UUID {
        lock.withLock {
            storedCreateCount += 1
            storedLastCreateInitialSize = initialSize
        }
        return remoteID
    }

    func attachTerminal(_ reference: DroneTerminalSessionReference) async throws {
        _ = try await attachTerminal(reference, after: .zero, initialSize: nil, resyncIfGapped: false)
    }

    func attachTerminal(_ reference: DroneTerminalSessionReference, after cursor: DroneTerminalCursor) async throws {
        _ = try await attachTerminal(reference, after: cursor, initialSize: nil, resyncIfGapped: false)
    }

    func attachTerminal(
        _ reference: DroneTerminalSessionReference,
        after cursor: DroneTerminalCursor,
        initialSize: DroneResizeBody?,
        resyncIfGapped: Bool
    ) async throws -> DroneAttachedBody? {
        onAttachStarted?()
        let (attached, early, onAttached, handler) = lock.withLock {
            storedAttachCount += 1
            storedLastAttachResyncIfGapped = resyncIfGapped
            return (attachedResponse, earlyPromptOnAttach, onAttachedHandler, outputHandler)
        }
        if let attached {
            onAttached?(attached)
        }
        if let early {
            let startSeq = attached?.cursor.sequence ?? cursor.sequence
            let startOffset = attached?.cursor.offset ?? cursor.offset
            _ = handler?(DroneOutputBody(sequence: startSeq, offset: startOffset, data: early, isFinal: false))
        }
        return attached
    }

    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        for reference: DroneTerminalSessionReference
    ) async {
        lock.withLock { outputHandler = handler }
    }

    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        onAttached: (@Sendable (DroneAttachedBody) -> Void)?,
        for reference: DroneTerminalSessionReference
    ) async {
        lock.withLock {
            outputHandler = handler
            onAttachedHandler = onAttached
        }
    }

    func emit(_ data: Data, sequence: UInt64, offset: UInt64) {
        let handler = lock.withLock { outputHandler }
        _ = handler?(DroneOutputBody(sequence: sequence, offset: offset, data: data, isFinal: false))
    }

    func sendInput(_ data: Data, to reference: DroneTerminalSessionReference) async throws {
        lock.withLock { storedSendCount += 1 }
    }

    func foregroundActivity(for reference: DroneTerminalSessionReference) async throws -> TerminalProcessActivity {
        lock.withLock { storedActivityPollCount += 1 }
        return .idle
    }

    func currentDirectory(for reference: DroneTerminalSessionReference) async throws -> String? {
        lock.withLock { remoteDirectory }
    }

    func runFastCommand(_ command: String, for reference: DroneTerminalSessionReference) async throws {}
    func interrupt(_ reference: DroneTerminalSessionReference) async throws {}
    func detach(_ reference: DroneTerminalSessionReference) async throws {}
    func close(_ reference: DroneTerminalSessionReference) async throws {}

    func resynchronize(_ reference: DroneTerminalSessionReference) async throws {
        lock.withLock { storedResyncCount += 1 }
    }

    func resize(columns: UInt16, rows: UInt16, for reference: DroneTerminalSessionReference) async throws {
        try await resize(columns: columns, rows: rows, xpixel: nil, ypixel: nil, for: reference)
    }

    func resize(
        columns: UInt16,
        rows: UInt16,
        xpixel: UInt16?,
        ypixel: UInt16?,
        for reference: DroneTerminalSessionReference
    ) async throws {
        lock.withLock {
            storedResizes.append(DroneResizeBody(columns: columns, rows: rows, xpixel: xpixel, ypixel: ypixel))
        }
    }
}
