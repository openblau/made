import CryptoKit
import Darwin
import Foundation

enum DroneHarvestError: Error, Equatable, Sendable {
    case invalidWorkspaceId
    case invalidJobId
    case invalidWorkspaceRoot
    case invalidPattern(String)
    case tooManyPatterns(count: Int, limit: Int)
    case symlinkEscape(String)
    case tooManyMatchedFiles(count: Int, limit: Int)
    case archiveTooLarge(bytes: Int, limit: Int)
    case archiveCreationFailed(exitCode: Int32)
    case archiveNotFound
    case invalidArchivePath
    case unsafeStagingDirectory
    case scanLimitExceeded
}

struct DroneHarvestConfiguration: Equatable, Sendable {
    var maxPatterns: Int
    var maxIncludedPaths: Int
    var maxArchiveBytes: Int
    var maxScannedEntries: Int
    var maxDirectoryDepth: Int
    var maxWildcardsPerPattern: Int
    var tarTimeoutSeconds: TimeInterval
    var tarExecutablePath: String

    static let `default` = DroneHarvestConfiguration(
        maxPatterns: DroneLimits.maxHarvestPatterns,
        maxIncludedPaths: DroneLimits.maxHarvestIncludedPaths,
        maxArchiveBytes: DroneLimits.maxHarvestArchiveBytes,
        maxScannedEntries: 100_000,
        maxDirectoryDepth: 64,
        maxWildcardsPerPattern: 16,
        tarTimeoutSeconds: 60,
        tarExecutablePath: "/usr/bin/tar"
    )
}

