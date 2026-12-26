import Darwin
import Foundation

enum DroneWorktreeRegistryError: Error, Equatable, Sendable {
    case fileTooLarge(bytes: Int, limit: Int)
    case unsupportedSchemaVersion(Int)
    case corruptedRegistry
    case tooManyWorktrees(count: Int, limit: Int)
    case workspaceNotFound(String)
    case mismatchedJobId(expected: String?, actual: String)
    case invalidJobId
    case persistenceFailed(String)
}

struct DroneFleetWorktreeStatusSummary: Codable, Equatable, CustomStringConvertible, Sendable {
    struct DroneSummary: Codable, Equatable, Sendable {
        let droneHostname: String
        let worktreeCount: Int
        let activeJobCount: Int
        let activeJobIds: [String]
        let workspaceIds: [String]
        let lastUpdatedAt: Date?

        private enum CodingKeys: String, CodingKey {
            case droneHostname = "drone_hostname"
            case worktreeCount = "worktree_count"
            case activeJobCount = "active_job_count"
            case activeJobIds = "active_job_ids"
            case workspaceIds = "workspace_ids"
            case lastUpdatedAt = "last_updated_at"
        }
    }

    let generatedAt: Date
    let totalWorktrees: Int
    let activeJobCount: Int
    let drones: [DroneSummary]
    let worktrees: [DroneWorktreeRecord]

    private enum CodingKeys: String, CodingKey {
        case generatedAt = "generated_at"
        case totalWorktrees = "total_worktrees"
        case activeJobCount = "active_job_count"
        case drones
        case worktrees
    }

    var description: String {
        formattedTable()
    }

    func formattedTable() -> String {
        guard !worktrees.isEmpty else {
            return "No synced worktrees registered."
        }

        let headers = ["WORKSPACE", "DRONE", "TIP", "ACTIVE JOB", "UPDATED"]
        let isoStyle = Date.ISO8601FormatStyle(timeZone: TimeZone(secondsFromGMT: 0) ?? .gmt)
        let rows: [[String]] = worktrees.map { record in
            [
                record.workspaceId,
                record.droneHostname,
                String(record.lastSyncedTip.prefix(12)),
                record.activeJobId ?? "-",
                record.updatedAt.formatted(isoStyle),
            ]
        }

        var widths = headers.map(\.count)
        for row in rows {
            for (index, cell) in row.enumerated() where cell.count > widths[index] {
                widths[index] = cell.count
            }
        }

        var lines: [String] = []
        lines.reserveCapacity(rows.count + 3)
        lines.append(Self.formatRow(headers, widths: widths))
        lines.append(widths.map { String(repeating: "-", count: $0) }.joined(separator: "  "))
        for row in rows {
            lines.append(Self.formatRow(row, widths: widths))
        }
        let droneLabel = drones.count == 1 ? "drone" : "drones"
        let worktreeLabel = totalWorktrees == 1 ? "worktree" : "worktrees"
        let jobLabel = activeJobCount == 1 ? "active job" : "active jobs"
        lines.append(
            "Fleet: \(totalWorktrees) \(worktreeLabel) across \(drones.count) \(droneLabel) "
                + "(\(activeJobCount) \(jobLabel))"
        )
        return lines.joined(separator: "\n")
    }

    func formattedJSON(prettyPrinted: Bool = true) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = prettyPrinted
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard let text = String(data: data, encoding: .utf8) else {
            throw DroneWorktreeRegistryError.persistenceFailed("utf8_encoding_failed")
        }
        return text
    }

    private static func formatRow(_ cells: [String], widths: [Int]) -> String {
        cells.enumerated().map { index, cell in
            if index == cells.count - 1 {
                return cell
            }
            let padding = max(0, widths[index] - cell.count)
            return cell + String(repeating: " ", count: padding)
        }.joined(separator: "  ")
    }
}

