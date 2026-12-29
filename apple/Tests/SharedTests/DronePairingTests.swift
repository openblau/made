import CryptoKit
import Foundation
import Network
import XCTest

@testable import Walkie

final class DronePairingTests: XCTestCase {
    private final class MemoryStorage: PairingSecretStoring {
        var values: [String: Data] = [:]

        func read(account: String) throws -> Data? { values[account] }
        func write(_ data: Data, account: String) throws { values[account] = data }
        func delete(account: String) throws { values.removeValue(forKey: account) }
    }

    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value

        init(_ value: Value) {
            stored = value
        }

        func get() -> Value {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func set(_ value: Value) {
            lock.lock()
            stored = value
            lock.unlock()
        }

        func update(_ transform: (inout Value) -> Void) {
            lock.lock()
            transform(&stored)
            lock.unlock()
        }
    }

    func testIdentityStoresAreNamespacedPersistentAndExplicitlyRotated() throws {
        let storage = MemoryStorage()
        let controllerStore = DroneIdentityStore(role: .controller, storage: storage)
        let workerStore = DroneIdentityStore(role: .worker, storage: storage)
        let controller = try controllerStore.loadOrCreate()
        let worker = try workerStore.loadOrCreate()

        XCTAssertEqual(try controllerStore.loadOrCreate().rawRepresentation, controller.rawRepresentation)
        XCTAssertEqual(try workerStore.loadOrCreate().rawRepresentation, worker.rawRepresentation)
        XCTAssertNotEqual(controller.rawRepresentation, worker.rawRepresentation)
        XCTAssertNotEqual(controllerStore.account, workerStore.account)
        XCTAssertEqual(storage.values[controllerStore.account], controller.rawRepresentation)
        XCTAssertEqual(storage.values[workerStore.account], worker.rawRepresentation)

        let rotated = try workerStore.rotate()
        XCTAssertNotEqual(rotated.rawRepresentation, worker.rawRepresentation)
        XCTAssertEqual(try workerStore.loadOrCreate().rawRepresentation, rotated.rawRepresentation)
    }

    func testFifteenWorkersHaveIndependentPinsAndSessionRecords() throws {
        let controllerStorage = MemoryStorage()
        let pairings = DronePairingStore(role: .controller, storage: controllerStorage)
        let controller = try DroneIdentityStore(
            role: .controller,
            storage: controllerStorage
        ).loadOrCreate()
        var records: [Data] = []

        for index in 0 ..< 15 {
            let worker = Curve25519.KeyAgreement.PrivateKey()
            let peerID = DronePeerID()
            try pairings.approve(worker.publicKey, for: peerID, replacing: nil)
            let started = try DroneHandshake.start(
                localKey: controller,
                pinnedWorkerKey: worker.publicKey,
                hello: DroneHello(capabilities: ["terminal.v1", "proof.\(index)"])
            )
            let accepted = try DroneHandshake.accept(
                localKey: worker,
                pinnedControllerKey: controller.publicKey,
                message: started.message
            )
            var controllerChannel = try started.pending.receive(accepted.response).channel
            var workerChannel = accepted.channel
            let record = try controllerChannel.seal(DroneEnvelope(kind: .heartbeat))
            XCTAssertEqual(try workerChannel.open(record), DroneEnvelope(kind: .heartbeat))
            records.append(record)

            let otherWorker = Curve25519.KeyAgreement.PrivateKey()
            let otherStart = try DroneHandshake.start(
                localKey: controller,
                pinnedWorkerKey: otherWorker.publicKey
            )
            let otherAccepted = try DroneHandshake.accept(
                localKey: otherWorker,
                pinnedControllerKey: controller.publicKey,
                message: otherStart.message
            )
            var otherChannel = otherAccepted.channel
            XCTAssertThrowsError(try otherChannel.open(record))
        }

        XCTAssertEqual(try pairings.pairedPeerIDs().count, 15)
        XCTAssertEqual(Set(records).count, records.count)
    }

