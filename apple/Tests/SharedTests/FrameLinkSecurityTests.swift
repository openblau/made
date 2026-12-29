import CryptoKit
import Foundation
import Network
import XCTest

@testable import Walkie

final class FrameLinkSecurityTests: XCTestCase {
    func testFirstPairingRequiresApprovalThenEncryptsBothDirections() throws {
        let pilotKey = Curve25519.KeyAgreement.PrivateKey()
        let plotterKey = Curve25519.KeyAgreement.PrivateKey()
        var pilot = FrameLinkSecureSession(localKey: pilotKey)
        var plotter = FrameLinkSecureSession(localKey: plotterKey)

        let pilotHello = try XCTUnwrap(pilot.begin(random: { Data(repeating: 1, count: $0) }))
        let plotterHello = try XCTUnwrap(plotter.begin(random: { Data(repeating: 2, count: $0) }))
        let plotterRequest = try pairingRequest(pilot.receive(plotterHello, displayName: "Copilot"))
        let pilotRequest = try pairingRequest(plotter.receive(pilotHello, displayName: "Pilot"))
        // `localPublicKeyBase64` reports the key the hello actually carries.
        XCTAssertEqual(pilotRequest.publicKey, pilot.localPublicKeyBase64)
        XCTAssertEqual(plotterRequest.publicKey, plotter.localPublicKeyBase64)
        XCTAssertFalse(pilot.isAuthenticated)
        XCTAssertFalse(plotter.isAuthenticated)

        let pilotApproval = try XCTUnwrap(pilot.approvePending(publicKey: plotterRequest.publicKey))
        let plotterApproval = try XCTUnwrap(plotter.approvePending(publicKey: pilotRequest.publicKey))
        XCTAssertEqual(pilot.receive(plotterApproval.proof), .authenticated)
        XCTAssertEqual(plotter.receive(pilotApproval.proof), .authenticated)

        let frame = FrameProtocol.encode(.sample(.init(
            frameID: 1,
            isKeyFrame: true,
            data: Data([1, 2, 3, 4])
        )))
        let annotation = FrameProtocol.encode(.annotation(seq: 1, message: .clear))
        let sealedFrame = try XCTUnwrap(pilot.seal(frame))
        let sealedAnnotation = try XCTUnwrap(plotter.seal(annotation))
        XCTAssertEqual(plotter.receive(sealedFrame), .plaintext(frame))
        XCTAssertEqual(pilot.receive(sealedAnnotation), .plaintext(annotation))
    }

    func testWrongKeyRequiresKeyChangeApprovalAndCannotSendPlaintext() throws {
        let pilotKey = Curve25519.KeyAgreement.PrivateKey()
        let trustedCopilot = Curve25519.KeyAgreement.PrivateKey()
        let rogue = Curve25519.KeyAgreement.PrivateKey()
        var pilot = FrameLinkSecureSession(
            localKey: pilotKey,
            trustedPeerPublicKey: trustedCopilot.publicKey.rawRepresentation.base64EncodedString()
        )
        var rogueSession = FrameLinkSecureSession(localKey: rogue)
        _ = try XCTUnwrap(pilot.begin(random: { Data(repeating: 3, count: $0) }))
        let rogueHello = try XCTUnwrap(rogueSession.begin(random: { Data(repeating: 4, count: $0) }))

        let request = try pairingRequest(pilot.receive(rogueHello, displayName: "Rogue"))
        XCTAssertTrue(request.isKeyChange)
        XCTAssertFalse(pilot.isAuthenticated)
        XCTAssertNil(pilot.receive(FrameProtocol.encode(.keyframeRequest)))
        pilot.rejectPending()
        XCTAssertNil(pilot.approvePending(publicKey: request.publicKey))
    }