/// Pilot-side atomic persistence manager for `worktrees.json` (§9).
/// Maps `workspaceId -> DroneWorktreeRecord` (`droneHostname`, `lastSyncedTip`,
/// `activeJobId`, `updatedAt`), survives Pilot crashes via `loadRecoveryMap()`,
/// and formats fleet-wide status views.
actor DroneWorktreeRegistry {
    static let maxFileBytes = 4 * 1_024 * 1_024
    static let maxWorktreeRecords = 4_096

    let fileURL: URL
    private let maxRecords: Int
    private let maxFileBytes: Int
    private let now: @Sendable () -> Date
    private var records: [String: DroneWorktreeRecord] = [:]
    private var isLoaded = false

    init(
        fileURL: URL = DroneWorktreeRecord.defaultRegistryURL(),
        maxRecords: Int = maxWorktreeRecords,
        maxFileBytes: Int = maxFileBytes,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.fileURL = fileURL.standardizedFileURL
        self.maxRecords = max(1, maxRecords)
        self.maxFileBytes = max(1_024, maxFileBytes)
        self.now = now
    }

    static func production(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> DroneWorktreeRegistry {
        DroneWorktreeRegistry(
            fileURL: DroneWorktreeRecord.defaultRegistryURL(environment: environment)
        )
    }

    // MARK: - Recovery & Queries

    /// Reloads `worktrees.json` from disk so Pilot recovers every workspace's last drone,
    /// last synced tip, and active job ID after a crash or restart.
    @discardableResult
    func loadRecoveryMap() throws -> [String: DroneWorktreeRecord] {
        let loaded = try readSnapshotFromDisk()
        let cutoff = now().addingTimeInterval(-30 * 24 * 60 * 60)
        let retained = loaded.worktrees.filter { !$0.value.jobs.isEmpty || $0.value.updatedAt >= cutoff }
        if retained.count != loaded.worktrees.count { try persistAtomically(retained) }
        records = retained
        isLoaded = true
        return records
    }

    func record(for workspaceId: String) throws -> DroneWorktreeRecord? {
        try DroneToolValidation.validate(workspaceId: workspaceId)
        try loadIfNeeded()
        return records[workspaceId]
    }

    func allRecords() throws -> [DroneWorktreeRecord] {
        try loadIfNeeded()
        return Self.sortedRecords(records.values)
    }

    func activeJobs() throws -> [DroneWorktreeRecord] {
        try loadIfNeeded()
        return Self.sortedRecords(records.values.filter { $0.activeJobId != nil })
    }

    func records(forDrone hostname: String) throws -> [DroneWorktreeRecord] {
        try loadIfNeeded()
        let normalized = hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Self.sortedRecords(
            records.values.filter { $0.droneHostname.lowercased() == normalized }
        )
    }

    func snapshot() throws -> DroneWorktreeRegistrySnapshot {
        try loadIfNeeded()
        return DroneWorktreeRegistrySnapshot(
            schemaVersion: DroneWorktreeRegistrySnapshot.currentSchemaVersion,
            worktrees: records
        )
    }

    // MARK: - Atomic Mutations

    /// Atomically updates `worktrees.json` when a workspace completes `toolSync`.
    @discardableResult
    func recordSync(
        workspaceId: String,
        droneHostname: String,
        tip: String,
        preserveActiveJobId: Bool = false, droneId: UUID? = nil, plane: DroneWorktreeRecord.Plane? = nil
    ) throws -> DroneWorktreeRecord {
        try loadIfNeeded()
        let existing = records[workspaceId]
        let record = DroneWorktreeRecord(
            workspaceId: workspaceId,
            droneHostname: droneHostname,
            lastSyncedTip: tip,
            updatedAt: now(), droneId: droneId ?? (existing?.droneHostname == droneHostname ? existing?.droneId : nil),
            activeJobIds: preserveActiveJobId ? existing?.jobs : nil, plane: plane ?? existing?.plane
        )
        try record.validate()

        var next = records
        if next[workspaceId] == nil, next.count >= maxRecords {
            throw DroneWorktreeRegistryError.tooManyWorktrees(
                count: next.count + 1,
                limit: maxRecords
            )
        }
        next[workspaceId] = record
        try persistAtomically(next)
        records = next
        return record
    }

    /// Atomically updates `worktrees.json` when a job is created on a synced workspace.
    @discardableResult
    func recordJobCreate(
        workspaceId: String,
        jobId: String,
        droneHostname: String? = nil,
        lastSyncedTip: String? = nil
    ) throws -> DroneWorktreeRecord {
        try DroneToolValidation.validate(workspaceId: workspaceId)
        try Self.validateJobId(jobId)
        try loadIfNeeded()

        let existing = records[workspaceId]
        guard let resolvedHostname = droneHostname ?? existing?.droneHostname,
              let resolvedTip = lastSyncedTip ?? existing?.lastSyncedTip
        else { throw DroneWorktreeRegistryError.workspaceNotFound(workspaceId) }

        let record = DroneWorktreeRecord(
            workspaceId: workspaceId,
            droneHostname: resolvedHostname,
            lastSyncedTip: resolvedTip,
            updatedAt: now(), droneId: existing?.droneId,
            activeJobIds: (existing?.jobs.filter { $0 != jobId } ?? []) + [jobId], plane: existing?.plane
        )
        try record.validate()

        var next = records
        if next[workspaceId] == nil, next.count >= maxRecords {
            throw DroneWorktreeRegistryError.tooManyWorktrees(
                count: next.count + 1,
                limit: maxRecords
            )
        }
        next[workspaceId] = record
        try persistAtomically(next)
        records = next
        return record
    }

    /// Atomically clears `activeJobId` in `worktrees.json` when a job completes or cancels.
    @discardableResult
    func recordJobComplete(
        workspaceId: String,
        jobId: String? = nil
    ) throws -> DroneWorktreeRecord {
        try DroneToolValidation.validate(workspaceId: workspaceId)
        if let jobId {
            try Self.validateJobId(jobId)
        }
        try loadIfNeeded()

        guard let existing = records[workspaceId] else {
            throw DroneWorktreeRegistryError.workspaceNotFound(workspaceId)
        }
        if let jobId, let currentActive = existing.activeJobId, !existing.jobs.contains(jobId) {
            throw DroneWorktreeRegistryError.mismatchedJobId(
                expected: currentActive,
                actual: jobId
            )
        }

        let updated = DroneWorktreeRecord(
            workspaceId: existing.workspaceId,
            droneHostname: existing.droneHostname,
            lastSyncedTip: existing.lastSyncedTip,
            updatedAt: now(), droneId: existing.droneId,
            activeJobIds: jobId.map { finished in existing.jobs.filter { $0 != finished } }, plane: existing.plane
        )
        try updated.validate()

        var next = records
        next[workspaceId] = updated
        try persistAtomically(next)
        records = next
        return updated
    }

    /// Atomically removes a workspace entry from `worktrees.json`.
    @discardableResult
    func removeWorktree(workspaceId: String) throws -> Bool {
        try DroneToolValidation.validate(workspaceId: workspaceId)
        try loadIfNeeded()
        guard records[workspaceId] != nil else { return false }

        var next = records
        next.removeValue(forKey: workspaceId)
        try persistAtomically(next)
        records = next
        return true
    }

    // MARK: - Fleet Status Views

    func fleetStatusSummary() throws -> DroneFleetWorktreeStatusSummary {
        try loadIfNeeded()
        let sorted = Self.sortedRecordsForFleetView(records.values)
        var grouped: [String: [DroneWorktreeRecord]] = [:]
        for record in sorted {
            grouped[record.droneHostname, default: []].append(record)
        }
        let droneSummaries = grouped.keys.sorted().map { hostname -> DroneFleetWorktreeStatusSummary.DroneSummary in
            let entries = grouped[hostname] ?? []
            let activeIds = entries.flatMap(\.jobs).sorted()
            let workspaceIds = entries.map(\.workspaceId).sorted()
            let latestUpdate = entries.map(\.updatedAt).max()
            return DroneFleetWorktreeStatusSummary.DroneSummary(
                droneHostname: hostname,
                worktreeCount: entries.count,
                activeJobCount: activeIds.count,
                activeJobIds: activeIds,
                workspaceIds: workspaceIds,
                lastUpdatedAt: latestUpdate
            )
        }
        let totalActiveJobs = sorted.reduce(0) { $0 + $1.jobs.count }
        return DroneFleetWorktreeStatusSummary(
            generatedAt: now(),
            totalWorktrees: sorted.count,
            activeJobCount: totalActiveJobs,
            drones: droneSummaries,
            worktrees: sorted
        )
    }

    func fleetStatusTable() throws -> String {
        try fleetStatusSummary().formattedTable()
    }

    func fleetStatusJSON(prettyPrinted: Bool = true) throws -> String {
        try fleetStatusSummary().formattedJSON(prettyPrinted: prettyPrinted)
    }

    // MARK: - Disk I/O (Bounded & Atomic with fsync)

    private func loadIfNeeded() throws {
        guard !isLoaded else { return }
        _ = try loadRecoveryMap()
    }

    private func readSnapshotFromDisk() throws -> DroneWorktreeRegistrySnapshot {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT {
                return DroneWorktreeRegistrySnapshot()
            }
            throw DroneWorktreeRegistryError.persistenceFailed("open_failed_\(errno)")
        }
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG
        else { throw DroneWorktreeRegistryError.corruptedRegistry }

        let size = max(0, info.st_size)
        guard size <= Int64(maxFileBytes) else {
            throw DroneWorktreeRegistryError.fileTooLarge(
                bytes: Int(clamping: size),
                limit: maxFileBytes
            )
        }
        let data = try Self.readAll(from: fd, expectedMaxBytes: maxFileBytes)
        guard data.count <= maxFileBytes else {
            throw DroneWorktreeRegistryError.fileTooLarge(bytes: data.count, limit: maxFileBytes)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: DroneWorktreeRegistrySnapshot
        do {
            decoded = try decoder.decode(DroneWorktreeRegistrySnapshot.self, from: data)
        } catch {
            throw DroneWorktreeRegistryError.corruptedRegistry
        }

        guard decoded.schemaVersion == DroneWorktreeRegistrySnapshot.currentSchemaVersion else {
            throw DroneWorktreeRegistryError.unsupportedSchemaVersion(decoded.schemaVersion)
        }
        guard decoded.worktrees.count <= maxRecords else {
            throw DroneWorktreeRegistryError.tooManyWorktrees(
                count: decoded.worktrees.count,
                limit: maxRecords
            )
        }
        for (key, record) in decoded.worktrees {
            guard key == record.workspaceId else {
                throw DroneWorktreeRegistryError.corruptedRegistry
            }
            do {
                try record.validate()
            } catch {
                throw DroneWorktreeRegistryError.corruptedRegistry
            }
        }
        return decoded
    }

    private func persistAtomically(_ worktrees: [String: DroneWorktreeRecord]) throws {
        guard worktrees.count <= maxRecords else {
            throw DroneWorktreeRegistryError.tooManyWorktrees(
                count: worktrees.count,
                limit: maxRecords
            )
        }
        for (key, record) in worktrees {
            guard key == record.workspaceId else {
                throw DroneWorktreeRegistryError.corruptedRegistry
            }
            try record.validate()
        }

        let snapshot = DroneWorktreeRegistrySnapshot(
            schemaVersion: DroneWorktreeRegistrySnapshot.currentSchemaVersion,
            worktrees: worktrees
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        guard data.count <= maxFileBytes else {
            throw DroneWorktreeRegistryError.fileTooLarge(bytes: data.count, limit: maxFileBytes)
        }

        let parentDir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true
            )
        } catch {
            throw DroneWorktreeRegistryError.persistenceFailed("mkdir_failed")
        }

        var existingInfo = stat()
        if Darwin.lstat(fileURL.path, &existingInfo) == 0 {
            guard (existingInfo.st_mode & S_IFMT) == S_IFREG else {
                throw DroneWorktreeRegistryError.persistenceFailed("destination_not_regular_file")
            }
        }

        let tempURL = parentDir.appendingPathComponent(
            ".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp"
        )
        var fd = Darwin.open(
            tempURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard fd >= 0 else {
            throw DroneWorktreeRegistryError.persistenceFailed("temp_open_failed_\(errno)")
        }

        do {
            try Self.writeAll(data, to: fd)
            guard Darwin.fchmod(fd, 0o600) == 0 else {
                throw DroneWorktreeRegistryError.persistenceFailed("fchmod_failed_\(errno)")
            }
            guard Darwin.fsync(fd) == 0 else {
                throw DroneWorktreeRegistryError.persistenceFailed("fsync_failed_\(errno)")
            }
            guard Darwin.close(fd) == 0 else {
                fd = -1
                throw DroneWorktreeRegistryError.persistenceFailed("close_failed_\(errno)")
            }
            fd = -1
            guard Darwin.rename(tempURL.path, fileURL.path) == 0 else {
                throw DroneWorktreeRegistryError.persistenceFailed("rename_failed_\(errno)")
            }
            Self.fsyncDirectory(parentDir)
        } catch {
            if fd >= 0 { _ = Darwin.close(fd) }
            _ = Darwin.unlink(tempURL.path)
            throw error
        }
    }

    // MARK: - Private Helpers

    private static func validateJobId(_ jobId: String) throws {
        guard (1 ... 128).contains(jobId.utf8.count),
              !jobId.utf8.contains(0),
              jobId.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
        else { throw DroneWorktreeRegistryError.invalidJobId }
    }

    private static func sortedRecords<S: Sequence>(
        _ sequence: S
    ) -> [DroneWorktreeRecord] where S.Element == DroneWorktreeRecord {
        sequence.sorted { $0.workspaceId < $1.workspaceId }
    }

    private static func sortedRecordsForFleetView<S: Sequence>(
        _ sequence: S
    ) -> [DroneWorktreeRecord] where S.Element == DroneWorktreeRecord {
        sequence.sorted { lhs, rhs in
            if lhs.droneHostname != rhs.droneHostname {
                return lhs.droneHostname < rhs.droneHostname
            }
            return lhs.workspaceId < rhs.workspaceId
        }
    }

    private static func readAll(from fd: Int32, expectedMaxBytes: Int) throws -> Data {
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if bytesRead > 0 {
                if output.count + bytesRead > expectedMaxBytes {
                    throw DroneWorktreeRegistryError.fileTooLarge(
                        bytes: output.count + bytesRead,
                        limit: expectedMaxBytes
                    )
                }
                output.append(contentsOf: chunk.prefix(bytesRead))
            } else if bytesRead == 0 {
                return output
            } else if errno == EINTR {
                continue
            } else {
                throw DroneWorktreeRegistryError.persistenceFailed("read_failed_\(errno)")
            }
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let bytesWritten = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if bytesWritten > 0 {
                    written += bytesWritten
                } else if bytesWritten < 0, errno == EINTR {
                    continue
                } else {
                    throw DroneWorktreeRegistryError.persistenceFailed("write_failed_\(errno)")
                }
            }
        }
    }

    private static func fsyncDirectory(_ directory: URL) {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        _ = Darwin.fsync(fd)
        _ = Darwin.close(fd)
    }
}
