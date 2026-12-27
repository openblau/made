import CryptoKit
import Darwin
import Foundation

/// Parsed peer public key record for `DroneSupport` (independent of `Sources/Shared`),
/// supporting strict canonical v1 32-byte X25519 base64 pins alongside versioned
/// algorithm-tagged key records (`v2:<alg>:<base64>`).
struct DroneTrustedPublicKeyRecord: Equatable, Hashable, Sendable {
    static let x25519Algorithm = "x25519"
    static let x25519MLKEM768Algorithm = "x25519+mlkem768"
    static let x25519ByteCount = 32
    static let mlkem768PublicKeyByteCount = 1_184

    let version: UInt8
    let algorithm: String
    let x25519PublicKeyData: Data
    let mlkem768PublicKeyData: Data?
    let canonicalString: String

    static func parse(
        _ raw: String,
        requireCanonicalBase64: Bool = false
    ) -> DroneTrustedPublicKeyRecord? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("v2:") {
            let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0] == "v2" else { return nil }
            let alg = String(parts[1])
            let base64Part = String(parts[2])
            guard !base64Part.isEmpty, let decoded = Data(base64Encoded: base64Part) else { return nil }
            let canonicalBase64 = decoded.base64EncodedString()
            if requireCanonicalBase64 && canonicalBase64 != base64Part { return nil }
            switch alg {
            case x25519Algorithm:
                guard decoded.count == x25519ByteCount,
                      (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: decoded)) != nil
                else { return nil }
                return DroneTrustedPublicKeyRecord(
                    version: 2,
                    algorithm: alg,
                    x25519PublicKeyData: decoded,
                    mlkem768PublicKeyData: nil,
                    canonicalString: "v2:\(alg):\(canonicalBase64)"
                )
            case x25519MLKEM768Algorithm:
                guard decoded.count == x25519ByteCount + mlkem768PublicKeyByteCount else { return nil }
                let x25519Raw = Data(decoded.prefix(x25519ByteCount))
                let mlkemRaw = Data(decoded.dropFirst(x25519ByteCount))
                guard (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: x25519Raw)) != nil else {
                    return nil
                }
                if #available(macOS 26, iOS 26, *) {
                    guard (try? MLKEM768.PublicKey(rawRepresentation: mlkemRaw)) != nil else {
                        return nil
                    }
                }
                return DroneTrustedPublicKeyRecord(
                    version: 2,
                    algorithm: alg,
                    x25519PublicKeyData: x25519Raw,
                    mlkem768PublicKeyData: mlkemRaw,
                    canonicalString: "v2:\(alg):\(canonicalBase64)"
                )
            default:
                return nil
            }
        }
        guard !trimmed.contains(":"),
              let decoded = Data(base64Encoded: trimmed),
              decoded.count == x25519ByteCount,
              (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: decoded)) != nil
        else { return nil }
        let canonicalBase64 = decoded.base64EncodedString()
        if requireCanonicalBase64 && canonicalBase64 != trimmed { return nil }
        return DroneTrustedPublicKeyRecord(
            version: 1,
            algorithm: x25519Algorithm,
            x25519PublicKeyData: decoded,
            mlkem768PublicKeyData: nil,
            canonicalString: canonicalBase64
        )
    }
}

struct DroneTrustedControllerRecord: Codable, Equatable, Sendable {
    let controllerID: UUID
    let publicKeyBase64: String
    let permissions: [String]
    let enrollmentKeyBase64: String?
    let enrollmentTokenID: UUID?
    let enrollmentExpiresAt: TimeInterval?
    let hostBindingHashBase64: String?

    init(
        controllerID: UUID,
        publicKeyBase64: String,
        permissions: [String],
        enrollmentKeyBase64: String? = nil,
        enrollmentTokenID: UUID? = nil,
        enrollmentExpiresAt: TimeInterval? = nil,
        hostBindingHashBase64: String? = nil
    ) {
        self.controllerID = controllerID
        self.publicKeyBase64 = publicKeyBase64
        self.permissions = permissions
        self.enrollmentKeyBase64 = enrollmentKeyBase64
        self.enrollmentTokenID = enrollmentTokenID
        self.enrollmentExpiresAt = enrollmentExpiresAt
        self.hostBindingHashBase64 = hostBindingHashBase64
    }

    var parsedPublicKeyRecord: DroneTrustedPublicKeyRecord? {
        DroneTrustedPublicKeyRecord.parse(publicKeyBase64, requireCanonicalBase64: true)
    }

