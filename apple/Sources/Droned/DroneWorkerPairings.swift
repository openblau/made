import CryptoKit
import Darwin
import Foundation

/// In-memory state for the local approval UI. Both dictionaries use the
/// worker's connection UUID, so a retry cannot inherit an earlier grant.
struct DroneWorkerPairings {
    struct Approval {
        let controllerID: UUID
        let grants: DroneControllerPermissions?
        var progress: DronePairingProgress = .waitingForPilot
    }

    var pending: [UUID: DronePairingRequest] = [:]
    private(set) var approved: [UUID: Approval] = [:]

    var summaries: [DroneApprovalSummary] {
        pending.values.map {
            DroneApprovalSummary(requestID: $0.id, verificationCode: $0.verificationCode, isKeyChange: $0.isKeyChange)
        }.sorted { $0.requestID.uuidString < $1.requestID.uuidString }
    }

    mutating func resolve(id: UUID, accepting: Bool, grants: DroneControllerPermissions?) -> UUID? {
        guard let request = pending.removeValue(forKey: id) else { return nil }
        let controllerID = request.peerID.rawValue
        if accepting {
            approved[id] = Approval(controllerID: controllerID, grants: grants)
        }
        return controllerID
    }

    mutating func finish(id: UUID, progress: DronePairingProgress) {
        approved[id]?.progress = progress
    }

    mutating func remove(id: UUID) {
        pending.removeValue(forKey: id)
        approved.removeValue(forKey: id)
    }

    mutating func revoke(controllerID: UUID) {
        approved = approved.filter { $0.value.controllerID != controllerID }
    }
}

/// Durable, fail-closed storage for owner-approved per-controller grants.
/// A controller granted everything the Drone allowed keeps following the Drone's
/// settings when its owner changes them; a narrower grant stays as given.
/// Short-lived tool leases are intentionally never stored here.
struct DroneControllerGrantStore: Sendable {
    private static let schemaVersion = 1
    private static let maximumBytes = 64 * 1_024
    private static let fileName = "controller-grants.json"
    /// `followers` is absent in files written before 0.0.6.
    private struct Record: Codable {
        let schemaVersion: Int
        let grants: [String: [String]]
        let followers: [String]?
    }
    struct LoadResult: Sendable {
        let grants: [UUID: DroneControllerPermissions]
        var followers: Set<UUID> = []
        let quarantinedCount: Int
        let storageError: Bool

        init(grants: [UUID: DroneControllerPermissions], quarantinedCount: Int, storageError: Bool = false) {
            self.grants = grants
            self.quarantinedCount = quarantinedCount
            self.storageError = storageError
        }
    }

    private enum DecodeOutcome {
        case decoded([UUID: DroneControllerPermissions], followers: Set<UUID>)
        case corrupt
        case pairingStorageError
    }

    let directory: URL
    private var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    private var quarantineDirectory: URL { directory.appendingPathComponent("quarantine", isDirectory: true) }

    func load(pairingStore: DronePairingStore, ceiling: DroneControllerPermissions) -> LoadResult {
        var dirInfo = stat()
        if lstat(directory.path, &dirInfo) == 0 {
            guard (dirInfo.st_mode & S_IFMT) == S_IFDIR, dirInfo.st_uid == getuid(),
                  dirInfo.st_mode & 0o077 == 0 else { return LoadResult(grants: [:], quarantinedCount: 1) }
        } else if errno != ENOENT { return LoadResult(grants: [:], quarantinedCount: 1) }
        var quarantined = existingQuarantineCount()
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            if errno != ENOENT { quarantined += 1 }
            return LoadResult(grants: [:], quarantinedCount: quarantined)
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              info.st_size >= 0, info.st_size <= Self.maximumBytes,
              let data = try? Data(contentsOf: fileURL), data.count <= Self.maximumBytes,
              let record = try? JSONDecoder().decode(Record.self, from: data), record.schemaVersion == Self.schemaVersion
        else {
            quarantineFile()
            return LoadResult(grants: [:], quarantinedCount: max(quarantined + 1, existingQuarantineCount()))
        }
        switch decodeGrants(record, pairingStore: pairingStore, ceiling: ceiling) {
        case .decoded(let decoded, let followers):
            var result = LoadResult(grants: decoded, quarantinedCount: quarantined)
            result.followers = followers
            return result
        case .corrupt:
            quarantineFile()
            return LoadResult(grants: [:], quarantinedCount: max(quarantined + 1, existingQuarantineCount()))
        case .pairingStorageError:
            // Preserve controller-grants.json intact when pairing storage is temporarily unreadable.
            return LoadResult(grants: [:], quarantinedCount: quarantined, storageError: true)
        }
    }

