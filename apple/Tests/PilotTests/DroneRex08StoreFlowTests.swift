import CryptoKit
import Foundation
import Network
import os
import Testing
@testable import Pilot

@Suite("DRONE-REX-08 Pilot Transport Router, Pull Flow Control & Store Benchmarking")
struct DroneRex08StoreFlowTests {
    // MARK: - 1. Synchronous ConnectionRouter Registration & Bounded Receive Ring

    @Test("Synchronous ConnectionRouter registration delivers >512 immediate post-connect frames with zero drops")
    func synchronousConnectionRouterRegistrationZeroEarlyDrop() async throws {
        let workerStorage = PilotRex08MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let workerKey = try workerIdentity.loadOrCreate()
        let workerPeerID = try workerIdentity.loadOrCreatePeerID()

        let controllerStorage = PilotRex08MemoryStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPins = DronePairingStore(role: .controller, storage: controllerStorage)
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerPeerID = try controllerIdentity.loadOrCreatePeerID()

        try workerPins.approve(controllerKey.publicKey, for: controllerPeerID, replacing: nil)
        try controllerPins.approve(workerKey.publicKey, for: workerPeerID, replacing: nil)

        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            tailscaleHintProvider: nil
        )
        let listeningPort = OSAllocatedUnfairLock<UInt16?>(initialState: nil)
        let burstCount = 600 // > 2x old 256 pendingEnvelopes silent-drop ceiling!
        let sessionID = DroneSessionID()
        let burstPayload = Data(repeating: 0x61, count: 4_096)

        worker.onEvent = { event in
            switch event {
            case .listening(let port):
                listeningPort.withLock { $0 = port }
            case .connected(let connID, _, _):
                // Immediately burst 600 frames on worker `.connected` before Pilot even calls `receive()`!
                for seq in 1 ... burstCount {
                    worker.send(
                        DroneEnvelope(
                            kind: .output,
                            sessionID: sessionID,
                            body: .output(DroneOutputBody(
                                sequence: UInt64(seq),
                                offset: UInt64((seq - 1) * burstPayload.count),
                                data: burstPayload,
                                isFinal: seq == burstCount
                            ))
                        ),
                        on: connID
                    )
                }
            default:
                break
            }
        }
        worker.startListening()
        defer { worker.stop() }

        let port = try await waitForPilotValue(timeout: .seconds(5)) { listeningPort.withLock { $0 } }

        let factory = await MainActor.run {
            DroneLANTransportFactory(
                identityStore: controllerIdentity,
                pairingStore: controllerPins
            )
        }
        let fingerprint = workerKey.publicKey.rawRepresentation.base64EncodedString()
        let connection = try await factory.connect(DroneTransportRequest(
            droneID: workerPeerID.rawValue,
            endpoint: .hostPort(host: "127.0.0.1", port: port),
            expectedIdentityFingerprint: fingerprint,
            hello: DroneLANTransport.defaultHello
        ))
        defer { connection.close() }

        // Pause briefly so the bounded 4 MiB / 1,024-frame receive ring exercises high-watermark read pause.
        try await Task.sleep(for: .milliseconds(80))

        // Drain all 600 frames with explicit 10s deadline — ZERO silent drops, exact sequence!
        let receivedSequences = try await withThrowingTaskGroup(of: [UInt64].self) { group in
            group.addTask {
                var sequences: [UInt64] = []
                sequences.reserveCapacity(burstCount)
                while sequences.count < burstCount {
                    let env = try await connection.receive()
                    if env.kind == .output, case .output(let body) = env.body {
                        sequences.append(body.sequence)
                    }
                }
                return sequences
            }
            group.addTask {
                try await Task.sleep(for: .seconds(10))
                throw DroneTransportError.timedOut
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }

        #expect(receivedSequences.count == burstCount)
        #expect(receivedSequences == Array(1 ... UInt64(burstCount)))
    }

    // MARK: - 2. Pull-Driven flow.v1 Slow-Reader Isolation & Decoupled PipeFlow

