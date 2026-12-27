import CryptoKit
import Darwin
import Foundation
import Security

@_silgen_name("flock")
private func dronePairingFlock(_ fd: Int32, _ operation: Int32) -> Int32

struct DronePeerID: Codable, Hashable, Sendable {
    let rawValue: UUID

    init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }
}

enum DroneRole: String, Codable, Sendable {
    case controller
    case worker
}

enum DronePairingError: Error, Equatable {
    case invalidIdentity
    case invalidPublicKey
    case invalidAnnouncement
    case invalidPairingIndex
    case pinChanged
    case duplicatePeerKey
    case pairingLimit
    case selfPairing
}

struct DroneIdentityStore {
    let role: DroneRole
    private let storage: any PairingSecretStoring

    init(
        role: DroneRole,
        storage: any PairingSecretStoring = KeychainPairingSecretStorage()
    ) {
        self.role = role
        self.storage = storage
    }

    var account: String { "app.blau.drone.identity.\(role.rawValue)" }
    var peerIDAccount: String { "app.blau.drone.identity-peer-id.\(role.rawValue)" }

    func loadOrCreatePeerID() throws -> DronePeerID {
        if let data = try storage.read(account: peerIDAccount),
           let identifier = String(data: data, encoding: .utf8) {
            guard let id = UUID(uuidString: identifier) else { throw DronePairingError.invalidIdentity }
            return DronePeerID(rawValue: id)
        }
        let peerID = DronePeerID()
        let data = Data(peerID.rawValue.uuidString.utf8)
        try storage.write(data, account: peerIDAccount)
        return peerID
    }

    func loadOrCreate() throws -> Curve25519.KeyAgreement.PrivateKey {
        if let data = try storage.read(account: account) {
            guard data.count == NoiseIK.keyLength,
                  let key = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: data)
            else { throw DronePairingError.invalidIdentity }
            return key
        }
        let key = Curve25519.KeyAgreement.PrivateKey()
        try storage.write(key.rawRepresentation, account: account)
        return key
    }

    func rotate() throws -> Curve25519.KeyAgreement.PrivateKey {
        let key = Curve25519.KeyAgreement.PrivateKey()
        try storage.write(key.rawRepresentation, account: account)
        return key
    }
}

struct DronePairingStore {
    let role: DroneRole
    private let storage: any PairingSecretStoring

    init(
        role: DroneRole,
        storage: any PairingSecretStoring = KeychainPairingSecretStorage()
    ) {
        self.role = role
        self.storage = storage
    }

    var indexAccount: String { "app.blau.drone.pairing-index.\(role.rawValue)" }

    func account(for peerID: DronePeerID) -> String {
        "app.blau.drone.pairing.\(role.rawValue).\(peerID.rawValue.uuidString.lowercased())"
    }

    func pairedPeerIDs() throws -> [DronePeerID] {
        guard let data = try storage.read(account: indexAccount) else { return [] }
        guard let peerIDs = try? JSONDecoder().decode([DronePeerID].self, from: data),
              peerIDs.count <= DroneLimits.maxPairedWorkers,
              Set(peerIDs).count == peerIDs.count
        else { throw DronePairingError.invalidPairingIndex }
        return peerIDs
    }

    func pinnedKey(for peerID: DronePeerID) throws -> Curve25519.KeyAgreement.PublicKey? {
        guard let data = try storage.read(account: account(for: peerID)) else { return nil }
        guard data.count == NoiseIK.keyLength,
              let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: data)
        else { throw DronePairingError.invalidPublicKey }
        return key
    }

    func approve(
        _ candidate: Curve25519.KeyAgreement.PublicKey,
        for peerID: DronePeerID,
        replacing expected: Curve25519.KeyAgreement.PublicKey?
    ) throws {
        let current = try pinnedKey(for: peerID)
        guard current?.rawRepresentation == expected?.rawRepresentation else {
            throw DronePairingError.pinChanged
        }
        let peerIDs = try pairedPeerIDs()
        for otherID in peerIDs where otherID != peerID {
            if try pinnedKey(for: otherID)?.rawRepresentation == candidate.rawRepresentation {
                throw DronePairingError.duplicatePeerKey
            }
        }
        if current == nil && !peerIDs.contains(peerID) {
            guard peerIDs.count < DroneLimits.maxPairedWorkers else {
                throw DronePairingError.pairingLimit
            }
        }

        try storage.write(candidate.rawRepresentation, account: account(for: peerID))
        var updated = peerIDs.filter { $0 != peerID }
        updated.append(peerID)
        do {
            try writeIndex(updated)
        } catch {
            if let current {
                try? storage.write(current.rawRepresentation, account: account(for: peerID))
            } else {
                try? storage.delete(account: account(for: peerID))
            }
            throw error
        }
    }

    func storePairKey(_ key: SymmetricKey, for peer: DronePeerID, local: Curve25519.KeyAgreement.PublicKey, remote: Curve25519.KeyAgreement.PublicKey) throws {
        guard try pinnedKey(for: peer)?.rawRepresentation == remote.rawRepresentation, key.bitCount == 256 else { throw DronePairingError.pinChanged }
        var record = local.rawRepresentation + remote.rawRepresentation
        key.withUnsafeBytes { record.append(contentsOf: $0) }
        defer { record.resetBytes(in: 0..<record.count) }
        try storage.write(record, account: account(for: peer) + ".psk2")
    }

    func pairKey(for peer: DronePeerID, local: Curve25519.KeyAgreement.PublicKey, remote: Curve25519.KeyAgreement.PublicKey) throws -> SymmetricKey? {
        guard var record = try storage.read(account: account(for: peer) + ".psk2") else { return nil }
        defer { record.resetBytes(in: 0..<record.count) }
        guard record.count == 96 else { throw DronePairingError.invalidIdentity }
        guard record.prefix(64) == local.rawRepresentation + remote.rawRepresentation else { return nil }
        return record.withUnsafeBytes { SymmetricKey(data: UnsafeRawBufferPointer(rebasing: $0[64..<96])) }
    }

    func revoke(_ peerID: DronePeerID) throws {
        try storage.delete(account: account(for: peerID) + ".psk2")
        try storage.delete(account: account(for: peerID))
        let remaining = try pairedPeerIDs().filter { $0 != peerID }
        try writeIndex(remaining)
    }

    private func writeIndex(_ peerIDs: [DronePeerID]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try storage.write(encoder.encode(peerIDs), account: indexAccount)
    }
}