    func testTamperingReplayAndPriorSessionRecordsAreRejected() throws {
        let pilotKey = Curve25519.KeyAgreement.PrivateKey()
        let plotterKey = Curve25519.KeyAgreement.PrivateKey()
        var pilot = FrameLinkSecureSession(
            localKey: pilotKey,
            trustedPeerPublicKey: plotterKey.publicKey.rawRepresentation.base64EncodedString()
        )
        var plotter = FrameLinkSecureSession(
            localKey: plotterKey,
            trustedPeerPublicKey: pilotKey.publicKey.rawRepresentation.base64EncodedString()
        )
        try authenticateTrusted(&pilot, &plotter, pilotNonce: 0x10, plotterNonce: 0x20)

        let record = try XCTUnwrap(pilot.seal(Data("private frame".utf8)))
        var tampered = record
        tampered[tampered.index(before: tampered.endIndex)] ^= 1
        XCTAssertNil(plotter.receive(tampered))
        XCTAssertEqual(plotter.receive(record), .plaintext(Data("private frame".utf8)))
        XCTAssertNil(plotter.receive(record), "encrypted records must not replay")

        let priorSession = try XCTUnwrap(pilot.seal(Data("prior".utf8)))
        try authenticateTrusted(&pilot, &plotter, pilotNonce: 0x30, plotterNonce: 0x40)
        XCTAssertNil(plotter.receive(priorSession), "reconnects use fresh transcript-bound keys")
    }

    func testProofMayArriveWhilePeerAwaitsApproval() throws {
        let pilotKey = Curve25519.KeyAgreement.PrivateKey()
        let plotterKey = Curve25519.KeyAgreement.PrivateKey()
        var pilot = FrameLinkSecureSession(localKey: pilotKey)
        var plotter = FrameLinkSecureSession(localKey: plotterKey)
        let pilotHello = try XCTUnwrap(pilot.begin(random: { Data(repeating: 5, count: $0) }))
        let plotterHello = try XCTUnwrap(plotter.begin(random: { Data(repeating: 6, count: $0) }))
        let plotterRequest = try pairingRequest(pilot.receive(plotterHello))
        let pilotRequest = try pairingRequest(plotter.receive(pilotHello))

        let pilotApproval = try XCTUnwrap(pilot.approvePending(publicKey: plotterRequest.publicKey))
        XCTAssertEqual(plotter.receive(pilotApproval.proof), .waiting)
        let plotterApproval = try XCTUnwrap(plotter.approvePending(publicKey: pilotRequest.publicKey))
        XCTAssertTrue(plotterApproval.authenticated)
        XCTAssertEqual(pilot.receive(plotterApproval.proof), .authenticated)
    }

    func testBufferedProofDoesNotSurviveReconnect() throws {
        let pilotKey = Curve25519.KeyAgreement.PrivateKey()
        let plotterKey = Curve25519.KeyAgreement.PrivateKey()
        var pilot = FrameLinkSecureSession(localKey: pilotKey)
        var plotter = FrameLinkSecureSession(localKey: plotterKey)

        // First connection: Pilot approves, Copilot buffers the proof and
        // never answers before the connection is torn down.
        let firstPilotHello = try XCTUnwrap(pilot.begin(random: { Data(repeating: 7, count: $0) }))
        let firstCopilotHello = try XCTUnwrap(plotter.begin(random: { Data(repeating: 8, count: $0) }))
        let plotterRequest = try pairingRequest(pilot.receive(firstCopilotHello))
        _ = try pairingRequest(plotter.receive(firstPilotHello))
        let firstApproval = try XCTUnwrap(pilot.approvePending(publicKey: plotterRequest.publicKey))
        XCTAssertEqual(plotter.receive(firstApproval.proof), .waiting)
        plotter.resetSession()

        // Reconnect: Pilot already trusts Copilot and sends its proof at once.
        let pilotHello = try XCTUnwrap(pilot.begin(random: { Data(repeating: 9, count: $0) }))
        let plotterHello = try XCTUnwrap(plotter.begin(random: { Data(repeating: 10, count: $0) }))
        guard case .send(let pilotProof)? = pilot.receive(plotterHello) else {
            return XCTFail("trusted Pilot must answer the hello with its proof")
        }
        let pilotRequest = try pairingRequest(plotter.receive(pilotHello))
        XCTAssertEqual(
            plotter.receive(pilotProof),
            .waiting,
            "a proof from a torn-down connection must not block the new handshake"
        )
        XCTAssertNil(plotter.receive(firstApproval.proof), "only one proof is buffered per handshake")
        let plotterApproval = try XCTUnwrap(plotter.approvePending(publicKey: pilotRequest.publicKey))
        XCTAssertTrue(plotterApproval.authenticated)
        XCTAssertEqual(pilot.receive(plotterApproval.proof), .authenticated)
    }

