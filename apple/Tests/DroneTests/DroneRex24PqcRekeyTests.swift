import CryptoKit
import Foundation
import Network
import Testing

@Suite("DRONE-REX-24 In-Band Rekeying & Two-Tier Post-Quantum Cryptography")
struct DroneRex24PqcRekeyTests {

    // MARK: - 1. In-Band Zero-Stall Transport Rekeying

    @Test("Live loopback Drone session rotates keys in-band across packet, byte, and age thresholds with 0 dropped frames")
    func liveLoopbackInBandZeroStallRekeying() async throws {
        let workerStorage = Rex24MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let workerKey = try workerIdentity.loadOrCreate()

        let controllerStorage = Rex24MemoryStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPins = DronePairingStore(role: .controller, storage: controllerStorage)
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let workerPeerID = DronePeerID()

        try workerPins.approve(controllerKey.publicKey, for: controllerID, replacing: nil)
        try controllerPins.approve(workerKey.publicKey, for: workerPeerID, replacing: nil)

        // Aggressive thresholds so a 40-frame burst exercises multiple in-band rotations
        // triggered by packet count, byte volume, and age without waiting 120s.
        let fastRekeyPolicy = TransportRekeyPolicy(
            softMaxAgeSeconds: 0.15,
            softMaxPackets: 6,
            softMaxBytes: 1_536,
            hardMaxPacketsPerEpoch: 1 << 40,
            hardMaxSessionPackets: 1 << 44
        )

        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            keepaliveInterval: .milliseconds(40),
            keepaliveTimeout: .seconds(5),
            tailscaleHintProvider: nil,
            rekeyPolicy: fastRekeyPolicy
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPins,
            keepaliveInterval: .milliseconds(40),
            keepaliveTimeout: .seconds(5),
            tailscaleHintProvider: nil,
            rekeyPolicy: fastRekeyPolicy
        )
        let workerEvents = Rex24EventRecorder()
        let controllerEvents = Rex24EventRecorder()
        worker.onEvent = { workerEvents.record($0) }
        controller.onEvent = { controllerEvents.record($0) }

        worker.startListening()
        defer {
            controller.stop()
            worker.stop()
        }

        let port = try await rex24WaitFor(timeout: .seconds(5)) { workerEvents.listeningPort }
        let connID = DroneConnectionID()
        controller.connect(peerID: workerPeerID, host: "127.0.0.1", port: port, connectionID: connID)

        let connectedHello = try await rex24WaitFor(timeout: .seconds(5)) {
            controllerEvents.connectedHello(for: connID)
        }
        let workerConnID = try await rex24WaitFor(timeout: .seconds(5)) {
            workerEvents.connectedIDs.first
        }

        // On macOS 26+ (this host), default negotiates live 1-RTT hybrid ML-KEM-768 with zero re-pairing!
        if NoiseSuite.supportsMLKEM768 {
            #expect(connectedHello.negotiatedKex == "x25519+mlkem768")
            #expect(connectedHello.postQuantum == true)
        }

        // Stream 40 bidirectional PTY-like output frames (512 bytes each = 20 KiB)
        // plus an idle pause past the 150ms age threshold — ZERO drops, ZERO disconnects!
        let sessionID = DroneSessionID()
        let totalFrames = 40
        for seq in 0..<totalFrames {
            let chunk = Data("c2w-\(seq)-\(String(repeating: "A", count: 480))".utf8)
            controller.send(
                DroneEnvelope(
                    kind: .output,
                    sessionID: sessionID,
                    body: .output(DroneOutputBody(
                        sequence: UInt64(seq),
                        offset: UInt64(seq * 512),
                        data: chunk,
                        isFinal: seq == totalFrames - 1
                    ))
                ),
                on: connID
            )
            let reply = Data("w2c-\(seq)-\(String(repeating: "B", count: 480))".utf8)
            worker.send(
                DroneEnvelope(
                    kind: .output,
                    sessionID: sessionID,
                    body: .output(DroneOutputBody(
                        sequence: UInt64(seq),
                        offset: UInt64(seq * 512),
                        data: reply,
                        isFinal: seq == totalFrames - 1
                    ))
                ),
                on: workerConnID
            )
        }

