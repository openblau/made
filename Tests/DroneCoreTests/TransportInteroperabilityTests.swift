import Foundation
import XCTest
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import DroneCore
import DroneSupport
import DroneWorker

final class TransportInteroperabilityTests: XCTestCase {
    func testPinnedHandshakeCarriesBothPayloads() throws {
        let pilot = Curve25519.KeyAgreement.PrivateKey()
        let worker = Curve25519.KeyAgreement.PrivateKey()
        let offer = try NoiseIK.Initiator.start(staticKey: pilot, responderStatic: worker.publicKey, payload: Data("pilot".utf8))
        let responder = try NoiseIK.Responder.receive(staticKey: worker, message: offer.message, expectedInitiator: pilot.publicKey)
        XCTAssertEqual(responder.initiatorPayload, Data("pilot".utf8))
        let response = try responder.respond(payload: Data("worker".utf8))
        let accepted = try offer.takeState().receive(response.message)
        XCTAssertEqual(accepted.payload, Data("worker".utf8))
        XCTAssertEqual(accepted.keys, response.keys)
    }

    func testWireFramingAndPairingAnnouncementParity() throws {
        let payload = Data("hello-drone".utf8)
        let framed = try DroneWireRecordFraming.encodeFrame(payload)
        XCTAssertEqual(framed.count, 4 + payload.count)
        let decodedLength = try DroneWireRecordFraming.decodeLength(Data(framed.prefix(4)))
        XCTAssertEqual(decodedLength, payload.count)

        let controller = Curve25519.KeyAgreement.PrivateKey()
        let worker = Curve25519.KeyAgreement.PrivateKey()
        let controllerID = UUID()
        let workerID = UUID()
        let enrollmentKey = DronePortablePairingAnnouncement.randomBytes(32)
        let controllerNonce = DronePortablePairingAnnouncement.randomBytes(32)

        let initProof = Data(HMAC<SHA256>.authenticationCode(
            for: Data("BLAUDRONEPAIR2-INIT".utf8) + controllerNonce + controller.publicKey.rawRepresentation + Data(controllerID.uuidString.utf8),
            using: SymmetricKey(data: enrollmentKey)
        ))
        let announcement = DronePortablePairingAnnouncement(
            publicKey: controller.publicKey,
            nonce: controllerNonce,
            senderID: controllerID,
            enrollmentProof: initProof
        )
        let encoded = try announcement.encode()
        XCTAssertEqual(encoded.count, DronePortablePairingAnnouncement.enrolledByteCount)
        let decoded = try DronePortablePairingAnnouncement.decode(encoded)
        XCTAssertEqual(decoded, announcement)
        XCTAssertTrue(DronePortablePairingAnnouncement.verifyInitProof(
            initProof,
            enrollmentKey: enrollmentKey,
            controllerNonce: controllerNonce,
            controllerPublicKey: controller.publicKey.rawRepresentation,
            controllerID: controllerID
        ))

        let workerNonce = DronePortablePairingAnnouncement.randomBytes(32)
        let responseProof = DronePortablePairingAnnouncement.makeResponseProof(
            enrollmentKey: enrollmentKey,
            controllerNonce: controllerNonce,
            workerNonce: workerNonce,
            controllerPublicKey: controller.publicKey.rawRepresentation,
            workerPublicKey: worker.publicKey.rawRepresentation,
            controllerID: controllerID,
            workerID: workerID
        )
        XCTAssertEqual(responseProof.count, DronePortablePairingAnnouncement.proofLength)

        let codeA = try XCTUnwrap(DronePortablePairingAnnouncement.verificationCode(
            localPublicKey: controller.publicKey.rawRepresentation,
            peerPublicKey: worker.publicKey.rawRepresentation
        ))
        let codeB = try XCTUnwrap(DronePortablePairingAnnouncement.verificationCode(
            localPublicKey: worker.publicKey.rawRepresentation,
            peerPublicKey: controller.publicKey.rawRepresentation
        ))
        XCTAssertEqual(codeA, codeB)
        XCTAssertEqual(codeA.count, 23)
    }

    func testPinnedNoiseIKRefusesKeySubstitution() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DronePortableIdentityAndPinStore(
            identityDirectory: folder.appendingPathComponent("identity"),
            pairingsDirectory: folder.appendingPathComponent("pairings")
        )
        let controllerID = UUID()
        let originalKey = Curve25519.KeyAgreement.PrivateKey()
        let attackerKey = Curve25519.KeyAgreement.PrivateKey()
        let workerKey = try store.loadOrCreatePrivateKey()