    func testFrameLinkEndpointsProveTheStoredKeyAfterAnIdentityRotation() async throws {
        // An in-memory vault stands in for the Keychain identity, so this
        // drives the production path: regenerate -> notification ->
        // observer -> reload through the vault -> rebuilt FrameLink identity.
        let vault = DeviceIdentity.Vault.inMemory()
        let stored = try base64(vault.loadOrCreate())
        let sender = FrameSender(usesEphemeralIdentity: true, identityChanges: vault.changeSource)
        let receiver = FrameReceiver(identityChanges: vault.changeSource)
        // Both endpoints began from an ephemeral key; each reloads once after
        // subscribing, so a rotation before the observer existed is not missed.
        let senderAtStart = await sender.localIdentityPublicKeyBase64()
        let receiverAtStart = await receiver.localIdentityPublicKeyBase64()
        XCTAssertEqual(senderAtStart, stored)
        XCTAssertEqual(receiverAtStart, stored)

        // `post` runs both observers synchronously and each reload is queued
        // on its endpoint's queue ahead of the getter, so these reads are ordered.
        let rotated = try base64(vault.regenerate())
        XCTAssertNotEqual(rotated, stored)

        let senderKey = await sender.localIdentityPublicKeyBase64()
        let receiverKey = await receiver.localIdentityPublicKeyBase64()
        XCTAssertEqual(senderKey, rotated, "Pilot's FrameLink must prove the stored key")
        XCTAssertEqual(receiverKey, rotated, "Copilot's FrameLink must prove the stored key")
    }

    /// #429 with a handshake in flight: Copilot is waiting on Pilot's
    /// pairing approval when the identity rotates. The approval request and
    /// the connection handshaking with the old key must both be dropped.
    func testIdentityRotationDropsTheSenderConnectionAndPendingPairing() async throws {
        let vault = DeviceIdentity.Vault.inMemory()
        let sender = FrameSender(usesEphemeralIdentity: true, identityChanges: vault.changeSource)
        let pairing = PairingEvents()
        sender.onPairingRequestChanged = { pairing.record($0 != nil) }
        let kneeboardSocket = try LoopbackTCPPeer()
        defer { kneeboardSocket.stop() }
        let endpoint = try await kneeboardSocket.endpoint()
        sender.adoptForTesting(NWConnection(to: endpoint, using: FrameLink.tcpParameters()))

        // Pilot's hello arrives first; Copilot answers with an identity
        // Pilot has not pinned, so Pilot asks the user to pair.
        try await waitUntil("Pilot hello") { kneeboardSocket.receivedByteCount > 0 }
        var kneeboard = FrameLinkSecureSession(localKey: Curve25519.KeyAgreement.PrivateKey())
        let kneeboardHello = try XCTUnwrap(kneeboard.begin())
        kneeboardSocket.send(FrameLink.frame(kneeboardHello))
        try await waitUntil("pairing approval requested") { pairing.events == [true] }

        try vault.regenerate()

        try await waitUntil("pending pairing dropped") { pairing.events == [true, false] }
        try await waitUntil("old-key connection closed") { kneeboardSocket.isClosedByPeer }
        let senderKey = await sender.localIdentityPublicKeyBase64()
        XCTAssertEqual(senderKey, try base64(vault.loadOrCreate()))
    }

