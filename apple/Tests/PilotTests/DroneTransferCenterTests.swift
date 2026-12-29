import AppKit
import CryptoKit
import Foundation
import os
@testable import Pilot
import Testing

@MainActor
@Suite("DroneTransferCenter & Cancel UI")
struct DroneTransferCenterTests {
    @Test func keyedByTransferAndDroneIDSetsSurviveConcurrentTransfersAndRenames() {
        let center = DroneTransferCenter()
        let droneA = UUID()
        let droneB = UUID()
        let first = DroneTransferCenter.ID(droneID: droneA)
        let second = DroneTransferCenter.ID(droneID: droneA)
        let other = DroneTransferCenter.ID(droneID: droneB)

        center.begin(first, kind: .project, root: "/work/app", total: 10_000) {}
        center.begin(second, kind: .upload, root: "/work/app", total: 20_000) {}
        center.begin(other, kind: .copy, root: "/work/other", total: 5_000) {}

        #expect(center.active.count == 3)
        #expect(center.activeCount(droneID: droneA, folder: "/work/app/sub") == 2)
        #expect(center.activeCount(droneID: droneB, folder: "/work/other") == 1)
        #expect(center.entry(droneID: droneA, folder: "/work/app/sub")?.id == second)
        #expect(center.progress(droneID: droneB, folder: "/work/app") == nil)

        center.finish(second)
        #expect(center.entry(droneID: droneA, folder: "/work/app")?.id == first)
        center.finish(first)
        center.finish(other)
        #expect(center.active.isEmpty)
    }

    @Test func smoothEWMASpeedAndETAAfter500MillisecondsAndImmediateTotalUpdate() {
        let center = DroneTransferCenter()
        let droneID = UUID()
        let id = DroneTransferCenter.ID(droneID: droneID)
        center.begin(id, kind: .sync, root: "/work/app", total: 0) {}
        let start = center.active[id]!.progress.started

        // Initial total transition updates immediately even before the 100ms throttle window.
        center.update(id, sent: 0, total: 10_000_000, at: start + .milliseconds(10))
        #expect(center.active[id]?.progress.total == 10_000_000)
        #expect(center.active[id]?.progress.speed(at: start + .milliseconds(200)) == nil)

        // Feed smooth progress across 1 second; speed and ETA appear after 500ms.
        center.update(id, sent: 2_000_000, total: 10_000_000, at: start + .milliseconds(600))
        let mid = center.active[id]!.progress
        #expect(mid.percent == 20)
        let speed = mid.speed(at: start + .milliseconds(600))
        #expect(speed != nil && speed! > 0)
        let summary = mid.summary(at: start + .milliseconds(600))
        #expect(summary.contains("20% of 10 MB"))
        #expect(summary.contains("/s"))
        #expect(summary.contains("left"))

        // Small KB/B summaries format cleanly without rounding down to 0 MB.
        let small = DroneCopyProgress(sent: 512, total: 2_048, started: start)
        #expect(small.summary(at: start).contains("25% of 2 KB"))
    }

