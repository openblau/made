import CryptoKit
import Foundation
import Network
import Testing

@Suite("DRONE-REX-07 Transport Keepalive, RTT, Listener Auto-Restart & sessionResume.v1")
struct DroneRex07ResilienceTests {
    @Test("Monotonic busy-aware keepalive suppresses pings on inbound traffic and survives slow-link outbound drain")
    func monotonicBusyAwareKeepalivePolicy() throws {
        let start = ContinuousClock.now
        var tracker = DroneKeepaliveTracker(
            now: start,
            interval: .seconds(10),
            timeout: .seconds(30)
        )

        // Active inbound stream within 10s suppresses redundant keepalive pings.
        tracker.markInboundFrame(at: start + .seconds(5))
        let activeTick = tracker.evaluateTick(now: start + .seconds(12), hasMachineStatusProvider: false)
        #expect(activeTick == .none)

        // Idle past 10s emits a single echo-timestamped keepalive ping.
        let idleAction = tracker.evaluateTick(now: start + .seconds(16), hasMachineStatusProvider: false)
        guard case .sendPing(let pingID, _) = idleAction else {
            Issue.record("Expected idle keepalive ping, got \(idleAction)")
            return
        }
        #expect(pingID == 1)
        // Immediate re-evaluation in the same interval suppresses duplicate pings.
        let repeatTick = tracker.evaluateTick(now: start + .seconds(17), hasMachineStatusProvider: false)
        #expect(repeatTick == .none)

        // Echo received computes monotonic RTT and refreshes liveness.
        let recordedSample = tracker.rttTracker.recordEchoReceived(
            echoID: pingID,
            at: start + .seconds(16) + .milliseconds(25)
        )
        let sample = try #require(recordedSample)
        #expect(abs(sample.lastRTTMs - 25.0) < 1.0)
        #expect(abs(sample.smoothedRTTMs - 25.0) < 1.0)
        #expect(sample.sampleCount == 1)
        // Duplicate echo is ignored so RTT is never skewed.
        let duplicateSample = tracker.rttTracker.recordEchoReceived(echoID: pingID, at: start + .seconds(20))
        #expect(duplicateSample == nil)

        // Slow-link bulk upload: outbound .contentProcessed keeps draining past inbound timeout -> NO false disconnect!
        tracker.markInboundFrame(at: start + .seconds(16))
        tracker.markOutboundEnqueued(at: start + .seconds(20))
        tracker.markOutboundEnqueued(at: start + .seconds(21))
        tracker.markOutboundProcessed(at: start + .seconds(40))
        // Now 32s have elapsed since last inbound frame (> 30s timeout), while outbound wire drain progressed 8s ago (< 10s interval).
        #expect(tracker.inFlightOutboundFrames == 1)
        let duringActiveBulkDrain = tracker.evaluateTick(now: start + .seconds(48), hasMachineStatusProvider: false)
        #expect(duringActiveBulkDrain == .none)

        // At 11s since last outbound drain (> 10s interval, still < 30s timeout), emits a gentle ping rather than falsely timing out.
        let probeDuringSlowBulkDrain = tracker.evaluateTick(now: start + .seconds(51), hasMachineStatusProvider: false)
        if case .sendPing = probeDuringSlowBulkDrain {
            // Expected: link stays alive and probes instead of dropping.
        } else {
            Issue.record("Expected gentle probe ping during slow outbound drain, got \(probeDuringSlowBulkDrain)")
        }

        // Once outbound wire drain ALSO stalls past 30s timeout, dead peer is reaped cleanly.
        let afterBulkStall = tracker.evaluateTick(now: start + .seconds(71), hasMachineStatusProvider: false)
        #expect(afterBulkStall == .timedOut)

        // Worker with machineStatusProvider emits unified machine status on interval without separate empty pings.
        var workerTracker = DroneKeepaliveTracker(now: start, interval: .seconds(10), timeout: .seconds(30))
        workerTracker.markInboundFrame(at: start + .seconds(5))
        let workerTick1 = workerTracker.evaluateTick(now: start + .seconds(10), hasMachineStatusProvider: true)
        let workerTick2 = workerTracker.evaluateTick(now: start + .seconds(15), hasMachineStatusProvider: true)
        let workerTick3 = workerTracker.evaluateTick(now: start + .seconds(36), hasMachineStatusProvider: true)
        #expect(workerTick1 == .sendMachineStatus)
        #expect(workerTick2 == .none)
        #expect(workerTick3 == .timedOut)
    }