    /// #429 with Copilot's stream connected and awaiting pairing approval:
    /// the rotation tears that connection down instead of letting it keep
    /// proving the old key.
    func testIdentityRotationTearsDownTheReceiverConnection() async throws {
        let vault = DeviceIdentity.Vault.inMemory()
        let receiver = FrameReceiver(identityChanges: vault.changeSource)
        let pairing = PairingEvents()
        receiver.onPairingRequestChanged = { pairing.record($0 != nil) }
        let cockpitSocket = try LoopbackTCPPeer()
        defer { cockpitSocket.stop() }
        let endpoint = try await cockpitSocket.endpoint()
        receiver.connectForTesting(to: endpoint)

        try await waitUntil("Copilot hello") { cockpitSocket.receivedByteCount > 0 }
        var cockpit = FrameLinkSecureSession(localKey: Curve25519.KeyAgreement.PrivateKey())
        let cockpitHello = try XCTUnwrap(cockpit.begin())
        cockpitSocket.send(FrameLink.frame(cockpitHello))
        try await waitUntil("pairing approval requested") { pairing.events == [true] }

        try vault.regenerate()

        try await waitUntil("old-key connection closed") { cockpitSocket.isClosedByPeer }
        XCTAssertEqual(pairing.events, [true, false], "the pending approval must be dropped")
        let receiverKey = await receiver.localIdentityPublicKeyBase64()
        XCTAssertEqual(receiverKey, try base64(vault.loadOrCreate()))
    }

    func testSealPartsMatchesSealFramedAndTwoPartSamplePrefixParity() throws {
        let pilotKey = Curve25519.KeyAgreement.PrivateKey()
        let plotterKey = Curve25519.KeyAgreement.PrivateKey()
        let pilotPub = base64(pilotKey)
        let plotterPub = base64(plotterKey)

        var pilotParts = FrameLinkSecureSession(localKey: pilotKey, trustedPeerPublicKey: plotterPub)
        var pilotFramed = FrameLinkSecureSession(localKey: pilotKey, trustedPeerPublicKey: plotterPub)
        var plotterA = FrameLinkSecureSession(localKey: plotterKey, trustedPeerPublicKey: pilotPub)
        var plotterB = FrameLinkSecureSession(localKey: plotterKey, trustedPeerPublicKey: pilotPub)
        try authenticateTrusted(&pilotParts, &plotterA, pilotNonce: 0x51, plotterNonce: 0x62)
        try authenticateTrusted(&pilotFramed, &plotterB, pilotNonce: 0x51, plotterNonce: 0x62)

        let sample = FrameProtocol.VideoSample(
            frameID: 77,
            isKeyFrame: true,
            data: Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        )
        let fullEncoded = FrameProtocol.encode(.sample(sample))
        let prefix = FrameProtocol.encodeSampleHeader(sample)

        // Scatter-gather two-part encryption must produce byte-for-byte
        // identical framed wire output to contiguous `sealFramed`.
        let parts = try XCTUnwrap(pilotParts.sealParts(prefix: prefix, payload: sample.data))
        let expectedFramed = try XCTUnwrap(pilotFramed.sealFramed(fullEncoded))
        var assembled = Data()
        assembled.append(parts.header)
        assembled.append(parts.ciphertext)
        assembled.append(parts.tag)
        XCTAssertEqual(assembled, expectedFramed)

        var decoder = FrameLink.StreamDecoder(maxPayloadBytes: FrameLink.maxSecureRecordBytes)
        let records = try decoder.append(assembled).get()
        XCTAssertEqual(records.count, 1)
        guard case .plaintext(let opened)? = plotterA.receive(records[0]) else {
            return XCTFail("expected decrypted plaintext")
        }
        XCTAssertEqual(FrameProtocol.decode(opened), .sample(sample))

        // Unframed `sealParts(..., includeTCPFrameHeader: false)` matches `seal`.
        let control = FrameProtocol.encode(.ping(123_456))
        let unframedParts = try XCTUnwrap(pilotParts.sealParts(control, includeTCPFrameHeader: false))
        let expectedRecord = try XCTUnwrap(pilotFramed.seal(control))
        XCTAssertEqual(unframedParts.header + unframedParts.ciphertext + unframedParts.tag, expectedRecord)
        XCTAssertEqual(plotterA.receive(expectedRecord), .plaintext(control))
    }