/// Packages completed job outputs matched by a `DroneHarvestSpec` into a deterministic,
/// size-bounded `.tar` archive staged for `toolRead`, and discards unharvested output
/// before the next workspace sync wipes the tree (§8).
actor DroneHarvestManager {
    static let harvestReadPathPrefix = ".drone-harvest"
    static let archiveFilename = "harvest.tar"

    private static let metadataFilename = "metadata.json"
    private static let emptyTarArchiveByteCount = 1_024
    private static let maxMetadataBytes = 256 * 1_024

    private struct StagedHarvestRecord: Codable, Equatable, Sendable {
        let artifact: DroneHarvestArtifact
        let discardUnharvested: Bool
        let ownerControllerId: UUID?

        private enum CodingKeys: String, CodingKey {
            case artifact
            case discardUnharvested = "discard_unharvested"
            case ownerControllerId = "owner_controller_id"
        }
    }

    let stagingRoot: URL
    let configuration: DroneHarvestConfiguration
    private let now: @Sendable () -> Date
    private var stagedRecords: [String: [String: StagedHarvestRecord]] = [:]

    init(
        stagingRoot: URL,
        configuration: DroneHarvestConfiguration = .default,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.stagingRoot = stagingRoot.standardizedFileURL
        self.configuration = configuration
        self.now = now
    }

    // MARK: - Validation & Glob Matching

    nonisolated static func validateWorkspaceId(_ workspaceId: String) throws {
        do {
            try DroneToolValidation.validate(workspaceId: workspaceId)
        } catch {
            throw DroneHarvestError.invalidWorkspaceId
        }
    }

    nonisolated static func validateJobId(_ jobId: String) throws {
        let bytes = Array(jobId.utf8)
        guard (1 ... 128).contains(bytes.count),
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !jobId.contains(".."),
              bytes.allSatisfy({ isASCIIAlphaNum($0) || $0 == 46 || $0 == 45 || $0 == 95 })
        else { throw DroneHarvestError.invalidJobId }
    }

    nonisolated static func validateSpec(
        _ spec: DroneHarvestSpec,
        configuration: DroneHarvestConfiguration = .default
    ) throws {
        let maxPatterns = min(configuration.maxPatterns, DroneLimits.maxHarvestPatterns)
        guard !spec.patterns.isEmpty else {
            throw DroneHarvestError.invalidPattern("")
        }
        guard spec.patterns.count <= maxPatterns else {
            throw DroneHarvestError.tooManyPatterns(count: spec.patterns.count, limit: maxPatterns)
        }
        var seen = Set<String>()
        seen.reserveCapacity(spec.patterns.count)
        for pattern in spec.patterns {
            try validatePattern(pattern, maxWildcards: configuration.maxWildcardsPerPattern)
            guard seen.insert(pattern).inserted else {
                throw DroneHarvestError.invalidPattern(pattern)
            }
        }
    }

    nonisolated static func validatePattern(
        _ pattern: String,
        maxWildcards: Int = DroneHarvestConfiguration.default.maxWildcardsPerPattern
    ) throws {
        guard !pattern.isEmpty,
              pattern.utf8.count <= DroneLimits.maxToolPathBytes,
              !pattern.hasPrefix("/"),
              !pattern.hasPrefix("~"),
              !pattern.contains("\\"),
              !pattern.contains("//"),
              !pattern.utf8.contains(0),
              !pattern.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F })
        else { throw DroneHarvestError.invalidPattern(pattern) }

        let components = pattern.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else {
            throw DroneHarvestError.invalidPattern(pattern)
        }
        var wildcardCount = 0
        for component in components {
            guard !component.isEmpty, component != ".", component != ".." else {
                throw DroneHarvestError.invalidPattern(pattern)
            }
            if component.contains("***") {
                throw DroneHarvestError.invalidPattern(pattern)
            }
            for scalar in component.unicodeScalars where scalar == "*" || scalar == "?" {
                wildcardCount += 1
            }
        }
        guard wildcardCount <= maxWildcards else {
            throw DroneHarvestError.invalidPattern(pattern)
        }
        do {
            try DroneToolValidation.validate(path: pattern)
        } catch {
            throw DroneHarvestError.invalidPattern(pattern)
        }
    }

    nonisolated static func matchesPattern(_ relativePath: String, pattern: String) -> Bool {
        guard (try? validatePattern(pattern)) != nil,
              (try? DroneToolValidation.validate(path: relativePath)) != nil
        else { return false }
        let pathSegments = relativePath.split(separator: "/").map(String.init)
        let patternSegments = pattern.split(separator: "/").map(String.init)
        return DroneHarvestGlob.matches(pathSegments: pathSegments, patternSegments: patternSegments)
    }

    nonisolated static func relativeArchivePath(workspaceId: String, jobId: String) throws -> String {
        try validateWorkspaceId(workspaceId)
        try validateJobId(jobId)
        let path = "\(harvestReadPathPrefix)/\(workspaceId)/\(jobId)/\(archiveFilename)"
        do {
            try DroneToolValidation.validate(path: path)
        } catch {
            throw DroneHarvestError.invalidArchivePath
        }
        return path
    }

    nonisolated static func isHarvestArchivePath(_ relativePath: String) -> Bool {
        relativePath.hasPrefix("\(harvestReadPathPrefix)/")
    }

    // MARK: - Harvest Packaging

    func harvest(
        workspaceRoot: URL,
        workspaceId: String,
        jobId: String,
        spec: DroneHarvestSpec,
        ownerControllerId: UUID? = nil
    ) throws -> DroneHarvestArtifact {
        try Self.validateWorkspaceId(workspaceId)
        try Self.validateJobId(jobId)
        try Self.validateSpec(spec, configuration: configuration)

        let canonicalRoot = try DroneHarvestFS.canonicalWorkspaceRoot(workspaceRoot)
        let compiledPatterns = spec.patterns.map(DroneHarvestCompiledPattern.init)
        let matched = try DroneHarvestScanner.collectMatchedFiles(
            in: canonicalRoot,
            patterns: compiledPatterns,
            configuration: configuration
        )

        let effectiveMaxArchiveBytes = min(configuration.maxArchiveBytes, DroneLimits.maxHarvestArchiveBytes)
        guard matched.totalRawBytes <= effectiveMaxArchiveBytes else {
            throw DroneHarvestError.archiveTooLarge(
                bytes: matched.totalRawBytes,
                limit: effectiveMaxArchiveBytes
            )
        }

        let jobDir = try prepareJobStagingDirectory(workspaceId: workspaceId, jobId: jobId)
        let archiveURL = jobDir.appendingPathComponent(Self.archiveFilename)
        let tempArchiveURL = jobDir.appendingPathComponent(".\(Self.archiveFilename).\(UUID().uuidString).tmp")

        do {
            if matched.relativePaths.isEmpty {
                try DroneHarvestFS.writeAtomicallyWithFsync(
                    Data(repeating: 0, count: Self.emptyTarArchiveByteCount),
                    to: archiveURL,
                    mode: 0o600
                )
            } else {
                try DroneHarvestArchiver.createDeterministicTarArchive(
                    destination: tempArchiveURL,
                    workspaceRoot: canonicalRoot,
                    relativePaths: matched.relativePaths,
                    configuration: configuration
                )
                try DroneHarvestArchiver.finalizeStagedArchive(
                    from: tempArchiveURL,
                    to: archiveURL,
                    maxBytes: effectiveMaxArchiveBytes
                )
            }
        } catch {
            _ = Darwin.unlink(tempArchiveURL.path)
            throw error
        }

        let (byteCount, digest) = try DroneHarvestArchiver.inspectAndHashArchive(
            at: archiveURL,
            maxBytes: effectiveMaxArchiveBytes
        )
        let wirePath = try Self.relativeArchivePath(workspaceId: workspaceId, jobId: jobId)
        let artifact = DroneHarvestArtifact(
            jobId: jobId,
            workspaceId: workspaceId,
            archivePath: wirePath,
            includedPaths: matched.relativePaths,
            byteCount: byteCount,
            sha256: digest,
            createdAt: now()
        )
        try DroneToolValidation.validate(harvestArtifact: artifact)

        let record = StagedHarvestRecord(
            artifact: artifact,
            discardUnharvested: spec.discardUnharvested,
            ownerControllerId: ownerControllerId
        )
        try persistRecord(record, in: jobDir)
        var workspaceRecords = stagedRecords[workspaceId] ?? [:]
        workspaceRecords[jobId] = record
        stagedRecords[workspaceId] = workspaceRecords
        return artifact
    }

    /// Fail-closed ownership check that survives daemon restarts via persisted `metadata.json`.
    func authorizesController(_ controllerID: UUID, workspaceId: String, jobId: String) -> Bool {
        guard (try? Self.validateWorkspaceId(workspaceId)) != nil,
              (try? Self.validateJobId(jobId)) != nil
        else { return false }
        if let cached = stagedRecords[workspaceId]?[jobId] {
            return cached.ownerControllerId == controllerID
        }
        guard let onDisk = try? loadStagedRecordFromDisk(workspaceId: workspaceId, jobId: jobId) else {
            return false
        }
        var workspaceRecords = stagedRecords[workspaceId] ?? [:]
        workspaceRecords[jobId] = onDisk
        stagedRecords[workspaceId] = workspaceRecords
        return onDisk.ownerControllerId == controllerID
    }

    // MARK: - Archive Lookup & Chunked toolRead Support

    func resolveArchiveURL(forRelativePath relativePath: String) throws -> URL {
        let (workspaceId, jobId) = try parseRelativeArchivePath(relativePath)
        return try resolveArchiveURL(workspaceId: workspaceId, jobId: jobId)
    }

    func resolveArchiveURL(workspaceId: String, jobId: String) throws -> URL {
        try Self.validateWorkspaceId(workspaceId)
        try Self.validateJobId(jobId)

        let canonicalStaging = try existingCanonicalStagingRoot()
        let workspaceDir = canonicalStaging.appendingPathComponent(workspaceId, isDirectory: true)
        let jobDir = workspaceDir.appendingPathComponent(jobId, isDirectory: true)
        let archiveURL = jobDir.appendingPathComponent(Self.archiveFilename)

        var dirInfo = stat()
        guard Darwin.lstat(workspaceDir.path, &dirInfo) == 0,
              (dirInfo.st_mode & S_IFMT) == S_IFDIR,
              Darwin.lstat(jobDir.path, &dirInfo) == 0,
              (dirInfo.st_mode & S_IFMT) == S_IFDIR
        else { throw DroneHarvestError.archiveNotFound }

        var fileInfo = stat()
        guard Darwin.lstat(archiveURL.path, &fileInfo) == 0 else {
            throw DroneHarvestError.archiveNotFound
        }
        guard (fileInfo.st_mode & S_IFMT) == S_IFREG, fileInfo.st_uid == getuid() else {
            throw DroneHarvestError.unsafeStagingDirectory
        }
        let canonicalArchive = try DroneHarvestFS.canonicalPath(of: archiveURL)
        guard DroneHarvestFS.isContained(canonicalArchive, within: canonicalStaging) else {
            throw DroneHarvestError.symlinkEscape(archiveURL.lastPathComponent)
        }
        return canonicalArchive
    }

    func readArchive(_ request: DroneToolReadRequest) throws -> DroneToolReadResult {
        try readArchive(
            relativePath: request.path,
            offset: request.offset ?? 0,
            maxBytes: request.maxBytes
        )
    }

    func readArchive(
        relativePath: String,
        offset: UInt64 = 0,
        maxBytes: Int = DroneLimits.maxToolReadBytes
    ) throws -> DroneToolReadResult {
        try DroneToolValidation.validate(
            read: DroneToolReadRequest(path: relativePath, maxBytes: maxBytes, offset: offset)
        )
        let archiveURL = try resolveArchiveURL(forRelativePath: relativePath)
        let fd = Darwin.open(archiveURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DroneHarvestError.archiveNotFound }
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid()
        else { throw DroneHarvestError.unsafeStagingDirectory }

        let fileSize = max(0, info.st_size)
        let effectiveLimit = min(configuration.maxArchiveBytes, DroneLimits.maxHarvestArchiveBytes)
        guard fileSize <= Int64(effectiveLimit) else {
            throw DroneHarvestError.archiveTooLarge(bytes: Int(clamping: fileSize), limit: effectiveLimit)
        }
        if offset >= UInt64(fileSize) {
            return DroneToolReadResult(data: Data(), truncated: false)
        }

        let remaining = Int64(fileSize) - Int64(offset)
        let wantBytes = Int(min(remaining, Int64(maxBytes) + 1))
        var buffer = Data(count: wantBytes)
        var bytesRead = 0
        try buffer.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            while bytesRead < wantBytes {
                let currentOffset = off_t(offset) + off_t(bytesRead)
                let transferred = Darwin.pread(
                    fd,
                    base.advanced(by: bytesRead),
                    wantBytes - bytesRead,
                    currentOffset
                )
                if transferred > 0 {
                    bytesRead += transferred
                } else if transferred == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        buffer.count = bytesRead
        let truncated = bytesRead > maxBytes
        return DroneToolReadResult(
            data: truncated ? Data(buffer.prefix(maxBytes)) : buffer,
            truncated: truncated
        )
    }

    func artifact(workspaceId: String, jobId: String) throws -> DroneHarvestArtifact? {
        try Self.validateWorkspaceId(workspaceId)
        try Self.validateJobId(jobId)
        if let cached = stagedRecords[workspaceId]?[jobId] {
            if (try? resolveArchiveURL(workspaceId: workspaceId, jobId: jobId)) != nil {
                return cached.artifact
            }
            stagedRecords[workspaceId]?.removeValue(forKey: jobId)
            return nil
        }
        return try loadStagedRecordFromDisk(workspaceId: workspaceId, jobId: jobId)?.artifact
    }

    func artifacts(forWorkspace workspaceId: String) throws -> [DroneHarvestArtifact] {
        try Self.validateWorkspaceId(workspaceId)
        guard let workspaceDir = try existingWorkspaceStagingDirectory(workspaceId: workspaceId) else {
            stagedRecords.removeValue(forKey: workspaceId)
            return []
        }
        let jobNames = try DroneHarvestFS.sortedDirectoryEntries(at: workspaceDir)
        var results: [DroneHarvestArtifact] = []
        for jobId in jobNames {
            guard (try? Self.validateJobId(jobId)) != nil else { continue }
            if let record = try loadStagedRecordFromDisk(workspaceId: workspaceId, jobId: jobId) {
                results.append(record.artifact)
            }
        }
        return results.sorted { $0.jobId < $1.jobId }
    }

    // MARK: - Unharvested Discard & Purge

    /// Discards staged harvest artifacts for `workspaceId` whose policy is `discardUnharvested == true`
    /// (the default). Call before the next `toolSync` wipes the workspace tree.
    @discardableResult
    func discardUnharvested(workspaceId: String) throws -> Int {
        try Self.validateWorkspaceId(workspaceId)
        guard let workspaceDir = try existingWorkspaceStagingDirectory(workspaceId: workspaceId) else {
            stagedRecords.removeValue(forKey: workspaceId)
            return 0
        }
        let jobNames = try DroneHarvestFS.sortedDirectoryEntries(at: workspaceDir)
        var discardedCount = 0
        for jobId in jobNames {
            let jobDir = workspaceDir.appendingPathComponent(jobId, isDirectory: true)
            let shouldDiscard: Bool
            if let cached = stagedRecords[workspaceId]?[jobId] {
                shouldDiscard = cached.discardUnharvested
            } else if let onDisk = try? loadStagedRecordFromDisk(workspaceId: workspaceId, jobId: jobId) {
                shouldDiscard = onDisk.discardUnharvested
            } else {
                // Default per §8: discard unharvested or orphaned staging entries.
                shouldDiscard = true
            }
            guard shouldDiscard else { continue }
            try DroneHarvestFS.removeContainedItem(jobDir, under: workspaceDir)
            stagedRecords[workspaceId]?.removeValue(forKey: jobId)
            discardedCount += 1
        }
        if stagedRecords[workspaceId]?.isEmpty == true {
            stagedRecords.removeValue(forKey: workspaceId)
        }
        DroneHarvestFS.removeDirectoryIfEmpty(workspaceDir)
        return discardedCount
    }

    /// Unconditionally removes all staged harvest artifacts for `workspaceId`.
    @discardableResult
    func purgeHarvestArtifacts(workspaceId: String) throws -> Int {
        try Self.validateWorkspaceId(workspaceId)
        stagedRecords.removeValue(forKey: workspaceId)
        guard let workspaceDir = try existingWorkspaceStagingDirectory(workspaceId: workspaceId) else {
            return 0
        }
        let entries = try DroneHarvestFS.sortedDirectoryEntries(at: workspaceDir)
        let canonicalStaging = try existingCanonicalStagingRoot()
        try DroneHarvestFS.removeContainedItem(workspaceDir, under: canonicalStaging)
        return entries.count
    }

    func purgeJobArtifact(workspaceId: String, jobId: String) throws {
        try Self.validateWorkspaceId(workspaceId)
        try Self.validateJobId(jobId)
        stagedRecords[workspaceId]?.removeValue(forKey: jobId)
        if stagedRecords[workspaceId]?.isEmpty == true {
            stagedRecords.removeValue(forKey: workspaceId)
        }
        guard let workspaceDir = try existingWorkspaceStagingDirectory(workspaceId: workspaceId) else {
            return
        }
        let jobDir = workspaceDir.appendingPathComponent(jobId, isDirectory: true)
        var info = stat()
        guard Darwin.lstat(jobDir.path, &info) == 0 else { return }
        try DroneHarvestFS.removeContainedItem(jobDir, under: workspaceDir)
        DroneHarvestFS.removeDirectoryIfEmpty(workspaceDir)
    }

    // MARK: - Staging Helpers

    private func prepareJobStagingDirectory(workspaceId: String, jobId: String) throws -> URL {
        try DroneHarvestFS.ensurePrivateDirectory(stagingRoot)
        let canonicalStaging = try DroneHarvestFS.canonicalPath(of: stagingRoot)

        let workspaceDir = canonicalStaging.appendingPathComponent(workspaceId, isDirectory: true)
        try DroneHarvestFS.ensurePrivateDirectory(workspaceDir)
        let canonicalWorkspace = try DroneHarvestFS.canonicalPath(of: workspaceDir)
        guard DroneHarvestFS.isContained(canonicalWorkspace, within: canonicalStaging) else {
            throw DroneHarvestError.unsafeStagingDirectory
        }

        let jobDir = canonicalWorkspace.appendingPathComponent(jobId, isDirectory: true)
        try DroneHarvestFS.ensurePrivateDirectory(jobDir)
        let canonicalJob = try DroneHarvestFS.canonicalPath(of: jobDir)
        guard DroneHarvestFS.isContained(canonicalJob, within: canonicalWorkspace) else {
            throw DroneHarvestError.unsafeStagingDirectory
        }
        return canonicalJob
    }

    private func existingCanonicalStagingRoot() throws -> URL {
        var info = stat()
        guard Darwin.lstat(stagingRoot.path, &info) == 0 else {
            throw DroneHarvestError.archiveNotFound
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw DroneHarvestError.unsafeStagingDirectory
        }
        return try DroneHarvestFS.canonicalPath(of: stagingRoot)
    }

    private func existingWorkspaceStagingDirectory(workspaceId: String) throws -> URL? {
        var stagingInfo = stat()
        guard Darwin.lstat(stagingRoot.path, &stagingInfo) == 0 else { return nil }
        guard (stagingInfo.st_mode & S_IFMT) == S_IFDIR, stagingInfo.st_uid == getuid() else {
            throw DroneHarvestError.unsafeStagingDirectory
        }
        let canonicalStaging = try DroneHarvestFS.canonicalPath(of: stagingRoot)
        let workspaceDir = canonicalStaging.appendingPathComponent(workspaceId, isDirectory: true)
        var info = stat()
        guard Darwin.lstat(workspaceDir.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw DroneHarvestError.unsafeStagingDirectory
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw DroneHarvestError.unsafeStagingDirectory
        }
        let canonicalWorkspace = try DroneHarvestFS.canonicalPath(of: workspaceDir)
        guard DroneHarvestFS.isContained(canonicalWorkspace, within: canonicalStaging) else {
            throw DroneHarvestError.unsafeStagingDirectory
        }
        return canonicalWorkspace
    }

    private func persistRecord(_ record: StagedHarvestRecord, in jobDir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)
        guard data.count <= Self.maxMetadataBytes else {
            throw DroneHarvestError.unsafeStagingDirectory
        }
        try DroneHarvestFS.writeAtomicallyWithFsync(
            data,
            to: jobDir.appendingPathComponent(Self.metadataFilename),
            mode: 0o600
        )
    }

    private func loadStagedRecordFromDisk(workspaceId: String, jobId: String) throws -> StagedHarvestRecord? {
        guard let workspaceDir = try existingWorkspaceStagingDirectory(workspaceId: workspaceId) else {
            return nil
        }
        let jobDir = workspaceDir.appendingPathComponent(jobId, isDirectory: true)
        let metadataURL = jobDir.appendingPathComponent(Self.metadataFilename)
        var info = stat()
        guard Darwin.lstat(metadataURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_size <= Int64(Self.maxMetadataBytes)
        else { return nil }

        let data = try Data(contentsOf: metadataURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(StagedHarvestRecord.self, from: data)
        guard record.artifact.workspaceId == workspaceId,
              record.artifact.jobId == jobId
        else { return nil }
        try DroneToolValidation.validate(harvestArtifact: record.artifact)
        guard (try? resolveArchiveURL(workspaceId: workspaceId, jobId: jobId)) != nil else {
            return nil
        }
        var workspaceRecords = stagedRecords[workspaceId] ?? [:]
        workspaceRecords[jobId] = record
        stagedRecords[workspaceId] = workspaceRecords
        return record
    }

    private func parseRelativeArchivePath(_ relativePath: String) throws -> (workspaceId: String, jobId: String) {
        do {
            try DroneToolValidation.validate(path: relativePath)
        } catch {
            throw DroneHarvestError.invalidArchivePath
        }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 4,
              components[0] == Self.harvestReadPathPrefix,
              components[3] == Self.archiveFilename
        else { throw DroneHarvestError.invalidArchivePath }
        let workspaceId = String(components[1])
        let jobId = String(components[2])
        try Self.validateWorkspaceId(workspaceId)
        try Self.validateJobId(jobId)
        return (workspaceId, jobId)
    }

    private nonisolated static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }
}