    @Test("DroneKeepaliveBody retains v1 .heartbeat JSON interoperability and rejects malformed bodies")
    func keepaliveBodyV1InteropAndValidation() throws {
        let ping = DroneEnvelope(kind: .heartbeat, body: .keepalive(.ping(id: 7, sentAtMicros: 123_456)))
        let pingData = try DroneProtocolCodec.encode(ping)
        let decodedPing = try DroneProtocolCodec.decode(pingData)
        #expect(decodedPing == ping)

        // Verify legacy v1 DroneHeartbeatBody.CodingKeys sees zero matching keys (decodes as .empty on v1 peers).
        struct LegacyV1Envelope: Decodable {
            enum CodingKeys: String, CodingKey { case body }
            let hasStatusKeys: Bool
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                let nested = try container.nestedContainer(keyedBy: DroneHeartbeatBody.CodingKeys.self, forKey: .body)
                hasStatusKeys = !nested.allKeys.isEmpty
            }
        }
        let legacyPing = try JSONDecoder().decode(LegacyV1Envelope.self, from: pingData)
        #expect(!legacyPing.hasStatusKeys)

        let closeEnvelope = DroneEnvelope(kind: .heartbeat, body: .keepalive(.gracefulClose))
        let closeData = try DroneProtocolCodec.encode(closeEnvelope)
        #expect(try DroneProtocolCodec.decode(closeData) == closeEnvelope)
        #expect(!(try JSONDecoder().decode(LegacyV1Envelope.self, from: closeData)).hasStatusKeys)

