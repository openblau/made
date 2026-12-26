import CryptoKit
import Foundation

private final class ProofPairingStorage: PairingSecretStoring {
    var values: [String: Data] = [:]

    func read(account: String) throws -> Data? { values[account] }
    func write(_ data: Data, account: String) throws { values[account] = data }
    func delete(account: String) throws { values.removeValue(forKey: account) }
}

enum ProofPairing {
    private static func verifyRotatingRecords() throws {
        let first = Curve25519.KeyAgreement.PrivateKey(), second = Curve25519.KeyAgreement.PrivateKey()
        let hello = DroneHello(capabilities: ["terminal.v1", DroneProtocol.rekeyCapability])
        let request = try DroneHandshake.start(localKey: first, pinnedWorkerKey: second.publicKey, hello: hello)
        let response = try DroneHandshake.accept(localKey: second, pinnedControllerKey: first.publicKey, message: request.message, hello: hello)
        var sender = try request.pending.receive(response.response).channel
        var receiver = response.channel
        sender.rekeyThresholds.packets = 2
        receiver.rekeyThresholds.packets = 1
        let heartbeat = DroneEnvelope(kind: .heartbeat)
        let records = try (0..<6).map { _ in try sender.seal(heartbeat) }
        guard records.allSatisfy({ $0.first == 2 }), try receiver.open(records[0]) == heartbeat else { throw ProofError.pairingProofFailed }
        var corrupted = records[2]
        corrupted[corrupted.index(before: corrupted.endIndex)] ^= 1
        guard (try? receiver.open(corrupted)) == nil,
              try receiver.open(records[2]) == heartbeat, try receiver.open(records[1]) == heartbeat,
              (try? receiver.open(records[1])) == nil, try receiver.open(records[4]) == heartbeat,
              try receiver.open(records[3]) == heartbeat, try receiver.open(records[5]) == heartbeat else { throw ProofError.pairingProofFailed }
        for _ in 0..<4 {
            guard try sender.open(receiver.seal(heartbeat)) == heartbeat else { throw ProofError.pairingProofFailed }
        }
        print("Transport rekey proof passed in both directions, including one-epoch delayed delivery and duplicate rejection.")
    }

    private static func verifyNegotiatedSuite(_ suite: DroneNoiseSuite) throws {
        let controller = Curve25519.KeyAgreement.PrivateKey(), worker = Curve25519.KeyAgreement.PrivateKey()
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let start = try DroneHandshake.start(localKey: controller, pinnedWorkerKey: worker.publicKey, suite: suite, enrollmentSecret: secret)
        let response = try DroneHandshake.accept(localKey: worker, pinnedControllerKeys: [controller.publicKey], message: start.message,
                                                 requirePostQuantum: true, enrollmentSecret: { _ in secret })
        var sender = try start.pending.receive(response.response).channel
        var recipient = response.channel
        let heartbeat = DroneEnvelope(kind: .heartbeat)
        guard try recipient.open(sender.seal(heartbeat)) == heartbeat, try sender.open(recipient.seal(heartbeat)) == heartbeat else {
            throw ProofError.pairingProofFailed
        }
        let first = try DroneNoiseSuite.parse(start.message, initiator: true)
        let second = try DroneNoiseSuite.parse(response.response, initiator: false)
        guard first.suite == suite, second.suite == suite, first.kem.count == (suite == .ik25519MLKEM768 ? 1184 : 0),
              second.kem.count == (suite == .ik25519MLKEM768 ? 1088 : 0) else { throw ProofError.pairingProofFailed }
        if suite == .ik25519Psk2 {
            let legacy = try DroneHandshake.start(localKey: controller, pinnedWorkerKey: worker.publicKey)
            let legacyReply = try DroneHandshake.accept(localKey: worker, pinnedControllerKey: controller.publicKey, message: legacy.message)
            for (upgraded, classical) in [(start.message, legacy.message), (response.response, legacyReply.response)] {
                let framed = try DroneNoiseSuite.compactPSKFrame(upgraded)
                let size = try DroneNoiseSuite.handshakeLength(Data(framed.prefix(DroneWire.headerSize)))
                let restored = DroneNoiseSuite.header(.ik25519Psk2, kem: Data()) + framed.dropFirst(DroneWire.headerSize)
                guard size.compactPSK, size.bytes == classical.count,
                      framed.count == (try DroneWire.frame(classical)).count, restored == upgraded else { throw ProofError.pairingProofFailed }
            }
            print("Both PSK handshake flights match the framed classical wire byte counts.")
        }
        let mismatch = try DroneHandshake.start(localKey: controller, pinnedWorkerKey: worker.publicKey, suite: suite, enrollmentSecret: secret)
        let otherSecret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let mismatchReply = try DroneHandshake.accept(localKey: worker, pinnedControllerKeys: [controller.publicKey],
                                                      message: mismatch.message, enrollmentSecret: { _ in otherSecret })
        do {
            _ = try mismatch.pending.receive(mismatchReply.response)
            throw ProofError.pairingProofFailed
        } catch NoiseIK.HandshakeError.decryptFailed {}

        if suite == .ik25519MLKEM768 {
            let existingPin = try DroneHandshake.start(localKey: controller, pinnedWorkerKey: worker.publicKey, suite: suite)
            let reply = try DroneHandshake.accept(localKey: worker, pinnedControllerKeys: [controller.publicKey],
                                                  message: existingPin.message, requirePostQuantum: true)
            guard try existingPin.pending.receive(reply.response).peerHello.pqc == true else { throw ProofError.pairingProofFailed }
        }
        let legacy = try DroneHandshake.start(localKey: controller, pinnedWorkerKey: worker.publicKey)
        do {
            _ = try DroneHandshake.accept(localKey: worker, pinnedControllerKeys: [controller.publicKey], message: legacy.message, requirePostQuantum: true)
            throw ProofError.pairingProofFailed
        } catch DroneProtocolError.negotiationFailed {}
        print("Verified the paired transport suite", suite.label, "with a two-flight handshake.")
    }

