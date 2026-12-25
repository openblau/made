import CryptoKit
import Darwin
import Foundation

struct DroneTrustedControllerRecord: Codable, Equatable, Sendable {
    let controllerID: UUID
    let publicKeyBase64: String
    let permissions: [String]
    let enrollmentKeyBase64: String?

    init(
        controllerID: UUID,
        publicKeyBase64: String,
        permissions: [String],
        enrollmentKeyBase64: String? = nil
    ) {
        self.controllerID = controllerID
        self.publicKeyBase64 = publicKeyBase64
        self.permissions = permissions
        self.enrollmentKeyBase64 = enrollmentKeyBase64
    }

    var publicKeyData: Data? {
        guard let raw = Data(base64Encoded: publicKeyBase64),
              raw.count == 32,
              (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)) != nil
        else { return nil }
        return raw
    }

    var enrollmentKeyData: Data? {
        guard let enrollmentKeyBase64 else { return nil }
        guard let raw = Data(base64Encoded: enrollmentKeyBase64), raw.count == 32 else { return nil }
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
    }
}

enum DroneTrustedControllerParser {
    static let enrollmentTokenPrefix = "blau-drone-enroll-v1:"
    private static let tokenVersion: UInt8 = 1
    private static let tokenPayloadBytes = 1 + 16 + 32 + 32
    private static let fleetTagDomain = Data("BLAUDRONEFLEET1".utf8)

    static func parseEnrollmentToken(
        _ rawToken: String,
        permissions: [String]
    ) throws -> DroneTrustedControllerRecord {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(enrollmentTokenPrefix) else {
            throw DroneWorkerError.invalidArguments
        }
        var base64 = String(trimmed.dropFirst(enrollmentTokenPrefix.count))
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let decoded = Data(base64Encoded: base64),
              decoded.count == tokenPayloadBytes,
              decoded[decoded.startIndex] == tokenVersion
        else { throw DroneWorkerError.invalidArguments }

        let uuidBytes: uuid_t = decoded.subdata(in: 1 ..< 17).withUnsafeBytes { bytes in
            (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15]
            )
        }
        let controllerID = UUID(uuid: uuidBytes)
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

    static func parseTrustedControllerSpec(
        _ raw: String,
        permissions: [String]
    ) throws -> DroneTrustedControllerRecord {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(enrollmentTokenPrefix) {
            return try parseEnrollmentToken(trimmed, permissions: permissions)
        }
        guard let colon = trimmed.firstIndex(of: ":") else {
            throw DroneWorkerError.invalidArguments
        }
        let rawUUID = String(trimmed[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawKey = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let controllerID = UUID(uuidString: rawUUID),
              let keyData = Data(base64Encoded: rawKey),
              keyData.count == 32,
              (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData)) != nil
        else { throw DroneWorkerError.invalidArguments }
        let record = DroneTrustedControllerRecord(
            controllerID: controllerID,
            publicKeyBase64: keyData.base64EncodedString(),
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

    init(paths: DronePaths) {
        self.fileURL = paths.trustedControllersFile
    }

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func load() throws -> [DroneTrustedControllerRecord] {
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            if errno == ENOENT { return [] }
            throw DroneWorkerError.unsafeFile
        }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_mode & 0o077 == 0,
              info.st_size >= 0,
              info.st_size <= Self.maximumBytes
        else { throw DroneWorkerError.unsafeFile }

        let data = try Data(contentsOf: fileURL)
        guard data.count <= Self.maximumBytes else { throw DroneWorkerError.unsafeFile }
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

    func save(_ records: [DroneTrustedControllerRecord]) throws {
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
        try DroneFileSystem.ensurePrivateDirectory(fileURL.deletingLastPathComponent())
        try DroneFileSystem.writeAtomically(data, to: fileURL, mode: 0o600)
    }

    @discardableResult
    func upsert(_ record: DroneTrustedControllerRecord) throws -> [DroneTrustedControllerRecord] {
        try record.validate()
        var existing = try load()
        existing.removeAll { $0.controllerID == record.controllerID }
        guard existing.count < Self.maximumEntries else { throw DroneWorkerError.invalidArguments }
        if let incomingKey = record.publicKeyData,
           existing.contains(where: { $0.publicKeyData == incomingKey }) {
            throw DroneWorkerError.invalidArguments
        }
        existing.append(record)
        try save(existing)
        return existing.sorted { $0.controllerID.uuidString < $1.controllerID.uuidString }
    }

    @discardableResult
    func remove(controllerID: UUID) throws -> Bool {
        var existing = try load()
        let beforeCount = existing.count
        existing.removeAll { $0.controllerID == controllerID }
        guard existing.count != beforeCount else { return false }
        try save(existing)
        return true
    }

    func primaryFleetTag() -> String? {
        (try? load())?.compactMap(\.fleetTag).first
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