    func testChangedKeyApprovalCannotReplacePinWithoutCurrentValue() throws {
        let storage = MemoryStorage()
        let store = DronePairingStore(role: .controller, storage: storage)
        let peerID = DronePeerID()
        let original = Curve25519.KeyAgreement.PrivateKey().publicKey
        let replacement = Curve25519.KeyAgreement.PrivateKey().publicKey
        try store.approve(original, for: peerID, replacing: nil)

        XCTAssertThrowsError(try store.approve(replacement, for: peerID, replacing: nil)) {
            XCTAssertEqual($0 as? DronePairingError, .pinChanged)
        }
        XCTAssertEqual(try store.pinnedKey(for: peerID)?.rawRepresentation, original.rawRepresentation)
        try store.approve(replacement, for: peerID, replacing: original)
        XCTAssertEqual(try store.pinnedKey(for: peerID)?.rawRepresentation, replacement.rawRepresentation)

        try store.revoke(peerID)
        XCTAssertNil(try store.pinnedKey(for: peerID))
        XCTAssertEqual(try store.pairedPeerIDs(), [])
    }

    func testPairingStoreRejectsDuplicateKeysAndThirtyThirdPeer() throws {
        let storage = MemoryStorage()
        let store = DronePairingStore(role: .controller, storage: storage)
        let peerIDs = (0 ..< DroneLimits.maxPairedWorkers).map { _ in DronePeerID() }
        for peerID in peerIDs {
            let key = Curve25519.KeyAgreement.PrivateKey().publicKey
            try store.approve(key, for: peerID, replacing: nil)
            XCTAssertThrowsError(try store.approve(key, for: DronePeerID(), replacing: nil)) {
                XCTAssertEqual($0 as? DronePairingError, .duplicatePeerKey)
            }
        }
        XCTAssertThrowsError(try store.approve(
            Curve25519.KeyAgreement.PrivateKey().publicKey,
            for: DronePeerID(),
            replacing: nil
        )) { XCTAssertEqual($0 as? DronePairingError, .pairingLimit) }
        XCTAssertEqual(try store.pairedPeerIDs().count, 32)
    }

    func testDirectConnectionAnnouncementProducesMatchingFreshApprovalRequests() throws {
        let controller = Curve25519.KeyAgreement.PrivateKey()
        let worker = Curve25519.KeyAgreement.PrivateKey()
        let controllerNonce = Data(repeating: 7, count: 32)
        let workerNonce = Data(repeating: 9, count: 32)
        let controllerAnnouncement = DronePairingAnnouncement(
            publicKey: controller.publicKey,
            nonce: controllerNonce
        )
        let workerAnnouncement = DronePairingAnnouncement(
            publicKey: worker.publicKey,
            nonce: workerNonce
        )
        let decoded = try DronePairingAnnouncement.decode(controllerAnnouncement.encode())
        XCTAssertEqual(decoded, controllerAnnouncement)

        let controllerRequest = try workerAnnouncement.request(
            localKey: controller,
            peerID: DronePeerID(),
            existingPin: nil
        )
        let workerRequest = try controllerAnnouncement.request(
            localKey: worker,
            peerID: DronePeerID(),
            existingPin: nil
        )
        XCTAssertEqual(controllerRequest.verificationCode, workerRequest.verificationCode)
        XCTAssertFalse(controllerRequest.isKeyChange)
        let changed = try workerAnnouncement.request(
            localKey: controller,
            peerID: DronePeerID(),
            existingPin: Curve25519.KeyAgreement.PrivateKey().publicKey
        )
        XCTAssertTrue(changed.isKeyChange)
        XCTAssertNotEqual(
            try DronePairingAnnouncement.make(localKey: worker).nonce,
            try DronePairingAnnouncement.make(localKey: worker).nonce
        )
        XCTAssertThrowsError(try DronePairingAnnouncement.decode(Data("plaintext".utf8)))
        XCTAssertThrowsError(try controllerAnnouncement.request(
            localKey: controller,
            peerID: DronePeerID(),
            existingPin: nil
        )) { XCTAssertEqual($0 as? DronePairingError, .selfPairing) }
    }

    func testWorkerSelectsOnlyApprovedControllerAmongManyPins() throws {
        let worker = Curve25519.KeyAgreement.PrivateKey()
        let controllers = (0 ..< 15).map { _ in Curve25519.KeyAgreement.PrivateKey() }
        let selected = controllers[11]
        let started = try DroneHandshake.start(
            localKey: selected,
            pinnedWorkerKey: worker.publicKey
        )
        let accepted = try DroneHandshake.accept(
            localKey: worker,
            pinnedControllerKeys: controllers.map(\.publicKey),
            message: started.message
        )
        XCTAssertEqual(accepted.controllerKey.rawRepresentation, selected.publicKey.rawRepresentation)
        var controller = try started.pending.receive(accepted.response).channel
        var workerChannel = accepted.channel
        XCTAssertEqual(
            try workerChannel.open(controller.seal(DroneEnvelope(kind: .heartbeat))),
            DroneEnvelope(kind: .heartbeat)
        )

        let rogue = try DroneHandshake.start(
            localKey: Curve25519.KeyAgreement.PrivateKey(),
            pinnedWorkerKey: worker.publicKey
        )
        XCTAssertThrowsError(try DroneHandshake.accept(
            localKey: worker,
            pinnedControllerKeys: controllers.map(\.publicKey),
            message: rogue.message
        ))
    }

