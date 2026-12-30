import AppKit
import Foundation
import Synchronization
import Testing
@testable import Pilot

@Suite("DroneStore sessionResume.v1 client preservation (#554)")
struct DroneSessionResumeClientTests {
    @Test("Preserves the exact DroneRemoteTerminalClient across sessionResume.v1 drop/reconnect with 0 dropped early output bytes and 0 spurious attach replays")
    @MainActor
    func preservesClientAndEarlyOutputAcrossSessionResumeReconnect() async throws {
        let dir = try makeTempDir("resume-drop")
        defer { try? FileManager.default.removeItem(at: dir) }
        let persistence = DroneRegistryPersistence(url: dir.appendingPathComponent("drones.json"))
        let endpoint = DroneEndpoint.hostPort(host: "192.168.1.40", port: 9_443)
        var record = DroneRecord(name: "Mini", endpoints: [endpoint])
        record.verifiedIdentityFingerprint = "fp-mini"
        try persistence.save([record])

        let remoteSessionID = UUID()
        let resumeCapabilities = ["terminal.v1", "terminal.v2", DroneProtocol.sessionResumeCapability]
        let earlyChunks = [
            DroneOutputBody(sequence: 1, offset: 6, data: Data("early-1|".utf8), isFinal: false),
            DroneOutputBody(sequence: 2, offset: 14, data: Data("early-2|".utf8), isFinal: false),
            DroneOutputBody(sequence: 3, offset: 22, data: Data("early-3".utf8), isFinal: true),
        ]

        let transport = ResumeSwapFakeTransport(fingerprint: "fp-mini", capabilities: resumeCapabilities)
        // Connection 2 immediately delivers resumed `.output` frames upon connect BEFORE any `.attach` could run.
        transport.onConnect = { attemptIndex, connection in
            if attemptIndex == 2 {
                for chunk in earlyChunks {
                    connection.emit(DroneEnvelope(
                        kind: .output,
                        sessionID: DroneSessionID(rawValue: remoteSessionID),
                        body: .output(chunk)
                    ))
                }
            }
        }

        let store = DroneStore(
            persistence: persistence,
            transport: transport,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                sleep: { _ in try await Task.sleep(for: .milliseconds(10)) }
            )
        )
        store.start()
        defer { store.stop() }

        #expect(await waitUntil { store.states[record.id]?.isConnected == true })
        let client1 = try #require(store.terminalClient(for: record.id) as? DroneRemoteTerminalClient)
        let conn1 = try #require(transport.connections.first)

        // Register a live terminal subscription on client1 and receive initial output.
        let reference = DroneTerminalSessionReference(droneID: record.id, sessionID: remoteSessionID, generation: 1)
        let receivedOutput = Mutex(Data())
        await client1.setOutputHandler({ body in
            receivedOutput.withLock { $0.append(body.data) }
            return true
        }, for: reference)

        conn1.emit(DroneEnvelope(
            kind: .output,
            sessionID: DroneSessionID(rawValue: remoteSessionID),
            body: .output(DroneOutputBody(sequence: 0, offset: 0, data: Data("hello|".utf8), isFinal: false))
        ))
        #expect(await waitUntil { String(decoding: receivedOutput.withLock { $0 }, as: UTF8.self) == "hello|" })

        // Start an in-flight RPC on conn1 that will never be answered before drop; swap must fail it cleanly.
        let staleRequestTask = Task { try await client1.currentDirectory(for: reference) }
        #expect(await waitUntil { conn1.sent.contains(where: { $0.kind == .workingDirectory }) })