    @Test func cooperativeCancelCancelsTrackedTaskAndCleansUpActiveEntry() async {
        let center = DroneTransferCenter()
        let id = DroneTransferCenter.ID(droneID: UUID())
        let observedCancellation = OSAllocatedUnfairLock(initialState: false)

        let run = Task {
            try await center.track(id: id, kind: .copy, root: "/work/app", total: 1_000) { report in
                report(100, 1_000)
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch is CancellationError {
                    observedCancellation.withLock { $0 = true }
                    throw CancellationError()
                }
            }
        }

        for _ in 0 ..< 100 where center.active[id] == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(center.active[id] != nil)
        center.cancel(id)

        do {
            try await run.value
            Issue.record("Expected tracked transfer to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(observedCancellation.withLock { $0 })
        #expect(center.active[id] == nil)
    }

    @Test func runTargetPickerShowsAndInvokesCancelTransferRow() {
        let droneID = UUID()
        let transferID = DroneTransferCenter.ID(droneID: droneID)
        let center = DroneTransferCenter()
        center.begin(transferID, kind: .project, root: "/work/app", total: 1_000_000) {}
        var cancelledID: DroneTransferCenter.ID?

        let picker = DroneRunTargetPicker(
            content: { DroneRunTargetList(sections: []) },
            activeTransfer: { center.entry(droneID: droneID, folder: "/work/app") },
            onPick: { _ in },
            onAdd: {},
            onCancelTransfer: { cancelledID = $0 }
        )
        _ = picker.view
        #expect(!picker.cancelTransferRow.isHidden)
        picker.cancelTransferRow.activate()
        #expect(cancelledID == transferID)

        center.finish(transferID)
        picker.refresh()
        #expect(picker.cancelTransferRow.isHidden)
    }

    @Test func dronePipeInputWindowAlignsWithFlowV1StreamLimit() {
        let controllerID = UUID()
        let droneID = UUID()

        func makeClient(capabilities: [String]) -> DroneRemoteTerminalClient {
            let peer = DroneAuthenticatedPeer(
                identityFingerprint: "fp-pipe-window",
                hardware: .unknown,
                hello: DroneHello(capabilities: capabilities, selectedVersion: 1)
            )
            return DroneRemoteTerminalClient(
                droneID: droneID,
                controllerID: controllerID,
                connection: PipelinedTransferScriptedConnection(peer: peer)
            )
        }

        let modern = makeClient(capabilities: DroneProtocol.supportedCapabilities)
        #expect(modern.pipeInputWindowBytes == DroneStreamCreditWindow.streamLimit)

        let legacyPipeV2 = makeClient(capabilities: ["terminal.v1", "pipe.v1", "pipe.v2"])
        #expect(legacyPipeV2.pipeInputWindowBytes == DroneLimits.maxPipeWindowBytes)

        let legacyPipeV1 = makeClient(capabilities: ["terminal.v1", "pipe.v1"])
        #expect(legacyPipeV1.pipeInputWindowBytes == 0)
    }

    @Test func pipelinedStreamUploadUsesSlidingWindowAndPreservesExactOffsets() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pilot-pipelined-upload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let totalBytes = 12 * 256 * 1_024
        let payload = Data((0..<totalBytes).map { UInt8(($0 &* 131 &+ 17) & 0xFF) })
        let expectedSHA = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let sourceURL = tempDir.appendingPathComponent("payload.bin")
        try payload.write(to: sourceURL)

        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fp-pipelined-upload",
            hardware: .unknown,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, selectedVersion: 1)
        )
        let connection = PipelinedTransferScriptedConnection(peer: peer)
        let client = DroneRemoteTerminalClient(droneID: UUID(), controllerID: UUID(), connection: connection)

        let transferID = UUID()
        let uploadState = OSAllocatedUnfairLock(initialState: (
            offsets: [Int64](),
            received: Data(),
            inFlight: 0,
            peakInFlight: 0,
            finishedSHA: ""
        ))
        connection.onSend = { [weak client] envelope in
            guard let client, let reqID = envelope.requestID, case .transfer(let message) = envelope.body else { return }
            switch message {
            case .openPath:
                Task {
                    await client.handle(DroneEnvelope(
                        kind: .transferAck, requestID: reqID,
                        body: .transfer(.ack(id: transferID, offset: 0, path: nil))
                    ))
                }
            case .chunk(let id, let offset, let data):
                let nextEnd = offset + Int64(data.count)
                uploadState.withLock { state in
                    state.offsets.append(offset)
                    state.received.append(data)
                    state.inFlight += 1
                    state.peakInFlight = max(state.peakInFlight, state.inFlight)
                }
                Task {
                    try? await Task.sleep(for: .milliseconds(25))
                    uploadState.withLock { $0.inFlight -= 1 }
                    await client.handle(DroneEnvelope(
                        kind: .transferAck, requestID: reqID,
                        body: .transfer(.ack(id: id, offset: nextEnd, path: nil))
                    ))
                }
            case .finish(let id, let sha):
                uploadState.withLock { $0.finishedSHA = sha }
                Task {
                    await client.handle(DroneEnvelope(
                        kind: .transferAck, requestID: reqID,
                        body: .transfer(.ack(id: id, offset: Int64(totalBytes), path: "/workspace/payload.bin"))
                    ))
                }
            default: break
            }
        }