    func testLZFSECompressesLargeDashboardAndAnnotationAndDecodesRawJSON() throws {
        // Large annotation (~5,000 points) compresses well (> 70% shrinkage) and round-trips.
        let strokes = (0..<100).map { strokeIndex in
            AnnotationStroke(
                color: AnnotationColor(red: 1, green: 0.25, blue: 0, alpha: 1),
                width: 0.005,
                points: (0..<50).map { pointIndex in
                    AnnotationPoint(
                        x: Double(strokeIndex * 50 + pointIndex) / 5_000.0,
                        y: Double(pointIndex) / 50.0
                    )
                }
            )
        }
        let annotationMessage = AnnotationMessage.replaceDrawing(AnnotationDrawing(strokes: strokes))
        let rawAnnotationJSON = try JSONEncoder().encode(annotationMessage)
        let encodedAnnotation = FrameProtocol.encode(.annotation(seq: 42, message: annotationMessage))
        XCTAssertEqual(encodedAnnotation[encodedAnnotation.startIndex + 5], FrameProtocol.lzfseMagic)
        XCTAssertLessThan(encodedAnnotation.count, rawAnnotationJSON.count / 4)
        XCTAssertEqual(FrameProtocol.decode(encodedAnnotation), .annotation(seq: 42, message: annotationMessage))

        // Backward compatibility: raw uncompressed JSON annotation still decodes.
        var rawAnnotationPacket = Data([FrameProtocol.Kind.annotation.rawValue])
        var seqBE = UInt32(42).bigEndian
        withUnsafeBytes(of: &seqBE) { rawAnnotationPacket.append(contentsOf: $0) }
        rawAnnotationPacket.append(rawAnnotationJSON)
        XCTAssertEqual(FrameProtocol.decode(rawAnnotationPacket), .annotation(seq: 42, message: annotationMessage))

        // Large dashboard snapshot (> 1 KiB) compresses and round-trips.
        let runs = (0..<20).map { index in
            ActionsDashboardRun(
                workspaceName: "made",
                repository: "openblau/made",
                runID: index + 1,
                branch: "main",
                workflow: "Apple CI",
                title: "Verify FrameLink performance #\(index)",
                status: "completed",
                conclusion: "success",
                startedAt: 1_765_000_000,
                finishedAt: 1_765_000_300
            )
        }
        let envelope = DashboardSnapshotEnvelope(
            actions: ActionsDashboardSnapshot(updatedAt: 1_765_000_000, runs: runs)
        )
        let rawDashboardJSON = try JSONEncoder().encode(envelope)
        let encodedDashboard = FrameProtocol.encode(.dashboard(envelope))
        XCTAssertEqual(encodedDashboard[encodedDashboard.startIndex + 1], FrameProtocol.lzfseMagic)
        XCTAssertLessThan(encodedDashboard.count, rawDashboardJSON.count / 3)
        XCTAssertEqual(FrameProtocol.decode(encodedDashboard), .dashboard(envelope))

        // Backward compatibility: raw uncompressed JSON dashboard still decodes.
        var rawDashboardPacket = Data([FrameProtocol.Kind.dashboard.rawValue])
        rawDashboardPacket.append(rawDashboardJSON)
        XCTAssertEqual(FrameProtocol.decode(rawDashboardPacket), .dashboard(envelope))
    }

