#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DroneCore
import DroneSupport
import Foundation

public enum DronePortableProtocolError: Error, Equatable, Sendable {
    case invalidAnnouncement
    case identityMismatch
    case unauthorizedPeer
    case selfPairing
    case negotiationFailed
    case malformedMessage
    case storageFailed
}

/// Forward-compatible protocol suite identifier aligned with `#509 (DRONE-REX-24)`
/// so Linux workers negotiate baseline pinned Noise IK (`x25519-chachapoly-v1`)
/// cleanly while remaining ready for versioned suite & key-rotation extensions.
public enum DroneKeyExchangeSuite: String, Codable, Equatable, Sendable {
    case x25519NoiseIKv1 = "x25519-noise-ik-v1"
}

/// Exact byte-for-byte wire equivalent of `DronePairingAnnouncement`
/// (`BLAUDRONEPAIR1`, `BLAUDRONEPAIR2`, `BLAUDRONEPAIR3`).
public struct DronePortablePairingAnnouncement: Equatable, Sendable {
    private static let markerV1 = Data("BLAUDRONEPAIR1".utf8)
    private static let markerV2 = Data("BLAUDRONEPAIR2".utf8)
    private static let markerV3 = Data("BLAUDRONEPAIR3".utf8)
    private static let initProofDomain = Data("BLAUDRONEPAIR2-INIT".utf8)
    private static let responseProofDomain = Data("BLAUDRONEPAIR2-RESP".utf8)
    private static let pairingCodePrefix = Data("blau-pairing-code-v1".utf8)
    private static let hexTable = Array("0123456789ABCDEF".utf8)
    private static let identifierBytes = 36
    public static let proofLength = 32
    public static let byteCount = markerV1.count + 2 * DroneCoreCrypto.keyLength + identifierBytes
    public static let enrolledByteCount = markerV2.count + 2 * DroneCoreCrypto.keyLength + identifierBytes + proofLength
    public static let rotatedByteCount = markerV3.count + 2 * DroneCoreCrypto.keyLength + identifierBytes + 2 * proofLength

    public let publicKeyRaw: Data
    public let nonce: Data
    public let senderID: UUID
    public let enrollmentProof: Data?
    public let rotationProof: Data?

    public init(
        publicKey: Curve25519.KeyAgreement.PublicKey,
        nonce: Data = Self.randomBytes(DroneCoreCrypto.keyLength),
        senderID: UUID,
        enrollmentProof: Data? = nil,
        rotationProof: Data? = nil
    ) {
        publicKeyRaw = publicKey.rawRepresentation
        self.nonce = nonce
        self.senderID = senderID
        self.enrollmentProof = enrollmentProof
        self.rotationProof = rotationProof
    }

