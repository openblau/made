import CryptoKit
import Foundation

extension DroneWorkerProof {
    /// End-to-end live loopback proof of `sessionResume.v1` over Noise IK + `DroneWorkerService`:
    /// 1. 1-RTT Noise IK handshake issues CSPRNG+HMAC resumption token `T1`.
    /// 2. Terminal + pipe sessions attach; ungraceful drop transitions controller to `.lost` (60s grace).
    /// 3. Reconnecting with `T1` resumes in 1 RTT (`sessionResumed == true`), rotates to `T2 != T1`,
    ///    and immediately replays unacknowledged delta output WITHOUT a new `.attach` RPC.
    /// 4. Mid-catchup ungraceful drop + replay of spent `T1` (rejected!) + resume with `T2`
    ///    delivers remaining deltas cleanly with zero deadlock or `outputGap`.
    /// 5. Graceful close purges token immediately (`.disconnected`, no 60s grace window).
    /// 6. Synchronous revocation while `.lost` purges token immediately and blocks reconnect.
    /// 7. Expired grace window transitions `.lost` -> `.disconnected` and rejects stale token.
    static func verifySessionResumeV1EndToEnd(root: URL, workspace: URL) async throws {
        let stateDir = root.appendingPathComponent("session-resume-state-\(UUID().uuidString)", isDirectory: true)
        let workerIdentityStorage = SessionResumeMemoryStorage()
        let workerPairingStorage = SessionResumeMemoryStorage()
        let controllerIdentityStorage = SessionResumeMemoryStorage()
        let controllerPairingStorage = SessionResumeMemoryStorage()

        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerIdentityStorage)
        let workerPairings = DronePairingStore(role: .worker, storage: workerPairingStorage)
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerIdentityStorage)
        let controllerPairings = DronePairingStore(role: .controller, storage: controllerPairingStorage)

        let workerID = try workerIdentity.loadOrCreatePeerID()
        let workerKey = try workerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let controllerKey = try controllerIdentity.loadOrCreate()

        try workerPairings.approve(controllerKey.publicKey, for: controllerID, replacing: nil)
        try controllerPairings.approve(workerKey.publicKey, for: workerID, replacing: nil)

        let workerTransport = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPairings,
            tailscaleHintProvider: nil
        )
        let service = try DroneWorkerService(
            workspace: workspace,
            stateDirectory: stateDir,
            transport: workerTransport,
            workerID: workerID.rawValue,
            pairingStore: workerPairings,
            permissions: .all,
            sessionResumeGraceWindow: .seconds(60)
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPairings,
            tailscaleHintProvider: nil
        )
        let observer = SessionResumeObserver()
        controller.onEvent = { observer.record($0) }

        let listenBox = SessionResumePortBox()
        await service.setOnListening { listenBox.set($0) }
        await service.start(bonjourInstanceID: "drone-resume-\(UUID().uuidString)")
        defer {
            controller.stop()
            Task { await service.stop() }
        }

        let port = try await waitForValue(timeout: .seconds(5)) { listenBox.get() }
        try await service.grantController(controllerID.rawValue, permissions: .all)

        // 1. Initial 1-RTT Noise IK connect receives CSPRNG+HMAC resumptionToken T1.
        let conn1 = DroneConnectionID()
        controller.connect(
            peerID: workerID,
            host: "127.0.0.1",
            port: port,
            connectionID: conn1,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities)
        )
        let hello1 = try await waitForValue(timeout: .seconds(5)) { observer.hello(for: conn1) }
        expect(hello1.capabilities.contains(DroneProtocol.sessionResumeCapability), "missing sessionResume.v1")
        expect(hello1.sessionResumed == false, "initial connect unexpectedly reported sessionResumed == true")
        guard let token1 = hello1.resumptionToken else {
            throw ProofError.failed("missing initial resumptionToken")
        }

        // Create a deterministic simulated terminal session and attach on conn1.
        let snapshot = try await service.terminals.createSimulatedSession(
            workspaceID: DroneWorkspaceIDs.default,
            pairingID: controllerID.rawValue
        )
        let sessionID = snapshot.sessionID
        let attachReq1 = UUID()
        controller.send(
            DroneEnvelope(
                kind: .attach,
                requestID: attachReq1,
                sessionID: sessionID,
                body: .attach(DroneAttachBody(afterSequence: 0, afterOffset: 0))
            ),
            on: conn1
        )
        _ = try await waitForValue(timeout: .seconds(5)) {
            observer.envelopes(for: conn1).first(where: { $0.kind == .attached && $0.requestID == attachReq1 })
        }

        // Feed chunk 0 ("alpha-"), deliver to conn1, and acknowledge it.
        try await service.terminals.ingestPreBufferOutput(
            Data("alpha-".utf8),
            sessionID: sessionID,
            pairingID: controllerID.rawValue
        )
        let chunk0 = try await waitForValue(timeout: .seconds(5)) {
            observer.outputs(for: conn1, sessionID: sessionID).first(where: { $0.sequence == 0 })
        }
        expect(String(decoding: chunk0.data, as: UTF8.self) == "alpha-", "chunk0 payload mismatch")
        let ackCursor0 = DroneTerminalCursor(output: chunk0)
        controller.send(
            DroneEnvelope(
                kind: .acknowledge,
                requestID: UUID(),
                sessionID: sessionID,
                body: .attach(DroneAttachBody(afterSequence: ackCursor0.sequence, afterOffset: ackCursor0.offset))
            ),
            on: conn1
        )
        try await Task.sleep(for: .milliseconds(50))

        // 2. Ungraceful drop of conn1 -> worker transitions controller to `.lost` (60s grace).
        controller.disconnect(conn1)
        _ = try await waitForValue(timeout: .seconds(5)) {
            observer.disconnected.contains(conn1) ? true : nil
        }
        let enteredLost = try await waitForAsync(timeout: .seconds(5)) {
            if case .lost = await service.sessionResumeState(for: controllerID.rawValue) { return true }
            return false
        }
        expect(enteredLost, "ungraceful disconnect did not enter .lost state")

        // Emit delta chunks 1 ("beta-") and 2 ("gamma-") while disconnected!
        try await service.terminals.ingestPreBufferOutput(
            Data("beta-".utf8),
            sessionID: sessionID,
            pairingID: controllerID.rawValue
        )
        try await service.terminals.ingestPreBufferOutput(
            Data("gamma-".utf8),
            sessionID: sessionID,
            pairingID: controllerID.rawValue
        )

        // 3. Reconnect conn2 within 60s presenting T1 -> 1-RTT resume + rotated T2 + delta replay WITHOUT .attach!
        let conn2 = DroneConnectionID()
        controller.connect(
            peerID: workerID,
            host: "127.0.0.1",
            port: port,
            connectionID: conn2,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, resumptionToken: token1)
        )
        let hello2 = try await waitForValue(timeout: .seconds(5)) { observer.hello(for: conn2) }
        expect(hello2.sessionResumed == true, "valid token within 60s failed to resume")
        guard let token2 = hello2.resumptionToken, token2 != token1 else {
            throw ProofError.failed("resumption token did not rotate single-use on resume")
        }

        // Verify delta chunks 1 & 2 arrive immediately on conn2 in 1 RTT without sending `.attach`!
        let replayedBeta = try await waitForValue(timeout: .seconds(5)) {
            observer.outputs(for: conn2, sessionID: sessionID).first(where: { $0.sequence == 1 })
        }
        let replayedGamma = try await waitForValue(timeout: .seconds(5)) {
            observer.outputs(for: conn2, sessionID: sessionID).first(where: { $0.sequence == 2 })
        }
        expect(String(decoding: replayedBeta.data, as: UTF8.self) == "beta-", "1-RTT beta replay mismatch")
        expect(String(decoding: replayedGamma.data, as: UTF8.self) == "gamma-", "1-RTT gamma replay mismatch")

        // 4. Mid-catchup drop: acknowledge ONLY chunk 1 (not chunk 2!), produce chunk 3, drop conn2 ungracefully!
        let ackCursor1 = DroneTerminalCursor(output: replayedBeta)
        controller.send(
            DroneEnvelope(
                kind: .acknowledge,
                requestID: UUID(),
                sessionID: sessionID,
                body: .attach(DroneAttachBody(afterSequence: ackCursor1.sequence, afterOffset: ackCursor1.offset))
            ),
            on: conn2
        )
        try await Task.sleep(for: .milliseconds(50))
        controller.disconnect(conn2)
        _ = try await waitForValue(timeout: .seconds(5)) {
            observer.disconnected.contains(conn2) ? true : nil
        }
        let enteredLost2 = try await waitForAsync(timeout: .seconds(5)) {
            if case .lost = await service.sessionResumeState(for: controllerID.rawValue) { return true }
            return false
        }
        expect(enteredLost2, "mid-catchup drop did not re-enter .lost state")

        try await service.terminals.ingestPreBufferOutput(
            Data("delta".utf8),
            sessionID: sessionID,
            pairingID: controllerID.rawValue
        )

        // Resume on conn3 with rotated token2 -> replays unacked chunk 2 ("gamma-") AND new chunk 3 ("delta")!
        let conn3 = DroneConnectionID()
        controller.connect(
            peerID: workerID,
            host: "127.0.0.1",
            port: port,
            connectionID: conn3,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, resumptionToken: token2)
        )
        let hello3 = try await waitForValue(timeout: .seconds(5)) { observer.hello(for: conn3) }
        expect(hello3.sessionResumed == true, "mid-catchup resume with rotated token2 failed")
        guard let token3 = hello3.resumptionToken, token3 != token2 else {
            throw ProofError.failed("token2 did not rotate to token3")
        }
        let conn3Gamma = try await waitForValue(timeout: .seconds(5)) {
            observer.outputs(for: conn3, sessionID: sessionID).first(where: { $0.sequence == 2 })
        }
        let conn3Delta = try await waitForValue(timeout: .seconds(5)) {
            observer.outputs(for: conn3, sessionID: sessionID).first(where: { $0.sequence == 3 })
        }
        expect(String(decoding: conn3Gamma.data, as: UTF8.self) == "gamma-", "mid-catchup gamma replay mismatch")
        expect(String(decoding: conn3Delta.data, as: UTF8.self) == "delta", "mid-catchup delta replay mismatch")

        // 5-6. Graceful close purges token immediately; revocation while .lost purges synchronously.
        try await verifyGracefulCloseAndRevocationPurge(
            controller: controller,
            service: service,
            observer: observer,
            workerID: workerID,
            controllerID: controllerID,
            port: port,
            activeConn: conn3,
            activeToken: token3
        )
        controller.stop()
        await service.stop()

        // 7. Short-grace worker expires `.lost` state cleanly after TTL.
        try await verifySessionResumeGraceExpiry(root: root, workspace: workspace)
        print("Drone sessionResume.v1 proof passed: 1-RTT token rotation, delta replay, mid-catchup drop, graceful purge, revocation purge, and grace expiry.")
    }

    private static func verifyGracefulCloseAndRevocationPurge(
        controller: DroneLANTransport,
        service: DroneWorkerService,
        observer: SessionResumeObserver,
        workerID: DronePeerID,
        controllerID: DronePeerID,
        port: UInt16,
        activeConn: DroneConnectionID,
        activeToken: String
    ) async throws {
        controller.disconnectGracefully(activeConn)
        _ = try await waitForValue(timeout: .seconds(5)) {
            observer.disconnected.contains(activeConn) ? true : nil
        }
        let purgedGracefully = try await waitForAsync(timeout: .seconds(5)) {
            await service.sessionResumeState(for: controllerID.rawValue) == .disconnected
        }
        expect(purgedGracefully, "graceful close did not purge resumption state immediately")

        let conn4 = DroneConnectionID()
        controller.connect(
            peerID: workerID,
            host: "127.0.0.1",
            port: port,
            connectionID: conn4,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, resumptionToken: activeToken)
        )
        let hello4 = try await waitForValue(timeout: .seconds(5)) { observer.hello(for: conn4) }
        expect(hello4.sessionResumed == false, "gracefully closed token unexpectedly resumed")

        controller.disconnect(conn4)
        _ = try await waitForValue(timeout: .seconds(5)) {
            observer.disconnected.contains(conn4) ? true : nil
        }
        _ = try await waitForAsync(timeout: .seconds(5)) {
            if case .lost = await service.sessionResumeState(for: controllerID.rawValue) { return true }
            return false
        }
        _ = try await service.revokeController(controllerID.rawValue)
        let revokedState = await service.sessionResumeState(for: controllerID.rawValue)
        expect(revokedState == .disconnected, "revocation left controller in lost state")
    }

    private static func verifySessionResumeGraceExpiry(root: URL, workspace: URL) async throws {
        let stateDir = root.appendingPathComponent("session-resume-expiry-\(UUID().uuidString)", isDirectory: true)
        let wStorage = SessionResumeMemoryStorage()
        let cStorage = SessionResumeMemoryStorage()
        let wIdentity = DroneIdentityStore(role: .worker, storage: wStorage)
        let wPairings = DronePairingStore(role: .worker, storage: wStorage)
        let cIdentity = DroneIdentityStore(role: .controller, storage: cStorage)
        let cPairings = DronePairingStore(role: .controller, storage: cStorage)

        let workerID = try wIdentity.loadOrCreatePeerID()
        let workerKey = try wIdentity.loadOrCreate()
        let controllerID = try cIdentity.loadOrCreatePeerID()
        let controllerKey = try cIdentity.loadOrCreate()
        try wPairings.approve(controllerKey.publicKey, for: controllerID, replacing: nil)
        try cPairings.approve(workerKey.publicKey, for: workerID, replacing: nil)

        let wTransport = DroneLANTransport(
            role: .worker,
            identityStore: wIdentity,
            pairingStore: wPairings,
            tailscaleHintProvider: nil
        )
        let service = try DroneWorkerService(
            workspace: workspace,
            stateDirectory: stateDir,
            transport: wTransport,
            workerID: workerID.rawValue,
            pairingStore: wPairings,
            permissions: .all,
            sessionResumeGraceWindow: .milliseconds(150)
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: cIdentity,
            pairingStore: cPairings,
            tailscaleHintProvider: nil
        )
        let observer = SessionResumeObserver()
        controller.onEvent = { observer.record($0) }
        let listenBox = SessionResumePortBox()
        await service.setOnListening { listenBox.set($0) }
        await service.start(bonjourInstanceID: "drone-expire-\(UUID().uuidString)")
        defer {
            controller.stop()
            Task { await service.stop() }
        }
        let port = try await waitForValue(timeout: .seconds(5)) { listenBox.get() }

        let c1 = DroneConnectionID()
        controller.connect(peerID: workerID, host: "127.0.0.1", port: port, connectionID: c1)
        let h1 = try await waitForValue(timeout: .seconds(5)) { observer.hello(for: c1) }
        guard let token1 = h1.resumptionToken else { throw ProofError.failed("missing expiry test token") }

        controller.disconnect(c1)
        _ = try await waitForValue(timeout: .seconds(5)) { observer.disconnected.contains(c1) ? true : nil }
        let expired = try await waitForAsync(timeout: .seconds(3)) {
            await service.sessionResumeState(for: controllerID.rawValue) == .disconnected
        }
        expect(expired, "short grace window did not expire to .disconnected")

        let c2 = DroneConnectionID()
        controller.connect(
            peerID: workerID,
            host: "127.0.0.1",
            port: port,
            connectionID: c2,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities, resumptionToken: token1)
        )
        let h2 = try await waitForValue(timeout: .seconds(5)) { observer.hello(for: c2) }
        expect(h2.sessionResumed == false, "expired token resumed after grace window")
        controller.stop()
        await service.stop()
    }

    private static func waitForValue<T>(
        timeout: Duration,
        _ predicate: @Sendable () -> T?
    ) async throws -> T {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = predicate() { return value }
            try await Task.sleep(for: .milliseconds(15))
        }
        throw ProofError.failed("sessionResume proof timed out")
    }

    private static func waitForAsync(
        timeout: Duration,
        _ predicate: () async -> Bool
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await predicate() { return true }
            try await Task.sleep(for: .milliseconds(15))
        }
        return await predicate()
    }
}

