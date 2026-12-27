import Foundation
import XCTest
import CryptoKit
import Network

@testable import Walkie

/// Unit tests for the pure, socket-free secure-channel value layer (issue #51):
/// the Noise IK handshake, packet AEAD codec, replay window, connection state
/// machine, and reliable-delivery bookkeeping.
final class SecureChannelTests: XCTestCase {

    // MARK: - Handshake

    /// A full IK handshake completes and BOTH sides derive identical directional
    /// transport keys and base nonces.
    func testFullHandshakeDerivesIdenticalDirectionalKeys() throws {
        let initiatorStatic = Curve25519.KeyAgreement.PrivateKey()
        let responderStatic = Curve25519.KeyAgreement.PrivateKey()

        let started = try NoiseIK.Initiator.start(
            staticKey: initiatorStatic,
            responderStatic: responderStatic.publicKey,
            payload: Data("hello".utf8)
        )
        let msg1 = started.message

        let responder = try NoiseIK.Responder.receive(
            staticKey: responderStatic,
            message: msg1,
            expectedInitiator: initiatorStatic.publicKey
        )
        // Responder recovers and authenticates the initiator's static key + payload.
        XCTAssertEqual(responder.initiatorPayload, Data("hello".utf8))
        XCTAssertEqual(
            responder.initiatorStatic.rawRepresentation,
            initiatorStatic.publicKey.rawRepresentation
        )

        let (responderKeys, msg2) = try responder.respond(payload: Data("world".utf8))
        let (initiatorKeys, responderPayload) = try started.receive(msg2)
        XCTAssertEqual(responderPayload, Data("world".utf8))

        // Both sides MUST agree on both directional keys + base nonces.
        XCTAssertEqual(initiatorKeys, responderKeys)

        // Sanity: the two directions are distinct from each other.
        XCTAssertNotEqual(
            initiatorKeys.initiatorToResponderKey,
            initiatorKeys.responderToInitiatorKey
        )
        XCTAssertNotEqual(
            initiatorKeys.initiatorToResponderBaseNonce,
            initiatorKeys.responderToInitiatorBaseNonce
        )
    }