    public func publicKey() throws -> Curve25519.KeyAgreement.PublicKey {
        do {
            return try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKeyRaw)
        } catch {
            throw DronePortableProtocolError.invalidAnnouncement
        }
    }

    public func encode() throws -> Data {
        guard publicKeyRaw.count == DroneCoreCrypto.keyLength,
              nonce.count == DroneCoreCrypto.keyLength
        else { throw DronePortableProtocolError.invalidAnnouncement }
        var out: Data
        if let enrollmentProof, let rotationProof {
            guard enrollmentProof.count == Self.proofLength, rotationProof.count == Self.proofLength else {
                throw DronePortableProtocolError.invalidAnnouncement
            }
            out = Self.markerV3
            out.append(publicKeyRaw)
            out.append(nonce)
            out.append(Data(senderID.uuidString.utf8))
            out.append(enrollmentProof)
            out.append(rotationProof)
        } else if let enrollmentProof {
            guard enrollmentProof.count == Self.proofLength else {
                throw DronePortableProtocolError.invalidAnnouncement
            }
            out = Self.markerV2
            out.append(publicKeyRaw)
            out.append(nonce)
            out.append(Data(senderID.uuidString.utf8))
            out.append(enrollmentProof)
        } else {
            guard rotationProof == nil else { throw DronePortableProtocolError.invalidAnnouncement }
            out = Self.markerV1
            out.append(publicKeyRaw)
            out.append(nonce)
            out.append(Data(senderID.uuidString.utf8))
        }
        return out
    }

    public static func decode(_ data: Data) throws -> Self {
        let markerCount: Int
        let hasProof: Bool
        let hasRotationProof: Bool
        if data.count == byteCount, data.starts(with: markerV1) {
            markerCount = markerV1.count
            hasProof = false
            hasRotationProof = false
        } else if data.count == enrolledByteCount, data.starts(with: markerV2) {
            markerCount = markerV2.count
            hasProof = true
            hasRotationProof = false
        } else if data.count == rotatedByteCount, data.starts(with: markerV3) {
            markerCount = markerV3.count
            hasProof = true
            hasRotationProof = true
        } else {
            throw DronePortableProtocolError.invalidAnnouncement
        }
        let keyStart = markerCount
        let nonceStart = keyStart + DroneCoreCrypto.keyLength
        let idStart = nonceStart + DroneCoreCrypto.keyLength
        let idEnd = idStart + identifierBytes
        let keyData = data.subdata(in: keyStart ..< nonceStart)
        let nonce = data.subdata(in: nonceStart ..< idStart)
        let idString = String(decoding: data.subdata(in: idStart ..< idEnd), as: UTF8.self)
        guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData),
              let senderID = UUID(uuidString: idString)
        else { throw DronePortableProtocolError.invalidAnnouncement }
        let proof: Data?
        let rotationProof: Data?
        if hasRotationProof {
            let proofEnd = idEnd + proofLength
            proof = data.subdata(in: idEnd ..< proofEnd)
            rotationProof = data.subdata(in: proofEnd ..< data.count)
        } else if hasProof {
            proof = data.subdata(in: idEnd ..< data.count)
            rotationProof = nil
        } else {
            proof = nil
            rotationProof = nil
        }
        return Self(
            publicKey: key,
            nonce: nonce,
            senderID: senderID,
            enrollmentProof: proof,
            rotationProof: rotationProof
        )
    }

    /// Exact verification code matching `PeerSyncAuthenticator.pairingCode(local:peer:)`.
    public static func verificationCode(localPublicKey: Data, peerPublicKey: Data) -> String? {
        guard localPublicKey.count == DroneCoreCrypto.keyLength,
              peerPublicKey.count == DroneCoreCrypto.keyLength
        else { return nil }
        var hasher = SHA256()
        hasher.update(data: pairingCodePrefix)
        if localPublicKey.lexicographicallyPrecedes(peerPublicKey) {
            hasher.update(data: localPublicKey)
            hasher.update(data: peerPublicKey)
        } else {
            hasher.update(data: peerPublicKey)
            hasher.update(data: localPublicKey)
        }
        let digest = hasher.finalize()
        return digest.withUnsafeBytes { raw in
            var ascii: [UInt8] = []
            ascii.reserveCapacity(23)
            for index in 0 ..< 8 {
                if index > 0 { ascii.append(0x3A) }
                let byte = raw[index]
                ascii.append(hexTable[Int(byte >> 4)])
                ascii.append(hexTable[Int(byte & 0x0F)])
            }
            return String(decoding: ascii, as: UTF8.self)
        }
    }

    public static func verifyInitProof(
        _ proof: Data,
        enrollmentKey: Data,
        controllerNonce: Data,
        controllerPublicKey: Data,
        controllerID: UUID
    ) -> Bool {
        guard proof.count == proofLength,
              enrollmentKey.count == 32,
              controllerNonce.count == DroneCoreCrypto.keyLength,
              controllerPublicKey.count == DroneCoreCrypto.keyLength
        else { return false }
        var message = initProofDomain
        message.append(controllerNonce)
        message.append(controllerPublicKey)
        message.append(Data(controllerID.uuidString.utf8))
        let expected = Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: enrollmentKey)))
        return constantTimeEqual(proof, expected)
    }

    public static func makeResponseProof(
        enrollmentKey: Data,
        controllerNonce: Data,
        workerNonce: Data,
        controllerPublicKey: Data,
        workerPublicKey: Data,
        controllerID: UUID,
        workerID: UUID
    ) -> Data {
        var message = responseProofDomain
        message.append(controllerNonce)
        message.append(workerNonce)
        message.append(controllerPublicKey)
        message.append(workerPublicKey)
        message.append(Data(controllerID.uuidString.utf8))
        message.append(Data(workerID.uuidString.utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: enrollmentKey)))
    }

    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return lhs.withUnsafeBytes { (left: UnsafeRawBufferPointer) in
            rhs.withUnsafeBytes { (right: UnsafeRawBufferPointer) in
                var diff: UInt8 = 0
                for index in 0 ..< left.count { diff |= left[index] ^ right[index] }
                return diff == 0
            }
        }
    }

    public static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0 ..< count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