    var publicKeyData: Data? {
        parsedPublicKeyRecord?.x25519PublicKeyData
    }

    var mlkem768PublicKeyData: Data? {
        parsedPublicKeyRecord?.mlkem768PublicKeyData
    }

    var keyAlgorithm: String? {
        parsedPublicKeyRecord?.algorithm
    }

    var keyFormatVersion: UInt8? {
        parsedPublicKeyRecord?.version
    }

    var enrollmentKeyData: Data? {
        guard let enrollmentKeyBase64 else { return nil }
        guard let raw = Data(base64Encoded: enrollmentKeyBase64), raw.count == 32 else { return nil }
        return raw
    }

    var hostBindingHashData: Data? {
        guard let hostBindingHashBase64 else { return nil }
        guard let raw = Data(base64Encoded: hostBindingHashBase64), raw.count == 32 else { return nil }
        return raw
    }

    var fleetTag: String? {
        guard let enrollmentKeyData else { return nil }
        return DroneTrustedControllerParser.fleetTag(for: enrollmentKeyData)
    }

    func validate() throws {
        guard publicKeyData != nil,
              !permissions.isEmpty,
              permissions.count <= DronePermissionsPolicy.validNames.count,
              Set(permissions).count == permissions.count,
              permissions.allSatisfy({ DronePermissionsPolicy.validNames.contains($0) })
        else { throw DroneWorkerError.invalidArguments }
        if enrollmentKeyBase64 != nil {
            guard enrollmentKeyData != nil else { throw DroneWorkerError.invalidArguments }
        }
        if let enrollmentExpiresAt {
            guard enrollmentExpiresAt.isFinite, enrollmentExpiresAt > 0 else {
                throw DroneWorkerError.invalidArguments
            }
        }
        if hostBindingHashBase64 != nil {
            guard hostBindingHashData != nil else { throw DroneWorkerError.invalidArguments }
        }
    }
}

enum DroneTrustedControllerParser {
    static let enrollmentTokenPrefix = "blau-drone-enroll-v1:"
    static let enrollmentTokenV2Prefix = "blau-drone-enroll-v2:"
    private static let tokenVersion: UInt8 = 1
    private static let tokenV2Version: UInt8 = 2
    private static let tokenPayloadBytes = 1 + 16 + 32 + 32
    private static let tokenV2UnboundPayloadBytes = 1 + 1 + 16 + 32 + 16 + 8 + 32
    private static let tokenV2BoundPayloadBytes = tokenV2UnboundPayloadBytes + 32
    private static let tokenV2FlagHostBound: UInt8 = 1 << 0
    private static let fleetTagDomain = Data("BLAUDRONEFLEET1".utf8)
    private static let hostBindingDomain = Data("BLAUDRONEHOST1".utf8)

    static func isEnrollmentToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(enrollmentTokenPrefix) || trimmed.hasPrefix(enrollmentTokenV2Prefix)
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

    static func matchesHostBinding(_ expectedHash: Data, candidates: [String]) -> Bool {
        guard expectedHash.count == 32 else { return false }
        for candidate in candidates {
            guard let candidateHash = hostBindingHash(for: candidate) else { continue }
            if constantTimeEqual(expectedHash, candidateHash) { return true }
        }
        return false
    }

    static func localHostBindingCandidates(identity: DroneMachineIdentity = .current()) -> [String] {
        var candidates: [String] = []
        func appendWithLocalVariants(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            candidates.append(trimmed)
            let lowered = trimmed.lowercased()
            if lowered.hasSuffix(".local.") {
                candidates.append(String(trimmed.dropLast(".local.".count)))
            } else if lowered.hasSuffix(".local") {
                candidates.append(String(trimmed.dropLast(".local".count)))
            }
        }
        appendWithLocalVariants(identity.hostName)
        appendWithLocalVariants(identity.displayName)
        appendWithLocalVariants(ProcessInfo.processInfo.hostName)
        return candidates
    }