    func save(_ grants: [UUID: DroneControllerPermissions], followers: Set<UUID>) throws {
        try DroneFileSystem.ensurePrivateDirectory(directory)
        var encodedGrants: [String: [String]] = [:]
        encodedGrants.reserveCapacity(grants.count)
        for (controllerID, permissions) in grants where !permissions.isEmpty {
            encodedGrants[controllerID.uuidString] = Self.permissionNames(for: permissions)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Record(
            schemaVersion: Self.schemaVersion, grants: encodedGrants, followers: followers.map(\.uuidString).sorted()
        ))
        guard data.count <= Self.maximumBytes else { throw DroneWorkerError.operationFailed }
        try DroneFileSystem.writeAtomically(data, to: fileURL, mode: 0o600)
    }

    private func decodeGrants(
        _ record: Record, pairingStore: DronePairingStore, ceiling: DroneControllerPermissions
    ) -> DecodeOutcome {
        var result: [UUID: DroneControllerPermissions] = [:]
        var followers: Set<UUID> = []
        for (key, names) in record.grants {
            guard let controllerID = UUID(uuidString: key), !names.isEmpty,
                  names.count <= DronePermissionsPolicy.validNames.count, Set(names).count == names.count
            else { return .corrupt }
            var permissions: DroneControllerPermissions = []
            for name in names {
                switch name {
                case "terminal": permissions.insert(.terminal)
                case "jobs": permissions.insert(.jobs)
                case "files": permissions.insert(.files)
                case "git": permissions.insert(.git)
                case "agent": permissions.insert(.agent)
                default: return .corrupt
                }
            }
            let pinned: Bool
            do {
                pinned = try pairingStore.pinnedKey(for: DronePeerID(rawValue: controllerID)) != nil
            } catch {
                return .pairingStorageError
            }
            guard pinned else { continue }
            // Before 0.0.6 a grant of only jobs was the default, which Pilot's own
            // instructions repeated, so it says nothing about the owner's intent.
            if let saved = record.followers {
                if saved.contains(key) { followers.insert(controllerID); permissions = ceiling }
            } else if permissions == .jobs {
                permissions = ceiling.subtracting(.agent)
                if permissions == ceiling { followers.insert(controllerID) }
            }
            let clamped = permissions.intersection(ceiling)
            if !clamped.isEmpty { result[controllerID] = clamped }
        }
        return .decoded(result, followers: followers)
    }

    private static func permissionNames(for permissions: DroneControllerPermissions) -> [String] {
        let pairs: [(DroneControllerPermissions, String)] = [
            (.agent, "agent"), (.files, "files"), (.git, "git"), (.jobs, "jobs"), (.terminal, "terminal"),
        ]
        return pairs.compactMap { permissions.contains($0.0) ? $0.1 : nil }
    }

    private func existingQuarantineCount() -> Int {
        ((try? FileManager.default.contentsOfDirectory(
            at: quarantineDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []).count
    }

    private func quarantineFile() {
        let slot = quarantineDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try DroneFileSystem.ensurePrivateDirectory(directory)
            try DroneFileSystem.ensurePrivateDirectory(quarantineDirectory)
            try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: false)
            try DroneFileSystem.setMode(0o700, for: slot)
            try FileManager.default.moveItem(at: fileURL, to: slot.appendingPathComponent(Self.fileName))
        } catch {}
    }
}

/// Actor-owned pump bookkeeping; a connection may attach several independent sessions.
struct DroneWorkerTerminalPumps {
    struct Key: Hashable { let connectionID: DroneConnectionID; let sessionID: DroneSessionID }
    private struct Entry { let generation: UUID; let task: Task<Void, Never> }
    private var entries: [Key: Entry] = [:]