    func testPlaintextTamperedWrongKeyAndPriorSessionRecordsFailClosed() throws {
        let controller = Curve25519.KeyAgreement.PrivateKey()
        let worker = Curve25519.KeyAgreement.PrivateKey()
        let started = try DroneHandshake.start(
            localKey: controller,
            pinnedWorkerKey: worker.publicKey
        )
        let accepted = try DroneHandshake.accept(
            localKey: worker,
            pinnedControllerKey: controller.publicKey,
            message: started.message
        )
        var controllerChannel = try started.pending.receive(accepted.response).channel
        var workerChannel = accepted.channel
        let record = try controllerChannel.seal(DroneEnvelope(kind: .heartbeat))

        XCTAssertThrowsError(try workerChannel.open(DroneProtocolCodec.encode(DroneEnvelope(
            kind: .heartbeat
        ))))
        var tampered = record
        tampered[tampered.startIndex] ^= 1
        XCTAssertThrowsError(try workerChannel.open(tampered))
        tampered = record
        tampered[tampered.index(before: tampered.endIndex)] ^= 1
        XCTAssertThrowsError(try workerChannel.open(tampered))
        XCTAssertEqual(try workerChannel.open(record), DroneEnvelope(kind: .heartbeat))
        XCTAssertThrowsError(try workerChannel.open(record)) {
            XCTAssertEqual($0 as? DroneProtocolError, .rejectedRecord)
        }

        let reconnected = try DroneHandshake.start(
            localKey: controller,
            pinnedWorkerKey: worker.publicKey
        )
        let reaccepted = try DroneHandshake.accept(
            localKey: worker,
            pinnedControllerKey: controller.publicKey,
            message: reconnected.message
        )
        var freshWorker = reaccepted.channel
        XCTAssertThrowsError(try freshWorker.open(record))
    }

    func testWorkerRejectsSurplusConnectionBeforeAuthentication() throws {
        let listening = expectation(description: "worker listening")
        let connected = expectation(description: "eight authenticated connections")
        connected.expectedFulfillmentCount = DroneLimits.maxConnectionsPerWorker
        let surplus = expectation(description: "surplus connection rejected")
        let port = Locked<UInt16?>(nil)
        let workerStorage = MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPairings = DronePairingStore(role: .worker, storage: workerStorage)
        let workerKey = try workerIdentity.loadOrCreate()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let peerID = DronePeerID()
        try workerPairings.approve(controllerKey.publicKey, for: peerID, replacing: nil)
        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPairings
        )
        worker.onEvent = { event in
            switch event {
            case .listening(let boundPort):
                port.set(boundPort)
                listening.fulfill()
            case .connected:
                connected.fulfill()
            case .failed(_, let failure) where failure == .connectionLimit:
                surplus.fulfill()
            default:
                break
            }
        }
        worker.startListening()
        wait(for: [listening], timeout: 5)

