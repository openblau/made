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
        let initiatorState = started.takeState()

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
        let (initiatorKeys, responderPayload) = try initiatorState.receive(msg2)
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
        let started = try NoiseIK.Initiator.start(
            staticKey: initiatorStatic,
            responderStatic: wrongResponder.publicKey
        )
        let msg1 = started.message

        // The real responder (different static key) can't open msg1: DH(e,s)
        // differs, so the AEAD key differs and the open fails.
        XCTAssertThrowsError(
            _ = try NoiseIK.Responder.receive(
                staticKey: realResponder,
                message: msg1,
                expectedInitiator: initiatorStatic.publicKey
            )
        ) { error in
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
        let initiatorState = started.takeState()
        // responderB happens to also receive msg1 — but it was sealed to A, so
        // it cannot even open it.
        XCTAssertThrowsError(
            _ = try NoiseIK.Responder.receive(
                staticKey: responderB,
                message: msg1,
                expectedInitiator: initiatorStatic.publicKey
            )
        )
        // And the legitimate A completes fine (control).
        let respA = try NoiseIK.Responder.receive(
            staticKey: responderA,
            message: msg1,
            expectedInitiator: initiatorStatic.publicKey
        )
        let (_, msg2) = try respA.respond()
        _ = try initiatorState.receive(msg2)
    }

    func testResponderRejectsUnpinnedInitiatorBeforeReleasingKeys() throws {
        let pairedInitiator = Curve25519.KeyAgreement.PrivateKey()
        let attacker = Curve25519.KeyAgreement.PrivateKey()
        let responder = Curve25519.KeyAgreement.PrivateKey()
        let started = try NoiseIK.Initiator.start(
            staticKey: attacker,
            responderStatic: responder.publicKey
        )
        let attackerMessage = started.message

        XCTAssertThrowsError(
            _ = try NoiseIK.Responder.receive(
                staticKey: responder,
                message: attackerMessage,
                expectedInitiator: pairedInitiator.publicKey
            )
        ) { error in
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
        packet[0] = 0x02
        XCTAssertThrowsError(try PacketCodec.parse(packet)) { error in
            XCTAssertEqual(error as? PacketCodec.CodecError, .badVersion(0x02))
        }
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
    }

    func testSealPartsMatchesSealByteForByteForV1AndPhaseHeaderV2() throws {
        let keys = try completeHandshake().initiator
        let sizes = [0, 1, 64, 4_096, 65_536]
        let types: [PacketCodec.PacketType] = [.handshake, .reliableControl, .ack, .bestEffortBlob]

        for (index, size) in sizes.enumerated() {
            let plaintext = Data((0..<size).map { UInt8(($0 &+ index &* 31) & 0xFF) })
            let type = types[index % types.count]
            let counter = UInt64(index) + 42

            let sealed = try PacketCodec.seal(
                type: type,
                counter: counter,
                plaintext: plaintext,
                key: keys.initiatorToResponderKey,
                baseNonce: keys.initiatorToResponderBaseNonce
            )
            let parts = try PacketCodec.sealParts(
                type: type,
                counter: counter,
                plaintext: plaintext,
                key: keys.initiatorToResponderKey,
                baseNonce: keys.initiatorToResponderBaseNonce
            )
            XCTAssertEqual(parts.header.count, PacketCodec.headerLength)
            XCTAssertEqual(parts.ciphertext.count, plaintext.count)
            XCTAssertEqual(parts.tag.count, PacketCodec.tagLength)

            var reassembled = Data()
            reassembled.append(parts.header)
            reassembled.append(parts.ciphertext)
            reassembled.append(parts.tag)
            XCTAssertEqual(reassembled, sealed)

            let opened = try PacketCodec.open(
                reassembled,
                key: keys.initiatorToResponderKey,
                baseNonce: keys.initiatorToResponderBaseNonce
            )
            XCTAssertEqual(opened.type, type)
            XCTAssertEqual(opened.counter, counter)
            XCTAssertEqual(opened.plaintext, plaintext)
        }

        // PhaseHeader v2 (rekey.v1) parity across phases 0/1 and update flags false/true.
        for phase: UInt8 in [0, 1] {
            for update in [false, true] {
                let counter = UInt64(phase) * 100 + (update ? 7 : 3)
                let plaintext = Data(repeating: 0x5A, count: 16_384)
                let header = PacketCodec.PhaseHeader(phase: phase, update: update, counter: counter)
                let sealed = try PacketCodec.seal(
                    type: .reliableControl,
                    counter: counter,
                    plaintext: plaintext,
                    key: keys.responderToInitiatorKey,
                    baseNonce: keys.responderToInitiatorBaseNonce,
                    phaseHeader: header
                )
                let parts = try PacketCodec.sealParts(
                    type: .reliableControl,
                    counter: counter,
                    plaintext: plaintext,
                    key: keys.responderToInitiatorKey,
                    baseNonce: keys.responderToInitiatorBaseNonce,
                    phaseHeader: header
                )
                var reassembled = Data()
                reassembled.append(parts.header)
                reassembled.append(parts.ciphertext)
                reassembled.append(parts.tag)
                XCTAssertEqual(reassembled, sealed)

                let parsed = try PacketCodec.PhaseHeader.parse(reassembled)
                XCTAssertEqual(parsed.phase, phase)
                XCTAssertEqual(parsed.update, update)
                XCTAssertEqual(parsed.counter, counter)
                let opened = try PacketCodec.openParsed(
                    reassembled,
                    counter: parsed.counter,
                    key: keys.responderToInitiatorKey,
                    baseNonce: keys.responderToInitiatorBaseNonce
                )
                XCTAssertEqual(opened, plaintext)
            }
        }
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

    func testMonotonicWindowRejectsUnderflowAndRollover() {
        var window = ReplayWindow(size: 16)
        XCTAssertFalse(window.canAccept(UInt64.max - 15))
        XCTAssertFalse(window.accept(UInt64.max))
        XCTAssertTrue(window.accept(UInt64.max - 16))
        XCTAssertTrue(window.accept(UInt64.max))
        XCTAssertFalse(window.canAccept(0))
        XCTAssertFalse(window.accept(0))
    }

    func testReplayWindowHandlesCounterRollover() {
        var window = ReplayWindow(size: 16, mode: .wrappingSerial)
        XCTAssertTrue(window.accept(UInt64.max - 1))
        XCTAssertTrue(window.accept(UInt64.max))
        XCTAssertTrue(window.accept(0))
        XCTAssertTrue(window.accept(1))
        XCTAssertFalse(window.accept(UInt64.max))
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

    func testReliableMessengerAckClearsInFlight() {
        var sender = ReliableMessenger()
        let m = sender.enqueue(Data("ctrl".utf8), now: 0)
        XCTAssertTrue(sender.isOutstanding(m.id))
        XCTAssertEqual(sender.outstandingCount, 1)

        XCTAssertTrue(sender.acknowledge(m.id))
        XCTAssertFalse(sender.isOutstanding(m.id))
        XCTAssertEqual(sender.outstandingCount, 0)

        // Duplicate/late ACK is a no-op.
        XCTAssertFalse(sender.acknowledge(m.id))
    }

    func testReliableMessengerRetransmitsWithBackoffUntilAcked() {
        var sender = ReliableMessenger(maxAttempts: 8, baseBackoff: 1.0, maxBackoff: 100)
        let m = sender.enqueue(Data("ctrl".utf8), now: 0)

        // First send is due immediately.
        guard case .send(let first) = sender.due(now: 0) else {
            return XCTFail("expected initial send")
        }
        XCTAssertEqual(first.map(\.id), [m.id])

        // Nothing due before the first backoff (1.0s) elapses.
        guard case .waitUntil(let t) = sender.due(now: 0.5) else {
            return XCTFail("expected waitUntil")
        }
        XCTAssertEqual(t, 1.0, accuracy: 0.0001)

        // At 1.0s a retransmit fires; next backoff doubles to 2.0s.
        guard case .send(let second) = sender.due(now: 1.0) else {
            return XCTFail("expected retransmit")
        }
        XCTAssertEqual(second.map(\.id), [m.id])
        guard case .waitUntil(let t2) = sender.due(now: 1.5) else {
            return XCTFail("expected waitUntil after retransmit")
        }
        XCTAssertEqual(t2, 3.0, accuracy: 0.0001)  // 1.0 + 2.0

        // Once ACK'd, it goes idle.
        XCTAssertTrue(sender.acknowledge(m.id))
        XCTAssertEqual(sender.due(now: 100), .idle)
    }

    func testNewReliableMessagePreservesEarlierRetryDeadline() {
        var sender = ReliableMessenger(baseBackoff: 1)
        let first = sender.enqueue(Data([1]), now: 0)
        let initial = sender.drainDue(now: 0)
        XCTAssertEqual(initial.toSend, [first])
        XCTAssertEqual(initial.nextDeadline, 1)
        let second = sender.enqueue(Data([2]), now: 0.5)
        let next = sender.drainDue(now: 0.5)
        XCTAssertEqual(next.toSend, [second])
        XCTAssertEqual(next.nextDeadline, 1)
        sender.acknowledge(first.id)
        XCTAssertEqual(sender.drainDue(now: 1).nextDeadline, 1.5)
    }

    func testReliableMessengerAbandonsAfterMaxAttempts() {
        var sender = ReliableMessenger(maxAttempts: 3, baseBackoff: 1.0, maxBackoff: 100)
        let m = sender.enqueue(Data("ctrl".utf8), now: 0)

        // Drive the clock forward well past every backoff window so each call
        // fires the next attempt. After maxAttempts sends, it's abandoned.
        var now: TimeInterval = 0
        for _ in 0..<10 {
            _ = sender.due(now: now)
            now += 1000
        }
        XCTAssertFalse(sender.isOutstanding(m.id))
        XCTAssertTrue(sender.abandoned.contains(m.id))
        XCTAssertEqual(sender.due(now: now), .idle)
    }

    func testAckTrackerDeliversOnceDedupesRetransmits() {
        var tracker = AckTracker()
        XCTAssertTrue(tracker.receive(42))   // first delivery
        XCTAssertFalse(tracker.receive(42))  // retransmit: ack again, don't redeliver
        XCTAssertTrue(tracker.hasDelivered(42))
        XCTAssertTrue(tracker.receive(43))
    }

    func testAckTrackerUsesBoundedSlidingWindowWithReordering() {
        var tracker = AckTracker(windowSize: 64)
        for id in UInt64(0)..<10_000 {
            XCTAssertTrue(tracker.receive(id))
        }

        XCTAssertLessThanOrEqual(tracker.retainedCount, 64)
        XCTAssertFalse(tracker.receive(9_999)) // recent duplicate
        XCTAssertFalse(tracker.receive(1)) // too old to re-deliver
        XCTAssertTrue(tracker.receive(10_002))
        XCTAssertTrue(tracker.receive(10_001)) // bounded reordering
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

    // MARK: - SecureChannelCore handshake state (#427)

    /// An initiator msg1 retry can land inside the responder's hole-punch
    /// window because the receive loop is already running. Before #427 the
    /// responder installed transport keys there, the `.holePunching ->
    /// .connected` edge was silently dropped, and the responder stayed in
    /// `.handshake` forever: later retries only re-sent msg2 and `sendText`
    /// refused to send. Keys are now installed only in `.handshake`, so the
    /// early msg1 is ignored and the next retry completes the channel.
    @MainActor
    func testResponderAcceptsFirstHandshakeAfterSocketReadiness() async throws {
        let initiatorStatic = Curve25519.KeyAgreement.PrivateKey()
        let responderStatic = Curve25519.KeyAgreement.PrivateKey()
        let responderPort = SecureChannelCore.randomEphemeralPort()
        var peerPort = SecureChannelCore.randomEphemeralPort()
        while peerPort == responderPort {
            peerPort = SecureChannelCore.randomEphemeralPort()
        }

        // The test plays the initiator over a real loopback UDP socket so it
        // controls exactly when msg1 reaches the responder.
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
        responder.connect()

        try await waitUntil("responder hole-punch byte") { !peer.datagrams.isEmpty }
        XCTAssertEqual(responder.state, .handshake)

        let started = try NoiseIK.Initiator.start(
            staticKey: initiatorStatic,
            responderStatic: responderStatic.publicKey
        )
        let msg1 = started.message
        let initiator = started.takeState()
        var msg1Packet = PacketCodec.encodeHeader(type: .handshake, counter: 0)
        msg1Packet.append(msg1)
        peer.send(msg1Packet)

        try await waitUntil("responder connects on the first msg1") {
            responder.state == .connected
        }

        // The responder hands msg2 to the socket and then transitions to
        // .connected in the same main-actor task, but the test peer records
        // the datagram only after loopback delivery and a main-queue hop, so
        // wait for msg2 itself rather than reading it straight after connect.
        try await waitUntil("responder msg2 reply") {
            peer.datagrams.contains { (try? PacketCodec.parse($0))?.type == .handshake }
        }
        let reply = try XCTUnwrap(
            peer.datagrams
                .compactMap { try? PacketCodec.parse($0) }
                .first { $0.type == .handshake },
            "responder must answer the first msg1 with msg2"
        )
        let initiatorKeys = try initiator.receive(reply.ciphertextAndTag).keys

        // The responder is genuinely usable: it sends traffic the initiator's
        // keys can open, instead of refusing with "Not connected".
        // Look up the ping by type rather than by index: a late duplicate
        // msg2 from the cached re-send path may land after `sentBefore`.
        let sentBefore = peer.datagrams.count
        func firstControlPacket() -> Data? {
            peer.datagrams.dropFirst(sentBefore).first {
                (try? PacketCodec.parse($0))?.type == .reliableControl
            }
        }
        responder.sendText("ping")
        try await waitUntil("responder sends encrypted text") {
            firstControlPacket() != nil
        }
        let receive = SecureChannelCore.Role.initiator.receiveKey(from: initiatorKeys)
        let opened = try PacketCodec.open(
            try XCTUnwrap(firstControlPacket()),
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
        let msg1 = started.message
        let initiatorState = started.takeState()
        let responder = try NoiseIK.Responder.receive(
            staticKey: responderStatic,
            message: msg1,
            expectedInitiator: initiatorStatic.publicKey
        )
        let (responderKeys, msg2) = try responder.respond()
        let (initiatorKeys, _) = try initiatorState.receive(msg2)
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