        // Observe `.droneTerminalClientDidChange` notifications across the resumed swap.
        let clientChangeCount = Mutex(0)
        let observer = NotificationCenter.default.addObserver(
            forName: .droneTerminalClientDidChange, object: record.id, queue: nil
        ) { _ in clientChangeCount.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Drop conn1 unexpectedly -> DroneWorkerSupervisor reconnects via conn2 with sessionResume.v1!
        conn1.drop()
        #expect(await waitUntil { transport.connections.count == 2 && store.states[record.id]?.isConnected == true })

        let client2 = try #require(store.terminalClient(for: record.id) as? DroneRemoteTerminalClient)
        let conn2 = transport.connections[1]

        // 1. Exact same DroneRemoteTerminalClient instance preserved (===), 0 client-change notifications!
        #expect(client2 === client1)
        #expect(clientChangeCount.withLock { $0 } == 0)

        // 2. 100% of early resumed `.output` bytes delivered (0 bytes dropped)!
        let expectedText = "hello|early-1|early-2|early-3"
        #expect(await waitUntil { String(decoding: receivedOutput.withLock { $0 }, as: UTF8.self) == expectedText })
        #expect(String(decoding: receivedOutput.withLock { $0 }, as: UTF8.self) == expectedText)

        // 3. 0 spurious `.attach` requests sent on conn2!
        #expect(conn2.sent.filter { $0.kind == .attach }.isEmpty)

        // 4. `.acknowledge` for final early resumed output routed to conn2 (not dead conn1)!
        #expect(await waitUntil { conn2.sent.contains(where: { $0.kind == .acknowledge }) })

        // 5. Stale in-flight request from dead conn1 failed cleanly, while new input routes over conn2!
        do {
            _ = try await staleRequestTask.value
            Issue.record("Expected stale in-flight request on dead socket to fail")
        } catch {
            #expect(error as? DroneTransportError == .disconnected)
        }
        try await client2.sendInput(Data("ls\n".utf8), to: reference)
        #expect(conn2.sent.contains(where: { $0.kind == .input }))
    }

    @Test("Preserves DroneRemoteTerminalClient across make-before-break route swap when sessionResume.v1 is negotiated")
    @MainActor
    func preservesClientAcrossMakeBeforeBreakSwap() async throws {
        let dir = try makeTempDir("resume-mbb")
        defer { try? FileManager.default.removeItem(at: dir) }
        let persistence = DroneRegistryPersistence(url: dir.appendingPathComponent("drones.json"))
        let bonjour = DroneEndpoint.bonjour(name: "mini-lan", type: "_blau-drone._tcp", domain: "local.")
        let tailscale = DroneEndpoint.hostPort(host: "100.64.0.10", port: 9_443)
        var record = DroneRecord(name: "Mini", endpoints: [tailscale], discoveryID: "mini-mbb")
        record.verifiedIdentityFingerprint = "fp-mini"
        try persistence.save([record])

        let remoteSessionID = UUID()
        let transport = ResumeSwapFakeTransport(
            fingerprint: "fp-mini",
            capabilities: ["terminal.v1", DroneProtocol.sessionResumeCapability]
        )
        transport.onConnect = { attemptIndex, connection in
            if attemptIndex == 2 {
                connection.emit(DroneEnvelope(
                    kind: .output,
                    sessionID: DroneSessionID(rawValue: remoteSessionID),
                    body: .output(DroneOutputBody(sequence: 0, offset: 0, data: Data("promoted-bytes".utf8), isFinal: false))
                ))
            }
        }

        let store = DroneStore(
            persistence: persistence,
            transport: transport,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                upgradeProbeCooldown: .zero
            )
        )
        store.start()
        defer { store.stop() }

        #expect(await waitUntil { store.states[record.id]?.isConnected == true })
        let client1 = try #require(store.terminalClient(for: record.id) as? DroneRemoteTerminalClient)
        let gen1 = try #require(store.diagnostics[record.id]?.generation)
        let received = Mutex(Data())
        let reference = DroneTerminalSessionReference(droneID: record.id, sessionID: remoteSessionID, generation: 1)
        await client1.setOutputHandler({ body in
            received.withLock { $0.append(body.data) }
            return true
        }, for: reference)

        let changeCount = Mutex(0)
        let observer = NotificationCenter.default.addObserver(
            forName: .droneTerminalClientDidChange, object: record.id, queue: nil
        ) { _ in changeCount.withLock { $0 += 1 } }
        defer { NotificationCenter.default.removeObserver(observer) }