/// Wire-exact schema matching `DroneWorkerProfile` in `DroneSessionMessages.swift`.
public struct DronePortableWorkerProfile: Codable, Equatable, Sendable {
    public let physicalMemoryBytes: UInt64
    public let cpuCoreCount: Int
    public let harnesses: [String]
    public let acpAdapters: [String]
    public let maxAgentSlots: Int
    public let maxJobSlots: Int
    public var identityID: UUID?

    public init(
        physicalMemoryBytes: UInt64,
        cpuCoreCount: Int,
        harnesses: [String] = [],
        acpAdapters: [String] = [],
        maxAgentSlots: Int = 4,
        maxJobSlots: Int = 32,
        identityID: UUID? = nil
    ) {
        self.physicalMemoryBytes = physicalMemoryBytes
        self.cpuCoreCount = cpuCoreCount
        self.harnesses = harnesses
        self.acpAdapters = acpAdapters
        self.maxAgentSlots = maxAgentSlots
        self.maxJobSlots = maxJobSlots
        self.identityID = identityID
    }
}

/// Wire-exact schema matching `DroneHello` in `DroneProtocol.swift`.
public struct DronePortableHello: Codable, Equatable, Sendable {
    public var resumeToken: Data?
    public var workerProfile: DronePortableWorkerProfile?
    public let supportedVersions: [UInt16]
    public let capabilities: [String]
    public let selectedVersion: UInt16?
    public var displayName: String?
    public let hostName: String?
    public let hardwareModel: String?
    public let processor: String?

    public static let workerCapabilities = [
        "terminal.v1",
        "terminal.v2",
        "status.v1",
        "tools.v1",
        "tools.v2",
        "fleet.v1",
        "keepalive.v1",
        "pipe.v1",
    ]

    public init(
        supportedVersions: [UInt16] = [1],
        capabilities: [String] = DronePortableHello.workerCapabilities,
        selectedVersion: UInt16? = nil,
        displayName: String? = nil,
        hostName: String? = nil,
        hardwareModel: String? = nil,
        processor: String? = nil,
        workerProfile: DronePortableWorkerProfile? = nil,
        resumeToken: Data? = nil
    ) {
        self.supportedVersions = supportedVersions
        self.capabilities = capabilities
        self.selectedVersion = selectedVersion
        self.displayName = displayName
        self.hostName = hostName
        self.hardwareModel = hardwareModel
        self.processor = processor
        self.workerProfile = workerProfile
        self.resumeToken = resumeToken
    }
}

/// Wire-exact schema matching `DroneFleetTelemetry` in `DroneSessionMessages.swift`
/// consumed by macOS Pilot's `DroneFleetScheduler`.
public struct DronePortableFleetTelemetry: Codable, Equatable, Sendable {
    public let cpuFraction: Double?
    public let memoryFraction: Double?
    public let availableMemoryBytes: UInt64?
    public let workspaceFreeBytes: UInt64?
    public let stateFreeBytes: UInt64?
    public let thermalState: Int
    public let onACPower: Bool?
    public let activeJobs: Int
    public let activeAgentJobs: Int
    public let maxAgentSlots: Int
    public let liveTerminals: Int
    public let attachedTerminals: Int
    public let activePipes: Int
    public let recentOutput: Bool