        try store.pinController(originalKey.publicKey, for: controllerID)
        XCTAssertThrowsError(try store.pinController(attackerKey.publicKey, for: controllerID)) { error in
            XCTAssertEqual(error as? DronePortableProtocolError, .identityMismatch)
        }

        let spoofOffer = try DroneCoreCrypto.startInitiator(
            staticPrivateKey: attackerKey,
            responderStaticPublicKey: workerKey.publicKey,
            payload: Data("spoof".utf8)
        )
        let pinned = Array(try store.pinnedControllers().values)
        XCTAssertThrowsError(try DroneCoreCrypto.receiveResponder(
            staticPrivateKey: workerKey,
            message: spoofOffer.message,
            allowedInitiators: pinned
        )) { error in
            XCTAssertEqual(error as? DroneCoreCrypto.Error, .unauthorizedPeer)
        }
    }

    func testPortableWorkerEndToEndOverPOSIXTCP() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try Data("harvest-me\n".utf8).write(to: workspace.appendingPathComponent("artifact.txt"))

        let paths = DronePaths(environment: [
            "BLAU_DRONE_ROOT": root.appendingPathComponent("drone").path,
            "BLAU_DRONE_WORKSPACE": workspace.path,
            "BLAU_DRONE_PERMISSIONS": "terminal,jobs,files,git",
        ])

        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let controllerID = UUID()
        let enrollmentKey = DronePortablePairingAnnouncement.randomBytes(32)
        let policy = DronePortableEnrollmentPolicy(
            controllerID: controllerID,
            publicKey: controllerKey.publicKey,
            enrollmentKey: enrollmentKey
        )

        let worker = DronePortableWorker(paths: paths, workspace: workspace, host: "127.0.0.1", port: 0, enrollmentPolicies: [policy])
        let port = try worker.start()
        defer { worker.stop() }
        XCTAssertGreaterThan(port, 0)

        let backend = DronePOSIXTCPTransportBackend()
        let conn = try backend.connect(host: "127.0.0.1", port: port, timeoutMilliseconds: 5_000)
        defer { conn.close() }

        // 1. Auto-enroll pairing (`BLAUDRONEPAIR2`)
        let controllerNonce = DronePortablePairingAnnouncement.randomBytes(32)
        let initProof = Data(HMAC<SHA256>.authenticationCode(
            for: Data("BLAUDRONEPAIR2-INIT".utf8) + controllerNonce + controllerKey.publicKey.rawRepresentation + Data(controllerID.uuidString.utf8),
            using: SymmetricKey(data: enrollmentKey)
        ))
        let offer = DronePortablePairingAnnouncement(
            publicKey: controllerKey.publicKey,
            nonce: controllerNonce,
            senderID: controllerID,
            enrollmentProof: initProof
        )
        try conn.sendRecord(try offer.encode(), timeoutMilliseconds: 5_000)
        let workerAnnData = try conn.receiveRecord(maxBytes: DroneWireRecordFraming.maxHandshakeBytes, timeoutMilliseconds: 5_000)
        let workerAnn = try DronePortablePairingAnnouncement.decode(workerAnnData)
        let workerPubKey = try workerAnn.publicKey()
        XCTAssertNotNil(workerAnn.enrollmentProof)

        // 2. Pinned Curve25519 Noise IK handshake
        let session = try DronePortableSecureSession.connectAsController(
            connection: conn,
            controllerPrivateKey: controllerKey,
            pinnedWorkerPublicKey: workerPubKey,
            workerID: workerAnn.senderID
        )
        XCTAssertEqual(session.peerHello.selectedVersion, 1)
        XCTAssertNotNil(session.peerHello.workerProfile)
        XCTAssertGreaterThan(try XCTUnwrap(session.peerHello.workerProfile?.cpuCoreCount), 0)

        // 3. Initial host telemetry heartbeat matching Pilot's DroneFleetScheduler schema
        let hb = try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000)
        XCTAssertEqual(hb.kind, "heartbeat")
        XCTAssertNotNil(hb.body["telemetry"])

        // 4. Job execution (`toolRun`) with stdout + rusage
        let runReqID = UUID()
        try session.sendJSON(DroneWireEnvelope(
            kind: "toolRun",
            requestID: runReqID,
            idempotencyKey: "run-key-0123456789abcdef",
            body: [
                "executable": .string("/bin/echo"),
                "arguments": .array([.string("linux-worker-ok")]),
                "timeout": .integer(10),
            ]
        ))
        let outEnv = try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000)
        XCTAssertEqual(outEnv.kind, "toolOutput")
        let outBytes = try XCTUnwrap(outEnv.body["data"]?.stringValue.flatMap { Data(base64Encoded: $0) })
        XCTAssertTrue(String(decoding: outBytes, as: UTF8.self).contains("linux-worker-ok"))
        let compEnv = try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000)
        XCTAssertEqual(compEnv.kind, "toolCompletion")
        XCTAssertEqual(compEnv.body["status"]?.stringValue, "succeeded")
        XCTAssertEqual(compEnv.body["exitCode"]?.intValue, 0)
        XCTAssertNotNil(compEnv.body["rusage"])

        // 5. Raw-PTY terminal smoke (`create` -> `resize` -> `close`)
        let ptyReq = UUID()
        try session.sendJSON(DroneWireEnvelope(
            kind: "create",
            requestID: ptyReq,
            idempotencyKey: "pty-key-0123456789abcdef",
            body: ["columns": .integer(80), "rows": .integer(24)]
        ))
        let createdPTY = try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000)
        XCTAssertEqual(createdPTY.kind, "created")
        let ptySessionID = try XCTUnwrap(createdPTY.sessionID)
        try session.sendJSON(DroneWireEnvelope(
            kind: "resize",
            requestID: UUID(),
            sessionID: ptySessionID,
            body: ["columns": .integer(100), "rows": .integer(30)]
        ))
        XCTAssertEqual(try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000).kind, "ack")
        try session.sendJSON(DroneWireEnvelope(kind: "close", requestID: UUID(), sessionID: ptySessionID))
        XCTAssertEqual(try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000).kind, "closed")

        // 6. Plain-pipe smoke (`create(pipe:)` -> `input` -> `output` -> `close`)
        try session.sendJSON(DroneWireEnvelope(
            kind: "create",
            requestID: UUID(),
            idempotencyKey: "pipe-key-0123456789abcdef",
            body: ["pipe": .string("cat")]
        ))
        let createdPipe = try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000)
        XCTAssertEqual(createdPipe.kind, "created")
        let pipeSessionID = try XCTUnwrap(createdPipe.sessionID)
        try session.sendJSON(DroneWireEnvelope(
            kind: "input",
            requestID: UUID(),
            sessionID: pipeSessionID,
            body: ["data": .string(Data("pipe-roundtrip\n".utf8).base64EncodedString()), "offset": .integer(0)]
        ))
        XCTAssertEqual(try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000).kind, "ack")
        let pipeOut = try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000)
        XCTAssertEqual(pipeOut.kind, "output")
        let pipeBytes = try XCTUnwrap(pipeOut.body["data"]?.stringValue.flatMap { Data(base64Encoded: $0) })
        XCTAssertEqual(String(decoding: pipeBytes, as: UTF8.self), "pipe-roundtrip\n")
        try session.sendJSON(DroneWireEnvelope(kind: "close", requestID: UUID(), sessionID: pipeSessionID))
        XCTAssertEqual(try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000).kind, "closed")

        // 7. File read & verified harvest archive staging
        try session.sendJSON(DroneWireEnvelope(
            kind: "toolRead",
            requestID: UUID(),
            idempotencyKey: "read-key-0123456789abcdef",
            body: ["path": .string("artifact.txt"), "maxBytes": .integer(4096)]
        ))
        let readEnv = try session.receiveJSON(DroneWireEnvelope.self, timeoutMilliseconds: 15_000)
        XCTAssertEqual(readEnv.kind, "toolReadResult")
        let readBytes = try XCTUnwrap(readEnv.body["data"]?.stringValue.flatMap { Data(base64Encoded: $0) })
        XCTAssertEqual(String(decoding: readBytes, as: UTF8.self), "harvest-me\n")

        let harvest = try worker.stageHarvestArchive(jobID: "job-1", relativePaths: ["artifact.txt"])
        XCTAssertEqual(harvest.sha256.count, 64)
        XCTAssertGreaterThan(harvest.sizeBytes, 0)
        XCTAssertThrowsError(try worker.stageHarvestArchive(jobID: "job-2", relativePaths: ["../escape"]))

        try session.sendJSON(DroneWireEnvelope(kind: "sessionEnd"))
    }
}