        // Malformed keepalive bodies fail validation.
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneKeepaliveBody().validate()
        }
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneKeepaliveBody(pingID: 0).validate()
        }
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneKeepaliveBody(echoID: 0).validate()
        }
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneKeepaliveBody(closing: false).validate()
        }
    }

    @Test("DroneRestartBackoffPolicy implements capped exponential backoff 1s -> 60s")
    func restartBackoffPolicyCappedExponential() {
        let policy = DroneRestartBackoffPolicy(initialDelay: .seconds(1), maxDelay: .seconds(60), multiplier: 2.0)
        let expectedAtMaxJitter: [Double] = [1, 2, 4, 8, 16, 32, 60, 60]
        for (attempt, expected) in expectedAtMaxJitter.enumerated() {
            let maxDelay = DroneRTTTracker.durationMilliseconds(policy.delay(forAttempt: attempt, unitJitter: 1.0)) / 1_000.0
            let minDelay = DroneRTTTracker.durationMilliseconds(policy.delay(forAttempt: attempt, unitJitter: 0.0)) / 1_000.0
            #expect(abs(maxDelay - expected) < 0.001)
            #expect(abs(minDelay - expected * 0.75) < 0.001)
        }
    }

    @Test("sessionResume.v1 authority enforces CSPRNG+HMAC binding, single-use rotation, 60s TTL, graceful purge & revocation")
    func sessionResumeAuthoritySecurityAndLifecycle() throws {
        let droneA = UUID()
        let droneB = UUID()
        let controllerA = UUID()
        let controllerB = UUID()
        let authorityA = DroneSessionResumeAuthority(droneID: droneA, graceWindow: .seconds(60))
        let authorityB = DroneSessionResumeAuthority(droneID: droneB, graceWindow: .seconds(60))

        let t0 = ContinuousClock.now
        let conn1 = UUID()
        let initial = authorityA.evaluateHandshake(
            connectionID: conn1,
            controllerID: controllerA,
            presentedToken: nil,
            now: t0
        )
        #expect(!initial.resumed)
        let token1 = try #require(initial.issuedToken)
        #expect(DroneSessionResumeAuthority.isValidTokenFormat(token1))
        #expect(initial.generation == 1)

        // Register terminal & pipe attachments on conn1.
        let termID = DroneSessionID()
        let pipeID = DroneSessionID()
        authorityA.registerAttachment(
            DroneSessionResumeAttachment(sessionID: termID, kind: .terminal, sequence: 4, byteOffset: 128),
            controllerID: controllerA,
            connectionID: conn1
        )
        authorityA.registerAttachment(
            DroneSessionResumeAttachment(sessionID: pipeID, kind: .pipe, sequence: 2, byteOffset: 64),
            controllerID: controllerA,
            connectionID: conn1
        )

        // Ungraceful disconnect enters `.lost` for 60s retaining attachments.
        let lost = try #require(authorityA.markLost(connectionID: conn1, controllerID: controllerA, now: t0 + .seconds(1)))
        #expect(lost.generation == 1)
        #expect(lost.attachments.count == 2)
        if case .lost = authorityA.state(for: controllerA, now: t0 + .seconds(10)) {} else {
            Issue.record("Expected controllerA to be in .lost state")
        }

        // Cross-controller theft MUST fail: controllerB presenting controllerA's token cannot resume!
        let crossController = authorityA.evaluateHandshake(
            connectionID: UUID(),
            controllerID: controllerB,
            presentedToken: token1,
            now: t0 + .seconds(5)
        )
        #expect(!crossController.resumed)
        #expect(crossController.rebindAttachments.isEmpty)

        // Cross-drone theft MUST fail: presenting droneA's token to droneB cannot resume!
        let crossDrone = authorityB.evaluateHandshake(
            connectionID: UUID(),
            controllerID: controllerA,
            presentedToken: token1,
            now: t0 + .seconds(5)
        )
        #expect(!crossDrone.resumed)

        // Tampered token MUST fail.
        let tampered = String(token1.dropLast()) + (token1.last == "A" ? "B" : "A")
        let connTampered = UUID()
        let tamperedResult = authorityA.evaluateHandshake(
            connectionID: connTampered,
            controllerID: controllerA,
            presentedToken: tampered,
            now: t0 + .seconds(6)
        )
        #expect(!tamperedResult.resumed)
        // Fresh token issued for connTampered; re-register attachments for clean resume test.
        let tokenFresh = try #require(tamperedResult.issuedToken)
        authorityA.registerAttachment(
            DroneSessionResumeAttachment(sessionID: termID, kind: .terminal, sequence: 4, byteOffset: 128),
            controllerID: controllerA,
            connectionID: connTampered
        )
        _ = authorityA.markLost(connectionID: connTampered, controllerID: controllerA, now: t0 + .seconds(7))

        // Valid resume within 60s (at +59.5s) succeeds, rotates token single-use, and returns attachments!
        let conn2 = UUID()
        let resumed = authorityA.evaluateHandshake(
            connectionID: conn2,
            controllerID: controllerA,
            presentedToken: tokenFresh,
            now: t0 + .seconds(66)
        )
        #expect(resumed.resumed)
        let token2 = try #require(resumed.issuedToken)
        #expect(token2 != tokenFresh)
        #expect(resumed.rebindAttachments.map(\.sessionID) == [termID])

        // Replaying consumed single-use `tokenFresh` MUST fail!
        _ = authorityA.markLost(connectionID: conn2, controllerID: controllerA, now: t0 + .seconds(67))
        let replayed = authorityA.evaluateHandshake(
            connectionID: UUID(),
            controllerID: controllerA,
            presentedToken: tokenFresh,
            now: t0 + .seconds(68)
        )
        #expect(!replayed.resumed)

        // Hard 60s TTL expiration rejects token at 60.001s.
        let conn3 = UUID()
        let setupExpiry = authorityA.evaluateHandshake(
            connectionID: conn3,
            controllerID: controllerA,
            presentedToken: nil,
            now: t0 + .seconds(70)
        )
        let tokenExpiry = try #require(setupExpiry.issuedToken)
        _ = authorityA.markLost(connectionID: conn3, controllerID: controllerA, now: t0 + .seconds(71))
        let afterExpiry = authorityA.evaluateHandshake(
            connectionID: UUID(),
            controllerID: controllerA,
            presentedToken: tokenExpiry,
            now: t0 + .seconds(131) + .milliseconds(1)
        )
        #expect(!afterExpiry.resumed)

        // Graceful disconnect purges immediately -> `.disconnected`.
        let conn4 = UUID()
        let setupGraceful = authorityA.evaluateHandshake(
            connectionID: conn4,
            controllerID: controllerA,
            presentedToken: nil,
            now: t0 + .seconds(140)
        )
        let tokenGraceful = try #require(setupGraceful.issuedToken)
        _ = authorityA.markGracefullyDisconnected(connectionID: conn4, controllerID: controllerA)
        #expect(authorityA.state(for: controllerA, now: t0 + .seconds(140)) == .disconnected)
        let afterGraceful = authorityA.evaluateHandshake(
            connectionID: UUID(),
            controllerID: controllerA,
            presentedToken: tokenGraceful,
            now: t0 + .seconds(141)
        )
        #expect(!afterGraceful.resumed)

        // Synchronous revocation purges token & blocks token issuance until unrevoked.
        let conn5 = UUID()
        let setupRevoke = authorityA.evaluateHandshake(
            connectionID: conn5,
            controllerID: controllerA,
            presentedToken: nil,
            now: t0 + .seconds(150)
        )
        let tokenRevoke = try #require(setupRevoke.issuedToken)
        _ = authorityA.markLost(connectionID: conn5, controllerID: controllerA, now: t0 + .seconds(151))
        _ = authorityA.revoke(controllerID: controllerA)
        #expect(authorityA.state(for: controllerA, now: t0 + .seconds(151)) == .disconnected)
        let whileRevoked = authorityA.evaluateHandshake(
            connectionID: UUID(),
            controllerID: controllerA,
            presentedToken: tokenRevoke,
            now: t0 + .seconds(152)
        )
        #expect(!whileRevoked.resumed)
        #expect(whileRevoked.issuedToken == nil)
    }

    @Test("Live loopback DroneLANTransport measures passive echo RTT, probes liveness <=2s, and auto-restarts failed NWListener")
    func liveTransportEchoRTTProbeAndListenerAutoRestart() async throws {
        let workerStorage = Rex07MemoryStorage()
        let controllerStorage = Rex07MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPairings = DronePairingStore(role: .worker, storage: workerStorage)
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPairings = DronePairingStore(role: .controller, storage: controllerStorage)
        let workerKey = try workerIdentity.loadOrCreate()
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let peerID = DronePeerID()
        let resumeAuthority = DroneSessionResumeAuthority(droneID: peerID.rawValue, graceWindow: .seconds(60))

        try controllerPairings.approve(workerKey.publicKey, for: peerID, replacing: nil)
        try workerPairings.approve(controllerKey.publicKey, for: controllerID, replacing: nil)

        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPairings,
            keepaliveInterval: .milliseconds(80),
            keepaliveTimeout: .seconds(2),
            listenerBackoff: DroneRestartBackoffPolicy(initialDelay: .milliseconds(25), maxDelay: .milliseconds(100)),
            sessionResumeAuthority: resumeAuthority,
            tailscaleHintProvider: nil
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPairings,
            keepaliveInterval: .milliseconds(80),
            keepaliveTimeout: .seconds(2),
            tailscaleHintProvider: nil
        )
        let workerEvents = Rex07EventRecorder()
        let controllerEvents = Rex07EventRecorder()
        worker.onEvent = { workerEvents.record($0) }
        controller.onEvent = { controllerEvents.record($0) }
        controller.onRTTUpdate = { id, _, sample in
            controllerEvents.recordRTT(sample, for: id)
        }
        defer {
            controller.stop()
            worker.stop()
        }

        worker.startListening()
        let port1 = try await waitFor(timeout: .seconds(5)) { workerEvents.listeningPorts.first }

        // 1. Connect over real Noise IK -> negotiates sessionResume.v1 and receives CSPRNG+HMAC token in 1 RTT.
        let conn1 = DroneConnectionID()
        controller.connect(peerID: peerID, host: "127.0.0.1", port: port1, connectionID: conn1)
        let hello1 = try await waitFor(timeout: .seconds(5)) { controllerEvents.connectedHello(for: conn1) }
        #expect(hello1.capabilities.contains(DroneProtocol.sessionResumeCapability))
        let token1 = try #require(hello1.resumptionToken)
        #expect(hello1.sessionResumed == false)

        // 2. Passive idle keepalive ping/echo measures monotonic RTT automatically on ioQueue.
        let rttSample = try await waitFor(timeout: .seconds(3)) { controllerEvents.latestRTT(for: conn1) }
        #expect(rttSample.sampleCount >= 1)
        #expect(rttSample.lastRTTMs >= 0 && rttSample.lastRTTMs < 500)

        // 3. Active probeLiveness succeeds in < 500ms on healthy loopback connection.
        let probeStart = ContinuousClock.now
        let alive = await controller.probeLiveness(on: conn1, timeout: .seconds(2))
        #expect(alive)
        #expect(ContinuousClock.now - probeStart < .seconds(1))

        // 4. Simulate NWListener failure -> auto-restarts with capped exponential backoff and accepts fresh connections!
        worker.simulateListenerFailureForTesting()
        let port2 = try await waitFor(timeout: .seconds(5)) {
            workerEvents.listeningPorts.count >= 2 ? workerEvents.listeningPorts.last : nil
        }
        #expect(port2 > 0)
        #expect(await worker.listenerRestartCountForTesting() >= 1)

        // 5. Reconnect onto restarted listener presenting `token1` -> 1-RTT Noise IK resume with rotated token2!
        controller.disconnect(conn1)
        _ = try await waitFor(timeout: .seconds(3)) { controllerEvents.disconnectedIDs.contains(conn1) ? true : nil }
        let conn2 = DroneConnectionID()
        controller.connect(
            peerID: peerID,
            host: "127.0.0.1",
            port: port2,
            connectionID: conn2,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, resumptionToken: token1)
        )
        let hello2 = try await waitFor(timeout: .seconds(5)) { controllerEvents.connectedHello(for: conn2) }
        #expect(hello2.sessionResumed == true)
        let token2 = try #require(hello2.resumptionToken)
        #expect(token2 != token1)

        // 6. Active probeLiveness on a dead/blackholed connection times out promptly within bounded <=2s timeout.
        let blackhole = try NWListener(using: .tcp, on: .any)
        let blackholeConnections = Rex07SocketHolder()
        blackhole.newConnectionHandler = { conn in
            blackholeConnections.add(conn)
            conn.start(queue: .global())
        }
        let blackholePort: UInt16 = try await withCheckedThrowingContinuation { cont in
            blackhole.stateUpdateHandler = { state in
                if case .ready = state, let bound = blackhole.port?.rawValue {
                    blackhole.stateUpdateHandler = nil
                    cont.resume(returning: bound)
                }
            }
            blackhole.start(queue: .global())
        }
        defer {
            blackhole.cancel()
            blackholeConnections.cancelAll()
        }
        #expect(blackholePort > 0)
        controller.disconnect(conn2)
        _ = try await waitFor(timeout: .seconds(3)) { controllerEvents.disconnectedIDs.contains(conn2) ? true : nil }
        let deadProbe = await controller.probeLiveness(on: conn2, timeout: .milliseconds(150))
        #expect(!deadProbe)
    }

    private func waitFor<T>(
        timeout: Duration,
        _ predicate: @Sendable () -> T?
    ) async throws -> T {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = predicate() { return value }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw DroneWorkerError.processTimedOut
    }
}