    public init(
        sample: DroneHostSample,
        activeJobs: Int = 0,
        activeAgentJobs: Int = 0,
        maxAgentSlots: Int = 4,
        liveTerminals: Int = 0,
        attachedTerminals: Int = 0,
        activePipes: Int = 0,
        recentOutput: Bool = false
    ) {
        cpuFraction = sample.cpu
        memoryFraction = sample.memory
        availableMemoryBytes = sample.availableMemory
        workspaceFreeBytes = sample.workspaceFree
        stateFreeBytes = sample.stateFree
        thermalState = min(3, max(0, sample.thermal))
        onACPower = sample.onACPower
        self.activeJobs = activeJobs
        self.activeAgentJobs = activeAgentJobs
        self.maxAgentSlots = maxAgentSlots
        self.liveTerminals = liveTerminals
        self.attachedTerminals = attachedTerminals
        self.activePipes = activePipes
        self.recentOutput = recentOutput
    }
}

/// Wire-exact schema matching `DroneHeartbeatBody` in `DroneSessionMessages.swift`.
public struct DronePortableHeartbeatBody: Codable, Equatable, Sendable {
    public let status: String
    public let activeJobId: String?
    public var restarting: Bool?
    public var telemetry: DronePortableFleetTelemetry?

    private enum CodingKeys: String, CodingKey {
        case status, telemetry, restarting
        case activeJobId = "active_job_id"
    }

    public init(
        status: String,
        activeJobId: String? = nil,
        telemetry: DronePortableFleetTelemetry? = nil,
        restarting: Bool? = nil
    ) {
        self.status = status
        self.activeJobId = activeJobId
        self.telemetry = telemetry
        self.restarting = restarting
    }
}

/// Owner-only `0o600` identity and pinned controller store partitioned per
/// host via `DronePaths` (`/etc/machine-id` on Linux). Refuses silent key
/// substitution (`identityMismatch`) if a paired controller presents a new key.
public final class DronePortableIdentityAndPinStore: @unchecked Sendable {
    private let identityDir: URL
    private let pairingsDir: URL
    private let lock = NSLock()

    public init(paths: DronePaths) {
        identityDir = paths.identity
        pairingsDir = paths.pairings
    }

    public init(identityDirectory: URL, pairingsDirectory: URL) {
        identityDir = identityDirectory
        pairingsDir = pairingsDirectory
    }

    public func loadOrCreatePrivateKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        try lock.withLock {
            try DroneFileSystem.ensurePrivateDirectory(identityDir)
            let url = identityDir.appendingPathComponent("worker-static-key.bin")
            if let existing = try DroneFileSystem.readPrivateRegularFile(at: url, maxBytes: 32) {
                guard existing.count == 32 else { throw DronePortableProtocolError.storageFailed }
                return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: existing)
            }
            let key = Curve25519.KeyAgreement.PrivateKey()
            try DroneFileSystem.writeAtomically(key.rawRepresentation, to: url, mode: 0o600)
            return key
        }
    }

    public func loadOrCreateWorkerID() throws -> UUID {
        try lock.withLock {
            try DroneFileSystem.ensurePrivateDirectory(identityDir)
            let url = identityDir.appendingPathComponent("worker-id.txt")
            if let existing = try DroneFileSystem.readPrivateRegularFile(at: url, maxBytes: 64),
               let text = String(data: existing, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let uuid = UUID(uuidString: text) {
                return uuid
            }
            let uuid = UUID()
            try DroneFileSystem.writeAtomically(Data(uuid.uuidString.utf8), to: url, mode: 0o600)
            return uuid
        }
    }

    public func pinnedControllers() throws -> [UUID: Curve25519.KeyAgreement.PublicKey] {
        try lock.withLock {
            try loadPinsLocked()
        }
    }

    public func pinController(_ publicKey: Curve25519.KeyAgreement.PublicKey, for controllerID: UUID) throws {
        try lock.withLock {
            var pins = try loadPinsLocked()
            if let existing = pins[controllerID],
               !DronePortablePairingAnnouncement.constantTimeEqual(existing.rawRepresentation, publicKey.rawRepresentation) {
                throw DronePortableProtocolError.identityMismatch
            }
            pins[controllerID] = publicKey
            try savePinsLocked(pins)
        }
    }

    public func revokeController(_ controllerID: UUID) throws {
        try lock.withLock {
            var pins = try loadPinsLocked()
            pins.removeValue(forKey: controllerID)
            try savePinsLocked(pins)
        }
    }

    private func loadPinsLocked() throws -> [UUID: Curve25519.KeyAgreement.PublicKey] {
        let url = pairingsDir.appendingPathComponent("pinned-controllers.json")
        guard let data = try DroneFileSystem.readPrivateRegularFile(at: url, maxBytes: 64 * 1_024) else {
            return [:]
        }
        let rawMap = try JSONDecoder().decode([String: String].self, from: data)
        var result: [UUID: Curve25519.KeyAgreement.PublicKey] = [:]
        for (idStr, keyB64) in rawMap {
            guard let id = UUID(uuidString: idStr),
                  let keyData = Data(base64Encoded: keyB64),
                  keyData.count == 32,
                  let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData)
            else { throw DronePortableProtocolError.storageFailed }
            result[id] = key
        }
        return result
    }

    private func savePinsLocked(_ pins: [UUID: Curve25519.KeyAgreement.PublicKey]) throws {
        try DroneFileSystem.ensurePrivateDirectory(pairingsDir)
        let url = pairingsDir.appendingPathComponent("pinned-controllers.json")
        var rawMap: [String: String] = [:]
        for (id, key) in pins {
            rawMap[id.uuidString] = key.rawRepresentation.base64EncodedString()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try DroneFileSystem.writeAtomically(try encoder.encode(rawMap), to: url, mode: 0o600)
    }
}

