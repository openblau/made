import CryptoKit
import Foundation
import Network
import Testing

@Suite("DRONE-REX-06 Hot Path, Anti-Replay & Sharded Transport")
struct DroneRex06HotPathTests {
    @Test("Replaying a sniffed Noise IK msg1 is rejected before .ready slots and forged floods cannot evict e_I")
    func msg1ReplayRejectedAndForgedFloodCannotEvictStrikeRegister() async throws {
        let workerStorage = Rex06MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let workerKey = try workerIdentity.loadOrCreate()

        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerID = DronePeerID()
        try workerPins.approve(controllerKey.publicKey, for: controllerID, replacing: nil)

        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            tailscaleHintProvider: nil
        )
        let events = Rex06EventRecorder()
        worker.onEvent = { events.record($0) }
        worker.startListening()
        defer { worker.stop() }

        let port = try await waitFor(timeout: .seconds(5)) { events.listeningPort }

        // Craft one valid authenticated Noise IK msg1 from the pinned controller.
        let started = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello()
        )
        let framedMsg1 = try DroneWire.frame(started.message)

        // 1. Legitimate connection sends msg1 and authenticates cleanly.
        let legitimate = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        let clientQueue = DispatchQueue(label: "test.rex06.msg1.replay")
        defer { legitimate.cancel() }
        try await startAndSend(framedMsg1, on: legitimate, queue: clientQueue)
        let connectedID = try await waitFor(timeout: .seconds(5)) { events.connectedIDs.first }
        #expect(events.connectedCount == 1)

        // 2. Forged unauthenticated msg1 flood (20 unpinned keys) must NOT evict legitimate e_I.
        for _ in 0..<20 {
            let unpinned = Curve25519.KeyAgreement.PrivateKey()
            let forged = try DroneHandshake.start(
                localKey: unpinned,
                pinnedWorkerKey: workerKey.publicKey,
                hello: DroneHello()
            )
            let forgedWire = try DroneWire.frame(forged.message)
            let sock = NWConnection(
                host: "127.0.0.1",
                port: NWEndpoint.Port(rawValue: port)!,
                using: .tcp
            )
            try? await startAndSend(forgedWire, on: sock, queue: clientQueue)
            sock.cancel()
        }

        // 3. Replaying the exact sniffed msg1 from a LAN attacker must be rejected with .authentication
        // before allocating a .ready slot or emitting .connected.
        let authFailuresBefore = events.authFailureCount
        let attacker = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port)!,
            using: .tcp
        )
        defer { attacker.cancel() }
        try await startAndSend(framedMsg1, on: attacker, queue: clientQueue)

        _ = try await waitFor(timeout: .seconds(5)) {
            events.authFailureCount > authFailuresBefore ? true : nil
        }
        #expect(events.connectedIDs == [connectedID])
        #expect(events.connectedCount == 1)
    }

    @Test("Unauthenticated handshake socket cap is enforced independently of .ready worker slots")
    func independentUnauthenticatedHandshakeSlotCap() async throws {
        let workerStorage = Rex06MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let workerKey = try workerIdentity.loadOrCreate()

        let controllerStorage = Rex06MemoryStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPins = DronePairingStore(role: .controller, storage: controllerStorage)
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let workerPeerID = DronePeerID()

        try workerPins.approve(controllerKey.publicKey, for: controllerID, replacing: nil)
        try controllerPins.approve(workerKey.publicKey, for: workerPeerID, replacing: nil)

        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            tailscaleHintProvider: nil
        )
        let workerEvents = Rex06EventRecorder()
        worker.onEvent = { workerEvents.record($0) }
        worker.startListening()
        defer { worker.stop() }

        let port = try await waitFor(timeout: .seconds(5)) { workerEvents.listeningPort }

        // Open 7 stalling unauthenticated TCP sockets (1 below maxUnauthenticatedConnectionsPerWorker = 8).
        var stallers: [NWConnection] = []
        defer { stallers.forEach { $0.cancel() } }
        let queue = DispatchQueue(label: "test.rex06.unauth.cap")
        for _ in 0..<(DroneLimits.maxUnauthenticatedConnectionsPerWorker - 1) {
            let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            stallers.append(conn)
            conn.start(queue: queue)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(workerEvents.globalLimitFailures == 0)

        // A legitimate pinned controller still connects and promotes to .ready (freeing its unauth slot).
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPins,
            tailscaleHintProvider: nil
        )
        let controllerEvents = Rex06EventRecorder()
        controller.onEvent = { controllerEvents.record($0) }
        defer { controller.stop() }

        let connID = DroneConnectionID()
        controller.connect(peerID: workerPeerID, host: "127.0.0.1", port: port, connectionID: connID)
        _ = try await waitFor(timeout: .seconds(5)) { controllerEvents.connectedIDs.contains(connID) ? true : nil }
        _ = try await waitFor(timeout: .seconds(5)) { workerEvents.connectedCount == 1 ? true : nil }

        // Opening 2 more stalling unauthenticated sockets crosses the independent unauth cap (8)
        // without disrupting the already-authenticated .ready controller.
        for _ in 0..<2 {
            let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
            stallers.append(conn)
            conn.start(queue: queue)
        }
        _ = try await waitFor(timeout: .seconds(5)) { workerEvents.globalLimitFailures >= 1 ? true : nil }

        controller.send(DroneEnvelope(kind: .heartbeat), on: connID)
        _ = try await waitFor(timeout: .seconds(5)) { workerEvents.envelopeCount >= 1 ? true : nil }
    }

    @Test("Rapid per-peerID disconnect -> connect preserves FIFO lifecycle ordering across sharded ioQueues")
    func rapidDisconnectConnectFIFOLifecycle() async throws {
        let workerStorage = Rex06MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let workerKey = try workerIdentity.loadOrCreate()

        let controllerStorage = Rex06MemoryStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPins = DronePairingStore(role: .controller, storage: controllerStorage)
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let workerPeerID = DronePeerID()

        try workerPins.approve(controllerKey.publicKey, for: controllerID, replacing: nil)
        try controllerPins.approve(workerKey.publicKey, for: workerPeerID, replacing: nil)

        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            tailscaleHintProvider: nil
        )
        let workerEvents = Rex06EventRecorder()
        worker.onEvent = { workerEvents.record($0) }
        worker.startListening()
        defer { worker.stop() }
        let port = try await waitFor(timeout: .seconds(5)) { workerEvents.listeningPort }

        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPins,
            tailscaleHintProvider: nil
        )
        let controllerEvents = Rex06EventRecorder()
        controller.onEvent = { controllerEvents.record($0) }
        defer { controller.stop() }

        var previousID: DroneConnectionID?
        for iteration in 0..<8 {
            if let previousID {
                controller.disconnect(previousID)
            }
            let nextID = DroneConnectionID()
            controller.connect(peerID: workerPeerID, host: "127.0.0.1", port: port, connectionID: nextID)
            _ = try await waitFor(timeout: .seconds(5)) {
                controllerEvents.connectedIDs.contains(nextID) ? true : nil
            }
            controller.send(DroneEnvelope(kind: .heartbeat), on: nextID)
            _ = try await waitFor(timeout: .seconds(5)) {
                workerEvents.envelopeCount > iteration ? true : nil
            }
            previousID = nextID
        }
        #expect(controllerEvents.connectionLimitFailures == 0)
    }

    @Test("Coalesced StreamDecoder, single-pass 32-key handshake, pre-AEAD replay check, and lock-free coder")
    func coalescedDecoderPreAEADReplayAndLockFreeCoder() async throws {
        var decoder = DroneWire.StreamDecoder(
            maxBufferedBytes: DroneLANTransport.streamDecoderMaxBufferedBytes
        )
        let first = try DroneWire.frame(Data("alpha".utf8))
        let second = try DroneWire.frame(Data(repeating: 0x3C, count: 8_192))
        var burst = Data()
        burst.append(first)
        burst.append(second)
        try decoder.enqueue(burst).get()
        #expect(try decoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes).get() == Data("alpha".utf8))
        #expect(try decoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes).get() == Data(repeating: 0x3C, count: 8_192))
        #expect(try decoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes).get() == nil)
        #expect(decoder.bufferedByteCount == 0)

        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let initiatorKey = Curve25519.KeyAgreement.PrivateKey()
        var allowed = (0..<31).map { _ in Curve25519.KeyAgreement.PrivateKey().publicKey }
        allowed.insert(initiatorKey.publicKey, at: 19)

        let started = try DroneHandshake.start(
            localKey: initiatorKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello()
        )
        let accepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKeys: allowed,
            message: started.message,
            hello: DroneHello()
        )
        #expect(accepted.controllerKey.rawRepresentation == initiatorKey.publicKey.rawRepresentation)
        var initiator = try started.pending.receive(accepted.response).channel
        var responder = accepted.channel

        let framed = try initiator.sealFramed(DroneEnvelope(kind: .heartbeat))
        var rxDecoder = DroneWire.StreamDecoder()
        try rxDecoder.enqueue(framed).get()
        let packet = try #require(try rxDecoder.nextRecord(maxFrameLength: DroneLimits.maxFrameBytes).get())

        var tampered = packet
        tampered[tampered.count - 1] ^= 0xFF
        #expect(throws: (any Error).self) { _ = try responder.open(tampered) }
        #expect(try responder.open(packet).kind == .heartbeat)
        #expect(throws: DroneProtocolError.rejectedRecord) { _ = try responder.open(packet) }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for workerIdx in 0..<8 {
                group.addTask {
                    let coder = DroneProtocolCoder()
                    for seq in 0..<16 {
                        let env = DroneEnvelope(
                            kind: .output,
                            sessionID: DroneSessionID(),
                            body: .output(DroneOutputBody(
                                sequence: UInt64(seq),
                                offset: UInt64(seq),
                                data: Data("lane-\(workerIdx)-\(seq)".utf8),
                                isFinal: false
                            ))
                        )
                        let bytes = try coder.encode(env)
                        #expect(try coder.decode(bytes) == env)
                    }
                }
            }
            try await group.waitForAll()
        }
    }
}