struct DronePairingRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let peerID: DronePeerID
    let peerPublicKey: Data
    let verificationCode: String
    let isKeyChange: Bool

    init(
        id: UUID = UUID(),
        peerID: DronePeerID,
        peerPublicKey: Data,
        verificationCode: String,
        isKeyChange: Bool
    ) {
        self.id = id
        self.peerID = peerID
        self.peerPublicKey = peerPublicKey
        self.verificationCode = verificationCode
        self.isKeyChange = isKeyChange
    }
}

struct DronePairingAnnouncement: Equatable, Sendable {
    private static let marker = Data("BLAUDRONEPAIR1".utf8)
    private static let enrolledMarker = Data("BLAUDRONEPAIR2".utf8)
    private static let rotatedMarker = Data("BLAUDRONEPAIR3".utf8)
    private static let identifierBytes = 36
    static let proofLength = 32
    static let byteCount = marker.count + 2 * NoiseIK.keyLength + identifierBytes
    static let enrolledByteCount = enrolledMarker.count + 2 * NoiseIK.keyLength + identifierBytes + proofLength
    static let rotatedByteCount = rotatedMarker.count + 2 * NoiseIK.keyLength + identifierBytes + 2 * proofLength

    let publicKey: Curve25519.KeyAgreement.PublicKey
    let nonce: Data
    let senderID: DronePeerID
    let enrollmentProof: Data?
    let rotationProof: Data?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.publicKey.rawRepresentation == rhs.publicKey.rawRepresentation
            && lhs.nonce == rhs.nonce
            && lhs.senderID == rhs.senderID
            && lhs.enrollmentProof == rhs.enrollmentProof
            && lhs.rotationProof == rhs.rotationProof
    }

    init(
        publicKey: Curve25519.KeyAgreement.PublicKey,
        nonce: Data,
        senderID: DronePeerID = DronePeerID(),
        enrollmentProof: Data? = nil,
        rotationProof: Data? = nil
    ) {
        self.publicKey = publicKey
        self.nonce = nonce
        self.senderID = senderID
        self.enrollmentProof = enrollmentProof
        self.rotationProof = rotationProof
    }

    static func make(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        senderID: DronePeerID = DronePeerID(),
        enrollmentProof: Data? = nil,
        rotationProof: Data? = nil,
        random: (Int) -> Data = randomBytes
    ) throws -> DronePairingAnnouncement {
        let nonce = random(NoiseIK.keyLength)
        guard nonce.count == NoiseIK.keyLength else {
            throw DronePairingError.invalidAnnouncement
        }
        if let enrollmentProof, enrollmentProof.count != proofLength {
            throw DronePairingError.invalidAnnouncement
        }
        if let rotationProof, rotationProof.count != proofLength {
            throw DronePairingError.invalidAnnouncement
        }
        if rotationProof != nil, enrollmentProof == nil {
            throw DronePairingError.invalidAnnouncement
        }
        return DronePairingAnnouncement(
            publicKey: localKey.publicKey,
            nonce: nonce,
            senderID: senderID,
            enrollmentProof: enrollmentProof,
            rotationProof: rotationProof
        )
    }

    func encode() throws -> Data {
        guard nonce.count == NoiseIK.keyLength,
              publicKey.rawRepresentation.count == NoiseIK.keyLength
        else { throw DronePairingError.invalidAnnouncement }
        var data: Data
        if let enrollmentProof, let rotationProof {
            guard enrollmentProof.count == Self.proofLength, rotationProof.count == Self.proofLength else {
                throw DronePairingError.invalidAnnouncement
            }
            data = Self.rotatedMarker
            data.append(publicKey.rawRepresentation)
            data.append(nonce)
            data.append(Data(senderID.rawValue.uuidString.utf8))
            data.append(enrollmentProof)
            data.append(rotationProof)
        } else if let enrollmentProof {
            guard enrollmentProof.count == Self.proofLength else {
                throw DronePairingError.invalidAnnouncement
            }
            data = Self.enrolledMarker
            data.append(publicKey.rawRepresentation)
            data.append(nonce)
            data.append(Data(senderID.rawValue.uuidString.utf8))
            data.append(enrollmentProof)
        } else {
            guard rotationProof == nil else { throw DronePairingError.invalidAnnouncement }
            data = Self.marker
            data.append(publicKey.rawRepresentation)
            data.append(nonce)
            data.append(Data(senderID.rawValue.uuidString.utf8))
        }
        return data
    }

    static func decode(_ data: Data) throws -> DronePairingAnnouncement {
        let hasProof: Bool
        let hasRotationProof: Bool
        let markerCount: Int
        if data.count == byteCount, data.starts(with: marker) {
            hasProof = false
            hasRotationProof = false
            markerCount = marker.count
        } else if data.count == enrolledByteCount, data.starts(with: enrolledMarker) {
            hasProof = true
            hasRotationProof = false
            markerCount = enrolledMarker.count
        } else if data.count == rotatedByteCount, data.starts(with: rotatedMarker) {
            hasProof = true
            hasRotationProof = true
            markerCount = rotatedMarker.count
        } else {
            throw DronePairingError.invalidAnnouncement
        }
        let keyStart = markerCount
        let nonceStart = keyStart + NoiseIK.keyLength
        let identifierStart = nonceStart + NoiseIK.keyLength
        let identifierEnd = identifierStart + identifierBytes
        let keyData = data.subdata(in: keyStart ..< nonceStart)
        let nonce = data.subdata(in: nonceStart ..< identifierStart)
        let identifier = String(decoding: data.subdata(in: identifierStart ..< identifierEnd), as: UTF8.self)
        let proof: Data?
        let rotationProof: Data?
        if hasRotationProof {
            let proofEnd = identifierEnd + proofLength
            proof = data.subdata(in: identifierEnd ..< proofEnd)
            rotationProof = data.subdata(in: proofEnd ..< data.count)
        } else if hasProof {
            proof = data.subdata(in: identifierEnd ..< data.count)
            rotationProof = nil
        } else {
            proof = nil
            rotationProof = nil
        }
        guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData),
              let senderID = UUID(uuidString: identifier)
        else { throw DronePairingError.invalidPublicKey }
        return DronePairingAnnouncement(
            publicKey: key,
            nonce: nonce,
            senderID: DronePeerID(rawValue: senderID),
            enrollmentProof: proof,
            rotationProof: rotationProof
        )
    }

    func request(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        peerID: DronePeerID,
        existingPin: Curve25519.KeyAgreement.PublicKey?,
        id: UUID = UUID()
    ) throws -> DronePairingRequest {
        guard publicKey.rawRepresentation != localKey.publicKey.rawRepresentation else {
            throw DronePairingError.selfPairing
        }
        let local = localKey.publicKey.rawRepresentation.base64EncodedString()
        let peer = publicKey.rawRepresentation.base64EncodedString()
        guard let code = PeerSyncAuthenticator.pairingCode(local: local, peer: peer) else {
            throw DronePairingError.invalidPublicKey
        }
        return DronePairingRequest(
            id: id,
            peerID: peerID,
            peerPublicKey: publicKey.rawRepresentation,
            verificationCode: code,
            isKeyChange: existingPin?.rawRepresentation != publicKey.rawRepresentation
                && existingPin != nil
        )
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess {
            return Data(bytes)
        }
        var generator = SystemRandomNumberGenerator()
        return Data((0 ..< count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

struct DroneTrustedPeerPolicy: Sendable {
    let controllerID: DronePeerID
    let publicKey: Curve25519.KeyAgreement.PublicKey
    let enrollmentKey: Data?
    let enrollmentTokenID: UUID?
    let enrollmentExpiresAt: Date?
    let hostBindingHash: Data?

    init(
        controllerID: DronePeerID,
        publicKey: Curve25519.KeyAgreement.PublicKey,
        enrollmentKey: Data? = nil,
        enrollmentTokenID: UUID? = nil,
        enrollmentExpiresAt: Date? = nil,
        hostBindingHash: Data? = nil
    ) {
        self.controllerID = controllerID
        self.publicKey = publicKey
        self.enrollmentKey = enrollmentKey
        self.enrollmentTokenID = enrollmentTokenID
        self.enrollmentExpiresAt = enrollmentExpiresAt
        self.hostBindingHash = hostBindingHash
    }
}

enum DroneFleetEnrollment {
    static let tokenPrefix = "blau-drone-enroll-v1:"
    static let tokenV2Prefix = "blau-drone-enroll-v2:"
    static let tokenVersion: UInt8 = 1
    static let tokenV2Version: UInt8 = 2
    static let enrollmentKeyLength = 32
    static let fleetTagHexLength = 16
    static let defaultV2Lifetime: TimeInterval = 900
    static let maximumV2Lifetime: TimeInterval = 24 * 60 * 60
    private static let tokenPayloadBytes = 1 + 16 + NoiseIK.keyLength + enrollmentKeyLength
    private static let tokenV2UnboundPayloadBytes = 1 + 1 + 16 + NoiseIK.keyLength + 16 + 8 + enrollmentKeyLength
    private static let tokenV2BoundPayloadBytes = tokenV2UnboundPayloadBytes + 32
    private static let tokenV2FlagHostBound: UInt8 = 1 << 0
    private static let fleetTagDomain = Data("BLAUDRONEFLEET1".utf8)
    private static let hostBindingDomain = Data("BLAUDRONEHOST1".utf8)
    private static let enrollV2InfoDomain = Data("BLAUDRONEENROLL2".utf8)
    private static let initProofDomain = Data("BLAUDRONEPAIR2-INIT".utf8)
    private static let responseProofDomain = Data("BLAUDRONEPAIR2-RESP".utf8)
    private static let rotationKeyDomain = Data("BLAUDRONEROTATE1-KEY".utf8)
    private static let rotationProofDomain = Data("BLAUDRONEROTATE1-PROOF".utf8)

    struct TokenPayload: Equatable, Sendable {
        let version: UInt8
        let controllerID: DronePeerID
        let controllerPublicKey: Data
        let enrollmentKey: Data
        let tokenID: UUID?
        let expiresAt: Date?
        let hostBindingHash: Data?

        init(
            version: UInt8 = 1,
            controllerID: DronePeerID,
            controllerPublicKey: Data,
            enrollmentKey: Data,
            tokenID: UUID? = nil,
            expiresAt: Date? = nil,
            hostBindingHash: Data? = nil
        ) {
            self.version = version
            self.controllerID = controllerID
            self.controllerPublicKey = controllerPublicKey
            self.enrollmentKey = enrollmentKey
            self.tokenID = tokenID
            self.expiresAt = expiresAt
            self.hostBindingHash = hostBindingHash
        }
    }

    static func hostBindingHash(for host: String) -> Data? {
        var canonical = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while canonical.hasSuffix(".") { canonical.removeLast() }
        guard !canonical.isEmpty,
              canonical.utf8.count <= 253,
              canonical.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
        else { return nil }
        var input = hostBindingDomain
        input.append(Data(canonical.utf8))
        return Data(SHA256.hash(data: input))
    }

    static func deriveEnrollmentKey(
        fleetMasterKey: Data,
        tokenID: UUID,
        hostBindingHash: Data? = nil
    ) throws -> Data {
        guard fleetMasterKey.count == enrollmentKeyLength else {
            throw DronePairingError.invalidAnnouncement
        }
        if let hostBindingHash, hostBindingHash.count != 32 {
            throw DronePairingError.invalidAnnouncement
        }
        var salt = Data()
        salt.reserveCapacity(16)
        withUnsafeBytes(of: tokenID.uuid) { salt.append(contentsOf: $0) }
        var info = enrollV2InfoDomain
        if let hostBindingHash { info.append(hostBindingHash) }
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: fleetMasterKey),
            salt: salt,
            info: info,
            outputByteCount: enrollmentKeyLength
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    static func encodeToken(
        controllerID: DronePeerID,
        controllerPublicKey: Curve25519.KeyAgreement.PublicKey,
        enrollmentKey: Data
    ) throws -> String {
        guard enrollmentKey.count == enrollmentKeyLength,
              controllerPublicKey.rawRepresentation.count == NoiseIK.keyLength
        else { throw DronePairingError.invalidAnnouncement }
        var raw = Data()
        raw.reserveCapacity(tokenPayloadBytes)
        raw.append(tokenVersion)
        withUnsafeBytes(of: controllerID.rawValue.uuid) { raw.append(contentsOf: $0) }
        raw.append(controllerPublicKey.rawRepresentation)
        raw.append(enrollmentKey)
        return tokenPrefix + encodeBase64URL(raw)
    }

    static func encodeV2Token(
        controllerID: DronePeerID,
        controllerPublicKey: Curve25519.KeyAgreement.PublicKey,
        fleetMasterKey: Data,
        tokenID: UUID = UUID(),
        expiresAt: Date,
        hostBinding: String? = nil
    ) throws -> (token: String, derivedEnrollmentKey: Data, hostBindingHash: Data?) {
        guard fleetMasterKey.count == enrollmentKeyLength,
              controllerPublicKey.rawRepresentation.count == NoiseIK.keyLength
        else { throw DronePairingError.invalidAnnouncement }
        let rawExpiry = expiresAt.timeIntervalSince1970
        guard rawExpiry.isFinite, rawExpiry > 0, rawExpiry <= Double(Int64.max) else {
            throw DronePairingError.invalidAnnouncement
        }
        let expirySeconds = Int64(rawExpiry.rounded(.down))
        guard expirySeconds > 0 else { throw DronePairingError.invalidAnnouncement }
        let bindingHash: Data?
        if let hostBinding {
            guard let hashed = hostBindingHash(for: hostBinding) else {
                throw DronePairingError.invalidAnnouncement
            }
            bindingHash = hashed
        } else {
            bindingHash = nil
        }
        let derivedKey = try deriveEnrollmentKey(
            fleetMasterKey: fleetMasterKey,
            tokenID: tokenID,
            hostBindingHash: bindingHash
        )
        var raw = Data()
        raw.reserveCapacity(bindingHash == nil ? tokenV2UnboundPayloadBytes : tokenV2BoundPayloadBytes)
        raw.append(tokenV2Version)
        raw.append(bindingHash == nil ? 0 : tokenV2FlagHostBound)
        withUnsafeBytes(of: controllerID.rawValue.uuid) { raw.append(contentsOf: $0) }
        raw.append(controllerPublicKey.rawRepresentation)
        withUnsafeBytes(of: tokenID.uuid) { raw.append(contentsOf: $0) }
        var bigExpiry = UInt64(bitPattern: expirySeconds).bigEndian
        withUnsafeBytes(of: &bigExpiry) { raw.append(contentsOf: $0) }
        raw.append(derivedKey)
        if let bindingHash { raw.append(bindingHash) }
        return (tokenV2Prefix + encodeBase64URL(raw), derivedKey, bindingHash)
    }

    static func decodeToken(
        _ rawToken: String,
        now: Date = Date(),
        expectedHostBindings: [String]? = nil
    ) throws -> TokenPayload {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(tokenV2Prefix) {
            return try decodeV2Token(trimmed, now: now, expectedHostBindings: expectedHostBindings)
        }
        guard trimmed.hasPrefix(tokenPrefix),
              let decoded = decodeBase64URL(String(trimmed.dropFirst(tokenPrefix.count))),
              decoded.count == tokenPayloadBytes,
              decoded[decoded.startIndex] == tokenVersion
        else { throw DronePairingError.invalidAnnouncement }
        let controllerID = DronePeerID(rawValue: readUUID(decoded, at: 1))
        let pubKeyData = decoded.subdata(in: 17 ..< 49)
        let enrollmentKey = decoded.subdata(in: 49 ..< 81)
        guard (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pubKeyData)) != nil else {
            throw DronePairingError.invalidPublicKey
        }
        return TokenPayload(
            version: tokenVersion,
            controllerID: controllerID,
            controllerPublicKey: pubKeyData,
            enrollmentKey: enrollmentKey
        )
    }

    static func decodeV2Token(
        _ rawToken: String,
        now: Date = Date(),
        expectedHostBindings: [String]? = nil
    ) throws -> TokenPayload {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(tokenV2Prefix),
              let decoded = decodeBase64URL(String(trimmed.dropFirst(tokenV2Prefix.count))),
              decoded.count == tokenV2UnboundPayloadBytes || decoded.count == tokenV2BoundPayloadBytes,
              decoded[decoded.startIndex] == tokenV2Version
        else { throw DronePairingError.invalidAnnouncement }
        let flags = decoded[decoded.startIndex + 1]
        guard (flags & ~tokenV2FlagHostBound) == 0 else {
            throw DronePairingError.invalidAnnouncement
        }
        let hasHostBinding = (flags & tokenV2FlagHostBound) != 0
        guard decoded.count == (hasHostBinding ? tokenV2BoundPayloadBytes : tokenV2UnboundPayloadBytes) else {
            throw DronePairingError.invalidAnnouncement
        }
        let controllerID = DronePeerID(rawValue: readUUID(decoded, at: 2))
        let pubKeyData = decoded.subdata(in: 18 ..< 50)
        guard (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pubKeyData)) != nil else {
            throw DronePairingError.invalidPublicKey
        }
        let tokenID = readUUID(decoded, at: 50)
        let expirySeconds = readBEInt64(decoded, at: 66)
        guard expirySeconds > 0 else { throw DronePairingError.invalidAnnouncement }
        let expiresAt = Date(timeIntervalSince1970: TimeInterval(expirySeconds))
        guard expiresAt > now else { throw DronePairingError.invalidAnnouncement }
        let enrollmentKey = decoded.subdata(in: 74 ..< 106)
        let bindingHash = hasHostBinding ? decoded.subdata(in: 106 ..< 138) : nil
        if let bindingHash, let expectedHostBindings {
            let matched = expectedHostBindings.contains { candidate in
                guard let hash = hostBindingHash(for: candidate) else { return false }
                return constantTimeEqual(bindingHash, hash)
            }
            guard matched else { throw DronePairingError.invalidAnnouncement }
        }
        return TokenPayload(
            version: tokenV2Version,
            controllerID: controllerID,
            controllerPublicKey: pubKeyData,
            enrollmentKey: enrollmentKey,
            tokenID: tokenID,
            expiresAt: expiresAt,
            hostBindingHash: bindingHash
        )
    }

    static func rotationProof(
        priorWorkerStaticKey: Curve25519.KeyAgreement.PrivateKey,
        controllerPublicKey: Curve25519.KeyAgreement.PublicKey,
        controllerNonce: Data,
        workerNonce: Data,
        newWorkerPublicKey: Data,
        controllerID: DronePeerID,
        workerID: DronePeerID
    ) throws -> Data {
        guard controllerNonce.count == NoiseIK.keyLength,
              workerNonce.count == NoiseIK.keyLength,
              newWorkerPublicKey.count == NoiseIK.keyLength
        else { throw DronePairingError.invalidAnnouncement }
        let shared = try priorWorkerStaticKey.sharedSecretFromKeyAgreement(with: controllerPublicKey)
        let salt = controllerNonce + workerNonce
        let macKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: rotationKeyDomain,
            outputByteCount: 32
        )
        var message = rotationProofDomain
        message.append(controllerNonce)
        message.append(workerNonce)
        message.append(controllerPublicKey.rawRepresentation)
        message.append(priorWorkerStaticKey.publicKey.rawRepresentation)
        message.append(newWorkerPublicKey)
        message.append(Data(controllerID.rawValue.uuidString.utf8))
        message.append(Data(workerID.rawValue.uuidString.utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: macKey))
    }

    static func verifyRotationProof(
        _ proof: Data,
        controllerStaticKey: Curve25519.KeyAgreement.PrivateKey,
        priorWorkerPublicKey: Curve25519.KeyAgreement.PublicKey,
        controllerNonce: Data,
        workerNonce: Data,
        newWorkerPublicKey: Data,
        controllerID: DronePeerID,
        workerID: DronePeerID
    ) -> Bool {
        guard proof.count == DronePairingAnnouncement.proofLength,
              controllerNonce.count == NoiseIK.keyLength,
              workerNonce.count == NoiseIK.keyLength,
              newWorkerPublicKey.count == NoiseIK.keyLength,
              let shared = try? controllerStaticKey.sharedSecretFromKeyAgreement(with: priorWorkerPublicKey)
        else { return false }
        let salt = controllerNonce + workerNonce
        let macKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: rotationKeyDomain,
            outputByteCount: 32
        )
        var message = rotationProofDomain
        message.append(controllerNonce)
        message.append(workerNonce)
        message.append(controllerStaticKey.publicKey.rawRepresentation)
        message.append(priorWorkerPublicKey.rawRepresentation)
        message.append(newWorkerPublicKey)
        message.append(Data(controllerID.rawValue.uuidString.utf8))
        message.append(Data(workerID.rawValue.uuidString.utf8))
        let expected = Data(HMAC<SHA256>.authenticationCode(for: message, using: macKey))
        return constantTimeEqual(proof, expected)
    }

    private static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ raw: String) -> Data? {
        guard !raw.isEmpty else { return nil }
        var base64 = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }

    private static func readUUID(_ data: Data, at offset: Int) -> UUID {
        let base = data.startIndex + offset
        let uuidBytes: uuid_t = (
            data[base], data[base + 1], data[base + 2], data[base + 3],
            data[base + 4], data[base + 5], data[base + 6], data[base + 7],
            data[base + 8], data[base + 9], data[base + 10], data[base + 11],
            data[base + 12], data[base + 13], data[base + 14], data[base + 15]
        )
        return UUID(uuid: uuidBytes)
    }

    private static func readBEInt64(_ data: Data, at offset: Int) -> Int64 {
        let base = data.startIndex + offset
        var value: UInt64 = 0
        for index in 0 ..< 8 {
            value = (value << 8) | UInt64(data[base + index])
        }
        return Int64(bitPattern: value)
    }

    static func fleetTag(for enrollmentKey: Data) -> String? {
        guard enrollmentKey.count == enrollmentKeyLength else { return nil }
        var input = fleetTagDomain
        input.append(enrollmentKey)
        let digest = SHA256.hash(data: input)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func isValidFleetTag(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard bytes.count == fleetTagHexLength else { return false }
        return bytes.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }

    static func initProof(
        enrollmentKey: Data,
        controllerNonce: Data,
        controllerPublicKey: Data,
        controllerID: DronePeerID
    ) throws -> Data {
        guard enrollmentKey.count == enrollmentKeyLength,
              controllerNonce.count == NoiseIK.keyLength,
              controllerPublicKey.count == NoiseIK.keyLength
        else { throw DronePairingError.invalidAnnouncement }
        var message = initProofDomain
        message.append(controllerNonce)
        message.append(controllerPublicKey)
        message.append(Data(controllerID.rawValue.uuidString.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: enrollmentKey))
        return Data(mac)
    }

    static func verifyInitProof(
        _ proof: Data,
        enrollmentKey: Data,
        controllerNonce: Data,
        controllerPublicKey: Data,
        controllerID: DronePeerID
    ) -> Bool {
        guard proof.count == DronePairingAnnouncement.proofLength,
              let expected = try? initProof(
                  enrollmentKey: enrollmentKey,
                  controllerNonce: controllerNonce,
                  controllerPublicKey: controllerPublicKey,
                  controllerID: controllerID
              )
        else { return false }
        return constantTimeEqual(proof, expected)
    }

    static func responseProof(
        enrollmentKey: Data,
        controllerNonce: Data,
        workerNonce: Data,
        controllerPublicKey: Data,
        workerPublicKey: Data,
        controllerID: DronePeerID,
        workerID: DronePeerID
    ) throws -> Data {
        guard enrollmentKey.count == enrollmentKeyLength,
              controllerNonce.count == NoiseIK.keyLength,
              workerNonce.count == NoiseIK.keyLength,
              controllerPublicKey.count == NoiseIK.keyLength,
              workerPublicKey.count == NoiseIK.keyLength
        else { throw DronePairingError.invalidAnnouncement }
        var message = responseProofDomain
        message.append(controllerNonce)
        message.append(workerNonce)
        message.append(controllerPublicKey)
        message.append(workerPublicKey)
        message.append(Data(controllerID.rawValue.uuidString.utf8))
        message.append(Data(workerID.rawValue.uuidString.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: enrollmentKey))
        return Data(mac)
    }

    static func verifyResponseProof(
        _ proof: Data,
        enrollmentKey: Data,
        controllerNonce: Data,
        workerNonce: Data,
        controllerPublicKey: Data,
        workerPublicKey: Data,
        controllerID: DronePeerID,
        workerID: DronePeerID
    ) -> Bool {
        guard proof.count == DronePairingAnnouncement.proofLength,
              let expected = try? responseProof(
                  enrollmentKey: enrollmentKey,
                  controllerNonce: controllerNonce,
                  workerNonce: workerNonce,
                  controllerPublicKey: controllerPublicKey,
                  workerPublicKey: workerPublicKey,
                  controllerID: controllerID,
                  workerID: workerID
              )
        else { return false }
        return constantTimeEqual(proof, expected)
    }

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        lhs.withUnsafeBytes { leftRaw in
            rhs.withUnsafeBytes { rightRaw in
                let left = leftRaw.bindMemory(to: UInt8.self)
                let right = rightRaw.bindMemory(to: UInt8.self)
                for index in 0 ..< left.count {
                    diff |= left[index] ^ right[index]
                }
            }
        }
        return diff == 0
    }
}