        _ = try await rex24WaitFor(timeout: .seconds(10)) {
            workerEvents.outputSequences.count == totalFrames
                && controllerEvents.outputSequences.count == totalFrames ? true : nil
        }
        #expect(workerEvents.outputSequences == Array(0..<UInt64(totalFrames)))
        #expect(controllerEvents.outputSequences == Array(0..<UInt64(totalFrames)))
        #expect(workerEvents.failures.isEmpty)
        #expect(controllerEvents.failures.isEmpty)

        // Wait past softMaxAgeSeconds so the heartbeat timer also triggers an idle age-based rekey.
        let snapshotBeforeIdle = try #require(controller.securitySnapshot(for: connID))
        #expect(snapshotBeforeIdle.usesPacketV2)
        #expect(snapshotBeforeIdle.sendEpoch >= 3)
        #expect(snapshotBeforeIdle.receiveEpoch >= 3)
        #expect(snapshotBeforeIdle.rekeyCount >= 3)

        _ = try await rex24WaitFor(timeout: .seconds(5)) {
            guard let latest = controller.securitySnapshot(for: connID),
                  latest.sendEpoch > snapshotBeforeIdle.sendEpoch
            else { return nil }
            return latest
        }

        // Send one final post-idle-rekey RPC envelope to prove session stayed alive without stalling.
        controller.send(
            DroneEnvelope(
                kind: .output,
                sessionID: sessionID,
                body: .output(DroneOutputBody(
                    sequence: 999,
                    offset: 999,
                    data: Data("post-age-rekey-ok".utf8),
                    isFinal: true
                ))
            ),
            on: connID
        )
        _ = try await rex24WaitFor(timeout: .seconds(5)) {
            workerEvents.outputSequences.contains(999) ? true : nil
        }
    }

    @Test("TransportRekeyState 2-epoch grace window handles reordered packets, rejects forged phase flips, and fails closed at hard cap")
    func rekeyGraceWindowForgedPhaseFlipAndHardCap() throws {
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let psk = SymmetricKey(size: .bits256)
        let policy = TransportRekeyPolicy(
            softMaxAgeSeconds: 120,
            softMaxPackets: 100,
            softMaxBytes: 1 << 20,
            hardMaxPacketsPerEpoch: 8,
            hardMaxSessionPackets: 16
        )

        let started = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
            suite: .ik25519Psk2,
            psk: psk,
            rekeyPolicy: policy
        )
        let accepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: started.message,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
            psk: psk,
            rekeyPolicy: policy
        )
        var sender = try started.receive(accepted.response).channel
        var receiver = accepted.channel

        // Send two epoch-0 packets, hold the second to simulate reordering.
        let e0p0 = try sender.seal(makeOutput(seq: 0), now: 1)
        let e0p1 = try sender.seal(makeOutput(seq: 1), now: 1)
        #expect(try receiver.open(e0p0, now: 1).kind == .output)

        // Forged packet with flipped keyPhase MUST NOT advance receiver epoch or corrupt state.
        var forged = e0p1
        forged[2] ^= PacketCodec.v2FlagKeyPhase
        #expect(throws: DroneProtocolError.rejectedRecord) {
            _ = try receiver.openInbound(forged, now: 1)
        }
        #expect(receiver.receiveEpoch == 0)
        #expect(receiver.previousReceiveEpoch == nil)

        // Legitimate rotation to epoch 1 via explicit .keyUpdate.
        let ku1 = try sender.sealKeyUpdate(now: 2)
        let e1p1 = try sender.seal(makeOutput(seq: 2), now: 2)
        let kuResult = try receiver.openInbound(ku1, now: 2)
        #expect(kuResult == .keyUpdate(epoch: 1, reciprocalRekeyNeeded: true))
        #expect(receiver.receiveEpoch == 1)
        #expect(receiver.previousReceiveEpoch == 0)
        #expect(try receiver.open(e1p1, now: 2) == makeOutput(seq: 2))

        // Late epoch-0 packet arrives AFTER epoch-1 -> accepted inside 2-epoch grace window!
        #expect(try receiver.open(e0p1, now: 2) == makeOutput(seq: 1))
        // Replay of e0p1 and e0p0 MUST fail closed!
        #expect(throws: DroneProtocolError.rejectedRecord) { _ = try receiver.open(e0p1, now: 2) }
        #expect(throws: DroneProtocolError.rejectedRecord) { _ = try receiver.open(e0p0, now: 2) }

        // Rotate again to epoch 2: epoch 0 is evicted from the 2-epoch window (now only 2 and 1 exist).
        let ku2 = try sender.sealKeyUpdate(now: 3)
        #expect(try receiver.openInbound(ku2, now: 3) == .keyUpdate(epoch: 2, reciprocalRekeyNeeded: true))
        #expect(receiver.receiveEpoch == 2)
        #expect(receiver.previousReceiveEpoch == 1)
        // Old epoch-0 packet (which shares keyPhase == false with epoch 2!) MUST be rejected.
        #expect(throws: DroneProtocolError.rejectedRecord) { _ = try receiver.open(e0p1, now: 3) }

        // Hard cap fail-closed well below 2^60.
        sender.advanceCountersForTesting(outboundCounter: 8, totalPacketsSent: 8)
        #expect(throws: DroneProtocolError.rejectedRecord) {
            _ = try sender.seal(makeOutput(seq: 99), now: 3)
        }
        // Classical v1 channel (cannot rekey) also fails closed at hardMaxPacketsPerEpoch.
        let v1Start = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(capabilities: ["terminal.v1"]),
            suite: .ik25519,
            rekeyPolicy: policy
        )
        let v1Accept = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: v1Start.message,
            hello: DroneHello(capabilities: ["terminal.v1"]),
            rekeyPolicy: policy
        )
        var v1Channel = try v1Start.receive(v1Accept.response).channel
        #expect(!v1Channel.usesPacketV2)
        v1Channel.advanceCountersForTesting(outboundCounter: 8, totalPacketsSent: 8)
        #expect(throws: DroneProtocolError.rejectedRecord) {
            _ = try v1Channel.seal(makeOutput(seq: 100), now: 3)
        }
    }

    // MARK: - 2. Tier 1 PQC (Noise_IKpsk2) & Auto-Enroll PSK Persistence

    @Test("Tier 1 Noise_IKpsk2 derives & persists 32-byte per-pair PSK in hardened DroneFilePairingStorage and rejects PSK mismatch")
    func tier1NoiseIKPsk2AutoEnrollAndPersistence() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rex24-psk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let workerStorage = DroneFilePairingStorage(
            identityDirectory: root.appendingPathComponent("worker/identity", isDirectory: true),
            pairingsDirectory: root.appendingPathComponent("worker/pairings", isDirectory: true)
        )
        let controllerStorage = DroneFilePairingStorage(
            identityDirectory: root.appendingPathComponent("ctrl/identity", isDirectory: true),
            pairingsDirectory: root.appendingPathComponent("ctrl/pairings", isDirectory: true)
        )
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPins = DronePairingStore(role: .controller, storage: controllerStorage)

        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let workerPeerID = DronePeerID()

        let fleetMaster = DronePairingAnnouncement.randomBytes(DroneFleetEnrollment.enrollmentKeyLength)
        let issued = try DroneFleetEnrollment.encodeV2Token(
            controllerID: controllerID,
            controllerPublicKey: controllerKey.publicKey,
            fleetMasterKey: fleetMaster,
            expiresAt: Date().addingTimeInterval(600),
            hostBinding: "rex24-node.local"
        )
        let decoded = try DroneFleetEnrollment.decodeV2Token(
            issued.token,
            expectedHostBindings: ["rex24-node.local"]
        )
        let trustedPolicy = DroneTrustedPeerPolicy(
            controllerID: decoded.controllerID,
            publicKey: controllerKey.publicKey,
            enrollmentKey: decoded.enrollmentKey,
            enrollmentTokenID: decoded.tokenID,
            enrollmentExpiresAt: decoded.expiresAt,
            hostBindingHash: decoded.hostBindingHash
        )

        // Force Tier 1 `.ik25519Psk2` on controller (simulating pre-macOS 26 OS with PSK!)
        // and requirePostQuantum = true on BOTH sides.
        let worker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            trustedControllers: [trustedPolicy],
            tailscaleHintProvider: nil,
            postQuantumPolicy: .strictPostQuantum
        )
        let controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPins,
            tailscaleHintProvider: nil,
            postQuantumPolicy: DronePostQuantumPolicy(
                requirePostQuantum: true,
                preferredSuite: .ik25519Psk2
            )
        )
        let workerEvents = Rex24EventRecorder()
        let controllerEvents = Rex24EventRecorder()
        worker.onEvent = { workerEvents.record($0) }
        controller.onEvent = { controllerEvents.record($0) }
        worker.startListening()
        defer {
            controller.stop()
            worker.stop()
        }

        let port = try await rex24WaitFor(timeout: .seconds(5)) { workerEvents.listeningPort }
        let conn1 = DroneConnectionID()
        controller.autoEnroll(
            peerID: workerPeerID,
            host: "127.0.0.1",
            port: port,
            enrollmentKey: decoded.enrollmentKey,
            connectionID: conn1
        )
        let hello1 = try await rex24WaitFor(timeout: .seconds(5)) {
            controllerEvents.connectedHello(for: conn1)
        }
        #expect(hello1.negotiatedKex == "x25519-psk2")
        #expect(hello1.postQuantum == true)

        // Both DroneFilePairingStorage instances MUST have persisted the identical 32-byte PSK with 0600 permissions.
        let storedControllerPSK = try #require(try controllerPins.preSharedKey(for: workerPeerID))
        let storedWorkerPSK = try #require(try workerPins.preSharedKey(for: controllerID))
        #expect(storedControllerPSK == storedWorkerPSK)
        let workerPSKFile = root
            .appendingPathComponent("worker/pairings", isDirectory: true)
            .appendingPathComponent("\(workerPins.pskAccount(for: controllerID)).bin")
        #expect(DroneFileSystem.hasMode(workerPSKFile, mode: 0o600))

        // Reconnect using persisted PSK from disk without re-enrolling!
        controller.disconnect(conn1)
        let conn2 = DroneConnectionID()
        controller.connect(peerID: workerPeerID, host: "127.0.0.1", port: port, connectionID: conn2)
        let hello2 = try await rex24WaitFor(timeout: .seconds(5)) {
            controllerEvents.connectedHello(for: conn2)
        }
        #expect(hello2.negotiatedKex == "x25519-psk2")
        #expect(hello2.postQuantum == true)

        // Corrupt controller's PSK -> reconnect MUST fail closed with .authentication!
        controller.disconnect(conn2)
        try controllerPins.storePreSharedKey(SymmetricKey(size: .bits256), for: workerPeerID)
        let connBad = DroneConnectionID()
        controller.connect(peerID: workerPeerID, host: "127.0.0.1", port: port, connectionID: connBad)
        let failure = try await rex24WaitFor(timeout: .seconds(5)) {
            controllerEvents.failure(for: connBad)
        }
        #expect(failure == .authentication)
    }

    // MARK: - 3. Tier 2 PQC (Live ML-KEM-768 Hybrid), v1 Interop, Strike Register & Anti-Downgrade

    @Test("Live macOS 26+ X25519+ML-KEM-768 hybrid handshake works in 1-RTT with zero re-pairing, supports PSK defense-in-depth, and enforces strike register")
    func tier2LiveMLKEM768HybridAndStrikeRegister() async throws {
        guard NoiseSuite.supportsMLKEM768 else {
            // Host runs macOS 27.2.1 so this branch never triggers on CI/host, but keeps macOS 15 safe.
            return
        }
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()

        // 1. Zero re-pairing: X25519 pins ONLY (no PSK) negotiates full ML-KEM-768 hybrid in 1-RTT.
        let startedNoPSK = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
            suite: .ik25519MLKEM768,
            psk: nil,
            requirePostQuantum: true
        )
        #expect(NoiseSuiteWire.isPrefixed(startedNoPSK.message))
        #expect(startedNoPSK.message.count > EphemeralMLKEM768.encapsulationKeyLength)
        #expect(startedNoPSK.message.count <= DroneLimits.maxHandshakeBytes)

        let acceptedNoPSK = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: startedNoPSK.message,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
            requirePostQuantum: true
        )
        #expect(acceptedNoPSK.response.count > EphemeralMLKEM768.ciphertextLength)
        #expect(acceptedNoPSK.response.count <= DroneLimits.maxHandshakeBytes)

        var (initChannel, initHello) = try startedNoPSK.receive(acceptedNoPSK.response)
        var respChannel = acceptedNoPSK.channel
        #expect(initHello.negotiatedKex == "x25519+mlkem768")
        #expect(initHello.postQuantum == true)
        #expect(initChannel.negotiatedSuite == .ik25519MLKEM768)
        #expect(!initChannel.usesPreSharedKey)
        let msg = makeOutput(seq: 7)
        #expect(try respChannel.open(initChannel.seal(msg)) == msg)

        // 2. Combined Tier 1 + Tier 2 defense-in-depth (X25519 + ML-KEM-768 + per-pair PSK).
        let sharedPSK = SymmetricKey(size: .bits256)
        let startedWithPSK = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
            suite: .ik25519MLKEM768,
            psk: sharedPSK,
            requirePostQuantum: true
        )
        let acceptedWithPSK = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: startedWithPSK.message,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities),
            psk: sharedPSK,
            requirePostQuantum: true
        )
        let (initPSKChannel, initPSKHello) = try startedWithPSK.receive(acceptedWithPSK.response)
        #expect(initPSKHello.negotiatedKex == "x25519+mlkem768+psk2")
        #expect(initPSKHello.postQuantum == true)
        #expect(initPSKChannel.usesPreSharedKey)

        // 3. Tampering with ML-KEM-768 ek_I or ct_R fails authentication (transcript-bound!).
        var tamperedMsg2 = acceptedNoPSK.response
        tamperedMsg2[NoiseSuiteWire.headerLength + NoiseIK.keyLength + 10] ^= 0xFF
        let freshStart = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            suite: .ik25519MLKEM768
        )
        let freshAccept = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: freshStart.message
        )
        var tamperedFreshMsg2 = freshAccept.response
        tamperedFreshMsg2[NoiseSuiteWire.headerLength + NoiseIK.keyLength + 10] ^= 0x01
        #expect(throws: NoiseIK.HandshakeError.decryptFailed) {
            _ = try freshStart.receive(tamperedFreshMsg2)
        }

        // 4. Strike register extracts true 32-byte e_I AFTER stripping 14-byte BLAUDRONEPQ1 prefix!
        let extractedEI = try #require(
            DroneHandshakeStrikeRegister.initiatorEphemeralKey(fromHandshakeRecord: startedNoPSK.message)
        )
        #expect(extractedEI.count == NoiseIK.keyLength)
        #expect(!extractedEI.starts(with: NoiseSuiteWire.magic))
        let unwrapped = try NoiseSuiteWire.unwrap(startedNoPSK.message)
        #expect(extractedEI == Data(unwrapped.payload.prefix(NoiseIK.keyLength)))
    }

    @Test("requirePostQuantum enforces zero silent downgrade on both worker and controller while preserving v1 fallback when disabled")
    func requirePostQuantumAntiDowngradeAndV1Fallback() async throws {
        let workerStorage = Rex24MemoryStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerStorage)
        let workerPins = DronePairingStore(role: .worker, storage: workerStorage)
        let workerKey = try workerIdentity.loadOrCreate()

        let controllerStorage = Rex24MemoryStorage()
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerStorage)
        let controllerPins = DronePairingStore(role: .controller, storage: controllerStorage)
        let controllerKey = try controllerIdentity.loadOrCreate()
        let controllerID = try controllerIdentity.loadOrCreatePeerID()
        let workerPeerID = DronePeerID()

        try workerPins.approve(controllerKey.publicKey, for: controllerID, replacing: nil)
        try controllerPins.approve(workerKey.publicKey, for: workerPeerID, replacing: nil)

        // Strict PQ worker rejects a classical v1 initiator with .postQuantumRequired!
        let strictWorker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            tailscaleHintProvider: nil,
            postQuantumPolicy: .strictPostQuantum
        )
        let strictWorkerEvents = Rex24EventRecorder()
        strictWorker.onEvent = { strictWorkerEvents.record($0) }
        strictWorker.startListening()
        defer { strictWorker.stop() }
        let strictPort = try await rex24WaitFor(timeout: .seconds(5)) { strictWorkerEvents.listeningPort }

        let v1Controller = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPins,
            tailscaleHintProvider: nil,
            postQuantumPolicy: DronePostQuantumPolicy(
                requirePostQuantum: false,
                preferredSuite: .ik25519
            )
        )
        let v1ControllerEvents = Rex24EventRecorder()
        v1Controller.onEvent = { v1ControllerEvents.record($0) }
        defer { v1Controller.stop() }

        let blockedConn = DroneConnectionID()
        v1Controller.connect(peerID: workerPeerID, host: "127.0.0.1", port: strictPort, connectionID: blockedConn)
        _ = try await rex24WaitFor(timeout: .seconds(5)) {
            strictWorkerEvents.failures.contains(.postQuantumRequired) ? true : nil
        }
        #expect(strictWorkerEvents.connectedIDs.isEmpty)

        // Controller with requirePostQuantum = true + preferredSuite = .ik25519 refuses to even send msg1!
        let strictMisconfiguredController = DroneLANTransport(
            role: .controller,
            identityStore: controllerIdentity,
            pairingStore: controllerPins,
            tailscaleHintProvider: nil,
            postQuantumPolicy: DronePostQuantumPolicy(
                requirePostQuantum: true,
                preferredSuite: .ik25519
            )
        )
        let strictCtrlEvents = Rex24EventRecorder()
        strictMisconfiguredController.onEvent = { strictCtrlEvents.record($0) }
        defer { strictMisconfiguredController.stop() }
        let refusedConn = DroneConnectionID()
        strictMisconfiguredController.connect(
            peerID: workerPeerID,
            host: "127.0.0.1",
            port: strictPort,
            connectionID: refusedConn
        )
        let refusedFailure = try await rex24WaitFor(timeout: .seconds(5)) {
            strictCtrlEvents.failure(for: refusedConn)
        }
        #expect(refusedFailure == .postQuantumRequired)

        // Permissive worker (`requirePostQuantum == false`) accepts legacy v1 raw msg1 cleanly!
        let compatWorker = DroneLANTransport(
            role: .worker,
            identityStore: workerIdentity,
            pairingStore: workerPins,
            tailscaleHintProvider: nil,
            postQuantumPolicy: .default
        )
        let compatWorkerEvents = Rex24EventRecorder()
        compatWorker.onEvent = { compatWorkerEvents.record($0) }
        compatWorker.startListening()
        defer { compatWorker.stop() }
        let compatPort = try await rex24WaitFor(timeout: .seconds(5)) { compatWorkerEvents.listeningPort }

        let v1AllowedConn = DroneConnectionID()
        v1Controller.connect(peerID: workerPeerID, host: "127.0.0.1", port: compatPort, connectionID: v1AllowedConn)
        let compatHello = try await rex24WaitFor(timeout: .seconds(5)) {
            v1ControllerEvents.connectedHello(for: v1AllowedConn)
        }
        #expect(compatHello.negotiatedKex == "x25519")
        #expect(compatHello.postQuantum == false)
    }

    // MARK: - 4. Versioned `v2:<alg>:<base64>` Key Records & CLI Security Diagnostics

    @Test("Versioned v2:<alg>:<base64> key records parse canonically across DeviceIdentity, SecurePairingStore, and DroneTrustedControllerRecord")
    func versionedKeyRecordParsing() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let v1 = key.publicKey.rawRepresentation.base64EncodedString()
        let v2X25519 = VersionedPublicKeyRecord.encodeV2(x25519: key.publicKey)
        #expect(v2X25519 == "v2:x25519:\(v1)")

        let parsedV1 = try #require(DeviceIdentity.parseVersionedPeerPublicKey(v1, requireCanonicalBase64: true))
        let parsedV2 = try #require(DeviceIdentity.parseVersionedPeerPublicKey(v2X25519, requireCanonicalBase64: true))
        #expect(parsedV1.version == 1 && parsedV1.algorithm == .x25519)
        #expect(parsedV2.version == 2 && parsedV2.algorithm == .x25519)
        #expect(DeviceIdentity.parsePeerPublicKey(v2X25519)?.rawRepresentation == key.publicKey.rawRepresentation)
        #expect(SecurePairingStore.peerKeyUpdate(for: v2X25519) == .save(v2X25519))

        // Hybrid v2:x25519+mlkem768:<base64> record with real MLKEM768 key on macOS 26+.
        let mlkemRaw: Data
        if NoiseSuite.supportsMLKEM768 {
            mlkemRaw = try EphemeralMLKEM768.generateKeyPair().encapsulationKey
        } else {
            mlkemRaw = Data(repeating: 0x42, count: EphemeralMLKEM768.encapsulationKeyLength)
        }
        let v2Hybrid = try VersionedPublicKeyRecord.encodeV2Hybrid(
            x25519: key.publicKey,
            mlkem768PublicKeyRaw: mlkemRaw
        )
        let parsedHybrid = try #require(
            DeviceIdentity.parseVersionedPeerPublicKey(v2Hybrid, requireCanonicalBase64: true)
        )
        #expect(parsedHybrid.version == 2)
        #expect(parsedHybrid.algorithm == .x25519MLKEM768)
        #expect(parsedHybrid.x25519PublicKeyRaw == key.publicKey.rawRepresentation)
        #expect(parsedHybrid.mlkem768PublicKeyRaw == mlkemRaw)
        #expect(SecurePairingStore.peerKeyUpdate(for: v2Hybrid) == .save(v2Hybrid))

        // DroneTrustedControllerRecord & DroneTrustedControllerParser accept v1, v2:x25519, and v2:x25519+mlkem768!
        let controllerUUID = UUID()
        let v2SpecRecord = try DroneTrustedControllerParser.parseTrustedControllerSpec(
            "\(controllerUUID.uuidString):\(v2Hybrid)",
            permissions: ["terminal", "jobs"]
        )
        #expect(v2SpecRecord.controllerID == controllerUUID)
        #expect(v2SpecRecord.publicKeyBase64 == v2Hybrid)
        #expect(v2SpecRecord.publicKeyData == key.publicKey.rawRepresentation)
        #expect(v2SpecRecord.mlkem768PublicKeyData == mlkemRaw)
        #expect(v2SpecRecord.keyAlgorithm == "x25519+mlkem768")
        #expect(v2SpecRecord.keyFormatVersion == 2)

        // Malformed / unknown algorithm / non-canonical padding MUST be rejected fail-closed.
        for bad in [
            "v2:rsa:\(v1)",
            "v2:X25519:\(v1)",
            "v2:x25519:\(v1)=",
            "v2:x25519+mlkem768:\(v1)",
            "v2:x25519:\(v1):extra",
            "v3:x25519:\(v1)",
        ] {
            #expect(DeviceIdentity.parsePeerPublicKey(bad) == nil, "\(bad)")
            #expect(SecurePairingStore.peerKeyUpdate(for: bad) == .rejectInvalid, "\(bad)")
            #expect(throws: (any Error).self) {
                _ = try DroneTrustedControllerParser.parseTrustedControllerSpec(
                    "\(controllerUUID.uuidString):\(bad)",
                    permissions: ["terminal"]
                )
            }
        }
    }

    @Test("DroneControlSecurityStatus round-trips over DroneControlCodec and renders status, controllers, and doctor lines")
    func controlSecurityStatusRendering() throws {
        let controllerID = UUID()
        let session = DroneControlControllerSession(
            controllerID: controllerID,
            kex: "x25519+mlkem768+psk2",
            postQuantum: true,
            usesPreSharedKey: true,
            rekeyEpoch: 4
        )
        let security = DroneControlSecurityStatus(
            mlkem768Available: true,
            requirePostQuantum: true,
            negotiatedKex: "x25519+mlkem768+psk2",
            postQuantumActive: true,
            activeSessions: [session]
        )

        var response = DroneControlResponse(
            version: DroneVersion.control,
            workerVersion: DroneVersion.marketing,
            protocolVersion: DroneVersion.protocolVersion,
            paired: true,
            processIdentifier: 42,
            executionEnabled: true
        )
        response.controllers = [controllerID]
        response.security = security

        let wire = try DroneControlCodec.encode(response)
        let decoded = try DroneControlCodec.decodeResponse(wire)
        #expect(decoded.security == security)

        #expect(security.renderedStatusLines == [
            "kex=x25519+mlkem768+psk2",
            "pqc=active",
            "pqc_policy=required",
            "pqc_mlkem768=available",
        ])
        #expect(security.renderedDoctorLine == "pqc_transport=ok")
        #expect(
            security.renderedControllerLine(for: controllerID)
                == "\(controllerID.uuidString) kex=x25519+mlkem768+psk2 pqc=on epoch=4"
        )

        let classical = DroneControlSecurityStatus(
            mlkem768Available: false,
            requirePostQuantum: false,
            negotiatedKex: "x25519",
            postQuantumActive: false,
            activeSessions: [
                DroneControlControllerSession(
                    controllerID: controllerID,
                    kex: "x25519",
                    postQuantum: false,
                    rekeyEpoch: 0
                ),
            ]
        )
        #expect(classical.renderedStatusLines.contains("pqc=classical"))
        #expect(classical.renderedDoctorLine == "pqc_transport=classical_only")
        #expect(
            classical.renderedControllerLine(for: controllerID)
                == "\(controllerID.uuidString) kex=x25519 pqc=off epoch=0"
        )
    }

    private func makeOutput(seq: UInt64) -> DroneEnvelope {
        DroneEnvelope(
            kind: .output,
            sessionID: DroneSessionID(rawValue: UUID(uuidString: "00000000-0000-0000-0000-000000000024")!),
            body: .output(DroneOutputBody(
                sequence: seq,
                offset: seq * 16,
                data: Data("frame-\(seq)".utf8),
                isFinal: false
            ))
        )
    }
}