    func testLZFSEDecompressionBombsAndMalformedHeadersAreRejected() {
        func dashboardPacket(declaredSize: UInt32, body: Data) -> Data {
            var packet = Data([FrameProtocol.Kind.dashboard.rawValue, FrameProtocol.lzfseMagic])
            var sizeLE = declaredSize.littleEndian
            withUnsafeBytes(of: &sizeLE) { packet.append(contentsOf: $0) }
            packet.append(body)
            return packet
        }

        func annotationPacket(declaredSize: UInt32, body: Data) -> Data {
            var packet = Data([FrameProtocol.Kind.annotation.rawValue])
            var seqBE = UInt32(1).bigEndian
            withUnsafeBytes(of: &seqBE) { packet.append(contentsOf: $0) }
            packet.append(FrameProtocol.lzfseMagic)
            var sizeLE = declaredSize.littleEndian
            withUnsafeBytes(of: &sizeLE) { packet.append(contentsOf: $0) }
            packet.append(body)
            return packet
        }

        // Declared size above ceiling or zero must fail before allocation.
        XCTAssertNil(FrameProtocol.decode(dashboardPacket(declaredSize: UInt32(FrameProtocol.maxDashboardBytes + 1), body: Data([0x01]))))
        XCTAssertNil(FrameProtocol.decode(dashboardPacket(declaredSize: UInt32.max, body: Data([0x01]))))
        XCTAssertNil(FrameProtocol.decode(dashboardPacket(declaredSize: 0, body: Data([0x01]))))
        XCTAssertNil(FrameProtocol.decode(annotationPacket(declaredSize: UInt32(FrameProtocol.maxAnnotationBytes + 1), body: Data([0x01]))))
        XCTAssertNil(FrameProtocol.decode(annotationPacket(declaredSize: UInt32.max, body: Data([0x01]))))
        XCTAssertNil(FrameProtocol.decode(Data([FrameProtocol.Kind.dashboard.rawValue, FrameProtocol.lzfseMagic, 0x10])))

        // Lying-header bomb: take a real compressed dashboard (~6 KB) and
        // forge a tiny declared uncompressed size (16 bytes).
        let runs = (0..<20).map { index in
            ActionsDashboardRun(
                workspaceName: "made",
                repository: "openblau/made",
                runID: index + 1,
                branch: "main",
                workflow: "CI",
                title: "Run \(index)",
                status: "completed",
                conclusion: "success"
            )
        }
        let validCompressed = FrameProtocol.encode(.dashboard(
            DashboardSnapshotEnvelope(actions: ActionsDashboardSnapshot(updatedAt: 1, runs: runs))
        ))
        XCTAssertEqual(validCompressed[validCompressed.startIndex + 1], FrameProtocol.lzfseMagic)
        let lzfseBody = Data(validCompressed.dropFirst(6))
        XCTAssertNil(FrameProtocol.decode(dashboardPacket(declaredSize: 16, body: lzfseBody)))
    }

    func testFrameSendQueueGOPCoherenceAndControlPriority() {
        var queue = FrameSendQueue(maximumFrames: 2, maximumBytes: 10_240, enforceGOPCoherence: true)
        XCTAssertTrue(queue.enqueue(Data([0x10]), kind: .keyFrame, now: 0))
        XCTAssertTrue(queue.enqueue(Data([0x11]), kind: .deltaFrame, now: 1))
        XCTAssertFalse(queue.droppingUntilKeyFrame)
        XCTAssertFalse(queue.takeKeyframeRequest())

        // Queue is at `maximumFrames == 2`. Next delta tail-drops, marks the
        // GOP broken, and latches a single immediate keyframe request.
        XCTAssertTrue(queue.enqueue(Data([0x12]), kind: .deltaFrame, now: 2))
        XCTAssertTrue(queue.droppingUntilKeyFrame)
        XCTAssertTrue(queue.takeKeyframeRequest())
        XCTAssertFalse(queue.takeKeyframeRequest(), "latch must clear once consumed")

        // Further P-frames in the broken GOP are dropped without re-triggering.
        XCTAssertTrue(queue.enqueue(Data([0x13]), kind: .deltaFrame, now: 3))
        XCTAssertFalse(queue.takeKeyframeRequest())
        XCTAssertEqual(queue.droppedFrames, 2)
        XCTAssertEqual(queue.items.map(\.payload), [Data([0x10]), Data([0x11])])

        // Control packet jumps ahead of queued video frames on dequeue.
        XCTAssertTrue(queue.enqueue(Data([0xC1]), kind: .control, now: 4))
        XCTAssertTrue(queue.enqueue(Data([0xC2]), kind: .control, now: 5))
        XCTAssertEqual(queue.dequeueControl()?.payload, Data([0xC1]))
        XCTAssertEqual(queue.dequeue()?.payload, Data([0xC2]))

        // Next IDR keyframe clears `droppingUntilKeyFrame` and resumes deltas.
        XCTAssertTrue(queue.enqueue(Data([0x20]), kind: .keyFrame, now: 6))
        XCTAssertFalse(queue.droppingUntilKeyFrame)
        XCTAssertTrue(queue.enqueue(Data([0x21]), kind: .deltaFrame, now: 7))
        XCTAssertEqual(queue.items.map(\.payload), [Data([0x20]), Data([0x21])])

        // Control needing space evicts orphaned deltas in the broken GOP and
        // signals a keyframe request.
        var tightQueue = FrameSendQueue(
            maximumFrames: 3,
            maximumBytes: 1_024,
            maximumItems: 2,
            enforceGOPCoherence: true
        )
        XCTAssertTrue(tightQueue.enqueue(Data([0x31]), kind: .deltaFrame, now: 1))
        XCTAssertTrue(tightQueue.enqueue(Data([0x32]), kind: .deltaFrame, now: 2))
        XCTAssertTrue(tightQueue.enqueue(Data([0xCC]), kind: .control, now: 3))
        XCTAssertTrue(tightQueue.droppingUntilKeyFrame)
        XCTAssertTrue(tightQueue.takeKeyframeRequest())
        XCTAssertEqual(tightQueue.items.map(\.kind), [.control])
    }