struct DroneFleetEnrollmentKeyStore {
    static let account = "app.blau.drone.fleet-enrollment-key.controller"
    private let storage: any PairingSecretStoring

    init(storage: any PairingSecretStoring = KeychainPairingSecretStorage()) {
        self.storage = storage
    }

    func load() throws -> Data? {
        guard let data = try storage.read(account: Self.account) else { return nil }
        guard data.count == DroneFleetEnrollment.enrollmentKeyLength else {
            throw DronePairingError.invalidIdentity
        }
        return data
    }

    func loadOrCreate() throws -> Data {
        if let existing = try load() { return existing }
        let key = DronePairingAnnouncement.randomBytes(DroneFleetEnrollment.enrollmentKeyLength)
        try storage.write(key, account: Self.account)
        return key
    }

    func rotate() throws -> Data {
        let key = DronePairingAnnouncement.randomBytes(DroneFleetEnrollment.enrollmentKeyLength)
        try storage.write(key, account: Self.account)
        return key
    }

    func delete() throws {
        try storage.delete(account: Self.account)
    }
}

/// Private `0700`/`0600` file-backed pairing & identity store so headless workers
/// and rebuilt apps survive macOS reboots and upgrades without login-Keychain locks
/// or binary-ACL prompts. Optionally performs a one-time migration from legacy
/// `KeychainPairingSecretStorage` on first read.
final class DroneFilePairingStorage: PairingSecretStoring, @unchecked Sendable {
    private static let maxRecordBytes = 64 * 1_024
    private static let migrationMarkerName = ".legacy-keychain-migrated"