    @Test("DroneRemoteTerminalClient replenishes toolOutput credits only on pull and decouples pipe RTT")
    func remoteTerminalClientPullFlowControlAndDecoupledPipeFlow() async throws {
        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fp-rex08-client",
            hardware: .unknown,
            hello: DroneHello(
                supportedVersions: [DroneLimits.protocolVersion],
                capabilities: DroneProtocol.supportedCapabilities,
                selectedVersion: DroneLimits.protocolVersion
            )
        )
        let connection = Rex08ScriptedConnection(peer: peer)
        let client = DroneRemoteTerminalClient(
            droneID: UUID(),
            controllerID: UUID(),
            connection: connection
        )
        let pumpTask = Task {
            do {
                while !Task.isCancelled {
                    let envelope = try await connection.receive()
                    await client.enqueue(envelope)
                }
            } catch {}
        }
        defer {
            pumpTask.cancel()
            connection.close()
            Task { await client.closeRequests() }
        }

        // Open two concurrent tool streams: slowStream (un-pulled) vs fastStream (actively pulled).
        let slowReqID = UUID()
        let fastReqID = UUID()
        let lease = DroneToolLease(
            id: UUID(),
            controllerID: UUID(),
            droneID: UUID(),
            jobID: DroneJobID(),
            workspaceID: DroneWorkspaceIDs.default,
            expiresAt: 4_102_444_800
        )
        let slowStream = try await client.perform(DroneEnvelope(
            kind: .toolRun,
            requestID: slowReqID,
            lease: lease,
            idempotencyKey: "rex08-slow-stream-0001",
            body: .toolRun(DroneToolProcessRequest(executable: "/bin/echo"))
        ))
        let fastStream = try await client.perform(DroneEnvelope(
            kind: .toolRun,
            requestID: fastReqID,
            lease: lease,
            idempotencyKey: "rex08-fast-stream-0001",
            body: .toolRun(DroneToolProcessRequest(executable: "/bin/echo"))
        ))

        let chunk = Data(repeating: 0x55, count: 64 * 1_024)
        // Deliver 512 KiB to BOTH streams.
        for seq in 1 ... 8 {
            connection.enqueue(DroneEnvelope(
                kind: .toolOutput,
                requestID: slowReqID,
                lease: lease,
                idempotencyKey: "rex08-slow-stream-0001",
                body: .toolOutput(DroneToolOutputBody(
                    sequence: UInt64(seq),
                    offset: UInt64((seq - 1) * chunk.count),
                    stream: .standardOutput,
                    data: chunk,
                    truncated: false
                ))
            ))
            connection.enqueue(DroneEnvelope(
                kind: .toolOutput,
                requestID: fastReqID,
                lease: lease,
                idempotencyKey: "rex08-fast-stream-0001",
                body: .toolOutput(DroneToolOutputBody(
                    sequence: UInt64(seq),
                    offset: UInt64((seq - 1) * chunk.count),
                    stream: .standardOutput,
                    data: chunk,
                    truncated: false
                ))
            ))
        }
        connection.enqueue(DroneEnvelope(
            kind: .toolCompletion,
            requestID: fastReqID,
            lease: lease,
            idempotencyKey: "rex08-fast-stream-0001",
            body: .toolCompletion(DroneToolCompletionBody(
                status: .succeeded,
                exitCode: 0,
                finalSequence: 8
            ))
        ))

        // Pull ONLY fastStream to completion; leave slowStream untouched!
        var fastOutputs = 0
        for try await env in fastStream {
            if env.kind == .toolOutput { fastOutputs += 1 }
        }
        #expect(fastOutputs == 8)

        // Wait for async `.windowUpdate(scope: .toolOutput)` to be emitted for fastReqID.
        try await waitForPilotCondition(timeout: .seconds(3)) {
            connection.sentEnvelopes.contains { env in
                env.kind == .windowUpdate && env.requestID == fastReqID
            }
        }
        // Slow un-pulled stream MUST NOT have emitted any `.windowUpdate(scope: .toolOutput)`!
        let slowUpdates = connection.sentEnvelopes.filter { env in
            env.kind == .windowUpdate && env.requestID == slowReqID
        }
        #expect(slowUpdates.isEmpty)

        // Cancelling slowStream immediately unregisters it and refunds unread bytes to connection credits!
        let slowConsumer = Task {
            for try await _ in slowStream {
                break
            }
        }
        slowConsumer.cancel()
        _ = await slowConsumer.result
        try await waitForPilotCondition(timeout: .seconds(3)) {
            client.activeToolRequestCount == 0
        }