    func contains(_ key: Key) -> Bool { entries[key] != nil }
    mutating func insert(_ task: Task<Void, Never>, key: Key, generation: UUID) {
        entries.removeValue(forKey: key)?.task.cancel(); entries[key] = Entry(generation: generation, task: task)
    }
    mutating func finish(_ key: Key, generation: UUID) {
        guard entries[key]?.generation == generation else { return }; entries.removeValue(forKey: key)
    }
    mutating func cancel(connectionID: DroneConnectionID, sessionID: DroneSessionID) {
        entries.removeValue(forKey: Key(connectionID: connectionID, sessionID: sessionID))?.task.cancel()
    }
    mutating func cancel(connectionID: DroneConnectionID) {
        for key in entries.keys.filter({ $0.connectionID == connectionID }) { entries.removeValue(forKey: key)?.task.cancel() }
    }
    mutating func cancelAll() { for entry in entries.values { entry.task.cancel() }; entries.removeAll() }
}

extension DroneWorkerService {
    static func trustedPeerPolicies(
        from records: [DroneTrustedControllerRecord],
        excluding revoked: Set<UUID>
    ) -> [DroneTrustedPeerPolicy] {
        records.compactMap { record in
            guard !revoked.contains(record.controllerID),
                  let keyData = record.publicKeyData,
                  let publicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData)
            else { return nil }
            return DroneTrustedPeerPolicy(
                controllerID: DronePeerID(rawValue: record.controllerID),
                publicKey: publicKey,
                enrollmentKey: record.enrollmentKeyData
            )
        }
    }

    static func applyTrustedControllers(
        _ records: [DroneTrustedControllerRecord],
        revoked: Set<UUID>,
        pairingStore: DronePairingStore,
        ceiling: DroneControllerPermissions,
        controllerGrants: inout [UUID: DroneControllerPermissions],
        followers: inout Set<UUID>,
        grantStore: DroneControllerGrantStore,
        transport: DroneLANTransport
    ) -> (trustedGrants: [UUID: DroneControllerPermissions], storageFailed: Bool) {
        let policies = trustedPeerPolicies(from: records, excluding: revoked)
        transport.updateTrustedControllers(policies)
        var trustedGrants: [UUID: DroneControllerPermissions] = [:]
        var grantsModified = false
        var storageFailed = false
        for record in records where !revoked.contains(record.controllerID) {
            guard let keyData = record.publicKeyData,
                  let publicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData)
            else { continue }
            let peerID = DronePeerID(rawValue: record.controllerID)
            do {
                if let existingPin = try pairingStore.pinnedKey(for: peerID) {
                    guard existingPin.rawRepresentation == keyData else {
                        storageFailed = true
                        continue
                    }
                } else {
                    try pairingStore.approve(publicKey, for: peerID, replacing: nil)
                }
            } catch {
                storageFailed = true
                continue
            }
            let clamped = trustedPermissionSet(from: record.permissions).intersection(ceiling)
            trustedGrants[record.controllerID] = clamped
            if clamped == ceiling, !ceiling.isEmpty, followers.insert(record.controllerID).inserted { grantsModified = true }
            if !clamped.isEmpty {
                let merged = (controllerGrants[record.controllerID] ?? []).union(clamped).intersection(ceiling)
                if controllerGrants[record.controllerID] != merged {
                    controllerGrants[record.controllerID] = merged
                    grantsModified = true
                }
            }
        }
        if grantsModified {
            do {
                try grantStore.save(controllerGrants, followers: followers)
            } catch {
                storageFailed = true
            }
        }
        return (trustedGrants, storageFailed)
    }

    private static func trustedPermissionSet(from names: [String]) -> DroneControllerPermissions {
        var result: DroneControllerPermissions = []
        for name in names {
            switch name {
            case "terminal": result.insert(.terminal)
            case "jobs": result.insert(.jobs)
            case "files": result.insert(.files)
            case "git": result.insert(.git)
            case "agent": result.insert(.agent)
            default: break
            }
        }
        return result
    }
}

// MARK: - Saved benchmark

extension DroneWorkerService {
    static func loadBenchmarkSummary(from url: URL) -> DroneControlBenchmarkSummary? {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_size > 0, info.st_size <= 16 * 1_024, let data = try? Data(contentsOf: url),
              let summary = try? JSONDecoder().decode(DroneControlBenchmarkSummary.self, from: data)
        else { return nil }
        return summary
    }

    static func saveBenchmarkSummary(_ summary: DroneControlBenchmarkSummary, to url: URL) {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(summary), data.count <= 16 * 1_024 else { return }
        try? DroneFileSystem.ensurePrivateDirectory(url.deletingLastPathComponent())
        try? DroneFileSystem.writeAtomically(data, to: url, mode: 0o600)
    }
}