    static func parseEnrollmentToken(
        _ rawToken: String,
        permissions: [String],
        now: Date = Date(),
        hostBindings: [String]? = nil
    ) throws -> DroneTrustedControllerRecord {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(enrollmentTokenV2Prefix) {
            return try parseV2EnrollmentToken(trimmed, permissions: permissions, now: now, hostBindings: hostBindings)
        }
        guard trimmed.hasPrefix(enrollmentTokenPrefix),
              let decoded = decodeBase64URL(String(trimmed.dropFirst(enrollmentTokenPrefix.count))),
              decoded.count == tokenPayloadBytes,
              decoded[decoded.startIndex] == tokenVersion
        else { throw DroneWorkerError.invalidArguments }

        let controllerID = readUUID(decoded, at: 1)
        let publicKeyData = decoded.subdata(in: 17 ..< 49)
        let enrollmentKeyData = decoded.subdata(in: 49 ..< 81)
        let record = DroneTrustedControllerRecord(
            controllerID: controllerID,
            publicKeyBase64: publicKeyData.base64EncodedString(),
            permissions: permissions,
            enrollmentKeyBase64: enrollmentKeyData.base64EncodedString()
        )
        try record.validate()
        return record
    }

    private static func parseV2EnrollmentToken(
        _ trimmed: String,
        permissions: [String],
        now: Date,
        hostBindings: [String]?
    ) throws -> DroneTrustedControllerRecord {
        guard let decoded = decodeBase64URL(String(trimmed.dropFirst(enrollmentTokenV2Prefix.count))),
              decoded.count == tokenV2UnboundPayloadBytes || decoded.count == tokenV2BoundPayloadBytes,
              decoded[decoded.startIndex] == tokenV2Version
        else { throw DroneWorkerError.invalidArguments }

        let flags = decoded[decoded.startIndex + 1]
        guard (flags & ~tokenV2FlagHostBound) == 0 else { throw DroneWorkerError.invalidArguments }
        let hasHostBinding = (flags & tokenV2FlagHostBound) != 0
        let expectedCount = hasHostBinding ? tokenV2BoundPayloadBytes : tokenV2UnboundPayloadBytes
        guard decoded.count == expectedCount else { throw DroneWorkerError.invalidArguments }

        let controllerID = readUUID(decoded, at: 2)
        let publicKeyData = decoded.subdata(in: 18 ..< 50)
        let tokenID = readUUID(decoded, at: 50)
        let expiresAtSeconds = readBEInt64(decoded, at: 66)
        guard expiresAtSeconds > 0 else { throw DroneWorkerError.invalidArguments }
        let expiresAt = TimeInterval(expiresAtSeconds)
        guard expiresAt.isFinite, expiresAt > now.timeIntervalSince1970 else {
            throw DroneWorkerError.invalidArguments
        }
        let derivedEnrollmentKey = decoded.subdata(in: 74 ..< 106)
        let hostBindingHash = hasHostBinding ? decoded.subdata(in: 106 ..< 138) : nil
        if let hostBindingHash, let hostBindings {
            guard matchesHostBinding(hostBindingHash, candidates: hostBindings) else {
                throw DroneWorkerError.invalidArguments
            }
        }
        let record = DroneTrustedControllerRecord(
            controllerID: controllerID,
            publicKeyBase64: publicKeyData.base64EncodedString(),
            permissions: permissions,
            enrollmentKeyBase64: derivedEnrollmentKey.base64EncodedString(),
            enrollmentTokenID: tokenID,
            enrollmentExpiresAt: expiresAt,
            hostBindingHashBase64: hostBindingHash?.base64EncodedString()
        )
        try record.validate()
        return record
    }