/// Authenticated encrypted TCP session speaking Made's exact Noise IK +
/// ChaChaPoly `PacketCodec` record framing over `any DroneTransportConnection`.
public final class DronePortableSecureSession: @unchecked Sendable {
    public let peerID: UUID
    public let peerHello: DronePortableHello
    public let negotiatedSuite: DroneKeyExchangeSuite
    private let connection: any DroneTransportConnection
    private let sendLock = NSLock()
    private let receiveLock = NSLock()
    private let cipherLock = NSLock()
    private var cipher: DroneCoreCrypto.RecordCipher
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    public init(
        connection: any DroneTransportConnection,
        peerID: UUID,
        peerHello: DronePortableHello,
        cipher: DroneCoreCrypto.RecordCipher,
        suite: DroneKeyExchangeSuite = .x25519NoiseIKv1
    ) {
        self.connection = connection
        self.peerID = peerID
        self.peerHello = peerHello
        self.cipher = cipher
        negotiatedSuite = suite
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder = enc
    }

    public func sendPlaintext(_ plaintext: Data, timeoutMilliseconds: Int32 = 10_000) throws {
        try sendLock.withLock {
            let packet = try cipherLock.withLock { try cipher.seal(plaintext) }
            try connection.sendRecord(packet, timeoutMilliseconds: timeoutMilliseconds)
        }
    }

    public func receivePlaintext(timeoutMilliseconds: Int32 = 10_000) throws -> Data {
        try receiveLock.withLock {
            let packet = try connection.receiveRecord(
                maxBytes: DroneWireRecordFraming.maxFrameBytes,
                timeoutMilliseconds: timeoutMilliseconds
            )
            return try cipherLock.withLock { try cipher.open(packet) }
        }
    }

    public func sendJSON<T: Encodable>(_ value: T, timeoutMilliseconds: Int32 = 10_000) throws {
        let data = try sendLock.withLock { try encoder.encode(value) }
        try sendPlaintext(data, timeoutMilliseconds: timeoutMilliseconds)
    }

    public func receiveJSON<T: Decodable>(_ type: T.Type, timeoutMilliseconds: Int32 = 10_000) throws -> T {
        let data = try receivePlaintext(timeoutMilliseconds: timeoutMilliseconds)
        return try receiveLock.withLock { try decoder.decode(type, from: data) }
    }

    public func close() {
        connection.close()
    }