    func testStreamDecoderBurstAndReadOffsetCompaction() throws {
        var decoder = FrameLink.StreamDecoder(maxPayloadBytes: 512, receiveSlack: 256)
        var burst = Data()
        for index in 0..<64 {
            burst.append(FrameLink.frame(Data(repeating: UInt8(index), count: 8)))
        }
        // Append split across an arbitrary boundary so both buffered and
        // compaction paths execute cleanly.
        let split = 17
        let first = try decoder.append(burst.prefix(split)).get()
        let second = try decoder.append(burst.dropFirst(split)).get()
        let all = first + second
        XCTAssertEqual(all.count, 64)
        for (index, payload) in all.enumerated() {
            XCTAssertEqual(payload, Data(repeating: UInt8(index), count: 8))
        }
        XCTAssertTrue(decoder.buffer.isEmpty)
    }

    func testDeadPeerIsDisconnectedAfterInactivityTimeout() async throws {
        let sender = FrameSender(
            usesEphemeralIdentity: true,
            identityChanges: nil,
            peerInactivityTimeout: 0.35,
            probeInterval: 0.08
        )
        let clientCounts = ClientCountRecorder()
        sender.onClientCountChanged = { clientCounts.record($0) }
        let pairing = PairingEvents()
        sender.onPairingRequestChanged = { pairing.record($0 != nil) }

        let peerSocket = try LoopbackTCPPeer()
        defer { peerSocket.stop() }
        let endpoint = try await peerSocket.endpoint()
        sender.adoptForTesting(NWConnection(to: endpoint, using: FrameLink.tcpParameters()))

        // Complete mutual authentication, then go completely silent.
        try await waitUntil("sender hello") { peerSocket.receivedByteCount >= 4 + FrameLinkSecureSession.helloBytes }
        var peer = FrameLinkSecureSession(localKey: Curve25519.KeyAgreement.PrivateKey())
        let peerHello = try XCTUnwrap(peer.begin())
        peerSocket.send(FrameLink.frame(peerHello))
        try await waitUntil("pairing prompt") { pairing.events == [true] }
        sender.resolvePairingRequest(approved: true)

        var peerDecoder = FrameLink.StreamDecoder(maxPayloadBytes: FrameLink.maxSecureRecordBytes)
        var proofSent = false
        try await waitUntil("peer receives hello + proof") {
            let received = peerSocket.drainReceived()
            if !received.isEmpty, case .success(let records) = peerDecoder.append(received) {
                for record in records {
                    switch peer.receive(record) {
                    case .pairingRequired(let req):
                        if let approved = peer.approvePending(publicKey: req.publicKey) {
                            peerSocket.send(FrameLink.frame(approved.proof))
                            proofSent = true
                        }
                    case .send(let response):
                        peerSocket.send(FrameLink.frame(response))
                        proofSent = true
                    default:
                        break
                    }
                }
            }
            return proofSent && clientCounts.values.contains(1)
        }

        // Now send zero inbound traffic; sender must disconnect the dead peer.
        try await waitUntil("dead peer disconnected") {
            peerSocket.isClosedByPeer && clientCounts.values.last == 0
        }
    }