    static func parseTrustedControllerSpec(
        _ raw: String,
        permissions: [String],
        now: Date = Date(),
        hostBindings: [String]? = nil
    ) throws -> DroneTrustedControllerRecord {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isEnrollmentToken(trimmed) {
            return try parseEnrollmentToken(trimmed, permissions: permissions, now: now, hostBindings: hostBindings)
        }
        guard let colon = trimmed.firstIndex(of: ":") else {
            throw DroneWorkerError.invalidArguments
        }
        let rawUUID = String(trimmed[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawKey = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let controllerID = UUID(uuidString: rawUUID),
              let parsedKey = DroneTrustedPublicKeyRecord.parse(rawKey, requireCanonicalBase64: true)
        else { throw DroneWorkerError.invalidArguments }
        let record = DroneTrustedControllerRecord(
            controllerID: controllerID,
            publicKeyBase64: parsedKey.canonicalString,
            permissions: permissions,
            enrollmentKeyBase64: nil
        )
        try record.validate()
        return record
    }

    static func fleetTag(for enrollmentKey: Data) -> String? {
        guard enrollmentKey.count == 32 else { return nil }
        var input = fleetTagDomain
        input.append(enrollmentKey)
        let digest = SHA256.hash(data: input)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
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

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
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

/// Bounded private `0600` ledger of consumed single-use v2 enrollment token IDs.
/// Rejects replay fail-closed and garbage-collects expired entries under advisory `flock`.
struct DroneConsumedEnrollmentTokenStore: Sendable {
    static let schemaVersion = 1
    static let maximumEntries = 1_024
    static let maximumBytes = 128 * 1_024

    struct Entry: Codable, Equatable, Sendable {
        let tokenID: UUID
        let expiresAt: TimeInterval
    }

    private struct Envelope: Codable {
        let schemaVersion: Int
        let tokens: [Entry]
    }

    let fileURL: URL

    init(paths: DronePaths) {
        self.fileURL = paths.consumedEnrollmentTokensFile
    }

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    private var lockFileURL: URL {
        fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).lock")
    }

    func consume(tokenID: UUID, expiresAt: TimeInterval, now: Date = Date()) throws {
        let nowUnix = now.timeIntervalSince1970
        guard expiresAt.isFinite, expiresAt > nowUnix else {
            throw DroneWorkerError.invalidArguments
        }
        try DroneFileSystem.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
        try DroneFileSystem.withFileLock(at: lockFileURL, exclusive: true) {
            var entries = try loadUnlocked()
            entries.removeAll { $0.expiresAt <= nowUnix }
            guard !entries.contains(where: { $0.tokenID == tokenID }) else {
                throw DroneWorkerError.invalidArguments
            }
            guard entries.count < Self.maximumEntries else {
                throw DroneWorkerError.operationFailed
            }
            entries.append(Entry(tokenID: tokenID, expiresAt: expiresAt))
            entries.sort {
                $0.expiresAt == $1.expiresAt
                    ? $0.tokenID.uuidString < $1.tokenID.uuidString
                    : $0.expiresAt < $1.expiresAt
            }
            try saveUnlocked(entries)
        }
    }

    func isConsumed(tokenID: UUID, now: Date = Date()) throws -> Bool {
        let directory = fileURL.deletingLastPathComponent()
        guard try DroneFileSystem.verifyPrivateDirectoryIfPresent(directory) else { return false }
        let nowUnix = now.timeIntervalSince1970
        return try DroneFileSystem.withFileLock(at: lockFileURL, exclusive: false) {
            try loadUnlocked().contains { $0.tokenID == tokenID && $0.expiresAt > nowUnix }
        }
    }

    func activeEntries(now: Date = Date()) throws -> [Entry] {
        let directory = fileURL.deletingLastPathComponent()
        guard try DroneFileSystem.verifyPrivateDirectoryIfPresent(directory) else { return [] }
        let nowUnix = now.timeIntervalSince1970
        return try DroneFileSystem.withFileLock(at: lockFileURL, exclusive: false) {
            try loadUnlocked().filter { $0.expiresAt > nowUnix }
        }
    }

    private func loadUnlocked() throws -> [Entry] {
        guard let data = try DroneFileSystem.readPrivateRegularFile(
            at: fileURL,
            maxBytes: Self.maximumBytes
        ) else { return [] }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.schemaVersion == Self.schemaVersion,
              envelope.tokens.count <= Self.maximumEntries
        else { throw DroneWorkerError.invalidResponse }
        var seen = Set<UUID>()
        for entry in envelope.tokens {
            guard entry.expiresAt.isFinite, entry.expiresAt > 0, seen.insert(entry.tokenID).inserted else {
                throw DroneWorkerError.invalidResponse
            }
        }
        return envelope.tokens
    }

    private func saveUnlocked(_ entries: [Entry]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Envelope(schemaVersion: Self.schemaVersion, tokens: entries))
        guard data.count <= Self.maximumBytes else { throw DroneWorkerError.operationFailed }
        try DroneFileSystem.writeAtomically(data, to: fileURL, mode: 0o600)
    }
}

/// Durable, fail-closed storage for owner-configured trusted Pilot controllers
/// (`config/trusted-controllers.json`, mode `0600`). Survives worker restarts,
/// upgrades, and `state/` resets while keeping enrollment secrets out of logs
/// and control socket responses.
struct DroneTrustedControllerStore: Sendable {
    static let schemaVersion = 1
    static let maximumEntries = 32
    static let maximumBytes = 64 * 1_024

    private struct Envelope: Codable {
        let schemaVersion: Int
        let controllers: [DroneTrustedControllerRecord]
    }

    let fileURL: URL
    let consumedTokensFileURL: URL

    init(paths: DronePaths) {
        self.fileURL = paths.trustedControllersFile
        self.consumedTokensFileURL = paths.consumedEnrollmentTokensFile
    }

    init(fileURL: URL, consumedTokensFileURL: URL? = nil) {
        self.fileURL = fileURL
        self.consumedTokensFileURL = consumedTokensFileURL
            ?? fileURL.deletingLastPathComponent().appendingPathComponent("consumed-enrollment-tokens.json")
    }

    private var lockFileURL: URL {
        fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).lock")
    }

    func load() throws -> [DroneTrustedControllerRecord] {
        let directory = fileURL.deletingLastPathComponent()
        guard try DroneFileSystem.verifyPrivateDirectoryIfPresent(directory) else { return [] }
        return try DroneFileSystem.withFileLock(at: lockFileURL, exclusive: false) {
            try loadUnlocked()
        }
    }

    func save(_ records: [DroneTrustedControllerRecord]) throws {
        try DroneFileSystem.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
        try DroneFileSystem.withFileLock(at: lockFileURL, exclusive: true) {
            try saveUnlocked(records)
        }
    }

    @discardableResult
    func upsert(_ record: DroneTrustedControllerRecord) throws -> [DroneTrustedControllerRecord] {
        try record.validate()
        try DroneFileSystem.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
        return try DroneFileSystem.withFileLock(at: lockFileURL, exclusive: true) {
            var existing = try loadUnlocked()
            existing.removeAll { $0.controllerID == record.controllerID }
            guard existing.count < Self.maximumEntries else { throw DroneWorkerError.invalidArguments }
            if let incomingKey = record.publicKeyData,
               existing.contains(where: { $0.publicKeyData == incomingKey }) {
                throw DroneWorkerError.invalidArguments
            }
            existing.append(record)
            try saveUnlocked(existing)
            return existing.sorted { $0.controllerID.uuidString < $1.controllerID.uuidString }
        }
    }

    @discardableResult
    func enroll(
        _ rawToken: String,
        permissions: [String],
        hostBindings: [String]? = nil,
        now: Date = Date()
    ) throws -> DroneTrustedControllerRecord {
        let record = try DroneTrustedControllerParser.parseEnrollmentToken(
            rawToken,
            permissions: permissions,
            now: now,
            hostBindings: hostBindings
        )
        if record.hostBindingHashData != nil, hostBindings == nil {
            throw DroneWorkerError.invalidArguments
        }
        if let tokenID = record.enrollmentTokenID, let expiresAt = record.enrollmentExpiresAt {
            try DroneConsumedEnrollmentTokenStore(fileURL: consumedTokensFileURL).consume(
                tokenID: tokenID,
                expiresAt: expiresAt,
                now: now
            )
        }
        _ = try upsert(record)
        return record
    }

    @discardableResult
    func remove(controllerID: UUID) throws -> Bool {
        let directory = fileURL.deletingLastPathComponent()
        guard try DroneFileSystem.verifyPrivateDirectoryIfPresent(directory) else { return false }
        return try DroneFileSystem.withFileLock(at: lockFileURL, exclusive: true) {
            var existing = try loadUnlocked()
            let beforeCount = existing.count
            existing.removeAll { $0.controllerID == controllerID }
            guard existing.count != beforeCount else { return false }
            try saveUnlocked(existing)
            return true
        }
    }

    func primaryFleetTag() -> String? {
        (try? load())?.compactMap(\.fleetTag).first
    }

    private func loadUnlocked() throws -> [DroneTrustedControllerRecord] {
        guard let data = try DroneFileSystem.readPrivateRegularFile(
            at: fileURL,
            maxBytes: Self.maximumBytes
        ) else { return [] }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard envelope.schemaVersion == Self.schemaVersion,
              envelope.controllers.count <= Self.maximumEntries
        else { throw DroneWorkerError.invalidResponse }

        var seenIDs = Set<UUID>()
        var seenKeys = Set<Data>()
        for record in envelope.controllers {
            try record.validate()
            guard let keyData = record.publicKeyData,
                  seenIDs.insert(record.controllerID).inserted,
                  seenKeys.insert(keyData).inserted
            else { throw DroneWorkerError.invalidResponse }
        }
        return envelope.controllers.sorted { $0.controllerID.uuidString < $1.controllerID.uuidString }
    }

    private func saveUnlocked(_ records: [DroneTrustedControllerRecord]) throws {
        guard records.count <= Self.maximumEntries else { throw DroneWorkerError.invalidArguments }
        var seenIDs = Set<UUID>()
        var seenKeys = Set<Data>()
        for record in records {
            try record.validate()
            guard let keyData = record.publicKeyData,
                  seenIDs.insert(record.controllerID).inserted,
                  seenKeys.insert(keyData).inserted
            else { throw DroneWorkerError.invalidArguments }
        }
        let sorted = records.sorted { $0.controllerID.uuidString < $1.controllerID.uuidString }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Envelope(schemaVersion: Self.schemaVersion, controllers: sorted))
        guard data.count <= Self.maximumBytes else { throw DroneWorkerError.operationFailed }
        try DroneFileSystem.writeAtomically(data, to: fileURL, mode: 0o600)
    }
}