    private let identityDirectory: URL
    private let pairingsDirectory: URL
    private let legacyFallback: (any PairingSecretStoring)?
    private let lock = NSLock()

    init(
        identityDirectory: URL,
        pairingsDirectory: URL,
        legacyFallback: (any PairingSecretStoring)? = nil
    ) {
        self.identityDirectory = identityDirectory.standardizedFileURL
        self.pairingsDirectory = pairingsDirectory.standardizedFileURL
        self.legacyFallback = legacyFallback
    }

    func read(account: String) throws -> Data? {
        try lock.withLock {
            let fileURL = try resolvedURL(for: account)
            let directory = fileURL.deletingLastPathComponent()
            if try verifyPrivateDirectoryIfPresent(directory) {
                if let data = try withFileLock(in: directory, exclusive: false, body: {
                    try readPrivateFileIfPresentUnlocked(at: fileURL)
                }) {
                    return data
                }
            }
            guard let legacyFallback, !hasMigrationMarker() else { return nil }
            guard let migrated = try legacyFallback.read(account: account) else { return nil }
            try ensurePrivateDirectory(directory)
            try withFileLock(in: directory, exclusive: true) {
                try writePrivateFileAtomicallyUnlocked(migrated, to: fileURL)
            }
            return migrated
        }
    }