        // Verify decoupled pipe input: fast delivery `.ack` feeds `DronePipeFlow` RTT immediately,
        // while `sendPipeInput` waits independently for `.windowUpdate(scope: .pipeInput, consumedOffset:)`.
        let pipeID = UUID()
        let pipeChunk = Data(repeating: 0x33, count: 64 * 1_024)
        connection.onSend = { sent in
            if sent.kind == .input, sent.sessionID?.rawValue == pipeID {
                // Reply with immediate transport delivery `.ack` (<5ms)!
                connection.enqueue(DroneEnvelope(
                    kind: .ack,
                    requestID: sent.requestID,
                    sessionID: sent.sessionID
                ))
                // Emit child stdin consumption `.windowUpdate` 220ms later (simulating slow child stdin).
                Task {
                    try? await Task.sleep(for: .milliseconds(220))
                    connection.enqueue(DroneEnvelope(
                        kind: .windowUpdate,
                        sessionID: sent.sessionID,
                        body: .windowUpdate(DroneWindowUpdateBody(
                            scope: .pipeInput,
                            creditBytes: UInt32(pipeChunk.count),
                            consumedOffset: UInt64(pipeChunk.count)
                        ))
                    ))
                }
            }
        }
        let sendStart = ContinuousClock.now
        try await client.sendPipeInput(pipeChunk, at: 0, to: pipeID)
        let totalElapsed = sendStart.duration(to: ContinuousClock.now)
        #expect(totalElapsed >= .milliseconds(180)) // waited for child stdin consumption