struct DronePairOptions: Equatable, Sendable {
    var grantPermissions: [String]?
    var skipGrant = false

    static func parse(_ arguments: [String]) throws -> Self {
        var options = Self()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--grant", "-g":
                guard index + 1 < arguments.count, options.grantPermissions == nil, !options.skipGrant else {
                    throw DroneWorkerError.invalidArguments
                }
                options.grantPermissions = try DronePermissionsPolicy.parse(arguments[index + 1])
                index += 2
            case "--no-grant":
                guard options.grantPermissions == nil else { throw DroneWorkerError.invalidArguments }
                options.skipGrant = true
                index += 1
            default:
                if argument.hasPrefix("--grant="), options.grantPermissions == nil, !options.skipGrant {
                    options.grantPermissions = try DronePermissionsPolicy.parse(
                        String(argument.dropFirst("--grant=".count))
                    )
                    index += 1
                } else {
                    throw DroneWorkerError.invalidArguments
                }
            }
        }
        return options
    }
}

struct DroneApproveOptions: Equatable, Sendable {
    let requestID: UUID
    let grantPermissions: [String]?

    static func parse(_ arguments: [String]) throws -> Self {
        guard let rawID = arguments.first, let requestID = UUID(uuidString: rawID) else {
            throw DroneWorkerError.invalidArguments
        }
        let tail = Array(arguments.dropFirst())
        if tail.isEmpty {
            return Self(requestID: requestID, grantPermissions: nil)
        }
        if tail.count == 2, tail[0] == "--grant" || tail[0] == "-g" {
            return Self(requestID: requestID, grantPermissions: try DronePermissionsPolicy.parse(tail[1]))
        }
        if tail.count == 1, tail[0].hasPrefix("--grant=") {
            let value = String(tail[0].dropFirst("--grant=".count))
            return Self(requestID: requestID, grantPermissions: try DronePermissionsPolicy.parse(value))
        }
        throw DroneWorkerError.invalidArguments
    }
}