    func write(_ data: Data, account: String) throws {
        guard data.count <= Self.maxRecordBytes else { throw DronePairingError.invalidIdentity }
        try lock.withLock {
            let fileURL = try resolvedURL(for: account)
            let directory = fileURL.deletingLastPathComponent()
            try ensurePrivateDirectory(directory)
            try withFileLock(in: directory, exclusive: true) {
                try writePrivateFileAtomicallyUnlocked(data, to: fileURL)
            }
        }
    }

    func delete(account: String) throws {
        try lock.withLock {
            let fileURL = try resolvedURL(for: account)
            let directory = fileURL.deletingLastPathComponent()
            if try verifyPrivateDirectoryIfPresent(directory) {
                try withFileLock(in: directory, exclusive: true) {
                    try deletePrivateFileIfPresentUnlocked(at: fileURL)
                }
            }
            if let legacyFallback {
                try? legacyFallback.delete(account: account)
            }
        }
    }

    /// Migrates all known legacy Keychain accounts for `role` into private `0600`
    /// files once, then records a migration marker so subsequent boots never touch
    /// the login Keychain.
    @discardableResult
    func migrateLegacyAccountsIfNeeded(role: DroneRole) -> Bool {
        lock.withLock {
            guard let legacyFallback, !hasMigrationMarker() else { return true }
            let identityStore = DroneIdentityStore(role: role, storage: legacyFallback)
            let pairingStore = DronePairingStore(role: role, storage: legacyFallback)
            var accounts = [
                identityStore.account,
                identityStore.peerIDAccount,
                pairingStore.indexAccount,
            ]
            if role == .controller {
                accounts.append(DroneFleetEnrollmentKeyStore.account)
            }
            var allSucceeded = true
            var indexData: Data?
            for account in accounts {
                do {
                    let fileURL = try resolvedURL(for: account)
                    let directory = fileURL.deletingLastPathComponent()
                    try ensurePrivateDirectory(directory)
                    if let existing = try withFileLock(in: directory, exclusive: false, body: {
                        try readPrivateFileIfPresentUnlocked(at: fileURL)
                    }) {
                        if account == pairingStore.indexAccount { indexData = existing }
                        continue
                    }
                    if let legacyData = try legacyFallback.read(account: account) {
                        try withFileLock(in: directory, exclusive: true) {
                            try writePrivateFileAtomicallyUnlocked(legacyData, to: fileURL)
                        }
                        if account == pairingStore.indexAccount { indexData = legacyData }
                    }
                } catch {
                    allSucceeded = false
                }
            }
            if let indexData, let peerIDs = try? JSONDecoder().decode([DronePeerID].self, from: indexData) {
                for peerID in peerIDs.prefix(DroneLimits.maxPairedWorkers) {
                    let account = pairingStore.account(for: peerID)
                    do {
                        let fileURL = try resolvedURL(for: account)
                        let directory = fileURL.deletingLastPathComponent()
                        try ensurePrivateDirectory(directory)
                        let alreadyPresent = try withFileLock(in: directory, exclusive: false) {
                            try readPrivateFileIfPresentUnlocked(at: fileURL) != nil
                        }
                        if alreadyPresent { continue }
                        if let legacyData = try legacyFallback.read(account: account) {
                            try withFileLock(in: directory, exclusive: true) {
                                try writePrivateFileAtomicallyUnlocked(legacyData, to: fileURL)
                            }
                        }
                    } catch {
                        allSucceeded = false
                    }
                }
            }
            if allSucceeded {
                try? writeMigrationMarker()
            }
            return allSucceeded
        }
    }