    /// Initiator-side pinned Curve25519 Noise IK handshake (matches macOS Pilot's `DroneHandshake.start`).
    public static func connectAsController(
        connection: any DroneTransportConnection,
        controllerPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedWorkerPublicKey: Curve25519.KeyAgreement.PublicKey,
        workerID: UUID,
        hello: DronePortableHello = DronePortableHello(capabilities: DronePortableHello.workerCapabilities)
    ) throws -> DronePortableSecureSession {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let helloBytes = try encoder.encode(hello)
        let started = try DroneCoreCrypto.startInitiator(
            staticPrivateKey: controllerPrivateKey,
            responderStaticPublicKey: pinnedWorkerPublicKey,
            payload: helloBytes
        )
        try connection.sendRecord(started.message, timeoutMilliseconds: 8_000)
        let response = try connection.receiveRecord(
            maxBytes: DroneWireRecordFraming.maxHandshakeBytes,
            timeoutMilliseconds: 8_000
        )
        let opened = try started.pending.receive(response)
        let peerHello = try JSONDecoder().decode(DronePortableHello.self, from: opened.payload)
        guard peerHello.selectedVersion == 1 else { throw DronePortableProtocolError.negotiationFailed }
        let cipher = try DroneCoreCrypto.RecordCipher(
            sendKey: opened.keys.initiatorToResponderKey,
            sendBaseNonce: opened.keys.initiatorToResponderBaseNonce,
            receiveKey: opened.keys.responderToInitiatorKey,
            receiveBaseNonce: opened.keys.responderToInitiatorBaseNonce
        )
        return DronePortableSecureSession(
            connection: connection,
            peerID: workerID,
            peerHello: peerHello,
            cipher: cipher
        )
    }

    /// Responder-side pinned Curve25519 Noise IK handshake (matches macOS Drone's `DroneHandshake.accept`).
    public static func acceptAsWorker(
        connection: any DroneTransportConnection,
        firstRecord: Data,
        workerPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        pinnedControllers: [UUID: Curve25519.KeyAgreement.PublicKey],
        advertisedHello: DronePortableHello
    ) throws -> DronePortableSecureSession {
        let allowed = Array(pinnedControllers.values)
        guard !allowed.isEmpty else { throw DronePortableProtocolError.unauthorizedPeer }
        let responder: DroneCoreCrypto.PendingResponder
        do {
            responder = try DroneCoreCrypto.receiveResponder(
                staticPrivateKey: workerPrivateKey,
                message: firstRecord,
                allowedInitiators: allowed
            )
        } catch DroneCoreCrypto.Error.unauthorizedPeer {
            throw DronePortableProtocolError.unauthorizedPeer
        }
        guard let matchedControllerID = pinnedControllers.first(where: {
            DronePortablePairingAnnouncement.constantTimeEqual($0.value.rawRepresentation, responder.initiatorStaticPublicKey)
        })?.key else {
            throw DronePortableProtocolError.unauthorizedPeer
        }
        let peerHello = try JSONDecoder().decode(DronePortableHello.self, from: responder.initiatorPayload)
        guard peerHello.selectedVersion == nil, peerHello.supportedVersions.contains(1) else {
            throw DronePortableProtocolError.negotiationFailed
        }
        let negotiatedCaps = Set(advertisedHello.capabilities).intersection(peerHello.capabilities).sorted()
        let replyHello = DronePortableHello(
            supportedVersions: [1],
            capabilities: negotiatedCaps,
            selectedVersion: 1,
            displayName: advertisedHello.displayName,
            hostName: advertisedHello.hostName,
            hardwareModel: advertisedHello.hardwareModel,
            processor: advertisedHello.processor,
            workerProfile: negotiatedCaps.contains("fleet.v1") ? advertisedHello.workerProfile : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let responded = try responder.respond(payload: try encoder.encode(replyHello))
        try connection.sendRecord(responded.message, timeoutMilliseconds: 8_000)
        let cipher = try DroneCoreCrypto.RecordCipher(
            sendKey: responded.keys.responderToInitiatorKey,
            sendBaseNonce: responded.keys.responderToInitiatorBaseNonce,
            receiveKey: responded.keys.initiatorToResponderKey,
            receiveBaseNonce: responded.keys.initiatorToResponderBaseNonce
        )
        return DronePortableSecureSession(
            connection: connection,
            peerID: matchedControllerID,
            peerHello: peerHello,
            cipher: cipher
        )
    }
}