struct DroneTrustedControllerCLIOptions: Equatable, Sendable {
    let spec: String
    let grantPermissions: [String]?

    static func parse(_ arguments: [String], requireEnrollmentToken: Bool) throws -> Self {
        guard let rawSpec = arguments.first, !rawSpec.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DroneWorkerError.invalidArguments
        }
        if requireEnrollmentToken {
            _ = try DroneTrustedControllerParser.parseEnrollmentToken(rawSpec, permissions: DronePermissionsPolicy.defaultNames)
        } else {
            _ = try DroneTrustedControllerParser.parseTrustedControllerSpec(rawSpec, permissions: DronePermissionsPolicy.defaultNames)
        }
        let tail = Array(arguments.dropFirst())
        if tail.isEmpty {
            return Self(spec: rawSpec, grantPermissions: nil)
        }
        if tail.count == 2, tail[0] == "--grant" || tail[0] == "-g" {
            return Self(spec: rawSpec, grantPermissions: try DronePermissionsPolicy.parse(tail[1]))
        }
        if tail.count == 1, tail[0].hasPrefix("--grant=") {
            let value = String(tail[0].dropFirst("--grant=".count))
            return Self(spec: rawSpec, grantPermissions: try DronePermissionsPolicy.parse(value))
        }
        throw DroneWorkerError.invalidArguments
    }
}