    static func run() throws {
        try verifyRotatingRecords()
        try verifyNegotiatedSuite(.ik25519Psk2)
        if #available(macOS 26, *) { try verifyNegotiatedSuite(.ik25519MLKEM768) }
        let storage = ProofPairingStorage()
        let identity = DroneIdentityStore(role: .controller, storage: storage)
        let pairings = DronePairingStore(role: .controller, storage: storage)
        let controller = try identity.loadOrCreate()
        var records: [Data] = []

        for _ in 0 ..< 15 {
            let worker = Curve25519.KeyAgreement.PrivateKey()
            let peerID = DronePeerID()
            try pairings.approve(worker.publicKey, for: peerID, replacing: nil)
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
            guard try workerChannel.open(record) == DroneEnvelope(kind: .heartbeat) else {
                throw ProofError.pairingProofFailed
            }
            records.append(record)
        }
        guard try pairings.pairedPeerIDs().count == 15, Set(records).count == 15 else {
            throw ProofError.pairingProofFailed
        }

        let peerID = try require(pairings.pairedPeerIDs().first)
        let original = try require(pairings.pinnedKey(for: peerID))
        let pairKey = SymmetricKey(size: .bits256)
        try pairings.storePairKey(pairKey, for: peerID, local: controller.publicKey, remote: original)
        let reopened = DronePairingStore(role: .controller, storage: storage)
        guard try reopened.pairKey(for: peerID, local: controller.publicKey, remote: original) == pairKey else {
            throw ProofError.pairingProofFailed
        }
        let replacement = Curve25519.KeyAgreement.PrivateKey().publicKey
        do {
            try pairings.approve(replacement, for: peerID, replacing: nil)
            throw ProofError.pairingProofFailed
        } catch DronePairingError.pinChanged { }
        try pairings.approve(replacement, for: peerID, replacing: original)
        guard try reopened.pairKey(for: peerID, local: controller.publicKey, remote: replacement) == nil else { throw ProofError.pairingProofFailed }
        try pairings.revoke(peerID)
        guard try reopened.pairKey(for: peerID, local: controller.publicKey, remote: original) == nil,
              try pairings.pinnedKey(for: peerID) == nil else {
            throw ProofError.pairingProofFailed
        }
        print("pairing proof passed: 15 independent workers, explicit rotation and revocation")
    }

    private static func require<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw ProofError.pairingProofFailed }
        return value
    }
}