        let published = try await client.uploadWorkspaceFile(sourceURL, to: "payload.bin") { _, _ in }
        #expect(published == "/workspace/payload.bin")
        let summary = uploadState.withLock { $0 }
        #expect(summary.peakInFlight == 8)
        #expect(summary.offsets == (0..<12).map { Int64($0 * 256 * 1_024) })
        #expect(summary.received == payload)
        #expect(summary.finishedSHA == expectedSHA)
    }

    @Test func pipelinedDownloadWorkspaceFileHandlesFullPipelineShortReadsAndShrunkFiles() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pilot-pipelined-download-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let totalBytes = 12 * 256 * 1_024
        let source = Data((0..<totalBytes).map { UInt8(($0 &* 73 &+ 5) & 0xFF) })
        let expectedSHA = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()

        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fp-pipelined-download",
            hardware: .unknown,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, selectedVersion: 1)
        )
        let connection = PipelinedTransferScriptedConnection(peer: peer)
        let client = DroneRemoteTerminalClient(droneID: UUID(), controllerID: UUID(), connection: connection)

        // 1. Full 12-chunk pipelined download (expect peak 8 chunks in flight).
        let readStats = OSAllocatedUnfairLock(initialState: (inFlight: 0, peakInFlight: 0))
        connection.onSend = { [weak client] envelope in
            guard let client, let reqID = envelope.requestID,
                  case .transfer(.read(_, _, let offset, let maxBytes)) = envelope.body else { return }
            readStats.withLock {
                $0.inFlight += 1
                $0.peakInFlight = max($0.peakInFlight, $0.inFlight)
            }
            Task {
                try? await Task.sleep(for: .milliseconds(25))
                readStats.withLock { $0.inFlight -= 1 }
                let start = Int(offset)
                let end = min(source.count, start + maxBytes)
                let slice = start < source.count ? Data(source[start..<end]) : Data()
                await client.handle(DroneEnvelope(
                    kind: .transferAck, requestID: reqID,
                    body: .transfer(.readData(offset: offset, data: slice, eof: end >= source.count))
                ))
            }
        }
        let fullDest = tempDir.appendingPathComponent("full.bin")
        let fullResult = try await client.downloadWorkspaceFile("full.bin", to: fullDest, expectedBytes: Int64(totalBytes)) { _, _ in }
        #expect(fullResult.bytes == Int64(totalBytes))
        #expect(fullResult.sha256 == expectedSHA)
        #expect(try Data(contentsOf: fullDest) == source)
        #expect(readStats.withLock { $0.peakInFlight } == 8)

        // 2. Short-read server (returns 64 KiB chunks when asked for 256 KiB).
        let shortData = Data(source.prefix(300 * 1_024))
        let shortSHA = SHA256.hash(data: shortData).map { String(format: "%02x", $0) }.joined()
        connection.onSend = { [weak client] envelope in
            guard let client, let reqID = envelope.requestID,
                  case .transfer(.read(_, _, let offset, _)) = envelope.body else { return }
            Task {
                let start = Int(offset)
                let end = min(shortData.count, start + 64 * 1_024)
                let slice = start < shortData.count ? Data(shortData[start..<end]) : Data()
                await client.handle(DroneEnvelope(
                    kind: .transferAck, requestID: reqID,
                    body: .transfer(.readData(offset: offset, data: slice, eof: end >= shortData.count))
                ))
            }
        }
        let shortDest = tempDir.appendingPathComponent("short.bin")
        let shortResult = try await client.downloadWorkspaceFile("short.bin", to: shortDest, expectedBytes: Int64(shortData.count)) { _, _ in }
        #expect(shortResult.bytes == Int64(shortData.count))
        #expect(shortResult.sha256 == shortSHA)
        #expect(try Data(contentsOf: shortDest) == shortData)

        // 3. File shrunk mid-transfer: speculative reads past actual EOF return invalidCursor error,
        //    which must be discarded cleanly once EOF is observed.
        let shrunkData = Data(source.prefix(300 * 1_024))
        let shrunkSHA = SHA256.hash(data: shrunkData).map { String(format: "%02x", $0) }.joined()
        connection.onSend = { [weak client] envelope in
            guard let client, let reqID = envelope.requestID,
                  case .transfer(.read(_, _, let offset, let maxBytes)) = envelope.body else { return }
            Task {
                let start = Int(offset)
                if start > shrunkData.count {
                    await client.handle(DroneEnvelope(
                        kind: .error, requestID: reqID,
                        body: .error(DroneErrorBody(code: "invalidCursor", retryable: false))
                    ))
                    return
                }
                let end = min(shrunkData.count, start + maxBytes)
                let slice = Data(shrunkData[start..<end])
                await client.handle(DroneEnvelope(
                    kind: .transferAck, requestID: reqID,
                    body: .transfer(.readData(offset: offset, data: slice, eof: end >= shrunkData.count))
                ))
            }
        }
        let shrunkDest = tempDir.appendingPathComponent("shrunk.bin")
        let shrunkResult = try await client.downloadWorkspaceFile("shrunk.bin", to: shrunkDest, expectedBytes: Int64(2 * 1_024 * 1_024)) { _, _ in }
        #expect(shrunkResult.bytes == Int64(shrunkData.count))
        #expect(shrunkResult.sha256 == shrunkSHA)
        #expect(try Data(contentsOf: shrunkDest) == shrunkData)
    }

    @Test func pilotFleetCopyPipelinesSmallDirectoryCopiesWithBoundedConcurrency() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pilot-fleet-copy-\(UUID().uuidString)", isDirectory: true)
        let localSource = tempDir.appendingPathComponent("src", isDirectory: true)
        let localPulled = tempDir.appendingPathComponent("pulled", isDirectory: true)
        try FileManager.default.createDirectory(at: localSource, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var expectedFiles: [String: Data] = [:]
        for index in 0..<10 {
            let name = String(format: "file-%02d.txt", index)
            let content = Data("payload-\(index)-\(String(repeating: "x", count: 512))".utf8)
            try content.write(to: localSource.appendingPathComponent(name))
            expectedFiles[name] = content
        }

        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fp-fleet-copy",
            hardware: .unknown,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, selectedVersion: 1)
        )
        let connection = PipelinedTransferScriptedConnection(peer: peer)
        let factory = PipelinedTransferFactory(connection: connection)
        let persistence = DroneRegistryPersistence(url: tempDir.appendingPathComponent("drones.json"))
        let store = DroneStore(
            persistence: persistence,
            transport: factory,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120)),
            worktreeRegistry: DroneWorktreeRegistry(fileURL: tempDir.appendingPathComponent("worktrees.json")),
            tailscaleResolver: DroneTailscaleResolver(storageURL: tempDir.appendingPathComponent("tailscale.json"))
        )
        let droneID = try store.addManual(name: "CopyMini", host: "100.64.0.55", port: "9443")
        store.start()
        defer { store.stop() }

        for _ in 0..<100 where store.states[droneID]?.isConnected != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.states[droneID]?.isConnected == true)

        let remoteFS = OSAllocatedUnfairLock(initialState: (
            files: [String: Data](),
            uploads: [UUID: (path: String, data: Data)](),
            activeUploads: 0,
            peakUploads: 0,
            activeReads: 0,
            peakReads: 0
        ))
        connection.onSend = { [weak connection] envelope in
            guard let connection, let reqID = envelope.requestID, case .transfer(let message) = envelope.body else { return }
            switch message {
            case .inspect(_, let path):
                let reply: DroneFileTransferMessage = remoteFS.withLock { state in
                    if path == "dst" {
                        let names = state.files.keys
                            .filter { $0.hasPrefix("dst/") }
                            .map { String($0.dropFirst(4)) }
                            .sorted()
                        return .inspected(exists: !names.isEmpty, isDirectory: !names.isEmpty, bytes: 0, entries: names)
                    }
                    if let data = state.files[path] {
                        return .inspected(exists: true, isDirectory: false, bytes: Int64(data.count), entries: nil)
                    }
                    return .inspected(exists: false, isDirectory: false, bytes: 0, entries: nil)
                }
                connection.enqueue(DroneEnvelope(kind: .transferAck, requestID: reqID, body: .transfer(reply)))
            case .openPath(_, let path, _, let makeDir):
                if makeDir {
                    connection.enqueue(DroneEnvelope(
                        kind: .transferAck, requestID: reqID,
                        body: .transfer(.ack(id: UUID(), offset: 0, path: "/remote/\(path)"))
                    ))
                } else {
                    let id = UUID()
                    remoteFS.withLock { state in
                        state.uploads[id] = (path, Data())
                        state.activeUploads += 1
                        state.peakUploads = max(state.peakUploads, state.activeUploads)
                    }
                    Task {
                        try? await Task.sleep(for: .milliseconds(25))
                        connection.enqueue(DroneEnvelope(
                            kind: .transferAck, requestID: reqID,
                            body: .transfer(.ack(id: id, offset: 0, path: nil))
                        ))
                    }
                }
            case .chunk(let id, _, let data):
                let nextOffset: Int64 = remoteFS.withLock { state in
                    state.uploads[id]?.data.append(data)
                    return Int64(state.uploads[id]?.data.count ?? 0)
                }
                connection.enqueue(DroneEnvelope(
                    kind: .transferAck, requestID: reqID,
                    body: .transfer(.ack(id: id, offset: nextOffset, path: nil))
                ))
            case .finish(let id, _):
                let path: String = remoteFS.withLock { state in
                    state.activeUploads -= 1
                    guard let upload = state.uploads.removeValue(forKey: id) else { return "/remote/unknown" }
                    state.files[upload.path] = upload.data
                    return "/remote/\(upload.path)"
                }
                connection.enqueue(DroneEnvelope(
                    kind: .transferAck, requestID: reqID,
                    body: .transfer(.ack(id: id, offset: 0, path: path))
                ))
            case .read(_, let path, let offset, let maxBytes):
                remoteFS.withLock { state in
                    state.activeReads += 1
                    state.peakReads = max(state.peakReads, state.activeReads)
                }
                Task {
                    try? await Task.sleep(for: .milliseconds(25))
                    let reply: DroneFileTransferMessage = remoteFS.withLock { state in
                        state.activeReads -= 1
                        let data = state.files[path] ?? Data()
                        let start = Int(offset)
                        let end = min(data.count, start + maxBytes)
                        return .readData(offset: offset, data: Data(data[start..<end]), eof: end >= data.count)
                    }
                    connection.enqueue(DroneEnvelope(kind: .transferAck, requestID: reqID, body: .transfer(reply)))
                }
            default: break
            }
        }

        let coordinator = PilotFleetCoordinator(store: store)
        _ = try await coordinator.copy(fields: [
            "direction": .string("push"),
            "source": .string(localSource.path),
            "destination": .string("dst"),
            "recursive": .bool(true),
        ], target: droneID, emit: { _ in })

        _ = try await coordinator.copy(fields: [
            "direction": .string("pull"),
            "source": .string("dst"),
            "destination": .string(localPulled.path),
            "recursive": .bool(true),
        ], target: droneID, emit: { _ in })

        let stats = remoteFS.withLock { ($0.peakUploads, $0.peakReads, $0.files) }
        #expect(stats.0 > 1 && stats.0 <= PilotFleetCoordinator.maxConcurrentFileCopies)
        #expect(stats.1 > 1 && stats.1 <= PilotFleetCoordinator.maxConcurrentFileCopies)
        for (name, data) in expectedFiles {
            #expect(stats.2["dst/\(name)"] == data)
            #expect(try Data(contentsOf: localPulled.appendingPathComponent(name)) == data)
        }
    }
}