    private func hasMigrationMarker() -> Bool {
        let marker = pairingsDirectory.appendingPathComponent(Self.migrationMarkerName)
        let fd = Darwin.open(marker.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        return Darwin.fstat(fd, &info) == 0
            && (info.st_mode & S_IFMT) == S_IFREG
            && info.st_uid == getuid()
            && info.st_mode & 0o077 == 0
    }

    private func writeMigrationMarker() throws {
        try ensurePrivateDirectory(pairingsDirectory)
        let marker = pairingsDirectory.appendingPathComponent(Self.migrationMarkerName)
        try withFileLock(in: pairingsDirectory, exclusive: true) {
            try writePrivateFileAtomicallyUnlocked(Data("v1\n".utf8), to: marker)
        }
    }

    private func resolvedURL(for account: String) throws -> URL {
        let bytes = Array(account.utf8)
        guard (1 ... 128).contains(bytes.count),
              !account.contains(".."),
              bytes.allSatisfy({
                  (48 ... 57).contains($0) || (65 ... 90).contains($0)
                      || (97 ... 122).contains($0) || $0 == 46 || $0 == 45 || $0 == 95
              })
        else { throw DronePairingError.invalidIdentity }
        let directory: URL
        if account.hasPrefix("app.blau.drone.identity") || account == DroneFleetEnrollmentKeyStore.account {
            directory = identityDirectory
        } else {
            directory = pairingsDirectory
        }
        return directory.appendingPathComponent("\(account).bin")
    }

    private func verifyPrivateDirectoryIfPresent(_ directory: URL) throws -> Bool {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return false }
            throw DronePairingError.invalidIdentity
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0
        else { throw DronePairingError.invalidIdentity }
        return true
    }