// MARK: - Workspace File Scanner & Symlink Containment

private struct DroneHarvestCompiledPattern: Sendable {
    let raw: String
    let segments: [String]
    let hasWildcards: Bool

    init(_ raw: String) {
        self.raw = raw
        self.segments = raw.split(separator: "/").map(String.init)
        self.hasWildcards = raw.contains("*") || raw.contains("?")
    }

    func matches(_ pathSegments: [String]) -> Bool {
        DroneHarvestGlob.matches(pathSegments: pathSegments, patternSegments: segments)
    }

    func canPrefixMatch(_ dirSegments: [String]) -> Bool {
        DroneHarvestGlob.canPrefixMatch(
            dirSegments: dirSegments,
            patternSegments: segments,
            isLiteralPattern: !hasWildcards
        )
    }
}

private struct DroneHarvestMatchedFiles {
    let relativePaths: [String]
    let totalRawBytes: Int
}

private enum DroneHarvestScanner {
    private static let maxSymlinkHops = 16
    private static let skippedDirectoryNames: Set<String> = [".git", ".drone-harvest"]

    private struct FileIdentity: Hashable {
        let device: dev_t
        let inode: ino_t
    }

    private struct ResolvedEntry {
        let canonicalURL: URL
        let isRegularFile: Bool
        let isDirectory: Bool
        let fileSize: Int
        let identity: FileIdentity
    }