private final class PipelinedTransferScriptedConnection: DroneConnection, @unchecked Sendable {
    let peer: DroneAuthenticatedPeer
    private let incomingContinuation: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation
    private let incomingStream: AsyncThrowingStream<DroneEnvelope, any Error>
    private var incomingIterator: AsyncThrowingStream<DroneEnvelope, any Error>.AsyncIterator
    private let sendHandler = OSAllocatedUnfairLock<(@Sendable (DroneEnvelope) -> Void)?>(initialState: nil)

    var onSend: (@Sendable (DroneEnvelope) -> Void)? {
        get { sendHandler.withLock { $0 } }
        set { sendHandler.withLock { $0 = newValue } }
    }

    init(peer: DroneAuthenticatedPeer) {
        self.peer = peer
        var captured: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation!
        let stream = AsyncThrowingStream<DroneEnvelope, any Error> { captured = $0 }
        incomingStream = stream
        incomingContinuation = captured
        incomingIterator = stream.makeAsyncIterator()
    }

    func enqueue(_ envelope: DroneEnvelope) {
        incomingContinuation.yield(envelope)
    }

    func send(_ envelope: DroneEnvelope) async throws {
        onSend?(envelope)
    }

    func receive() async throws -> DroneEnvelope {
        guard let next = try await incomingIterator.next() else {
            throw DroneTransportError.disconnected
        }
        return next
    }

    func close() {
        incomingContinuation.finish()
    }
}

@MainActor
private final class PipelinedTransferFactory: DroneTransportFactory {
    var onPairingRequest: ((DronePairingRequest) -> Void)?
    private let connection: PipelinedTransferScriptedConnection

    init(connection: PipelinedTransferScriptedConnection) {
        self.connection = connection
    }

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        connection
    }

    func revoke(droneID: UUID) async throws {}
}