private func startAndSend(_ data: Data, on connection: NWConnection, queue: DispatchQueue) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        let done = OnceBox()
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: data, completion: .contentProcessed { error in
                    guard done.claim() else { return }
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                })
            case .failed(let error):
                guard done.claim() else { return }
                continuation.resume(throwing: error)
            case .cancelled:
                guard done.claim() else { return }
                continuation.resume(throwing: CancellationError())
            default:
                break
            }
        }
        connection.start(queue: queue)
    }
}

private func waitFor<T: Sendable>(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(10),
    condition: @Sendable () async -> T?
) async throws -> T {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if let value = await condition() { return value }
        try await Task.sleep(for: pollInterval)
    }
    throw Rex06TestTimeoutError()
}

private struct Rex06TestTimeoutError: Error {}

private final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.withLock {
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}

private final class Rex06MemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private final class Rex06EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var port: UInt16?
    private var connected: Set<DroneConnectionID> = []
    private var authFailures = 0
    private var globalLimits = 0
    private var connLimits = 0
    private var envelopes: [DroneEnvelope] = []

    var listeningPort: UInt16? { lock.withLock { port } }
    var connectedIDs: Set<DroneConnectionID> { lock.withLock { connected } }
    var connectedCount: Int { lock.withLock { connected.count } }
    var authFailureCount: Int { lock.withLock { authFailures } }
    var globalLimitFailures: Int { lock.withLock { globalLimits } }
    var connectionLimitFailures: Int { lock.withLock { connLimits } }
    var envelopeCount: Int { lock.withLock { envelopes.count } }

    func record(_ event: DroneTransportEvent) {
        lock.withLock {
            switch event {
            case .listening(let listeningPort):
                port = listeningPort
            case .connected(let id, _, _):
                connected.insert(id)
            case .disconnected(let id, _):
                connected.remove(id)
            case .envelope(_, _, let envelope):
                envelopes.append(envelope)
            case .failed(let id, let failure):
                if failure == .authentication { authFailures += 1 }
                if failure == .connectionLimit {
                    if id == nil { globalLimits += 1 } else { connLimits += 1 }
                }
            default:
                break
            }
        }
    }
}
