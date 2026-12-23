import CryptoKit
import Darwin
import Foundation
import Security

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

    func revoke(_ peerID: DronePeerID) throws {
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
    private static let identifierBytes = 36
    static let proofLength = 32
    static let byteCount = marker.count + 2 * NoiseIK.keyLength + identifierBytes
    static let enrolledByteCount = enrolledMarker.count + 2 * NoiseIK.keyLength + identifierBytes + proofLength

    let publicKey: Curve25519.KeyAgreement.PublicKey
    let nonce: Data
    let senderID: DronePeerID
    let enrollmentProof: Data?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.publicKey.rawRepresentation == rhs.publicKey.rawRepresentation
            && lhs.nonce == rhs.nonce
            && lhs.senderID == rhs.senderID
            && lhs.enrollmentProof == rhs.enrollmentProof
    }

    init(
        publicKey: Curve25519.KeyAgreement.PublicKey,
        nonce: Data,
        senderID: DronePeerID = DronePeerID(),
        enrollmentProof: Data? = nil
    ) {
        self.publicKey = publicKey
        self.nonce = nonce
        self.senderID = senderID
        self.enrollmentProof = enrollmentProof
    }

    static func make(
        localKey: Curve25519.KeyAgreement.PrivateKey,
        senderID: DronePeerID = DronePeerID(),
        enrollmentProof: Data? = nil,
        random: (Int) -> Data = randomBytes
    ) throws -> DronePairingAnnouncement {
        let nonce = random(NoiseIK.keyLength)
        guard nonce.count == NoiseIK.keyLength else {
            throw DronePairingError.invalidAnnouncement
        }
        if let enrollmentProof, enrollmentProof.count != proofLength {
            throw DronePairingError.invalidAnnouncement
        }
        return DronePairingAnnouncement(
            publicKey: localKey.publicKey,
            nonce: nonce,
            senderID: senderID,
            enrollmentProof: enrollmentProof
        )
    }

    func encode() throws -> Data {
        guard nonce.count == NoiseIK.keyLength,
              publicKey.rawRepresentation.count == NoiseIK.keyLength
        else { throw DronePairingError.invalidAnnouncement }
        var data: Data
        if let enrollmentProof {
            guard enrollmentProof.count == Self.proofLength else {
                throw DronePairingError.invalidAnnouncement
            }
            data = Self.enrolledMarker
            data.append(publicKey.rawRepresentation)
            data.append(nonce)
            data.append(Data(senderID.rawValue.uuidString.utf8))
            data.append(enrollmentProof)
        } else {
            data = Self.marker
            data.append(publicKey.rawRepresentation)
            data.append(nonce)
            data.append(Data(senderID.rawValue.uuidString.utf8))
        }
        return data
    }

    static func decode(_ data: Data) throws -> DronePairingAnnouncement {
        let hasProof: Bool
        let markerCount: Int
        if data.count == byteCount, data.starts(with: marker) {
            hasProof = false
            markerCount = marker.count
        } else if data.count == enrolledByteCount, data.starts(with: enrolledMarker) {
            hasProof = true
            markerCount = enrolledMarker.count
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
        let proof = hasProof ? data.subdata(in: identifierEnd ..< data.count) : nil
        guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData),
              let senderID = UUID(uuidString: identifier)
        else { throw DronePairingError.invalidPublicKey }
        return DronePairingAnnouncement(
            publicKey: key,
            nonce: nonce,
            senderID: DronePeerID(rawValue: senderID),
            enrollmentProof: proof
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

    init(
        controllerID: DronePeerID,
        publicKey: Curve25519.KeyAgreement.PublicKey,
        enrollmentKey: Data? = nil
    ) {
        self.controllerID = controllerID
        self.publicKey = publicKey
        self.enrollmentKey = enrollmentKey
    }
}

enum DroneFleetEnrollment {
    static let tokenPrefix = "blau-drone-enroll-v1:"
    static let tokenVersion: UInt8 = 1
    static let enrollmentKeyLength = 32
    static let fleetTagHexLength = 16
    private static let tokenPayloadBytes = 1 + 16 + NoiseIK.keyLength + enrollmentKeyLength
    private static let fleetTagDomain = Data("BLAUDRONEFLEET1".utf8)
    private static let initProofDomain = Data("BLAUDRONEPAIR2-INIT".utf8)
    private static let responseProofDomain = Data("BLAUDRONEPAIR2-RESP".utf8)

    struct TokenPayload: Equatable, Sendable {
        let controllerID: DronePeerID
        let controllerPublicKey: Data
        let enrollmentKey: Data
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
        let encoded = raw.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return tokenPrefix + encoded
    }

    static func decodeToken(_ rawToken: String) throws -> TokenPayload {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(tokenPrefix) else { throw DronePairingError.invalidAnnouncement }
        var base64 = String(trimmed.dropFirst(tokenPrefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let decoded = Data(base64Encoded: base64),
              decoded.count == tokenPayloadBytes,
              decoded[decoded.startIndex] == tokenVersion
        else { throw DronePairingError.invalidAnnouncement }
        let uuidSlice = decoded.subdata(in: 1 ..< 17)
        let uuidBytes: uuid_t = uuidSlice.withUnsafeBytes { bytes in
            (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15]
            )
        }
        let controllerID = DronePeerID(rawValue: UUID(uuid: uuidBytes))
        let pubKeyData = decoded.subdata(in: 17 ..< 49)
        let enrollmentKey = decoded.subdata(in: 49 ..< 81)
        guard (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: pubKeyData)) != nil else {
            throw DronePairingError.invalidPublicKey
        }
        return TokenPayload(
            controllerID: controllerID,
            controllerPublicKey: pubKeyData,
            enrollmentKey: enrollmentKey
        )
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
            if let data = try readPrivateFileIfPresent(at: fileURL) {
                return data
            }
            guard let legacyFallback, !hasMigrationMarker() else { return nil }
            guard let migrated = try legacyFallback.read(account: account) else { return nil }
            try ensurePrivateDirectory(fileURL.deletingLastPathComponent())
            try writePrivateFileAtomically(migrated, to: fileURL)
            return migrated
        }
    }

    func write(_ data: Data, account: String) throws {
        guard data.count <= Self.maxRecordBytes else { throw DronePairingError.invalidIdentity }
        try lock.withLock {
            let fileURL = try resolvedURL(for: account)
            try ensurePrivateDirectory(fileURL.deletingLastPathComponent())
            try writePrivateFileAtomically(data, to: fileURL)
        }
    }

    func delete(account: String) throws {
        try lock.withLock {
            let fileURL = try resolvedURL(for: account)
            try deletePrivateFileIfPresent(at: fileURL)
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
                    if let existing = try readPrivateFileIfPresent(at: fileURL) {
                        if account == pairingStore.indexAccount { indexData = existing }
                        continue
                    }
                    if let legacyData = try legacyFallback.read(account: account) {
                        try ensurePrivateDirectory(fileURL.deletingLastPathComponent())
                        try writePrivateFileAtomically(legacyData, to: fileURL)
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
                        if try readPrivateFileIfPresent(at: fileURL) != nil { continue }
                        if let legacyData = try legacyFallback.read(account: account) {
                            try ensurePrivateDirectory(fileURL.deletingLastPathComponent())
                            try writePrivateFileAtomically(legacyData, to: fileURL)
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
        var info = stat()
        return lstat(marker.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid()
    }

    private func writeMigrationMarker() throws {
        try ensurePrivateDirectory(pairingsDirectory)
        let marker = pairingsDirectory.appendingPathComponent(Self.migrationMarkerName)
        try writePrivateFileAtomically(Data("v1\n".utf8), to: marker)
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

    private func ensurePrivateDirectory(_ directory: URL) throws {
        var info = stat()
        if lstat(directory.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0
            else { throw DronePairingError.invalidIdentity }
            if info.st_mode & 0o7777 != 0o700 {
                guard chmod(directory.path, 0o700) == 0 else { throw DronePairingError.invalidIdentity }
            }
            return
        }
        guard errno == ENOENT else { throw DronePairingError.invalidIdentity }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard chmod(directory.path, 0o700) == 0 else { throw DronePairingError.invalidIdentity }
        try ensurePrivateDirectory(directory)
    }

    private func readPrivateFileIfPresent(at url: URL) throws -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw DronePairingError.invalidIdentity
        }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0,
              info.st_size >= 0,
              info.st_size <= Self.maxRecordBytes
        else { throw DronePairingError.invalidIdentity }
        let data = try Data(contentsOf: url)
        guard data.count <= Self.maxRecordBytes else { throw DronePairingError.invalidIdentity }
        return data
    }

    private func writePrivateFileAtomically(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data) else {
            throw DronePairingError.invalidIdentity
        }
        do {
            guard chmod(temporary.path, 0o600) == 0,
                  rename(temporary.path, url.path) == 0
            else { throw DronePairingError.invalidIdentity }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private func deletePrivateFileIfPresent(at url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return }
            throw DronePairingError.invalidIdentity
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
            throw DronePairingError.invalidIdentity
        }
        guard unlink(url.path) == 0 || errno == ENOENT else {
            throw DronePairingError.invalidIdentity
        }
    }
}