        var controllers: [DroneLANTransport] = []
        for _ in 0 ... DroneLimits.maxConnectionsPerWorker {
            let storage = MemoryStorage()
            let identity = DroneIdentityStore(role: .controller, storage: storage)
            try storage.write(controllerKey.rawRepresentation, account: identity.account)
            let pairings = DronePairingStore(role: .controller, storage: storage)
            try pairings.approve(workerKey.publicKey, for: peerID, replacing: nil)
            let controller = DroneLANTransport(
                role: .controller,
                identityStore: identity,
                pairingStore: pairings
            )
            controller.onEvent = { _ in }
            controllers.append(controller)
            controller.connect(peerID: peerID, host: "127.0.0.1", port: try XCTUnwrap(port.get()))
        }
        wait(for: [connected, surplus], timeout: 15)
        for controller in controllers { controller.stop() }
        worker.stop()
    }

    func testLoopbackPairingReconnectAndRevocation() throws {
        let listening = expectation(description: "worker listening")
        let paired = expectation(description: "paired on both sides")
        paired.expectedFulfillmentCount = 2
        let delivered = expectation(description: "authenticated envelope")
        let initialDisconnect = expectation(description: "transport-only disconnect")
        let reconnected = expectation(description: "fresh reconnect")
        let revokedDisconnect = expectation(description: "revocation disconnect")
        let rejectedReconnect = expectation(description: "revoked reconnect rejected")
        let port = Locked<UInt16?>(nil)
        let workerPeer = Locked<DronePeerID?>(nil)
        let controllerConnection = Locked<DroneConnectionID?>(nil)
        let controllerRequest = Locked<DronePairingRequest?>(nil)
        let workerRequest = Locked<DronePairingRequest?>(nil)
        let workerConnections = Locked(0)
        let controllerConnections = Locked(0)
        let disconnects = Locked(0)
        let deliveredOnce = Locked(false)
        let rejectedOnce = Locked(false)
        let workerStorage = MemoryStorage()
        let controllerStorage = MemoryStorage()
        let worker = DroneLANTransport(
            role: .worker,
            identityStore: DroneIdentityStore(role: .worker, storage: workerStorage),
            pairingStore: DronePairingStore(role: .worker, storage: workerStorage)
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: DroneIdentityStore(role: .controller, storage: controllerStorage),
            pairingStore: DronePairingStore(role: .controller, storage: controllerStorage)
        )
        let peerID = DronePeerID()

        worker.onEvent = { event in
            switch event {
            case .listening(let boundPort):
                port.set(boundPort)
                listening.fulfill()
            case .pairingRequired(let request):
                workerRequest.set(request)
                worker.resolvePairing(requestID: request.id, approved: true)
            case .connected:
                workerConnections.update { count in
                    if count == 0 { paired.fulfill() }
                    count += 1
                }
            case .envelope(_, _, let envelope) where envelope.kind == .heartbeat:
                deliveredOnce.update { deliveredBefore in
                    if !deliveredBefore { delivered.fulfill() }
                    deliveredBefore = true
                }
            default:
                break
            }
        }
        worker.startListening()
        wait(for: [listening], timeout: 5)

        controller.onEvent = { event in
            switch event {
            case .pairingRequired(let request):
                controllerRequest.set(request)
                controller.resolvePairing(requestID: request.id, approved: true)
            case .connected(let id, _, _):
                controllerConnections.update { count in
                    if count == 0 {
                        paired.fulfill()
                    } else if count == 1 {
                        reconnected.fulfill()
                    }
                    count += 1
                }
                controllerConnection.set(id)
            case .disconnected:
                disconnects.update { count in
                    if count == 0 {
                        initialDisconnect.fulfill()
                    } else if count == 1 {
                        revokedDisconnect.fulfill()
                    }
                    count += 1
                }
            case .failed where workerPeer.get() != nil && controllerConnections.get() >= 2:
                rejectedOnce.update { rejectedBefore in
                    if !rejectedBefore { rejectedReconnect.fulfill() }
                    rejectedBefore = true
                }
            default:
                break
            }
        }
        controller.pair(peerID: peerID, host: "127.0.0.1", port: try XCTUnwrap(port.get()))
        wait(for: [paired], timeout: 10)
        XCTAssertEqual(
            controllerRequest.get()?.verificationCode,
            workerRequest.get()?.verificationCode
        )
        controller.send(DroneEnvelope(kind: .heartbeat), on: try XCTUnwrap(controllerConnection.get()))
        wait(for: [delivered], timeout: 5)

        workerPeer.set(try DronePairingStore(role: .worker, storage: workerStorage).pairedPeerIDs().first)
        controller.disconnect(try XCTUnwrap(controllerConnection.get()))
        wait(for: [initialDisconnect], timeout: 5)
        controller.connect(peerID: peerID, host: "127.0.0.1", port: try XCTUnwrap(port.get()))
        wait(for: [reconnected], timeout: 10)

        worker.revoke(try XCTUnwrap(workerPeer.get()))
        wait(for: [revokedDisconnect], timeout: 5)
        controller.connect(peerID: peerID, host: "127.0.0.1", port: try XCTUnwrap(port.get()))
        wait(for: [rejectedReconnect], timeout: 10)
        controller.stop()
        worker.stop()
    }

    func testEnrollmentV2TokenDerivationExpiryHostBindingAndRotationProof() throws {
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let priorWorkerKey = Curve25519.KeyAgreement.PrivateKey()
        let newWorkerKey = Curve25519.KeyAgreement.PrivateKey()
        let rogueKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerID = DronePeerID()
        let workerID = DronePeerID()
        let fleetMaster = DronePairingAnnouncement.randomBytes(DroneFleetEnrollment.enrollmentKeyLength)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let issued = try DroneFleetEnrollment.encodeV2Token(
            controllerID: controllerID,
            controllerPublicKey: controllerKey.publicKey,
            fleetMasterKey: fleetMaster,
            expiresAt: now.addingTimeInterval(600),
            hostBinding: "studio-m4.local"
        )
        XCTAssertTrue(issued.token.hasPrefix(DroneFleetEnrollment.tokenV2Prefix))
        XCTAssertNotEqual(issued.derivedEnrollmentKey, fleetMaster)

        let decoded = try DroneFleetEnrollment.decodeV2Token(
            issued.token,
            now: now,
            expectedHostBindings: ["STUDIO-M4.LOCAL."]
        )
        XCTAssertEqual(decoded.version, 2)
        XCTAssertEqual(decoded.enrollmentKey, issued.derivedEnrollmentKey)
        XCTAssertEqual(decoded.hostBindingHash, issued.hostBindingHash)

        XCTAssertThrowsError(try DroneFleetEnrollment.decodeV2Token(
            issued.token,
            now: now.addingTimeInterval(601)
        ))
        XCTAssertThrowsError(try DroneFleetEnrollment.decodeV2Token(
            issued.token,
            now: now,
            expectedHostBindings: ["other-host.local"]
        ))

        let controllerNonce = DronePairingAnnouncement.randomBytes(NoiseIK.keyLength)
        let workerNonce = DronePairingAnnouncement.randomBytes(NoiseIK.keyLength)
        let proof = try DroneFleetEnrollment.rotationProof(
            priorWorkerStaticKey: priorWorkerKey,
            controllerPublicKey: controllerKey.publicKey,
            controllerNonce: controllerNonce,
            workerNonce: workerNonce,
            newWorkerPublicKey: newWorkerKey.publicKey.rawRepresentation,
            controllerID: controllerID,
            workerID: workerID
        )
        XCTAssertTrue(DroneFleetEnrollment.verifyRotationProof(
            proof,
            controllerStaticKey: controllerKey,
            priorWorkerPublicKey: priorWorkerKey.publicKey,
            controllerNonce: controllerNonce,
            workerNonce: workerNonce,
            newWorkerPublicKey: newWorkerKey.publicKey.rawRepresentation,
            controllerID: controllerID,
            workerID: workerID
        ))
        // Forged proof signed by a different key must fail verification.
        let forgedProof = try DroneFleetEnrollment.rotationProof(
            priorWorkerStaticKey: rogueKey,
            controllerPublicKey: controllerKey.publicKey,
            controllerNonce: controllerNonce,
            workerNonce: workerNonce,
            newWorkerPublicKey: newWorkerKey.publicKey.rawRepresentation,
            controllerID: controllerID,
            workerID: workerID
        )
        XCTAssertFalse(DroneFleetEnrollment.verifyRotationProof(
            forgedProof,
            controllerStaticKey: controllerKey,
            priorWorkerPublicKey: priorWorkerKey.publicKey,
            controllerNonce: controllerNonce,
            workerNonce: workerNonce,
            newWorkerPublicKey: newWorkerKey.publicKey.rawRepresentation,
            controllerID: controllerID,
            workerID: workerID
        ))

        // BLAUDRONEPAIR3 round-trips cleanly.
        let enrollProof = try DroneFleetEnrollment.responseProof(
            enrollmentKey: issued.derivedEnrollmentKey,
            controllerNonce: controllerNonce,
            workerNonce: workerNonce,
            controllerPublicKey: controllerKey.publicKey.rawRepresentation,
            workerPublicKey: newWorkerKey.publicKey.rawRepresentation,
            controllerID: controllerID,
            workerID: workerID
        )
        let rotatedAnnouncement = DronePairingAnnouncement(
            publicKey: newWorkerKey.publicKey,
            nonce: workerNonce,
            senderID: workerID,
            enrollmentProof: enrollProof,
            rotationProof: proof
        )
        let decodedAnnouncement = try DronePairingAnnouncement.decode(rotatedAnnouncement.encode())
        XCTAssertEqual(decodedAnnouncement, rotatedAnnouncement)
    }

    // MARK: - Loopback Transport Performance & Flow Control (#547, #548, #554)

    /// Transparent loopback TCP proxy that counts framed encrypted wire records in each direction.
    private final class CountingLoopbackRelay: @unchecked Sendable {
        private let queue = DispatchQueue(label: "app.blau.tests.counting-relay")
        private let listener: NWListener
        private let lock = NSLock()
        private var sockets: [NWConnection] = []
        private var clientToServerCount = 0
        private var serverToClientCount = 0

        var clientToServerRecords: Int { lock.withLock { clientToServerCount } }
        var serverToClientRecords: Int { lock.withLock { serverToClientCount } }

        init(targetPort: UInt16) throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [weak self] client in
                guard let self else { client.cancel(); return }
                let server = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: targetPort)!, using: .tcp)
                self.lock.withLock { self.sockets.append(contentsOf: [client, server]) }
                client.start(queue: self.queue)
                server.start(queue: self.queue)
                self.pipe(from: client, to: server, decoder: Locked(DroneWire.StreamDecoder()), isClientToServer: true)
                self.pipe(from: server, to: client, decoder: Locked(DroneWire.StreamDecoder()), isClientToServer: false)
            }
        }

        func start() throws -> UInt16 {
            let sem = DispatchSemaphore(value: 0)
            let result = Locked<Result<UInt16, any Error>?>(nil)
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue, port != 0 {
                        listener.stateUpdateHandler = nil
                        result.set(.success(port))
                        sem.signal()
                    }
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    result.set(.failure(error))
                    sem.signal()
                default: break
                }
            }
            listener.start(queue: queue)
            guard sem.wait(timeout: .now() + 5) == .success, let value = result.get() else {
                throw DroneTransportFailure.timedOut
            }
            return try value.get()
        }

        func resetCounts() {
            lock.withLock {
                clientToServerCount = 0
                serverToClientCount = 0
            }
        }

        func stop() {
            queue.sync {
                listener.cancel()
                let active = lock.withLock { () -> [NWConnection] in
                    defer { sockets.removeAll() }
                    return sockets
                }
                active.forEach { $0.cancel() }
            }
        }

        private func pipe(
            from source: NWConnection,
            to destination: NWConnection,
            decoder: Locked<DroneWire.StreamDecoder>,
            isClientToServer: Bool
        ) {
            source.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, ended, error in
                guard let self, let data, !data.isEmpty, error == nil else { destination.cancel(); return }
                var count = 0
                decoder.update { stream in
                    if case .success(let records) = stream.append(data) { count = records.count }
                }
                if count > 0 {
                    self.lock.withLock {
                        if isClientToServer {
                            self.clientToServerCount += count
                        } else {
                            self.serverToClientCount += count
                        }
                    }
                }
                destination.send(content: data, completion: .contentProcessed { sendError in
                    if ended || sendError != nil {
                        destination.cancel()
                    } else {
                        self.pipe(from: source, to: destination, decoder: decoder, isClientToServer: isClientToServer)
                    }
                })
            }
        }
    }

    private func makePairedLoopbackTransports(
        throughRelay: Bool = false
    ) throws -> (
        worker: DroneLANTransport,
        controller: DroneLANTransport,
        workerConn: DroneConnectionID,
        controllerConn: DroneConnectionID,
        relay: CountingLoopbackRelay?,
        workerEvents: Locked<[DroneEnvelope]>,
        controllerEvents: Locked<[DroneEnvelope]>,
        onWorkerEnvelope: Locked<(@Sendable (DroneEnvelope) -> Void)?>,
        onControllerEnvelope: Locked<(@Sendable (DroneEnvelope) -> Void)?>
    ) {
        let workerStorage = MemoryStorage()
        let controllerStorage = MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPairings = DronePairingStore(role: .worker, storage: workerStorage)
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPairings = DronePairingStore(role: .controller, storage: controllerStorage)
        let workerKey = try workerIdentity.loadOrCreate()
        let controllerKey = try controllerIdentity.loadOrCreate()
        let peerID = DronePeerID()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        try workerPairings.approve(controllerKey.publicKey, for: controllerID, replacing: nil)
        try controllerPairings.approve(workerKey.publicKey, for: peerID, replacing: nil)

        let worker = DroneLANTransport(
            role: .worker, identityStore: workerIdentity, pairingStore: workerPairings, tailscaleHintProvider: nil
        )
        let controller = DroneLANTransport(
            role: .controller, identityStore: controllerIdentity, pairingStore: controllerPairings, tailscaleHintProvider: nil
        )
        let listening = expectation(description: "listening")
        let connected = expectation(description: "both connected")
        connected.expectedFulfillmentCount = 2
        let port = Locked<UInt16?>(nil)
        let workerConn = Locked<DroneConnectionID?>(nil)
        let controllerConn = Locked<DroneConnectionID?>(nil)
        let workerEvents = Locked<[DroneEnvelope]>([])
        let controllerEvents = Locked<[DroneEnvelope]>([])
        let onWorkerEnvelope = Locked<(@Sendable (DroneEnvelope) -> Void)?>(nil)
        let onControllerEnvelope = Locked<(@Sendable (DroneEnvelope) -> Void)?>(nil)

        worker.onEvent = { event in
            switch event {
            case .listening(let bound):
                port.set(bound)
                listening.fulfill()
            case .connected(let id, _, _):
                workerConn.set(id)
                connected.fulfill()
            case .envelope(_, _, let envelope):
                workerEvents.update { $0.append(envelope) }
                onWorkerEnvelope.get()?(envelope)
            default: break
            }
        }
        controller.onEvent = { event in
            switch event {
            case .connected(let id, _, _):
                controllerConn.set(id)
                connected.fulfill()
            case .envelope(_, _, let envelope):
                controllerEvents.update { $0.append(envelope) }
                onControllerEnvelope.get()?(envelope)
            default: break
            }
        }
        worker.startListening()
        wait(for: [listening], timeout: 5)
        let workerPort = try XCTUnwrap(port.get())
        let relay = throughRelay ? try CountingLoopbackRelay(targetPort: workerPort) : nil
        let targetPort = try relay?.start() ?? workerPort
        controller.connect(peerID: peerID, host: "127.0.0.1", port: targetPort)
        wait(for: [connected], timeout: 5)
        return (
            worker, controller,
            try XCTUnwrap(workerConn.get()),
            try XCTUnwrap(controllerConn.get()),
            relay, workerEvents, controllerEvents, onWorkerEnvelope, onControllerEnvelope
        )
    }

    func testLoopbackWindowUpdateCoalescingEmitsAtMostTwoUpdatesForHundredSmallOutputs() throws {
        let pair = try makePairedLoopbackTransports(throughRelay: true)
        defer { pair.controller.stop(); pair.worker.stop(); pair.relay?.stop() }
        let relay = try XCTUnwrap(pair.relay)
        relay.resetCounts()

        let session = DroneSessionID()
        let receivedAll = expectation(description: "received 100 outputs")
        let count = Locked(0)
        pair.onControllerEnvelope.set { envelope in
            if envelope.kind == .output {
                count.update { value in
                    value += 1
                    if value == 100 { receivedAll.fulfill() }
                }
            }
        }

        let chunk = Data(repeating: 0x61, count: 128)
        for index in 0..<100 {
            pair.worker.send(DroneEnvelope(
                kind: .output,
                sessionID: session,
                body: .output(DroneOutputBody(sequence: UInt64(index), offset: UInt64(index * 128), data: chunk, isFinal: false))
            ), on: pair.workerConn)
        }
        wait(for: [receivedAll], timeout: 5)
        // Wait past the 40 ms coalescing timer so the single coalesced .windowUpdate flushes.
        Thread.sleep(forTimeInterval: 0.15)
        let updatesSent = relay.clientToServerRecords
        XCTAssertGreaterThanOrEqual(updatesSent, 1)
        XCTAssertLessThanOrEqual(updatesSent, 2, "Expected <= 2 coalesced .windowUpdate frames, saw \(updatesSent)")
    }

    func testLoopbackControlFramesBypassCreditBlockedWaitingSendsAndSurviveLargeBursts() async throws {
        let pair = try makePairedLoopbackTransports()
        defer { pair.controller.stop(); pair.worker.stop() }
        pair.worker.consumerReturnsCredit = true

        let session = DroneSessionID()
        let chunk = Data(repeating: 0x42, count: 256 * 1_024)
        let pipeInputsReceived = expectation(description: "8 chunks fill 2 MiB streamLimit")
        let pipeCount = Locked(0)
        let cancelReceived = expectation(description: "cancel bypassed credit-blocked waitingSends")
        let closeReceived = expectation(description: "close bypassed credit-blocked waitingSends")

        pair.onWorkerEnvelope.set { envelope in
            switch envelope.kind {
            case .input:
                pipeCount.update { value in
                    value += 1
                    if value == 8 { pipeInputsReceived.fulfill() }
                }
            case .cancel: cancelReceived.fulfill()
            case .close: closeReceived.fulfill()
            default: break
            }
        }

        // Fill the entire 2 MiB flow.v1 stream window without returning credits.
        for index in 0..<8 {
            try await pair.controller.sendWhenWritable(DroneEnvelope(
                kind: .input,
                requestID: UUID(),
                sessionID: session,
                body: .input(DroneInputBody(data: chunk, offset: UInt64(index * chunk.count)))
            ), on: pair.controllerConn)
        }
        await fulfillment(of: [pipeInputsReceived], timeout: 5)

        // Submit a 9th pipe chunk that blocks in waitingSends because credits are exhausted.
        let blockedSend = Task {
            try await pair.controller.sendWhenWritable(DroneEnvelope(
                kind: .input,
                requestID: UUID(),
                sessionID: session,
                body: .input(DroneInputBody(data: chunk, offset: UInt64(8 * chunk.count)))
            ), on: pair.controllerConn)
        }
        try await Task.sleep(for: .milliseconds(25))

        // .cancel and .close on the SAME credit-starved session must bypass waitingSends immediately.
        let started = ContinuousClock.now
        try await pair.controller.sendWhenWritable(DroneEnvelope(kind: .cancel, requestID: UUID(), sessionID: session), on: pair.controllerConn)
        try await pair.controller.sendWhenWritable(DroneEnvelope(kind: .close, requestID: UUID(), sessionID: session), on: pair.controllerConn)
        await fulfillment(of: [cancelReceived, closeReceived], timeout: 2)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(500))
        blockedSend.cancel()

        // Parallel burst of 350 envelopes (> legacy 256 cap) must succeed without fatal disconnect.
        let burstDone = expectation(description: "350 parallel burst envelopes delivered")
        let burstCount = Locked(0)
        pair.onWorkerEnvelope.set { envelope in
            if envelope.kind == .ack {
                burstCount.update { value in
                    value += 1
                    if value == 350 { burstDone.fulfill() }
                }
            }
        }
        for _ in 0..<350 {
            try await pair.controller.sendWhenWritable(
                DroneEnvelope(kind: .ack, requestID: UUID(), sessionID: session),
                on: pair.controllerConn
            )
        }
        await fulfillment(of: [burstDone], timeout: 5)
    }

    func testLoopbackLastValidRecordOnlyUpdatesOnAuthenticatedInboundRecords() async throws {
        let pair = try makePairedLoopbackTransports()
        defer { pair.controller.stop(); pair.worker.stop() }
        pair.worker.consumerReturnsCredit = true

        let initial = try XCTUnwrap(pair.controller.lastValidRecordTimestamp(for: pair.controllerConn))
        let session = DroneSessionID()
        let outboundDelivered = expectation(description: "worker received outbound envelopes")
        let receivedCount = Locked(0)
        pair.onWorkerEnvelope.set { envelope in
            if envelope.kind == .ack {
                receivedCount.update { value in
                    value += 1
                    if value == 5 { outboundDelivered.fulfill() }
                }
            }
        }

        try await Task.sleep(for: .milliseconds(20))
        for _ in 0..<5 {
            try await pair.controller.sendWhenWritable(
                DroneEnvelope(kind: .ack, requestID: UUID(), sessionID: session),
                on: pair.controllerConn
            )
        }
        await fulfillment(of: [outboundDelivered], timeout: 5)
        try await Task.sleep(for: .milliseconds(20))
        let afterOutbound = try XCTUnwrap(pair.controller.lastValidRecordTimestamp(for: pair.controllerConn))
        XCTAssertEqual(afterOutbound, initial, "Outbound .contentProcessed must not bump lastValidRecord")

        // An authenticated inbound record from the worker MUST advance lastValidRecord.
        let inboundDelivered = expectation(description: "controller received authenticated inbound record")
        pair.onControllerEnvelope.set { envelope in
            if envelope.kind == .ack { inboundDelivered.fulfill() }
        }
        pair.worker.send(DroneEnvelope(kind: .ack, requestID: UUID(), sessionID: session), on: pair.workerConn)
        await fulfillment(of: [inboundDelivered], timeout: 5)
        let afterInbound = try XCTUnwrap(pair.controller.lastValidRecordTimestamp(for: pair.controllerConn))
        XCTAssertGreaterThan(afterInbound, initial)
    }
}