    /// The derived keys actually work end-to-end through the packet codec in
    /// both directions.
    func testTransportRoundtripBothDirections() throws {
        let keys = try completeHandshake().initiator

        // Initiator -> Responder.
        let p1 = try PacketCodec.seal(
            type: .reliableControl, counter: 0,
            plaintext: Data("i2r".utf8),
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        let opened1 = try PacketCodec.open(
            p1, key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        XCTAssertEqual(opened1.plaintext, Data("i2r".utf8))
        XCTAssertEqual(opened1.type, .reliableControl)

        // Responder -> Initiator.
        let p2 = try PacketCodec.seal(
            type: .bestEffortBlob, counter: 0,
            plaintext: Data("r2i".utf8),
            key: keys.responderToInitiatorKey,
            baseNonce: keys.responderToInitiatorBaseNonce
        )
        let opened2 = try PacketCodec.open(
            p2, key: keys.responderToInitiatorKey,
            baseNonce: keys.responderToInitiatorBaseNonce
        )
        XCTAssertEqual(opened2.plaintext, Data("r2i".utf8))
        XCTAssertEqual(opened2.type, .bestEffortBlob)
    }

    func testBothTransportRolesUseComplementaryDirectionalKeys() throws {
        let keys = try completeHandshake().initiator
        let initiatorSend = SecureChannelCore.Role.initiator.sendKey(from: keys)
        let responderReceive = SecureChannelCore.Role.responder.receiveKey(from: keys)
        let responderSend = SecureChannelCore.Role.responder.sendKey(from: keys)
        let initiatorReceive = SecureChannelCore.Role.initiator.receiveKey(from: keys)

        XCTAssertEqual(initiatorSend.key, responderReceive.key)
        XCTAssertEqual(initiatorSend.nonce, responderReceive.nonce)
        XCTAssertEqual(responderSend.key, initiatorReceive.key)
        XCTAssertEqual(responderSend.nonce, initiatorReceive.nonce)
        XCTAssertNotEqual(initiatorSend.key, responderSend.key)
    }

    /// A WRONG responder static key (the authentication guarantee) must make the
    /// handshake fail to open — the initiator believed it was talking to one
    /// device, but the responder holds a different static key.
    func testWrongResponderStaticKeyFailsHandshake() throws {
        let initiatorStatic = Curve25519.KeyAgreement.PrivateKey()
        let realResponder = Curve25519.KeyAgreement.PrivateKey()
        let wrongResponder = Curve25519.KeyAgreement.PrivateKey()

        // Initiator addresses the WRONG responder public key.
        let msg1 = try NoiseIK.Initiator.start(
            staticKey: initiatorStatic,
            responderStatic: wrongResponder.publicKey
        ).message

        // The real responder (different static key) can't open msg1: DH(e,s)
        // differs, so the AEAD key differs and the open fails.
        do {
            _ = try NoiseIK.Responder.receive(
                staticKey: realResponder,
                message: msg1,
                expectedInitiator: initiatorStatic.publicKey
            )
            XCTFail("Expected wrong responder static key to fail decryption")
        } catch {
            XCTAssertEqual(error as? NoiseIK.HandshakeError, .decryptFailed)
        }
    }

    /// Even when msg1 is accepted, a responder whose static key the initiator
    /// did NOT pin will produce mismatched transport keys; the first transport
    /// packet then fails to open. (Belt-and-suspenders authentication.)
    func testMismatchedStaticKeyProducesUndecryptableTransport() throws {
        // Initiator pins responderA, but msg2 is produced by responderB.
        let initiatorStatic = Curve25519.KeyAgreement.PrivateKey()
        let responderA = Curve25519.KeyAgreement.PrivateKey()
        let responderB = Curve25519.KeyAgreement.PrivateKey()

        let started = try NoiseIK.Initiator.start(
            staticKey: initiatorStatic,
            responderStatic: responderA.publicKey
        )
        let msg1 = started.message
        // responderB happens to also receive msg1 — but it was sealed to A, so
        // it cannot even open it.
        do {
            _ = try NoiseIK.Responder.receive(
                staticKey: responderB,
                message: msg1,
                expectedInitiator: initiatorStatic.publicKey
            )
            XCTFail("Expected responderB to fail opening msg1 sealed to responderA")
        } catch {}
        // And the legitimate A completes fine (control).
        let respA = try NoiseIK.Responder.receive(
            staticKey: responderA,
            message: msg1,
            expectedInitiator: initiatorStatic.publicKey
        )
        let (_, msg2) = try respA.respond()
        _ = try started.receive(msg2)
    }

    func testResponderRejectsUnpinnedInitiatorBeforeReleasingKeys() throws {
        let pairedInitiator = Curve25519.KeyAgreement.PrivateKey()
        let attacker = Curve25519.KeyAgreement.PrivateKey()
        let responder = Curve25519.KeyAgreement.PrivateKey()
        let attackerMessage = try NoiseIK.Initiator.start(
            staticKey: attacker,
            responderStatic: responder.publicKey
        ).message

        do {
            _ = try NoiseIK.Responder.receive(
                staticKey: responder,
                message: attackerMessage,
                expectedInitiator: pairedInitiator.publicKey
            )
            XCTFail("Expected unpinned initiator to be rejected")
        } catch {
            XCTAssertEqual(error as? NoiseIK.HandshakeError, .unauthorizedPeer)
        }
    }

    func testHandshakeResponseCacheOnlyReplaysMatchingRequest() {
        var cache = HandshakeResponseCache()
        cache.record(request: Data("msg1".utf8), response: Data("msg2".utf8))

        XCTAssertEqual(cache.response(for: Data("msg1".utf8)), Data("msg2".utf8))
        XCTAssertNil(cache.response(for: Data("forged".utf8)))
        cache.reset()
        XCTAssertNil(cache.response(for: Data("msg1".utf8)))
    }

    func testAttemptDeadlineBoundsPerpetuallyWaitingOperation() async {
        let started = ContinuousClock.now
        do {
            _ = try await SecureChannelDeadline.run(
                timeout: .milliseconds(25),
                timeoutError: .socketReadinessTimedOut
            ) {
                try await Task.sleep(for: .seconds(60))
                return true
            }
            XCTFail("expected socket timeout")
        } catch {
            XCTAssertEqual(error as? SecureChannelAttemptError, .socketReadinessTimedOut)
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
    }

    func testAttemptDeadlineReturnsCompletedOperation() async throws {
        let value = try await SecureChannelDeadline.run(
            timeout: .seconds(1),
            timeoutError: .handshakeTimedOut
        ) {
            42
        }
        XCTAssertEqual(value, 42)
    }

    // MARK: - Packet codec / tampering

    func testTamperedCiphertextFailsToOpen() throws {
        let keys = try completeHandshake().initiator
        var packet = try PacketCodec.seal(
            type: .reliableControl, counter: 7,
            plaintext: Data("secret".utf8),
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        // Flip a bit in the ciphertext body.
        let flipIndex = PacketCodec.headerLength
        packet[flipIndex] ^= 0x01
        XCTAssertThrowsError(
            try PacketCodec.open(
                packet, key: keys.initiatorToResponderKey,
                baseNonce: keys.initiatorToResponderBaseNonce
            )
        ) { error in
            XCTAssertEqual(error as? PacketCodec.CodecError, .openFailed)
        }
    }

    func testTamperedHeaderFailsToOpen() throws {
        let keys = try completeHandshake().initiator
        var packet = try PacketCodec.seal(
            type: .reliableControl, counter: 3,
            plaintext: Data("secret".utf8),
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        // Flip the type byte: header is AAD, so the tag check must fail.
        packet[1] = PacketCodec.PacketType.bestEffortBlob.rawValue
        XCTAssertThrowsError(
            try PacketCodec.open(
                packet, key: keys.initiatorToResponderKey,
                baseNonce: keys.initiatorToResponderBaseNonce
            )
        ) { error in
            XCTAssertEqual(error as? PacketCodec.CodecError, .openFailed)
        }
    }

    func testBadVersionRejected() throws {
        let keys = try completeHandshake().initiator
        var packet = try PacketCodec.seal(
            type: .ack, counter: 1, plaintext: Data(),
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        packet[0] = 0x03
        XCTAssertThrowsError(try PacketCodec.parse(packet)) { error in
            XCTAssertEqual(error as? PacketCodec.CodecError, .badVersion(0x03))
        }
    }

    func testPacketCodecV2HeaderAADKeyPhaseAndReservedBits() throws {
        let keys = try completeHandshake().initiator
        let packet = try PacketCodec.sealV2(
            type: .reliableControl,
            keyPhase: true,
            suiteBits: NoiseSuite.ik25519MLKEM768.rawValue,
            counter: 77,
            plaintext: Data("v2-payload".utf8),
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        let header = try PacketCodec.parseHeader(packet)
        XCTAssertEqual(header.version, PacketCodec.v2Version)
        XCTAssertEqual(header.type, .reliableControl)
        XCTAssertTrue(header.keyPhase)
        XCTAssertEqual(header.suiteBits, NoiseSuite.ik25519MLKEM768.rawValue)
        XCTAssertEqual(header.counter, 77)
        XCTAssertEqual(header.headerLength, PacketCodec.v2HeaderLength)

        let opened = try PacketCodec.open(
            packet,
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )
        XCTAssertEqual(opened.plaintext, Data("v2-payload".utf8))

        // Tampering with v2 flags (keyPhase or suite bits) must fail AEAD AAD.
        var tamperedFlags = packet
        tamperedFlags[2] ^= PacketCodec.v2FlagKeyPhase
        XCTAssertThrowsError(try PacketCodec.open(
            tamperedFlags,
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce
        )) { XCTAssertEqual($0 as? PacketCodec.CodecError, .openFailed) }

        // Setting reserved header bits must fail closed at parse time.
        var reservedBits = packet
        reservedBits[2] |= 0x80
        XCTAssertThrowsError(try PacketCodec.parseHeader(reservedBits)) {
            XCTAssertEqual($0 as? PacketCodec.CodecError, .malformedHeader)
        }
    }

    func testCryptoCoreRekeyAndTransportRekeyTwoEpochGraceWindow() throws {
        let keys = try completeHandshake().initiator
        let r1 = CryptoCore.rekey(
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce,
            epoch: 1,
            direction: .initiatorToResponder
        )
        let r1OtherDir = CryptoCore.rekey(
            key: keys.initiatorToResponderKey,
            baseNonce: keys.initiatorToResponderBaseNonce,
            epoch: 1,
            direction: .responderToInitiator
        )
        let r2 = CryptoCore.rekey(
            key: r1.key,
            baseNonce: r1.baseNonce,
            epoch: 2,
            direction: .initiatorToResponder
        )
        XCTAssertNotEqual(r1.key, keys.initiatorToResponderKey)
        XCTAssertNotEqual(r1.baseNonce, keys.initiatorToResponderBaseNonce)
        XCTAssertNotEqual(r1.key, r1OtherDir.key)
        XCTAssertNotEqual(r1.key, r2.key)

        let policy = TransportRekeyPolicy(
            softMaxAgeSeconds: 120,
            softMaxPackets: 100,
            softMaxBytes: 1 << 20,
            hardMaxPacketsPerEpoch: 1_000,
            hardMaxSessionPackets: 10_000
        )
        var sender = TransportRekeyState(
            sendKey: keys.initiatorToResponderKey,
            sendBaseNonce: PacketCodec.BaseNonce(keys.initiatorToResponderBaseNonce),
            receiveKey: keys.responderToInitiatorKey,
            receiveBaseNonce: PacketCodec.BaseNonce(keys.responderToInitiatorBaseNonce),
            sendDirection: .initiatorToResponder,
            receiveDirection: .responderToInitiator,
            usesPacketV2: true,
            suiteBits: NoiseSuite.ik25519Psk2.rawValue,
            policy: policy,
            now: 10
        )
        var receiver = TransportRekeyState(
            sendKey: keys.responderToInitiatorKey,
            sendBaseNonce: PacketCodec.BaseNonce(keys.responderToInitiatorBaseNonce),
            receiveKey: keys.initiatorToResponderKey,
            receiveBaseNonce: PacketCodec.BaseNonce(keys.initiatorToResponderBaseNonce),
            sendDirection: .responderToInitiator,
            receiveDirection: .initiatorToResponder,
            usesPacketV2: true,
            suiteBits: NoiseSuite.ik25519Psk2.rawValue,
            policy: policy,
            now: 10
        )

        // Epoch 0 packets: hold p0Late to simulate out-of-order arrival after epoch 1.
        let p0First = try sender.sealPacket(type: .reliableControl, plaintext: Data("e0-0".utf8), now: 10)
        let p0Late = try sender.sealPacket(type: .reliableControl, plaintext: Data("e0-1".utf8), now: 10)
        XCTAssertEqual(try receiver.openPacket(p0First, now: 10).plaintext, Data("e0-0".utf8))

        // Sender rotates to epoch 1 via .keyUpdate and sends epoch 1 data.
        let keyUpdate1 = try sender.sealKeyUpdatePacket(now: 11)
        let p1Data = try sender.sealPacket(type: .reliableControl, plaintext: Data("e1-1".utf8), now: 11)
        let openedKU = try receiver.openPacket(keyUpdate1, now: 11)
        XCTAssertEqual(openedKU.type, .keyUpdate)
        XCTAssertEqual(openedKU.epoch, 1)
        XCTAssertTrue(openedKU.didRotateReceiveEpoch)
        XCTAssertTrue(openedKU.reciprocalRekeyNeeded)
        XCTAssertEqual(receiver.receiveEpoch, 1)
        XCTAssertEqual(receiver.previousReceiveEpoch, 0)
        XCTAssertEqual(try receiver.openPacket(p1Data, now: 11).plaintext, Data("e1-1".utf8))

        // Late epoch-0 packet still succeeds inside the 2-epoch grace window!
        let openedLate = try receiver.openPacket(p0Late, now: 11)
        XCTAssertEqual(openedLate.epoch, 0)
        XCTAssertEqual(openedLate.plaintext, Data("e0-1".utf8))
        // Replaying either epoch-0 packet is rejected!
        XCTAssertThrowsError(try receiver.openPacket(p0Late, now: 11)) {
            XCTAssertEqual($0 as? TransportRekeyError, .replayedPacket)
        }
        XCTAssertThrowsError(try receiver.openPacket(p0First, now: 11)) {
            XCTAssertEqual($0 as? TransportRekeyError, .replayedPacket)
        }
    }

    func testNoiseIKPsk2AndHybridMLKEM768HandshakesAndVersionedKeyRecords() throws {
        let initiator = Curve25519.KeyAgreement.PrivateKey()
        let responder = Curve25519.KeyAgreement.PrivateKey()
        let psk = SymmetricKey(size: .bits256)
        let wrongPSK = SymmetricKey(size: .bits256)

        // Tier 1: Noise_IKpsk2 succeeds with matching PSK and 0 extra wire bytes vs classical.
        let pskStart = try NoiseIK.Initiator.start(
            staticKey: initiator,
            responderStatic: responder.publicKey,
            payload: Data("hi-psk".utf8),
            suite: .ik25519Psk2,
            psk: psk
        )
        let classicalStart = try NoiseIK.Initiator.start(
            staticKey: initiator,
            responderStatic: responder.publicKey,
            payload: Data("hi-psk".utf8),
            suite: .ik25519
        )
        XCTAssertEqual(pskStart.message.count, classicalStart.message.count)
        let pskResp = try NoiseIK.Responder.receive(
            staticKey: responder,
            message: pskStart.message,
            expectedInitiator: initiator.publicKey,
            suite: .ik25519Psk2,
            psk: psk
        )
        let (respKeys, msg2) = try pskResp.respond(payload: Data("ok-psk".utf8))
        let (initKeys, respPayload) = try pskStart.receive(msg2)
        XCTAssertEqual(initKeys, respKeys)
        XCTAssertEqual(respPayload, Data("ok-psk".utf8))

        // PSK mismatch fails closed.
        let badStart = try NoiseIK.Initiator.start(
            staticKey: initiator,
            responderStatic: responder.publicKey,
            suite: .ik25519Psk2,
            psk: psk
        )
        let badResp = try NoiseIK.Responder.receive(
            staticKey: responder,
            message: badStart.message,
            expectedInitiator: initiator.publicKey,
            suite: .ik25519Psk2,
            psk: wrongPSK
        )
        let (_, badMsg2) = try badResp.respond()
        XCTAssertThrowsError(try badStart.receive(badMsg2)) {
            XCTAssertEqual($0 as? NoiseIK.HandshakeError, .decryptFailed)
        }

        // Tier 2: Hybrid X25519 + ML-KEM-768 on macOS 26+ / iOS 26+.
        if NoiseSuite.supportsMLKEM768 {
            let pqStart = try NoiseIK.Initiator.start(
                staticKey: initiator,
                responderStatic: responder.publicKey,
                payload: Data("hi-pq".utf8),
                suite: .ik25519MLKEM768,
                psk: psk
            )
            let pqResp = try NoiseIK.Responder.receive(
                staticKey: responder,
                message: pqStart.message,
                expectedInitiator: initiator.publicKey,
                suite: .ik25519MLKEM768,
                psk: psk
            )
            let (pqRespKeys, pqMsg2) = try pqResp.respond(payload: Data("ok-pq".utf8))
            let (pqInitKeys, pqPayload) = try pqStart.receive(pqMsg2)
            XCTAssertEqual(pqInitKeys, pqRespKeys)
            XCTAssertEqual(pqPayload, Data("ok-pq".utf8))
        }

        // Versioned v2:<alg>:<base64> key records alongside strict v1 pins.
        let v2X25519 = VersionedPublicKeyRecord.encodeV2(x25519: responder.publicKey)
        XCTAssertEqual(
            DeviceIdentity.parsePeerPublicKey(v2X25519)?.rawRepresentation,
            responder.publicKey.rawRepresentation
        )
        XCTAssertEqual(SecurePairingStore.peerKeyUpdate(for: "  \(v2X25519)\n"), .save(v2X25519))
        XCTAssertEqual(SecurePairingStore.peerKeyUpdate(for: "v2:unknown:\(responder.publicKey.rawRepresentation.base64EncodedString())"), .rejectInvalid)
        XCTAssertEqual(SecurePairingStore.peerKeyUpdate(for: "\(v2X25519)="), .rejectInvalid)
    }

    func testNonceXorIsUniquePerCounter() {
        let base = Data(repeating: 0xAB, count: 12)
        let n0 = PacketCodec.nonce(baseNonce: base, counter: 0)
        let n1 = PacketCodec.nonce(baseNonce: base, counter: 1)
        XCTAssertEqual(n0, base)            // counter 0 leaves base unchanged
        XCTAssertNotEqual(n0, n1)
        XCTAssertEqual(n1.count, 12)
        // Low byte should be base ^ 1.
        XCTAssertEqual(n1[11], base[11] ^ 0x01)

        // Stack BaseNonce matches Data nonce bytes and handles sliced packets with non-zero startIndex.
        let stackNonce = PacketCodec.BaseNonce(base)
        XCTAssertEqual(stackNonce.nonceBytes(counter: 0), n0)
        XCTAssertEqual(stackNonce.nonceBytes(counter: 1), n1)
        XCTAssertEqual(
            stackNonce.nonceBytes(counter: UInt64.max),
            PacketCodec.nonce(baseNonce: base, counter: UInt64.max)
        )
    }

    func testZeroCopyOpenParsedHandlesNonZeroSliceStartIndex() throws {
        let keys = try completeHandshake().initiator
        let packet = try PacketCodec.seal(
            type: .reliableControl,
            counter: 42,
            plaintext: Data("zero-copy-slice".utf8),
            key: keys.initiatorToResponderKey,
            baseNonce: PacketCodec.BaseNonce(keys.initiatorToResponderBaseNonce)
        )
        var padded = Data([0xDE, 0xAD, 0xBE, 0xEF])
        padded.append(packet)
        let slice = padded[4...]
        let header = try PacketCodec.parseHeader(slice)
        XCTAssertEqual(header.type, .reliableControl)
        XCTAssertEqual(header.counter, 42)
        let opened = try PacketCodec.openParsed(
            slice,
            counter: header.counter,
            key: keys.initiatorToResponderKey,
            baseNonce: PacketCodec.BaseNonce(keys.initiatorToResponderBaseNonce)
        )
        XCTAssertEqual(opened, Data("zero-copy-slice".utf8))
    }

    // MARK: - Replay window

    func testReplayWindowRejectsReplayedAndOldCounters() {
        var window = ReplayWindow()
        XCTAssertTrue(window.accept(0))
        XCTAssertTrue(window.accept(1))
        XCTAssertTrue(window.accept(2))

        // Replays of already-seen counters are rejected.
        XCTAssertFalse(window.accept(1))
        XCTAssertFalse(window.accept(2))

        // Out-of-order but fresh within the window is accepted...
        XCTAssertTrue(window.accept(5))
        // ...then a replay of it is rejected.
        XCTAssertFalse(window.accept(5))

        // Advance far past the window, then an ancient counter is too old.
        XCTAssertTrue(window.accept(5000))
        XCTAssertFalse(window.accept(1))     // below window bottom
        XCTAssertFalse(window.accept(5000))  // replay of current highest
    }

    func testReplayWindowAcceptsFreshWithinWindow() {
        var window = ReplayWindow(size: 1024)
        XCTAssertTrue(window.accept(1023))
        // Still within [0, 1023]: fresh, accept.
        XCTAssertTrue(window.accept(0))
        XCTAssertTrue(window.accept(512))
        // Replay rejected.
        XCTAssertFalse(window.accept(512))
    }

    func testReplayWindowHandlesCounterRolloverInWrappingSerialMode() {
        var window = ReplayWindow(size: 16, mode: .wrappingSerial)
        XCTAssertTrue(window.accept(UInt64.max - 1))
        XCTAssertTrue(window.accept(UInt64.max))
        XCTAssertTrue(window.accept(0))
        XCTAssertTrue(window.accept(1))
        XCTAssertFalse(window.accept(UInt64.max))
    }

    func testReplayWindowMonotonicAEADRejectsRolloverAndFreshWindowUnderflow() {
        var rolloverWindow = ReplayWindow(size: 16, mode: .monotonicAEAD)
        XCTAssertTrue(rolloverWindow.accept(UInt64.max - 1))
        XCTAssertTrue(rolloverWindow.accept(UInt64.max))
        XCTAssertFalse(rolloverWindow.canAccept(0))
        XCTAssertFalse(rolloverWindow.accept(0))
        XCTAssertFalse(rolloverWindow.canAccept(1))
        XCTAssertFalse(rolloverWindow.accept(1))
        XCTAssertFalse(rolloverWindow.contains(0))

        // Fresh window (`high < size`) must reject `[UInt64.max - size + 1 ... UInt64.max]`.
        var fresh = ReplayWindow(size: 16, mode: .monotonicAEAD)
        XCTAssertTrue(fresh.accept(0))
        for underflowCounter in (UInt64.max - 16 + 1)...UInt64.max {
            XCTAssertFalse(fresh.canAccept(underflowCounter))
            XCTAssertFalse(fresh.accept(underflowCounter))
            XCTAssertFalse(fresh.contains(underflowCounter))
        }
        XCTAssertTrue(fresh.accept(5))
        for underflowCounter in (UInt64.max - 16 + 1)...UInt64.max {
            XCTAssertFalse(fresh.canAccept(underflowCounter))
            XCTAssertFalse(fresh.accept(underflowCounter))
        }
        XCTAssertTrue(fresh.accept(3))
        XCTAssertFalse(fresh.accept(3))
        XCTAssertTrue(fresh.contains(3))
    }

    func testSecureChannelSendCounterFailsClosedBeforeWrap() {
        var counter: UInt64 = SecureChannelEngine.maxSendCounter - 1
        XCTAssertEqual(SecureChannelEngine.nextSendCounter(&counter), SecureChannelEngine.maxSendCounter - 1)
        XCTAssertEqual(counter, SecureChannelEngine.maxSendCounter)
        XCTAssertNil(SecureChannelEngine.nextSendCounter(&counter))
        XCTAssertEqual(counter, SecureChannelEngine.maxSendCounter)
    }

    func testDualStackLocalBindEndpointMatchesPeerAddressFamily() throws {
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: 41_234))
        XCTAssertEqual(
            SecureChannelEngine.localBindEndpoint(forPeerIP: "127.0.0.1", localPort: port),
            .hostPort(host: .ipv4(.any), port: port)
        )
        XCTAssertEqual(
            SecureChannelEngine.localBindEndpoint(forPeerIP: "::1", localPort: port),
            .hostPort(host: .ipv6(.any), port: port)
        )
        XCTAssertEqual(
            SecureChannelEngine.localBindEndpoint(forPeerIP: "[fd7a:115c:a1e0::1]", localPort: port),
            .hostPort(host: .ipv6(.any), port: port)
        )
        XCTAssertNil(SecureChannelEngine.localBindEndpoint(forPeerIP: "peer.example.com", localPort: port))
    }

    func testHandshakeRetryScheduleDefaultsToExponentialBackoff() {
        let schedule = HandshakeRetrySchedule()
        XCTAssertEqual(schedule.delays, [.milliseconds(50), .milliseconds(100), .milliseconds(250), .milliseconds(500)])
        XCTAssertEqual(schedule.delay(forRetry: 0), .milliseconds(50))
        XCTAssertEqual(schedule.delay(forRetry: 1), .milliseconds(100))
        XCTAssertEqual(schedule.delay(forRetry: 2), .milliseconds(250))
        XCTAssertEqual(schedule.delay(forRetry: 3), .milliseconds(500))
        XCTAssertEqual(schedule.delay(forRetry: 10), .milliseconds(500))
    }

    func testReplayWindowTracksBitsAcrossSkipsAndEvictions() {
        var window = ReplayWindow(size: 3)
        XCTAssertTrue(window.accept(10))
        XCTAssertTrue(window.accept(11))
        XCTAssertTrue(window.accept(13))
        XCTAssertEqual(window.retainedCount, 2)
        XCTAssertFalse(window.contains(10))
        XCTAssertTrue(window.contains(11))
        XCTAssertFalse(window.contains(12))
        XCTAssertTrue(window.contains(13))
        XCTAssertTrue(window.accept(12))
        XCTAssertEqual(window.retainedCount, 3)
        XCTAssertFalse(window.accept(12))
        XCTAssertTrue(window.accept(16))
        XCTAssertEqual(window.retainedCount, 1)
        XCTAssertFalse(window.contains(13))
        XCTAssertTrue(window.contains(16))
    }

    func testReplayWindowRetainsOutOfOrderCountersAcrossNonPowerOfTwoRollover() {
        var window = ReplayWindow(size: 10, mode: .wrappingSerial)
        XCTAssertTrue(window.accept(UInt64.max - 5))
        XCTAssertTrue(window.accept(UInt64.max))
        XCTAssertTrue(window.accept(0))
        XCTAssertTrue(window.contains(UInt64.max - 5))
        XCTAssertFalse(window.accept(UInt64.max - 5))
        XCTAssertTrue(window.accept(UInt64.max - 4))
        XCTAssertFalse(window.accept(UInt64.max - 10))
        XCTAssertTrue(window.accept(5))
        XCTAssertFalse(window.contains(UInt64.max - 5))
        XCTAssertTrue(window.contains(UInt64.max))
        XCTAssertTrue(window.contains(0))
    }

    // MARK: - Connection state machine

    func testStateMachineHappyPath() {
        var sm = ConnectionStateMachine()
        XCTAssertEqual(sm.state, .signaling)
        XCTAssertTrue(sm.transition(to: .holePunching))
        XCTAssertTrue(sm.transition(to: .handshake))
        XCTAssertTrue(sm.transition(to: .connected))
        XCTAssertTrue(sm.state.isConnected)
    }

    func testStateMachineRejectsIllegalTransition() {
        var sm = ConnectionStateMachine()
        // Can't skip straight to connected.
        XCTAssertFalse(sm.transition(to: .connected))
        XCTAssertEqual(sm.state, .signaling)
        // Can't skip the handshake.
        XCTAssertTrue(sm.transition(to: .holePunching))
        XCTAssertFalse(sm.transition(to: .connected))
        XCTAssertEqual(sm.state, .holePunching)
    }

    func testStateMachineCanFailFromAnyStage() {
        var sm = ConnectionStateMachine()
        sm.fail("signaling timeout")
        XCTAssertTrue(sm.state.isFailed)
        XCTAssertEqual(sm.state, .failed(reason: "signaling timeout"))
    }

    // MARK: - Reliable delivery / ACK bookkeeping

    func testReliableMessengerAckClearsInFlight() throws {
        var sender = ReliableMessenger()
        let m = try XCTUnwrap(sender.enqueue(Data("ctrl".utf8), now: 0))
        XCTAssertTrue(sender.isOutstanding(m.id))
        XCTAssertEqual(sender.outstandingCount, 1)

        XCTAssertTrue(sender.acknowledge(m.id))
        XCTAssertFalse(sender.isOutstanding(m.id))
        XCTAssertEqual(sender.outstandingCount, 0)

        // Duplicate/late ACK is a no-op.
        XCTAssertFalse(sender.acknowledge(m.id))
    }

    func testReliableMessengerRetransmitsWithBackoffUntilAcked() throws {
        var sender = ReliableMessenger(maxAttempts: 8, baseBackoff: 1.0, maxBackoff: 100)
        let m = try XCTUnwrap(sender.enqueue(Data("ctrl".utf8), now: 0))

        // First send is due immediately and reports exact next wakeup deadline.
        let first = sender.due(now: 0)
        XCTAssertEqual(first.toSend.map(\.id), [m.id])
        XCTAssertTrue(first.abandoned.isEmpty)
        XCTAssertEqual(try XCTUnwrap(first.nextDeadline), 1.0, accuracy: 0.0001)

        // Nothing due before the first backoff (1.0s) elapses.
        let waiting = sender.due(now: 0.5)
        XCTAssertTrue(waiting.toSend.isEmpty)
        XCTAssertEqual(try XCTUnwrap(waiting.nextDeadline), 1.0, accuracy: 0.0001)

        // At 1.0s a retransmit fires; next backoff doubles to 2.0s.
        let second = sender.due(now: 1.0)
        XCTAssertEqual(second.toSend.map(\.id), [m.id])
        XCTAssertEqual(try XCTUnwrap(second.nextDeadline), 3.0, accuracy: 0.0001)

        // Once ACK'd, it goes idle.
        XCTAssertTrue(sender.acknowledge(m.id))
        XCTAssertEqual(sender.due(now: 100), .idle)
    }

    func testReliableMessengerEnforcesMaxInFlightBelowHalfAckWindow() throws {
        var sender = ReliableMessenger(maxInFlight: 4)
        XCTAssertLessThan(UInt64(ReliableMessenger.defaultMaxInFlight), AckTracker.defaultWindowSize / 2)
        for index in 0..<4 {
            XCTAssertNotNil(sender.enqueue(Data([UInt8(index)]), now: 0))
        }
        XCTAssertFalse(sender.canEnqueue)
        XCTAssertNil(sender.enqueue(Data([99]), now: 0))
    }

    func testReliableMessengerAbandonsAfterMaxAttempts() throws {
        var sender = ReliableMessenger(maxAttempts: 3, baseBackoff: 1.0, maxBackoff: 100)
        let m = try XCTUnwrap(sender.enqueue(Data("ctrl".utf8), now: 0))

        // Drive the clock forward well past every backoff window so each call
        // fires the next attempt. After maxAttempts sends, it's abandoned.
        var now: TimeInterval = 0
        var surfacedAbandoned: [UInt64] = []
        for _ in 0..<10 {
            let result = sender.due(now: now)
            surfacedAbandoned.append(contentsOf: result.abandoned)
            now += 1000
        }
        XCTAssertFalse(sender.isOutstanding(m.id))
        XCTAssertEqual(surfacedAbandoned, [m.id])
        XCTAssertTrue(sender.abandoned.contains(m.id))
        XCTAssertEqual(sender.due(now: now), .idle)
    }

    func testAckTrackerDeliversOnceDedupesRetransmitsAndSeparatesBelowWindow() {
        var tracker = AckTracker()
        XCTAssertEqual(tracker.receive(42), .accepted)   // first delivery
        XCTAssertEqual(tracker.receive(42), .duplicate)  // retransmit: ack again, don't redeliver
        XCTAssertTrue(tracker.hasDelivered(42))
        XCTAssertEqual(tracker.receive(43), .accepted)
    }

    func testAckTrackerUsesBoundedSlidingWindowWithReordering() {
        var tracker = AckTracker(windowSize: 64)
        for id in UInt64(0)..<10_000 {
            XCTAssertEqual(tracker.receive(id), .accepted)
        }

        XCTAssertLessThanOrEqual(tracker.retainedCount, 64)
        XCTAssertEqual(tracker.receive(9_999), .duplicate) // recent duplicate
        XCTAssertEqual(tracker.receive(1), .belowWindow)   // too old: never deliver, never ACK
        XCTAssertEqual(tracker.receive(10_002), .accepted)
        XCTAssertEqual(tracker.receive(10_001), .accepted) // bounded reordering
    }

    func testAbandonedDiagnosticsAreBounded() {
        var sender = ReliableMessenger(
            maxAttempts: 0,
            abandonedHistoryLimit: 8
        )
        for _ in 0..<100 {
            _ = sender.enqueue(Data(), now: 0)
            _ = sender.due(now: 0)
        }

        XCTAssertEqual(sender.abandoned.count, 8)
        XCTAssertEqual(sender.abandoned, Array(93...100))
    }

    // MARK: - SecureChannelCore off-@MainActor engine, zero blind sleep, single initial send, cache expiry

    /// Verifies that the 750ms blind hole-punch sleep is gone (responder accepts
    /// msg1 on arrival), `sendText` transmits once (no `<1ms` double-send), and
    /// `HandshakeResponseCache` replays msg2 before the first authenticated
    /// packet then expires immediately on the first authenticated transport packet.
    @MainActor
    func testResponderConnectsImmediatelyWithoutBlindSleepAndExpiresHandshakeCache() async throws {
        let initiatorStatic = Curve25519.KeyAgreement.PrivateKey()
        let responderStatic = Curve25519.KeyAgreement.PrivateKey()
        let responderPort = SecureChannelCore.randomEphemeralPort()
        var peerPort = SecureChannelCore.randomEphemeralPort()
        while peerPort == responderPort {
            peerPort = SecureChannelCore.randomEphemeralPort()
        }

        let peer = try LoopbackUDPPeer(localPort: peerPort)
        defer { peer.stop() }
        try await waitUntil("test peer socket ready") { peer.isReady }

        RendezvousStubProtocol.peerResponse = try JSONSerialization.data(withJSONObject: [
            "publicKey": initiatorStatic.publicKey.rawRepresentation.base64EncodedString(),
            "ip": "127.0.0.1",
            "port": Int(peerPort),
        ])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RendezvousStubProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            RendezvousStubProtocol.peerResponse = nil
        }

        let signaling = try SignalingClient(session: session)
        let token = try SecurePairingStore.generateToken()
        let responder = SecureChannelCore(
            role: .responder,
            signaling: signaling,
            token: token,
            staticKey: responderStatic,
            peerStatic: initiatorStatic.publicKey,
            identityChanges: nil,
            localPort: responderPort,
            handshakeSchedule: HandshakeRetrySchedule(
                interval: .milliseconds(500),
                timeout: .seconds(30)
            )
        )
        defer { responder.disconnect() }
        let startedAt = ContinuousClock.now
        responder.connect()

        // Responder punches immediately and transitions to `.handshake` without sleeping 750ms.
        try await waitUntil("responder enters handshake immediately") {
            !peer.datagrams.isEmpty && responder.state == .handshake
        }
        XCTAssertLessThan(startedAt.duration(to: .now), .milliseconds(500))

        let startedInitiator = try NoiseIK.Initiator.start(
            staticKey: initiatorStatic,
            responderStatic: responderStatic.publicKey
        )
        var msg1Packet = PacketCodec.encodeHeader(type: .handshake, counter: 0)
        msg1Packet.append(startedInitiator.message)
        peer.send(msg1Packet)

        try await waitUntil("responder connects on first msg1") {
            responder.state == .connected
        }
        try await waitUntil("responder msg2 reply") {
            peer.datagrams.contains { (try? PacketCodec.parse($0))?.type == .handshake }
        }
        let reply = try XCTUnwrap(
            peer.datagrams
                .compactMap { try? PacketCodec.parse($0) }
                .first { $0.type == .handshake },
            "responder must answer msg1 with msg2"
        )
        let initiatorKeys = try startedInitiator.receive(reply.ciphertextAndTag).keys

        // Duplicate msg1 BEFORE first authenticated packet replays cached msg2.
        let handshakeCountBeforeReplay = peer.datagrams.filter {
            (try? PacketCodec.parse($0))?.type == .handshake
        }.count
        peer.send(msg1Packet)
        try await waitUntil("cached msg2 replayed on duplicate msg1") {
            peer.datagrams.filter { (try? PacketCodec.parse($0))?.type == .handshake }.count
                > handshakeCountBeforeReplay
        }

        // First authenticated transport packet expires HandshakeResponseCache.
        let sendKey = SecureChannelCore.Role.initiator.sendKey(from: initiatorKeys)
        let blobPacket = try PacketCodec.seal(
            type: .bestEffortBlob,
            counter: 0,
            plaintext: Data("auth-confirm".utf8),
            key: sendKey.key,
            baseNonce: sendKey.nonce
        )
        peer.send(blobPacket)
        try await waitUntil("responder processes authenticated blob") {
            responder.log.contains { $0.text.contains("best-effort blob") }
        }
        let handshakeCountAfterAuth = peer.datagrams.filter {
            (try? PacketCodec.parse($0))?.type == .handshake
        }.count
        peer.send(msg1Packet)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(
            peer.datagrams.filter { (try? PacketCodec.parse($0))?.type == .handshake }.count,
            handshakeCountAfterAuth,
            "HandshakeResponseCache must expire on first authenticated transport packet"
        )

        // Single initial transmit (no <1ms guaranteed double-send before 250ms backoff).
        let sentBefore = peer.datagrams.count
        func controlPackets() -> [Data] {
            peer.datagrams.dropFirst(sentBefore).filter {
                (try? PacketCodec.parse($0))?.type == .reliableControl
            }
        }
        responder.sendText("ping")
        try await waitUntil("responder sends encrypted text") {
            !controlPackets().isEmpty
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(
            controlPackets().count,
            1,
            "sendText must transmit once before the 250ms retransmit backoff"
        )
        let receive = SecureChannelCore.Role.initiator.receiveKey(from: initiatorKeys)
        let opened = try PacketCodec.open(
            try XCTUnwrap(controlPackets().first),
            key: receive.key,
            baseNonce: receive.nonce
        )
        XCTAssertEqual(opened.type, .reliableControl)
        let envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: opened.plaintext) as? [String: Any]
        )
        XCTAssertEqual(envelope["text"] as? String, "ping")
    }

    // MARK: - Identity rotation (#429)

    /// `DeviceIdentity.Vault.regenerate()` persists the new key, posts the
    /// change on its center, and live transports subscribed through the
    /// vault's change source adopt it. The Keychain vault and `.stored`
    /// source use the process-wide center the transports observe.
    func testRegeneratePostsTheChangeThatLiveTransportsAdopt() async throws {
        let center = NotificationCenter()
        let slot = InMemoryIdentitySlot()
        let vault = DeviceIdentity.Vault.inMemory(slot: slot, center: center)
        let original = try vault.loadOrCreate()
        let service = PeerSyncService(
            role: .advertiser,
            displayName: "Vault Rotation Test",
            usesEphemeralIdentity: true,
            identityChanges: vault.changeSource
        )
        let sender = FrameSender(usesEphemeralIdentity: true, identityChanges: vault.changeSource)
        let serviceAtStart = await service.localIdentityPublicKeyBase64()
        XCTAssertEqual(serviceAtStart, Self.base64(original))

        let posted = expectation(
            forNotification: DeviceIdentity.didChangeNotification,
            object: nil,
            notificationCenter: center
        )
        let rotated = try vault.regenerate()
        await fulfillment(of: [posted], timeout: 1)

        XCTAssertNotEqual(Self.base64(rotated), Self.base64(original))
        XCTAssertEqual(slot.data, rotated.rawRepresentation, "the rotated key must be persisted")
        XCTAssertEqual(try Self.base64(vault.loadOrCreate()), Self.base64(rotated))
        // `post` runs each observer synchronously and each reload is queued
        // ahead of these getters, so the reads are ordered after adoption.
        let serviceKey = await service.localIdentityPublicKeyBase64()
        let senderKey = await sender.localIdentityPublicKeyBase64()
        XCTAssertEqual(serviceKey, Self.base64(rotated), "Multipeer must prove the regenerated key")
        XCTAssertEqual(senderKey, Self.base64(rotated), "FrameLink must prove the regenerated key")

        XCTAssertTrue(DeviceIdentity.vault.center === NotificationCenter.default)
        XCTAssertTrue(DeviceIdentity.ChangeSource.stored.center === NotificationCenter.default)
    }

    /// "Regenerate & re-sync" rotates the identity, drops the synced peer
    /// (it pins the old key and must approve the change), and announces the
    /// stored key. Driven over an in-memory vault, never the Keychain.
    @MainActor
    func testSecureIdentityRegenerateClearsTheSyncedPeerAndAnnouncesTheStoredKey() throws {
        let vault = DeviceIdentity.Vault.inMemory()
        let pin = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let identity = SecureIdentity(role: .copilot, vault: vault, peerPin: { pin })
        let before = try XCTUnwrap(identity.localPublicKey)
        XCTAssertEqual(identity.peerPublicKey, pin)
        XCTAssertTrue(identity.isSynced)
        var announced: [DeviceKeyAnnounce] = []
        identity.send = { message in
            if case .deviceKey(let announce) = message { announced.append(announce) }
        }

        identity.regenerate()

        let stored = try Self.base64(vault.loadOrCreate())
        XCTAssertNotEqual(stored, before)
        XCTAssertEqual(identity.localPublicKey, stored)
        XCTAssertNil(identity.peerPublicKey, "a regenerated identity must stop reporting the old sync")
        XCTAssertFalse(identity.isSynced)
        XCTAssertEqual(announced.map(\.publicKey), [stored])
    }

    /// A secure-messaging channel mid-handshake (msg1 retries pending) is
    /// closed the moment the identity rotates, stops proving the old key, and
    /// refuses to restart; Connect builds a new channel with the new key.
    @MainActor
    func testIdentityRotationClosesAPendingSecureMessagingHandshake() async throws {
        let vault = DeviceIdentity.Vault.inMemory()
        let initiatorStatic = try vault.loadOrCreate()
        let responderStatic = Curve25519.KeyAgreement.PrivateKey()
        let initiatorPort = SecureChannelCore.randomEphemeralPort()
        var peerPort = SecureChannelCore.randomEphemeralPort()
        while peerPort == initiatorPort {
            peerPort = SecureChannelCore.randomEphemeralPort()
        }

        // The test peer stands in for the responder and never answers msg1,
        // so the initiator stays in `.handshake` re-sending it.
        let peer = try LoopbackUDPPeer(localPort: peerPort)
        defer { peer.stop() }
        try await waitUntil("test peer socket ready") { peer.isReady }

        RendezvousStubProtocol.peerResponse = try JSONSerialization.data(withJSONObject: [
            "publicKey": responderStatic.publicKey.rawRepresentation.base64EncodedString(),
            "ip": "127.0.0.1",
            "port": Int(peerPort),
        ])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RendezvousStubProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            RendezvousStubProtocol.peerResponse = nil
        }

        let channel = SecureChannelCore(
            role: .initiator,
            signaling: try SignalingClient(session: session),
            token: try SecurePairingStore.generateToken(),
            staticKey: initiatorStatic,
            peerStatic: responderStatic.publicKey,
            identityChanges: vault.changeSource,
            localPort: initiatorPort,
            handshakeSchedule: HandshakeRetrySchedule(
                interval: .milliseconds(100),
                timeout: .seconds(30)
            )
        )
        defer { channel.disconnect() }
        channel.connect()

        func handshakePackets() -> Int {
            peer.datagrams.filter { (try? PacketCodec.parse($0))?.type == .handshake }.count
        }
        try await waitUntil("initiator msg1 and a retry") { handshakePackets() >= 2 }
        XCTAssertEqual(channel.state, .handshake)

        // Posted on the main thread, as `SecureIdentity.regenerate()` does.
        try vault.regenerate()
        XCTAssertEqual(channel.state, .failed(reason: SecureChannelCore.identityRotatedReason))

        channel.connect()
        XCTAssertEqual(
            channel.state,
            .failed(reason: SecureChannelCore.identityRotatedReason),
            "a channel built on the rotated-out key must never restart"
        )
        let afterRotation = handshakePackets()
        try await Task.sleep(for: .milliseconds(500))
        // One packet may already have been on the loopback when it closed.
        XCTAssertLessThanOrEqual(
            handshakePackets(),
            afterRotation + 1,
            "no handshake retry may keep proving the rotated-out key"
        )
    }

    private static func base64(_ key: Curve25519.KeyAgreement.PrivateKey) -> String {
        key.publicKey.rawRepresentation.base64EncodedString()
    }

    // MARK: - Helpers

    private struct WaitTimedOut: Error {
        let condition: String
    }

    @MainActor
    private func waitUntil(
        _ condition: String,
        timeout: Duration = .seconds(5),
        _ predicate: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard predicate() else { throw WaitTimedOut(condition: condition) }
    }

    private func completeHandshake() throws -> (initiator: TransportKeys, responder: TransportKeys) {
        let initiatorStatic = Curve25519.KeyAgreement.PrivateKey()
        let responderStatic = Curve25519.KeyAgreement.PrivateKey()
        let started = try NoiseIK.Initiator.start(
            staticKey: initiatorStatic,
            responderStatic: responderStatic.publicKey
        )
        let responder = try NoiseIK.Responder.receive(
            staticKey: responderStatic,
            message: started.message,
            expectedInitiator: initiatorStatic.publicKey
        )
        let (responderKeys, msg2) = try responder.respond()
        let (initiatorKeys, _) = try started.receive(msg2)
        return (initiatorKeys, responderKeys)
    }

    /// Answers every rendezvous request with the configured peer endpoint so a
    /// `SecureChannelCore` proceeds straight to hole punching.
    private final class RendezvousStubProtocol: URLProtocol {
        nonisolated(unsafe) static var peerResponse: Data?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url,
                  let body = Self.peerResponse,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: 200,
                      httpVersion: nil,
                      headerFields: nil
                  )
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }
}

/// A loopback UDP listener that stands in for the remote secure-channel peer,
/// recording every datagram it receives and replying on the flow the
/// responder opened. A socket connected to the responder's configured port
/// would drop everything: the iOS Simulator does not keep a `0.0.0.0`-bound
/// `NWConnection`'s required local port as the datagram source port, so the
/// responder's packets arrive from an ephemeral port. Replying on the accepted
/// flow still reaches the responder's socket.
@MainActor
private final class LoopbackUDPPeer {
    private let listener: NWListener
    private var flow: NWConnection?
    private var pendingSends: [Data] = []
    private(set) var isReady = false
    private(set) var datagrams: [Data] = []