    private func ensurePrivateDirectory(_ directory: URL) throws {
        let existingFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if existingFD >= 0 {
            defer { _ = Darwin.close(existingFD) }
            var info = stat()
            guard Darwin.fstat(existingFD, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0
            else { throw DronePairingError.invalidIdentity }
            if info.st_mode & 0o7777 != 0o700 {
                guard Darwin.fchmod(existingFD, 0o700) == 0 else { throw DronePairingError.invalidIdentity }
            }
            return
        }
        guard errno == ENOENT else { throw DronePairingError.invalidIdentity }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let createdFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard createdFD >= 0 else { throw DronePairingError.invalidIdentity }
        defer { _ = Darwin.close(createdFD) }
        var info = stat()
        guard Darwin.fstat(createdFD, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(),
              Darwin.fchmod(createdFD, 0o700) == 0
        else { throw DronePairingError.invalidIdentity }
    }

    private func withFileLock<T>(
        in directory: URL,
        exclusive: Bool,
        body: () throws -> T
    ) throws -> T {
        let lockURL = directory.appendingPathComponent(".storage.lock")
        let fd = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DronePairingError.invalidIdentity }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              Darwin.fchmod(fd, 0o600) == 0
        else { throw DronePairingError.invalidIdentity }
        let operation = exclusive ? LOCK_EX : LOCK_SH
        while dronePairingFlock(fd, operation) != 0 {
            if errno == EINTR { continue }
            throw DronePairingError.invalidIdentity
        }
        defer { _ = dronePairingFlock(fd, LOCK_UN) }
        return try body()
    }

    private func readPrivateFileIfPresentUnlocked(at url: URL) throws -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw DronePairingError.invalidIdentity
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0,
              info.st_size >= 0,
              info.st_size <= Int64(Self.maxRecordBytes)
        else { throw DronePairingError.invalidIdentity }
        var data = Data()
        data.reserveCapacity(min(Int(info.st_size), Self.maxRecordBytes))
        var buffer = [UInt8](repeating: 0, count: 8_192)
        while true {
            let remaining = Self.maxRecordBytes - data.count + 1
            let readSize = min(buffer.count, remaining)
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, readSize)
            }
            if bytesRead > 0 {
                guard data.count + bytesRead <= Self.maxRecordBytes else {
                    throw DronePairingError.invalidIdentity
                }
                data.append(contentsOf: buffer.prefix(bytesRead))
            } else if bytesRead == 0 {
                return data
            } else if errno == EINTR {
                continue
            } else {
                throw DronePairingError.invalidIdentity
            }
        }
    }

    private func writePrivateFileAtomicallyUnlocked(_ data: Data, to url: URL) throws {
        let parentDir = url.deletingLastPathComponent()
        let temporary = parentDir
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        var fd = Darwin.open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard fd >= 0 else { throw DronePairingError.invalidIdentity }
        do {
            guard Darwin.fchmod(fd, 0o600) == 0 else { throw DronePairingError.invalidIdentity }
            if !data.isEmpty {
                try data.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { throw DronePairingError.invalidIdentity }
                    var written = 0
                    while written < data.count {
                        let count = Darwin.write(fd, base.advanced(by: written), data.count - written)
                        if count < 0, errno == EINTR { continue }
                        guard count > 0 else { throw DronePairingError.invalidIdentity }
                        written += count
                    }
                }
            }
            guard Darwin.fsync(fd) == 0 else { throw DronePairingError.invalidIdentity }
            let closed = Darwin.close(fd)
            fd = -1
            guard closed == 0, Darwin.rename(temporary.path, url.path) == 0 else {
                throw DronePairingError.invalidIdentity
            }
            let dirFD = Darwin.open(parentDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if dirFD >= 0 {
                defer { _ = Darwin.close(dirFD) }
                _ = Darwin.fsync(dirFD)
            }
        } catch {
            if fd >= 0 { _ = Darwin.close(fd) }
            _ = Darwin.unlink(temporary.path)
            throw error
        }
    }

    private func deletePrivateFileIfPresentUnlocked(at url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return }
            throw DronePairingError.invalidIdentity
        }
        var info = stat()
        let valid = Darwin.fstat(fd, &info) == 0
            && (info.st_mode & S_IFMT) == S_IFREG
            && info.st_uid == getuid()
        _ = Darwin.close(fd)
        guard valid else { throw DronePairingError.invalidIdentity }
        guard Darwin.unlink(url.path) == 0 || errno == ENOENT else {
            throw DronePairingError.invalidIdentity
        }
        let dirFD = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dirFD >= 0 {
            defer { _ = Darwin.close(dirFD) }
            _ = Darwin.fsync(dirFD)
        }
    }
}