    static func collectMatchedFiles(
        in canonicalRoot: URL,
        patterns: [DroneHarvestCompiledPattern],
        configuration: DroneHarvestConfiguration
    ) throws -> DroneHarvestMatchedFiles {
        let maxFiles = min(configuration.maxIncludedPaths, DroneLimits.maxHarvestIncludedPaths)
        var matchedSizes: [String: Int] = [:]
        var scannedCount = 0

        let literalPatterns = patterns.filter { !$0.hasWildcards }
        let globPatterns = patterns.filter(\.hasWildcards)

        for pattern in literalPatterns {
            guard let resolved = try resolveWorkspaceEntry(
                segments: pattern.segments,
                canonicalRoot: canonicalRoot
            ) else { continue }
            if resolved.isRegularFile {
                try recordMatchedFile(
                    relativePath: pattern.raw,
                    fileSize: resolved.fileSize,
                    maxFiles: maxFiles,
                    matchedSizes: &matchedSizes
                )
            } else if resolved.isDirectory {
                try walkDirectory(
                    startDirectory: resolved.canonicalURL,
                    relativePrefix: pattern.segments,
                    canonicalRoot: canonicalRoot,
                    globPatterns: nil,
                    configuration: configuration,
                    maxFiles: maxFiles,
                    scannedCount: &scannedCount,
                    matchedSizes: &matchedSizes
                )
            }
        }

        if !globPatterns.isEmpty {
            try walkDirectory(
                startDirectory: canonicalRoot,
                relativePrefix: [],
                canonicalRoot: canonicalRoot,
                globPatterns: globPatterns,
                configuration: configuration,
                maxFiles: maxFiles,
                scannedCount: &scannedCount,
                matchedSizes: &matchedSizes
            )
        }

        let sortedPaths = matchedSizes.keys.sorted {
            $0.utf8.lexicographicallyPrecedes($1.utf8)
        }
        let maxArchiveBytes = min(configuration.maxArchiveBytes, DroneLimits.maxHarvestArchiveBytes)
        var totalRawBytes = 0
        for path in sortedPaths {
            guard let fileSize = matchedSizes[path] else { continue }
            let (sum, overflow) = totalRawBytes.addingReportingOverflow(fileSize)
            if overflow {
                throw DroneHarvestError.archiveTooLarge(bytes: Int.max, limit: maxArchiveBytes)
            }
            totalRawBytes = sum
        }
        return DroneHarvestMatchedFiles(relativePaths: sortedPaths, totalRawBytes: totalRawBytes)
    }