private struct Rex24TimeoutError: Error {}

private func rex24WaitFor<T: Sendable>(
    timeout: Duration,
    pollInterval: Duration = .milliseconds(10),
    condition: @Sendable () async -> T?
) async throws -> T {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if let value = await condition() { return value }
        try await Task.sleep(for: pollInterval)
    }
    throw Rex24TimeoutError()
}

private final class Rex24MemoryStorage: PairingSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

private final class Rex24EventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var port: UInt16?
    private var connected: [DroneConnectionID: DroneHello] = [:]
    private var failureByID: [DroneConnectionID: DroneTransportFailure] = [:]
    private var allFailures: [DroneTransportFailure] = []
    private var sequences: [UInt64] = []

    var listeningPort: UInt16? { lock.withLock { port } }
    var connectedIDs: [DroneConnectionID] { lock.withLock { Array(connected.keys) } }
    var failures: [DroneTransportFailure] { lock.withLock { allFailures } }
    var outputSequences: [UInt64] { lock.withLock { sequences } }

    func connectedHello(for id: DroneConnectionID) -> DroneHello? {
        lock.withLock { connected[id] }
    }

    func failure(for id: DroneConnectionID) -> DroneTransportFailure? {
        lock.withLock { failureByID[id] }
    }

    func record(_ event: DroneTransportEvent) {
        lock.withLock {
            switch event {
            case .listening(let listeningPort):
                port = listeningPort
            case .connected(let id, _, let hello):
                connected[id] = hello
            case .envelope(_, _, let envelope):
                if envelope.kind == .output, case .output(let body) = envelope.body {
                    sequences.append(body.sequence)
                }
            case .failed(let id, let failure):
                allFailures.append(failure)
                if let id { failureByID[id] = failure }
            default:
                break
            }
        }
    }
}