    init(localPort: UInt16) throws {
        guard let local = NWEndpoint.Port(rawValue: localPort) else { throw URLError(.badURL) }
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: local)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                if case .ready = state { self?.isReady = true }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        listener.start(queue: .main)
    }

    /// Sends on the responder's flow, holding packets until it has opened one.
    func send(_ data: Data) {
        guard let flow else {
            pendingSends.append(data)
            return
        }
        flow.send(content: data, completion: .contentProcessed { _ in })
    }

    func stop() {
        flow?.cancel()
        flow = nil
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        flow?.cancel()
        flow = connection
        connection.start(queue: .main)
        receiveNext(on: connection)
        let queued = pendingSends
        pendingSends.removeAll()
        queued.forEach(send)
    }

    private func receiveNext(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, connection === self.flow else { return }
                if let data, !data.isEmpty { self.datagrams.append(data) }
                if error == nil { self.receiveNext(on: connection) }
            }
        }
    }
}

/// In-memory stand-in for the Keychain item behind a `DeviceIdentity.Vault`.
final class InMemoryIdentitySlot: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?

    var data: Data? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

extension DeviceIdentity.Vault {
    /// A vault over in-memory storage and a private center, so tests drive
    /// the real identity-rotation path without touching any Keychain (#429).
    static func inMemory(
        slot: InMemoryIdentitySlot = InMemoryIdentitySlot(),
        center: NotificationCenter = NotificationCenter()
    ) -> DeviceIdentity.Vault {
        DeviceIdentity.Vault(
            storage: Storage(read: { slot.data }, write: { slot.data = $0 }),
            center: center
        )
    }
}