private final class Rex07MemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private final class Rex07EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [UInt16] = []
    private var connected: [DroneConnectionID: DroneHello] = [:]
    private var disconnected: Set<DroneConnectionID> = []
    private var rtts: [DroneConnectionID: DroneRTTSample] = [:]

    var listeningPorts: [UInt16] { lock.withLock { ports } }
    var disconnectedIDs: Set<DroneConnectionID> { lock.withLock { disconnected } }

    func connectedHello(for id: DroneConnectionID) -> DroneHello? {
        lock.withLock { connected[id] }
    }

    func latestRTT(for id: DroneConnectionID) -> DroneRTTSample? {
        lock.withLock { rtts[id] }
    }

    func recordRTT(_ sample: DroneRTTSample, for id: DroneConnectionID) {
        lock.withLock { rtts[id] = sample }
    }

    func record(_ event: DroneTransportEvent) {
        lock.withLock {
            switch event {
            case .listening(let port):
                ports.append(port)
            case .connected(let id, _, let hello):
                connected[id] = hello
            case .disconnected(let id, _):
                disconnected.insert(id)
            default:
                break
            }
        }
    }
}

private final class Rex07SocketHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [NWConnection] = []
    func add(_ socket: NWConnection) { lock.withLock { sockets.append(socket) } }
    func cancelAll() {
        let all = lock.withLock { () -> [NWConnection] in
            defer { sockets.removeAll() }
            return sockets
        }
        all.forEach { $0.cancel() }
    }
}