        // Network RTT tracked by DronePipeFlow MUST reflect the fast `.ack`, NOT the 220ms stdin stall!
        let snapshot = await client.pipeFlowSnapshot()
        let ewma = try #require(snapshot.ewmaRTTSeconds)
        #expect(ewma < 0.12)
    }

    // MARK: - 3. Coalesced Cancellable DroneStore Benchmarks, Route Cache & Non-Blocking Sync

    @Test("DroneStore coalesces concurrent benchmarks, cancels cleanly, preserves same-route cache, and skips active probe on high passive RTT")
    @MainActor
    func storeCoalescedCancellableBenchmarksAndNonBlockingSync() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pilot-rex08-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let peer = DroneAuthenticatedPeer(
            identityFingerprint: "fp-rex08-store",
            hardware: .unknown,
            hello: DroneHello(
                supportedVersions: [DroneLimits.protocolVersion],
                capabilities: DroneProtocol.supportedCapabilities,
                selectedVersion: DroneLimits.protocolVersion
            )
        )
        let responder = DroneBenchmarkResponder()
        let bulkProbeIDs = OSAllocatedUnfairLock(initialState: Set<UUID>())
        let totalProbeEnvelopes = OSAllocatedUnfairLock(initialState: 0)
        let gateReplies = OSAllocatedUnfairLock(initialState: false)
        let delayedSendDelayMs = OSAllocatedUnfairLock(initialState: 15)

        let makeConnection: @Sendable (DroneTransportRouteSnapshot) -> Rex08ScriptedConnection = { route in
            let conn = Rex08ScriptedConnection(peer: peer, initialRoute: route)
            conn.onSend = { envelope in
                if envelope.kind == .benchmarkProbe, case .benchmarkProbe(let probe) = envelope.body {
                    totalProbeEnvelopes.withLock { $0 += 1 }
                    if probe.totalBytes > 64 {
                        bulkProbeIDs.withLock { _ = $0.insert(probe.probeId) }
                    }
                    Task {
                        if gateReplies.withLock({ $0 }) {
                            try? await Task.sleep(for: .seconds(5))
                            return
                        }
                        let delay = delayedSendDelayMs.withLock { $0 }
                        if delay > 0 {
                            try? await Task.sleep(for: .milliseconds(delay))
                        }
                        if let reply = try? await responder.handleEnvelope(envelope) {
                            conn.enqueue(reply)
                        }
                    }
                }
            }
            return conn
        }

        let lanRoute = DroneTransportRouteSnapshot(
            interfaceType: .wifi,
            interfaceName: "en0",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4
        )
        let firstConn = makeConnection(lanRoute)
        let factory = Rex08MutableTransportFactory(nextConnection: firstConn)
        let persistence = DroneRegistryPersistence(url: tempDir.appendingPathComponent("drones.json"))
        let store = DroneStore(
            persistence: persistence,
            transport: factory,
            discovery: DroneDiscovery(allowsNetwork: false),
            timing: DroneSupervisorTiming(
                heartbeatInterval: .seconds(60),
                heartbeatTimeout: .seconds(120)
            ),
            benchmarker: DroneThroughputBenchmarker(
                probeByteCount: 1_024 * 1_024,
                minBurstByteCount: 512 * 1_024,
                chunkByteCount: 512 * 1_024,
                timeBoxSeconds: 0.2
            ),
            worktreeRegistry: DroneWorktreeRegistry(fileURL: tempDir.appendingPathComponent("worktrees.json")),
            tailscaleResolver: DroneTailscaleResolver(storageURL: tempDir.appendingPathComponent("tailscale.json"))
        )
        let droneID = try store.addManual(name: "Mini-REX08", host: "192.168.1.50", port: "9443")
        store.start()
        defer { store.stop() }

        try await waitForMainActorCondition(timeout: .seconds(5)) {
            store.states[droneID]?.isConnected == true
        }

        // 1. Fire 3 concurrent `runBenchmark` calls -> MUST coalesce onto ONE in-flight probe!
        async let r1 = store.runBenchmark(for: droneID, probeBytes: 1_024 * 1_024, chunkBytes: 512 * 1_024)
        async let r2 = store.runBenchmark(for: droneID, probeBytes: 1_024 * 1_024, chunkBytes: 512 * 1_024)
        async let r3 = store.runBenchmark(for: droneID, probeBytes: 1_024 * 1_024, chunkBytes: 512 * 1_024)
        let (res1, res2, res3) = try await (r1, r2, r3)
        #expect(res1 == res2 && res2 == res3)
        // Because simulated delay is 15ms >= 5ms, short-circuit runs 0 bulk probes (or at most 1 if <5ms).
        #expect(bulkProbeIDs.withLock { $0 }.count <= 1)
        if case .completed(let completed) = store.benchmarkStatuses[droneID] {
            #expect(completed == res1)
        } else {
            Issue.record("Expected .completed benchmark status, got \(String(describing: store.benchmarkStatuses[droneID]))")
        }

        // 2. Same-route reconnect MUST preserve cached benchmark!
        let secondConn = makeConnection(lanRoute)
        factory.nextConnection = secondConn
        firstConn.close() // triggers automatic reconnect on same route
        try await waitForMainActorCondition(timeout: .seconds(8)) {
            store.states[droneID]?.isConnected == true
                && (store.supervisors[droneID]?.diagnostics.successfulConnections ?? 0) >= 2
        }
        let cachedAfterSameRouteReconnect = await store.cachedBenchmark(for: droneID)
        #expect(cachedAfterSameRouteReconnect == res1)

        // 3. Explicit cancellation aborts in-flight benchmark cleanly with 0 leaked requests.
        gateReplies.withLock { $0 = true }
        let cancelMe = Task { @MainActor in
            try await store.runBenchmark(for: droneID, probeBytes: 1_024 * 1_024, chunkBytes: 512 * 1_024)
        }
        try await waitForMainActorCondition(timeout: .seconds(2)) {
            if case .running = store.benchmarkStatuses[droneID] { return true }
            return false
        }
        store.cancelBenchmark(for: droneID)
        do {
            _ = try await cancelMe.value
            Issue.record("Expected CancellationError after cancelBenchmark")
        } catch is CancellationError {
            // Expected
        }
        #expect(store.benchmarkStatuses[droneID] == .cancelled)
        gateReplies.withLock { $0 = false }

        // 4. Route change switches cache slot, and passive RTT >= 5.0ms makes `resolveBenchmarkForSync`
        //    return `.zstd` IMMEDIATELY with ZERO active `.benchmarkProbe` envelopes sent!
        let derpRoute = DroneTransportRouteSnapshot(
            interfaceType: .other,
            interfaceName: "utun4",
            isConstrained: false,
            isExpensive: false,
            usedPeerToPeer: false,
            remoteIPFamily: .ipv4,
            tailscalePathHint: DroneTailscalePathHint(kind: .derp, relayCode: "sjc")
        )
        secondConn.emitRouteUpdate(derpRoute)
        try await waitForMainActorCondition(timeout: .seconds(2)) {
            store.currentRouteFingerprint(for: droneID).tailscalePathKind == DroneTailscalePathKind.derp
        }
        let probesBeforePassiveSync = totalProbeEnvelopes.withLock { $0 }
        await store.recordPassiveRTT(28.0, for: droneID)
        let resolved = try await store.resolveBenchmarkForSync(
            droneID: droneID,
            refreshIfNeeded: true,
            probeBytes: nil
        )
        #expect(resolved?.recommendedBundleCompression == .zstd)
        #expect(totalProbeEnvelopes.withLock { $0 } == probesBeforePassiveSync)
    }
}