        // Bonjour discovers LAN -> make-before-break promotion increments generation without dropping client1.
        store.applyDiscoveredCandidates([
            DroneDiscoveryCandidate(id: "mini-mbb", displayName: "Mini", endpoint: bonjour, advertisedProtocolVersions: [1]),
        ])
        #expect(await waitUntil { (store.diagnostics[record.id]?.generation ?? 0) > gen1 })
        let client2 = try #require(store.terminalClient(for: record.id) as? DroneRemoteTerminalClient)
        #expect(client2 === client1)
        #expect(changeCount.withLock { $0 } == 0)
        #expect(await waitUntil { String(decoding: received.withLock { $0 }, as: UTF8.self) == "promoted-bytes" })
        #expect(transport.connections[1].sent.filter { $0.kind == .attach }.isEmpty)
    }

    @Test("Non-resumed reconnects and expired resume windows cleanly replace DroneRemoteTerminalClient and re-attach")
    @MainActor
    func nonResumedAndExpiredReconnectsReplaceClientAndReattach() async throws {
        // 1. Peer WITHOUT sessionResume.v1 replaces client and triggers TerminalSessionProvider re-attach.
        let dir1 = try makeTempDir("non-resumed")
        defer { try? FileManager.default.removeItem(at: dir1) }
        let persistence1 = DroneRegistryPersistence(url: dir1.appendingPathComponent("drones.json"))
        var record1 = DroneRecord(name: "Legacy", endpoints: [.hostPort(host: "192.168.1.41", port: 9_443)])
        record1.verifiedIdentityFingerprint = "fp-legacy"
        try persistence1.save([record1])

        let remoteSessionID = UUID()
        let transport1 = ResumeSwapFakeTransport(
            fingerprint: "fp-legacy",
            capabilities: ["terminal.v1"],
            autoReplySessionID: remoteSessionID
        )
        let store1 = DroneStore(
            persistence: persistence1,
            transport: transport1,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                sleep: { _ in try await Task.sleep(for: .milliseconds(10)) }
            )
        )
        let provider = TerminalSessionProvider { id in MainActor.assumeIsolated { store1.terminalClient(for: id) } }
        let pane = Pane(kind: .terminal, terminalDestination: .drone(droneID: record1.id))
        store1.start()
        defer { store1.stop() }

        #expect(await waitUntil { store1.states[record1.id]?.isConnected == true })
        _ = try await provider.restore(pane: pane)
        let client1 = try #require(store1.terminalClient(for: record1.id) as? DroneRemoteTerminalClient)

        transport1.connections[0].drop()
        #expect(await waitUntil { transport1.connections.count == 2 && store1.states[record1.id]?.isConnected == true })
        let client2 = try #require(store1.terminalClient(for: record1.id) as? DroneRemoteTerminalClient)
        #expect(client2 !== client1)
        #expect(await waitUntil { transport1.connections[1].sent.contains(where: { $0.kind == .attach }) })

        // 2. Peer WITH sessionResume.v1 whose disconnect exceeds the 60 s ticket TTL replaces client cleanly.
        let dir2 = try makeTempDir("expired-resume")
        defer { try? FileManager.default.removeItem(at: dir2) }
        let persistence2 = DroneRegistryPersistence(url: dir2.appendingPathComponent("drones.json"))
        var record2 = DroneRecord(name: "Expired", endpoints: [.hostPort(host: "192.168.1.42", port: 9_443)])
        record2.verifiedIdentityFingerprint = "fp-exp"
        try persistence2.save([record2])

        let clockNow = Mutex(Date(timeIntervalSince1970: 1_000))
        let transport2 = ResumeSwapFakeTransport(
            fingerprint: "fp-exp",
            capabilities: ["terminal.v1", DroneProtocol.sessionResumeCapability]
        )
        let store2 = DroneStore(
            persistence: persistence2,
            transport: transport2,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120),
                sleep: { duration in
                    // Keep the 60 s expiry task parked while retry sleep finishes fast after clock jump.
                    if duration >= .seconds(30) { try await Task.sleep(for: .seconds(30)) } else {
                        clockNow.withLock { $0 = $0.addingTimeInterval(65) }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                }
            ),
            date: { clockNow.withLock { $0 } }
        )
        store2.start()
        defer { store2.stop() }

        #expect(await waitUntil { store2.states[record2.id]?.isConnected == true })
        let expClient1 = try #require(store2.terminalClient(for: record2.id) as? DroneRemoteTerminalClient)
        transport2.connections[0].drop()
        #expect(await waitUntil { transport2.connections.count == 2 && store2.states[record2.id]?.isConnected == true })
        let expClient2 = try #require(store2.terminalClient(for: record2.id) as? DroneRemoteTerminalClient)
        #expect(expClient2 !== expClient1)
    }

    @Test("NSWorkspace.didWakeNotification triggers immediate post-wake probe on connected DroneStore supervisors")
    @MainActor
    func didWakeNotificationTriggersPostWakeProbe() async throws {
        let dir = try makeTempDir("wake-probe")
        defer { try? FileManager.default.removeItem(at: dir) }
        let persistence = DroneRegistryPersistence(url: dir.appendingPathComponent("drones.json"))
        var record = DroneRecord(name: "WakeMini", endpoints: [.hostPort(host: "192.168.1.45", port: 9_443)])
        record.verifiedIdentityFingerprint = "fp-wake"
        try persistence.save([record])

        let transport = ResumeSwapFakeTransport(
            fingerprint: "fp-wake",
            capabilities: ["terminal.v1", DroneProtocol.sessionResumeCapability]
        )
        let store = DroneStore(
            persistence: persistence,
            transport: transport,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(heartbeatInterval: .seconds(60), heartbeatTimeout: .seconds(120))
        )
        store.start()
        defer { store.stop() }

        #expect(await waitUntil { store.states[record.id]?.isConnected == true })
        let conn1 = try #require(transport.connections.first)
        #expect(conn1.sent.filter { $0.kind == .benchmarkProbe }.isEmpty)

        // Post macOS didWakeNotification -> DroneStore triggers immediate post-wake liveness probe!
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(await waitUntil { conn1.sent.contains(where: { $0.kind == .benchmarkProbe }) })
    }

    private func makeTempDir(_ suffix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-session-resume-\(suffix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func waitUntil(timeout: Duration = .seconds(3), _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate()
    }
}

// MARK: - Test Doubles

@MainActor
private final class ResumeSwapFakeTransport: DroneTransportFactory {
    let fingerprint: String
    let capabilities: [String]
    let autoReplySessionID: UUID?
    var onConnect: ((Int, ResumeSwapFakeConnection) -> Void)?
    private(set) var connections: [ResumeSwapFakeConnection] = []

    init(fingerprint: String, capabilities: [String], autoReplySessionID: UUID? = nil) {
        self.fingerprint = fingerprint
        self.capabilities = capabilities
        self.autoReplySessionID = autoReplySessionID
    }

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        let connection = ResumeSwapFakeConnection(
            fingerprint: fingerprint,
            capabilities: capabilities,
            autoReplySessionID: autoReplySessionID
        )
        connections.append(connection)
        onConnect?(connections.count, connection)
        return connection
    }

    func revoke(droneID: UUID) async throws {}
}