    private func base64(_ key: Curve25519.KeyAgreement.PrivateKey) -> String {
        key.publicKey.rawRepresentation.base64EncodedString()
    }

    private func waitUntil(
        _ condition: String,
        timeout: TimeInterval = 5,
        _ predicate: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() {
            guard Date() < deadline else {
                throw NSError(
                    domain: "FrameLinkSecurityTests",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "timed out waiting for \(condition)"]
                )
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func authenticateTrusted(
        _ pilot: inout FrameLinkSecureSession,
        _ plotter: inout FrameLinkSecureSession,
        pilotNonce: UInt8,
        plotterNonce: UInt8
    ) throws {
        let pilotHello = try XCTUnwrap(pilot.begin(
            random: { Data(repeating: pilotNonce, count: $0) }
        ))
        let plotterHello = try XCTUnwrap(plotter.begin(
            random: { Data(repeating: plotterNonce, count: $0) }
        ))
        guard case .send(let proofForPilot)? = plotter.receive(pilotHello),
              case .send(let proofForCopilot)? = pilot.receive(plotterHello) else {
            return XCTFail("expected proofs from trusted peers")
        }
        XCTAssertEqual(pilot.receive(proofForPilot), .authenticated)
        XCTAssertEqual(plotter.receive(proofForCopilot), .authenticated)
    }

    private func pairingRequest(
        _ opened: FrameLinkSecureSession.Opened?
    ) throws -> FrameLinkPairingRequest {
        guard case .pairingRequired(let request)? = opened else {
            throw NSError(domain: "FrameLinkSecurityTests", code: 1)
        }
        return request
    }
}

/// Records pairing-request callbacks (`true` raised, `false` cleared); the
/// endpoints invoke them on their own queues.
private final class PairingEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []

    var events: [Bool] { lock.withLock { recorded } }

    func record(_ raised: Bool) {
        lock.withLock { recorded.append(raised) }
    }
}

private final class ClientCountRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Int] = []

    var values: [Int] { lock.withLock { recorded } }

    func record(_ count: Int) {
        lock.withLock { recorded.append(count) }
    }
}

/// A loopback TCP socket standing in for the other FrameLink device: it
/// records how many bytes arrive and whether the endpoint under test closed
/// the connection (#429).
private final class LoopbackTCPPeer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.blau.tests.framelink.loopback")
    private let listener: NWListener
    private let lock = NSLock()
    private var port: NWEndpoint.Port?
    private var accepted: NWConnection?
    private var received = 0
    private var receivedBuffer = Data()
    private var closed = false

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            let port = self.listener.port
            self.lock.withLock { self.port = port }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            self.accept(connection)
        }
        listener.start(queue: queue)
    }

    var receivedByteCount: Int { lock.withLock { received } }
    var isClosedByPeer: Bool { lock.withLock { closed } }

    func drainReceived() -> Data {
        lock.withLock {
            let data = receivedBuffer
            receivedBuffer.removeAll(keepingCapacity: true)
            return data
        }
    }

    /// The loopback address, once the listener is ready.
    func endpoint() async throws -> NWEndpoint {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let port = lock.withLock({ port }) {
                return .hostPort(host: "127.0.0.1", port: port)
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw NSError(domain: "FrameLinkSecurityTests", code: 3)
    }

    func send(_ data: Data) {
        lock.withLock { accepted }?.send(content: data, completion: .contentProcessed { _ in })
    }

    func stop() {
        lock.withLock { accepted }?.cancel()
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { accepted = connection }
        connection.start(queue: queue)
        receiveNext(on: connection)
    }

    private func receiveNext(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lock.withLock {
                    self.received += data.count
                    self.receivedBuffer.append(data)
                }
            }
            if isComplete || error != nil {
                self.lock.withLock { self.closed = true }
                return
            }
            self.receiveNext(on: connection)
        }
    }
}