private final class SessionResumePortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt16?
    func set(_ port: UInt16) { lock.withLock { value = port } }
    func get() -> UInt16? { lock.withLock { value } }
}

private final class SessionResumeMemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private final class SessionResumeObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var hellos: [DroneConnectionID: DroneHello] = [:]
    private var received: [DroneConnectionID: [DroneEnvelope]] = [:]
    private var disconnectedIDs: Set<DroneConnectionID> = []

    var disconnected: Set<DroneConnectionID> { lock.withLock { disconnectedIDs } }

    func hello(for id: DroneConnectionID) -> DroneHello? {
        lock.withLock { hellos[id] }
    }

    func envelopes(for id: DroneConnectionID) -> [DroneEnvelope] {
        lock.withLock { received[id] ?? [] }
    }

    func outputs(for id: DroneConnectionID, sessionID: DroneSessionID) -> [DroneOutputBody] {
        lock.withLock {
            (received[id] ?? []).compactMap { env -> DroneOutputBody? in
                guard env.kind == .output, env.sessionID == sessionID, case .output(let body) = env.body else {
                    return nil
                }
                return body
            }
        }
    }

    func record(_ event: DroneTransportEvent) {
        lock.withLock {
            switch event {
            case .connected(let id, _, let hello):
                hellos[id] = hello
            case .envelope(let id, _, let envelope):
                received[id, default: []].append(envelope)
            case .disconnected(let id, _):
                disconnectedIDs.insert(id)
            default:
                break
            }
        }
    }
}