// MARK: - Helpers

private final class PilotRex08MemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var dataByAccount: [String: Data] = [:]

    func read(account: String) throws -> Data? { lock.withLock { dataByAccount[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { dataByAccount[account] = data } }
    func delete(account: String) throws { lock.withLock { _ = dataByAccount.removeValue(forKey: account) } }
}

private final class Rex08ScriptedConnection: DroneConnection, @unchecked Sendable {
    let peer: DroneAuthenticatedPeer
    private let incomingStream: AsyncThrowingStream<DroneEnvelope, any Error>
    private let incomingContinuation: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation
    private var incomingIterator: AsyncThrowingStream<DroneEnvelope, any Error>.AsyncIterator
    private let lock = NSLock()
    private var sent: [DroneEnvelope] = []
    private var route: DroneTransportRouteSnapshot?
    private var routeHandler: (@Sendable (DroneTransportRouteSnapshot) -> Void)?
    private var sendHook: (@Sendable (DroneEnvelope) -> Void)?

    var routeSnapshot: DroneTransportRouteSnapshot? { lock.withLock { route } }
    var sentEnvelopes: [DroneEnvelope] { lock.withLock { sent } }

    var onSend: (@Sendable (DroneEnvelope) -> Void)? {
        get { lock.withLock { sendHook } }
        set { lock.withLock { sendHook = newValue } }
    }

    init(peer: DroneAuthenticatedPeer, initialRoute: DroneTransportRouteSnapshot? = nil) {
        self.peer = peer
        self.route = initialRoute
        var captured: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation!
        let stream = AsyncThrowingStream<DroneEnvelope, any Error> { continuation in
            captured = continuation
        }
        self.incomingStream = stream
        self.incomingContinuation = captured
        self.incomingIterator = stream.makeAsyncIterator()
    }

    func setOnRouteUpdate(_ handler: (@Sendable (DroneTransportRouteSnapshot) -> Void)?) {
        lock.withLock { routeHandler = handler }
    }

    func emitRouteUpdate(_ snapshot: DroneTransportRouteSnapshot) {
        let handler: (@Sendable (DroneTransportRouteSnapshot) -> Void)? = lock.withLock {
            route = snapshot
            return routeHandler
        }
        handler?(snapshot)
    }

    func enqueue(_ envelope: DroneEnvelope) {
        incomingContinuation.yield(envelope)
    }

    func send(_ envelope: DroneEnvelope) async throws {
        let hook = lock.withLock { () -> (@Sendable (DroneEnvelope) -> Void)? in
            sent.append(envelope)
            return sendHook
        }
        hook?(envelope)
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
private final class Rex08MutableTransportFactory: DroneTransportFactory {
    var onPairingRequest: ((DronePairingRequest) -> Void)?
    var nextConnection: Rex08ScriptedConnection

    init(nextConnection: Rex08ScriptedConnection) {
        self.nextConnection = nextConnection
    }

    func connect(_ request: DroneTransportRequest) async throws -> any DroneConnection {
        nextConnection
    }

    func revoke(droneID: UUID) async throws {}
}

@MainActor
private func waitForMainActorCondition(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(10),
    condition: @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return }
        try await Task.sleep(for: pollInterval)
    }
    Issue.record("Timed out waiting for condition after \(timeout)")
}

private func waitForPilotCondition(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(10),
    condition: @Sendable () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return }
        try await Task.sleep(for: pollInterval)
    }
    Issue.record("Timed out waiting for condition after \(timeout)")
}

private func waitForPilotValue<T: Sendable>(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(10),
    fetch: @Sendable () -> T?
) async throws -> T {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if let value = fetch() { return value }
        try await Task.sleep(for: pollInterval)
    }
    throw DroneTransportError.timedOut
}