private final class ResumeSwapFakeConnection: DroneConnection, @unchecked Sendable {
    let peer: DroneAuthenticatedPeer
    private let autoReplySessionID: UUID?
    private let lock = NSLock()
    private var sentEnvelopes: [DroneEnvelope] = []
    private var closed = false
    private let stream: AsyncThrowingStream<DroneEnvelope, any Error>
    private let continuation: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation

    var sent: [DroneEnvelope] { lock.withLock { sentEnvelopes } }

    init(fingerprint: String, capabilities: [String], autoReplySessionID: UUID?) {
        peer = DroneAuthenticatedPeer(
            identityFingerprint: fingerprint,
            hardware: .unknown,
            hello: DroneHello(capabilities: capabilities, selectedVersion: 1)
        )
        self.autoReplySessionID = autoReplySessionID
        (stream, continuation) = AsyncThrowingStream.makeStream()
    }

    func send(_ envelope: DroneEnvelope) async throws {
        try lock.withLock {
            guard !closed else { throw DroneTransportError.disconnected }
            sentEnvelopes.append(envelope)
        }
        if let autoReplySessionID {
            if envelope.kind == .create {
                continuation.yield(DroneEnvelope(
                    kind: .created, requestID: envelope.requestID, sessionID: DroneSessionID(rawValue: autoReplySessionID)
                ))
            } else if envelope.kind == .attach {
                continuation.yield(DroneEnvelope(
                    kind: .attached, requestID: envelope.requestID, sessionID: DroneSessionID(rawValue: autoReplySessionID)
                ))
            }
        }
    }

    func receive() async throws -> DroneEnvelope {
        var iterator = stream.makeAsyncIterator()
        guard let next = try await iterator.next() else { throw DroneTransportError.disconnected }
        return next
    }

    func emit(_ envelope: DroneEnvelope) {
        continuation.yield(envelope)
    }

    func drop() {
        lock.withLock { closed = true }
        continuation.finish(throwing: DroneTransportError.disconnected)
    }

    func close() {
        lock.withLock { closed = true }
        continuation.finish()
    }
}