    private static func walkDirectory(
        startDirectory: URL,
        relativePrefix: [String],
        canonicalRoot: URL,
        globPatterns: [DroneHarvestCompiledPattern]?,
        configuration: DroneHarvestConfiguration,
        maxFiles: Int,
        scannedCount: inout Int,
        matchedSizes: inout [String: Int]
    ) throws {
        var visited = Set<FileIdentity>()
        if let rootIdentity = fileIdentity(atPath: startDirectory.path) {
            visited.insert(rootIdentity)
        }
        var stack: [(url: URL, segments: [String], depth: Int)] = [
            (startDirectory, relativePrefix, relativePrefix.count),
        ]

        while let current = stack.popLast() {
            let entries = try DroneHarvestFS.sortedDirectoryEntries(at: current.url)
            for name in entries.reversed() {
                scannedCount += 1
                guard scannedCount <= configuration.maxScannedEntries else {
                    throw DroneHarvestError.scanLimitExceeded
                }
                if skippedDirectoryNames.contains(name) { continue }

                let childSegments = current.segments + [name]
                let childRelPath = childSegments.joined(separator: "/")
                let matchesFile = globPatterns.map { patterns in
                    patterns.contains { $0.matches(childSegments) }
                } ?? true
                let matchesPrefix = globPatterns.map { patterns in
                    patterns.contains { $0.canPrefixMatch(childSegments) }
                } ?? true
                guard matchesFile || matchesPrefix else { continue }

                let childURL = current.url.appendingPathComponent(name)
                var info = stat()
                guard Darwin.lstat(childURL.path, &info) == 0 else { continue }

                let fileType = info.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    let target = try resolveSymlinkWithinWorkspace(
                        at: childURL,
                        relativePath: childRelPath,
                        canonicalRoot: canonicalRoot,
                        requireContainmentIfNonDirectory: matchesFile
                    )
                    guard let target else { continue }
                    if target.isRegularFile, matchesFile {
                        try recordMatchedFile(
                            relativePath: childRelPath,
                            fileSize: target.fileSize,
                            maxFiles: maxFiles,
                            matchedSizes: &matchedSizes
                        )
                    } else if target.isDirectory,
                              matchesPrefix,
                              current.depth + 1 <= configuration.maxDirectoryDepth,
                              visited.insert(target.identity).inserted {
                        stack.append((target.canonicalURL, childSegments, current.depth + 1))
                    }
                } else if fileType == S_IFREG, matchesFile {
                    let canonicalFile = try DroneHarvestFS.canonicalPath(of: childURL)
                    guard DroneHarvestFS.isContained(canonicalFile, within: canonicalRoot) else {
                        throw DroneHarvestError.symlinkEscape(childRelPath)
                    }
                    try recordMatchedFile(
                        relativePath: childRelPath,
                        fileSize: Int(clamping: max(0, info.st_size)),
                        maxFiles: maxFiles,
                        matchedSizes: &matchedSizes
                    )
                } else if fileType == S_IFDIR, matchesPrefix {
                    guard current.depth + 1 <= configuration.maxDirectoryDepth else { continue }
                    let identity = FileIdentity(device: info.st_dev, inode: info.st_ino)
                    if visited.insert(identity).inserted {
                        stack.append((childURL, childSegments, current.depth + 1))
                    }
                }
            }
        }
    }

    private static func recordMatchedFile(
        relativePath: String,
        fileSize: Int,
        maxFiles: Int,
        matchedSizes: inout [String: Int]
    ) throws {
        do {
            try DroneToolValidation.validate(path: relativePath)
        } catch {
            throw DroneHarvestError.invalidPattern(relativePath)
        }
        if matchedSizes[relativePath] == nil {
            guard matchedSizes.count < maxFiles else {
                throw DroneHarvestError.tooManyMatchedFiles(
                    count: matchedSizes.count + 1,
                    limit: maxFiles
                )
            }
            matchedSizes[relativePath] = fileSize
        }
    }

    private static func resolveWorkspaceEntry(
        segments: [String],
        canonicalRoot: URL
    ) throws -> ResolvedEntry? {
        var currentURL = canonicalRoot
        var traversed: [String] = []

        for (index, segment) in segments.enumerated() {
            traversed.append(segment)
            let relSoFar = traversed.joined(separator: "/")
            let nextURL = currentURL.appendingPathComponent(segment)
            var info = stat()
            guard Darwin.lstat(nextURL.path, &info) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { return nil }
                throw DroneHarvestError.invalidPattern(relSoFar)
            }
            let fileType = info.st_mode & S_IFMT
            let isLast = index == segments.count - 1

            if fileType == S_IFLNK {
                guard let resolved = try resolveSymlinkWithinWorkspace(
                    at: nextURL,
                    relativePath: relSoFar,
                    canonicalRoot: canonicalRoot
                ) else { return nil }
                if isLast { return resolved }
                guard resolved.isDirectory else { return nil }
                currentURL = resolved.canonicalURL
            } else if fileType == S_IFDIR {
                let canonicalDir = try DroneHarvestFS.canonicalPath(of: nextURL)
                guard DroneHarvestFS.isContained(canonicalDir, within: canonicalRoot) else {
                    throw DroneHarvestError.symlinkEscape(relSoFar)
                }
                if isLast {
                    return ResolvedEntry(
                        canonicalURL: canonicalDir,
                        isRegularFile: false,
                        isDirectory: true,
                        fileSize: 0,
                        identity: FileIdentity(device: info.st_dev, inode: info.st_ino)
                    )
                }
                currentURL = canonicalDir
            } else if fileType == S_IFREG {
                guard isLast else { return nil }
                let canonicalFile = try DroneHarvestFS.canonicalPath(of: nextURL)
                guard DroneHarvestFS.isContained(canonicalFile, within: canonicalRoot) else {
                    throw DroneHarvestError.symlinkEscape(relSoFar)
                }
                return ResolvedEntry(
                    canonicalURL: canonicalFile,
                    isRegularFile: true,
                    isDirectory: false,
                    fileSize: Int(clamping: max(0, info.st_size)),
                    identity: FileIdentity(device: info.st_dev, inode: info.st_ino)
                )
            } else {
                return nil
            }
        }
        return nil
    }

    private static func resolveSymlinkWithinWorkspace(
        at linkURL: URL,
        relativePath: String,
        canonicalRoot: URL,
        requireContainmentIfNonDirectory: Bool = true
    ) throws -> ResolvedEntry? {
        var currentURL = linkURL
        for _ in 0 ..< maxSymlinkHops {
            let linkTarget = try DroneHarvestFS.readSymbolicLink(atPath: currentURL.path)
            let parentDir = currentURL.deletingLastPathComponent()
            let candidate: URL = if linkTarget.hasPrefix("/") {
                URL(fileURLWithPath: linkTarget).standardizedFileURL
            } else {
                parentDir.appendingPathComponent(linkTarget).standardizedFileURL
            }

            let resolvedCandidate = DroneHarvestFS.canonicalizeBestEffort(candidate)
            if !DroneHarvestFS.isContained(resolvedCandidate, within: canonicalRoot) {
                if requireContainmentIfNonDirectory {
                    throw DroneHarvestError.symlinkEscape(relativePath)
                }
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(
                    atPath: resolvedCandidate.path,
                    isDirectory: &isDirectory
                ), isDirectory.boolValue {
                    throw DroneHarvestError.symlinkEscape(relativePath)
                }
                return nil
            }

            var targetInfo = stat()
            guard Darwin.lstat(resolvedCandidate.path, &targetInfo) == 0 else {
                if errno == ENOENT { return nil }
                throw DroneHarvestError.symlinkEscape(relativePath)
            }
            let fileType = targetInfo.st_mode & S_IFMT
            if fileType == S_IFLNK {
                currentURL = resolvedCandidate
                continue
            }
            let finalCanonical = try DroneHarvestFS.canonicalPath(of: resolvedCandidate)
            guard DroneHarvestFS.isContained(finalCanonical, within: canonicalRoot) else {
                throw DroneHarvestError.symlinkEscape(relativePath)
            }
            return ResolvedEntry(
                canonicalURL: finalCanonical,
                isRegularFile: fileType == S_IFREG,
                isDirectory: fileType == S_IFDIR,
                fileSize: fileType == S_IFREG ? Int(clamping: max(0, targetInfo.st_size)) : 0,
                identity: FileIdentity(device: targetInfo.st_dev, inode: targetInfo.st_ino)
            )
        }
        throw DroneHarvestError.symlinkEscape(relativePath)
    }

    private static func fileIdentity(atPath path: String) -> FileIdentity? {
        var info = stat()
        guard Darwin.lstat(path, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }
}

// MARK: - Deterministic Tar Archiver

private enum DroneHarvestArchiver {
    private static let hashChunkBytes = 64 * 1_024
    private static let maxStderrBytes = 8 * 1_024
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func createDeterministicTarArchive(
        destination: URL,
        workspaceRoot: URL,
        relativePaths: [String],
        configuration: DroneHarvestConfiguration
    ) throws {
        guard FileManager.default.isExecutableFile(atPath: configuration.tarExecutablePath) else {
            throw DroneHarvestError.archiveCreationFailed(exitCode: 127)
        }

        var pathListData = Data()
        for path in relativePaths {
            pathListData.append(contentsOf: path.utf8)
            pathListData.append(0)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: configuration.tarExecutablePath)
        process.arguments = [
            "--no-xattrs",
            "--no-mac-metadata",
            "--no-acls",
            "--no-fflags",
            "--no-recursion",
            "--uid", "0",
            "--gid", "0",
            "--uname", "",
            "--gname", "",
            "--format", "gnutar",
            "-cf", destination.path,
            "-C", workspaceRoot.path,
            "--null",
            "-T", "-",
        ]
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "COPYFILE_DISABLE": "1",
            "LC_ALL": "C",
            "TZ": "UTC",
        ]

        let stdinPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSemaphore.signal() }

        do {
            try process.run()
        } catch {
            throw DroneHarvestError.archiveCreationFailed(exitCode: -1)
        }

        let ioGroup = DispatchGroup()
        let inputBytes = pathListData
        let writerHandle = stdinPipe.fileHandleForWriting
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                try? writerHandle.close()
                ioGroup.leave()
            }
            DroneHarvestFS.writeDataIgnoringBrokenPipe(inputBytes, to: writerHandle.fileDescriptor)
        }

        let stderrHandle = stderrPipe.fileHandleForReading
        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? stderrHandle.close()
                ioGroup.leave()
            }
            DroneHarvestFS.drainBounded(stderrHandle.fileDescriptor, maxBytes: maxStderrBytes)
        }

        let timeout = max(1, configuration.tarTimeoutSeconds)
        if exitSemaphore.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exitSemaphore.wait(timeout: .now() + 2) == .timedOut {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = exitSemaphore.wait(timeout: .now() + 2)
            }
            ioGroup.wait()
            throw DroneHarvestError.archiveCreationFailed(exitCode: -1)
        }
        ioGroup.wait()

        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw DroneHarvestError.archiveCreationFailed(exitCode: process.terminationStatus)
        }
    }

    static func finalizeStagedArchive(
        from tempArchiveURL: URL,
        to finalArchiveURL: URL,
        maxBytes: Int
    ) throws {
        var info = stat()
        guard Darwin.lstat(tempArchiveURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG
        else { throw DroneHarvestError.archiveCreationFailed(exitCode: -1) }

        let size = Int(clamping: max(0, info.st_size))
        guard size <= maxBytes else {
            throw DroneHarvestError.archiveTooLarge(bytes: size, limit: maxBytes)
        }

        guard Darwin.chmod(tempArchiveURL.path, 0o600) == 0 else {
            throw DroneHarvestError.unsafeStagingDirectory
        }
        let fd = Darwin.open(tempArchiveURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 {
            _ = Darwin.fsync(fd)
            _ = Darwin.close(fd)
        }
        guard Darwin.rename(tempArchiveURL.path, finalArchiveURL.path) == 0 else {
            throw DroneHarvestError.unsafeStagingDirectory
        }
        DroneHarvestFS.fsyncDirectory(finalArchiveURL.deletingLastPathComponent())
    }

    static func inspectAndHashArchive(
        at archiveURL: URL,
        maxBytes: Int
    ) throws -> (byteCount: Int, sha256: String) {
        let fd = Darwin.open(archiveURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DroneHarvestError.archiveNotFound }
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG
        else { throw DroneHarvestError.unsafeStagingDirectory }

        let byteCount = Int(clamping: max(0, info.st_size))
        guard byteCount <= maxBytes else {
            throw DroneHarvestError.archiveTooLarge(bytes: byteCount, limit: maxBytes)
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: hashChunkBytes)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if bytesRead > 0 {
                hasher.update(data: buffer.prefix(bytesRead))
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return (byteCount, hexDigest(hasher.finalize()))
    }

    private static func hexDigest(_ digest: SHA256.Digest) -> String {
        var utf8 = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in digest {
            utf8[index] = hexDigits[Int(byte >> 4)]
            utf8[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: utf8, as: UTF8.self)
    }
}

// MARK: - Low-level Filesystem Utilities

private enum DroneHarvestFS {
    static func canonicalWorkspaceRoot(_ workspaceRoot: URL) throws -> URL {
        let canonical = try canonicalPath(of: workspaceRoot)
        var info = stat()
        guard Darwin.lstat(canonical.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR
        else { throw DroneHarvestError.invalidWorkspaceRoot }
        return canonical
    }

    static func ensurePrivateDirectory(_ url: URL) throws {
        var info = stat()
        if Darwin.lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
                throw DroneHarvestError.unsafeStagingDirectory
            }
            guard Darwin.chmod(url.path, 0o700) == 0 else {
                throw DroneHarvestError.unsafeStagingDirectory
            }
            return
        }
        guard errno == ENOENT else { throw DroneHarvestError.unsafeStagingDirectory }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard Darwin.lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(),
              Darwin.chmod(url.path, 0o700) == 0
        else { throw DroneHarvestError.unsafeStagingDirectory }
    }

    static func canonicalPath(of url: URL) throws -> URL {
        guard let resolved = Darwin.realpath(url.path, nil) else {
            throw DroneHarvestError.invalidWorkspaceRoot
        }
        defer { Darwin.free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved)).standardizedFileURL
    }

    static func canonicalizeBestEffort(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        if let resolved = Darwin.realpath(standardized.path, nil) {
            defer { Darwin.free(resolved) }
            return URL(fileURLWithPath: String(cString: resolved)).standardizedFileURL
        }
        var suffix: [String] = []
        var cursor = standardized
        while cursor.path != "/" {
            suffix.append(cursor.lastPathComponent)
            cursor = cursor.deletingLastPathComponent()
            if let resolved = Darwin.realpath(cursor.path, nil) {
                defer { Darwin.free(resolved) }
                var rebuilt = URL(fileURLWithPath: String(cString: resolved))
                for component in suffix.reversed() {
                    rebuilt.appendPathComponent(component)
                }
                return rebuilt.standardizedFileURL
            }
        }
        return standardized
    }

    static func readSymbolicLink(atPath path: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = Darwin.readlink(path, &buffer, buffer.count - 1)
        guard length > 0, length < buffer.count else {
            throw DroneHarvestError.symlinkEscape(path)
        }
        buffer[length] = 0
        let bytes = buffer.prefix(length).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func sortedDirectoryEntries(at directory: URL) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    static func removeContainedItem(_ item: URL, under parent: URL) throws {
        var info = stat()
        guard Darwin.lstat(item.path, &info) == 0 else { return }
        guard isContained(item.standardizedFileURL, within: parent.standardizedFileURL),
              item.standardizedFileURL.path != parent.standardizedFileURL.path
        else { throw DroneHarvestError.unsafeStagingDirectory }
        try FileManager.default.removeItem(at: item)
    }

    static func removeDirectoryIfEmpty(_ directory: URL) {
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        if remaining.isEmpty {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    static func writeAtomicallyWithFsync(_ data: Data, to destination: URL, mode: mode_t) throws {
        let parent = destination.deletingLastPathComponent()
        let tempURL = parent.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        var fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw DroneHarvestError.unsafeStagingDirectory }
        do {
            try writeAll(data, to: fd)
            guard Darwin.fchmod(fd, mode) == 0, Darwin.fsync(fd) == 0 else {
                throw DroneHarvestError.unsafeStagingDirectory
            }
            _ = Darwin.close(fd)
            fd = -1
            guard Darwin.rename(tempURL.path, destination.path) == 0 else {
                throw DroneHarvestError.unsafeStagingDirectory
            }
            fsyncDirectory(parent)
        } catch {
            if fd >= 0 { _ = Darwin.close(fd) }
            _ = Darwin.unlink(tempURL.path)
            throw error
        }
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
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
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }

    static func writeDataIgnoringBrokenPipe(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let bytesWritten = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if bytesWritten > 0 {
                    written += bytesWritten
                } else if bytesWritten < 0, errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }

    static func drainBounded(_ fd: Int32, maxBytes: Int) {
        var buffer = [UInt8](repeating: 0, count: 1_024)
        var total = 0
        while total < maxBytes {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if bytesRead > 0 {
                total += bytesRead
            } else if bytesRead < 0, errno == EINTR {
                continue
            } else {
                break
            }
        }
    }

    static func fsyncDirectory(_ directory: URL) {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return }
        _ = Darwin.fsync(fd)
        _ = Darwin.close(fd)
    }

    static func isContained(_ candidate: URL, within root: URL) -> Bool {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return candidate.path == root.path || candidate.path.hasPrefix(rootPath)
    }
}

// MARK: - Polynomial-Time Glob Matcher

private enum DroneHarvestGlob {
    static func matches(pathSegments: [String], patternSegments: [String]) -> Bool {
        let finalRow = matchPrefixRow(segments: pathSegments, patternSegments: patternSegments)
        return finalRow[patternSegments.count]
    }

    /// Returns `true` if some non-empty descendant path `dirSegments + tail` could match `patternSegments`.
    static func canPrefixMatch(
        dirSegments: [String],
        patternSegments: [String],
        isLiteralPattern: Bool
    ) -> Bool {
        let row = matchPrefixRow(segments: dirSegments, patternSegments: patternSegments)
        let patternCount = patternSegments.count
        for index in 0 ..< patternCount where row[index] {
            return true
        }
        if row[patternCount], patternSegments.last == "**" || isLiteralPattern {
            return true
        }
        return false
    }

    private static func matchPrefixRow(segments: [String], patternSegments: [String]) -> [Bool] {
        let patternCount = patternSegments.count
        guard patternCount > 0 else { return [segments.isEmpty] }
        var current = [Bool](repeating: false, count: patternCount + 1)
        current[0] = true
        for j in 1 ... patternCount where patternSegments[j - 1] == "**" {
            current[j] = current[j - 1]
        }

        for segment in segments {
            var next = [Bool](repeating: false, count: patternCount + 1)
            for j in 1 ... patternCount {
                let pattern = patternSegments[j - 1]
                if pattern == "**" {
                    next[j] = next[j - 1] || current[j]
                } else if current[j - 1] {
                    next[j] = matchSegment(segment, pattern: pattern)
                }
            }
            current = next
        }
        return current
    }

    private static func matchSegment(_ text: String, pattern: String) -> Bool {
        if !pattern.contains("*"), !pattern.contains("?") {
            return text == pattern
        }
        let textChars = Array(text)
        let patternChars = Array(pattern)
        let patternCount = patternChars.count
        guard patternCount > 0 else { return textChars.isEmpty }

        var current = [Bool](repeating: false, count: patternCount + 1)
        current[0] = true
        for j in 1 ... patternCount where patternChars[j - 1] == "*" {
            current[j] = current[j - 1]
        }

        for char in textChars {
            var next = [Bool](repeating: false, count: patternCount + 1)
            for j in 1 ... patternCount {
                let pat = patternChars[j - 1]
                if pat == "*" {
                    next[j] = next[j - 1] || current[j]
                } else if pat == "?" || pat == char {
                    next[j] = current[j - 1]
                }
            }
            current = next
        }
        return current[patternCount]
    }
}
