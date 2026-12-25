import CryptoKit
import Darwin
import Foundation

private final class DroneWorkspaceMutationLocks: @unchecked Sendable {
    static let shared = DroneWorkspaceMutationLocks()

    private final class Entry {
        let lock = NSLock()
        var activeCount = 0
    }

    private let guardLock = NSLock()
    private var entries: [String: Entry] = [:]

    var activeEntryCount: Int {
        guardLock.withLock { entries.count }
    }

    func withLock<T>(canonicalPath: String, body: () throws -> T) rethrows -> T {
        let entry: Entry = guardLock.withLock {
            let existing = entries[canonicalPath] ?? Entry()
            existing.activeCount += 1
            entries[canonicalPath] = existing
            return existing
        }
        entry.lock.lock()
        defer {
            entry.lock.unlock()
            guardLock.withLock {
                entry.activeCount -= 1
                if entry.activeCount == 0, entries[canonicalPath] === entry {
                    entries.removeValue(forKey: canonicalPath)
                }
            }
        }
        return try body()
    }
}

private final class DroneDynamicWorkspaceRoots: @unchecked Sendable {
    private let lock = NSLock()
    private var rootsByKey: [String: URL] = [:]
    private var rootsByExactUUID: [UUID: URL] = [:]
    private var mappedUUIDByKey: [String: UUID] = [:]
    private var keysByMappedUUID: [UUID: Set<String>] = [:]

    func register(_ canonicalRoot: URL, workspaceId: String, mappedWorkspaceID: UUID?) {
        lock.withLock {
            rootsByKey[workspaceId] = canonicalRoot
            let parsedUUID = UUID(uuidString: workspaceId)
            if let parsedUUID {
                rootsByExactUUID[parsedUUID] = canonicalRoot
            }
            let effectiveMapped = mappedWorkspaceID ?? parsedUUID
            if let previous = mappedUUIDByKey[workspaceId], previous != effectiveMapped {
                keysByMappedUUID[previous]?.remove(workspaceId)
                if keysByMappedUUID[previous]?.isEmpty == true {
                    keysByMappedUUID.removeValue(forKey: previous)
                }
            }
            if let effectiveMapped {
                mappedUUIDByKey[workspaceId] = effectiveMapped
                keysByMappedUUID[effectiveMapped, default: []].insert(workspaceId)
            }
        }
    }

    func unregister(workspaceId: String) {
        lock.withLock {
            rootsByKey.removeValue(forKey: workspaceId)
            if let mapped = mappedUUIDByKey.removeValue(forKey: workspaceId) {
                keysByMappedUUID[mapped]?.remove(workspaceId)
                if keysByMappedUUID[mapped]?.isEmpty == true {
                    keysByMappedUUID.removeValue(forKey: mapped)
                }
            }
            if let parsed = UUID(uuidString: workspaceId) {
                rootsByExactUUID.removeValue(forKey: parsed)
            }
        }
    }

    func root(forKey key: String) -> (url: URL, mappedUUID: UUID?)? {
        lock.withLock {
            guard let url = rootsByKey[key] else { return nil }
            return (url, mappedUUIDByKey[key])
        }
    }

    func root(forExactUUID id: UUID) -> URL? {
        lock.withLock { rootsByExactUUID[id] ?? rootsByKey[id.uuidString] }
    }

    func uniqueMappedRoot(forUUID id: UUID) -> URL? {
        lock.withLock {
            guard let keys = keysByMappedUUID[id], keys.count == 1, let onlyKey = keys.first else {
                return nil
            }
            return rootsByKey[onlyKey]
        }
    }

    func contains(workspaceID: UUID) -> Bool {
        lock.withLock {
            rootsByExactUUID[workspaceID] != nil
                || rootsByKey[workspaceID.uuidString] != nil
                || !(keysByMappedUUID[workspaceID]?.isEmpty ?? true)
        }
    }

    func isMapped(workspaceKey: String, to leaseWorkspaceID: UUID) -> Bool {
        lock.withLock {
            if let mapped = mappedUUIDByKey[workspaceKey], mapped == leaseWorkspaceID {
                return true
            }
            if let parsed = UUID(uuidString: workspaceKey), parsed == leaseWorkspaceID {
                return rootsByExactUUID[parsed] != nil || rootsByKey[workspaceKey] != nil
            }
            return false
        }
    }
}

struct DroneWorkspaceRegistry: Sendable {
    private let roots: [UUID: URL]
    private let dynamicRoots = DroneDynamicWorkspaceRoots()
    private let maximumPathBytes: Int

    init(workspaces: [UUID: URL], maximumPathBytes: Int = 4_096) throws {
        var canonicalRoots: [UUID: URL] = [:]
        for (id, root) in workspaces {
            let canonical = root.resolvingSymlinksInPath().standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else { throw DroneJobError.unauthorized }
            canonicalRoots[id] = canonical
        }
        roots = canonicalRoots
        self.maximumPathBytes = maximumPathBytes
    }

    func contains(workspaceID: UUID) -> Bool {
        roots[workspaceID] != nil || dynamicRoots.contains(workspaceID: workspaceID)
    }

    func registerSyncedWorktree(
        _ root: URL,
        forWorkspaceId workspaceId: String,
        mappedWorkspaceID: UUID? = nil
    ) throws {
        do {
            try DroneToolValidation.validate(workspaceId: workspaceId)
        } catch {
            throw DroneJobError.invalidRequest
        }
        let canonical = root.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw DroneJobError.unauthorized }
        dynamicRoots.register(canonical, workspaceId: workspaceId, mappedWorkspaceID: mappedWorkspaceID)
    }

    func unregisterSyncedWorktree(forWorkspaceId workspaceId: String) {
        dynamicRoots.unregister(workspaceId: workspaceId)
    }

    func allowsHarvestAccess(workspaceKey: String, leaseWorkspaceID: UUID) -> Bool {
        if workspaceKey.lowercased() == leaseWorkspaceID.uuidString.lowercased() {
            return contains(workspaceID: leaseWorkspaceID)
        }
        return dynamicRoots.isMapped(workspaceKey: workspaceKey, to: leaseWorkspaceID)
    }

    func root(for id: UUID, workspaceKey: String? = nil) throws -> URL {
        if let workspaceKey {
            if let synced = dynamicRoots.root(forKey: workspaceKey) {
                if let mappedUUID = synced.mappedUUID, mappedUUID != id {
                    throw DroneJobError.unauthorized
                }
                return synced.url
            }
            if workspaceKey.lowercased() == id.uuidString.lowercased(), let staticRoot = roots[id] {
                return staticRoot
            }
            throw DroneJobError.syncRequired
        }
        if let exactSynced = dynamicRoots.root(forExactUUID: id) {
            return exactSynced
        }
        if let staticRoot = roots[id] {
            return staticRoot
        }
        if let uniqueSynced = dynamicRoots.uniqueMappedRoot(forUUID: id) {
            return uniqueSynced
        }
        throw DroneJobError.unauthorized
    }

    func resolve(
        _ relativePath: String,
        workspaceID: UUID,
        workspaceKey: String? = nil,
        allowMissingLeaf: Bool = false
    ) throws -> URL {
        let root = try root(for: workspaceID, workspaceKey: workspaceKey)
        try validateRelativePath(relativePath)
        let candidate = root.appendingPathComponent(relativePath).standardizedFileURL
        let canonical: URL
        if allowMissingLeaf {
            let parent = candidate.deletingLastPathComponent().resolvingSymlinksInPath()
            canonical = parent.appendingPathComponent(candidate.lastPathComponent).standardizedFileURL
        } else {
            canonical = candidate.resolvingSymlinksInPath().standardizedFileURL
        }
        guard Self.isDescendant(canonical, of: root) else { throw DroneJobError.unauthorized }
        return canonical
    }

    func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty,
              path.utf8.count <= maximumPathBytes,
              !path.utf8.contains(0),
              !(path as NSString).isAbsolutePath,
              !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
        else { throw DroneJobError.unauthorized }
    }

    private static func isDescendant(_ candidate: URL, of root: URL) -> Bool {
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return candidate.path == root.path || candidate.path.hasPrefix(rootPath)
    }
}

enum DroneJobRequestValidator {
    static func validate(_ create: DroneJobCreate, limits: DroneJobEngineLimits) throws {
        guard DroneEnvelope.isValidIdempotencyKey(create.idempotencyKey) else {
            throw DroneJobError.invalidRequest
        }
        try DroneAuthorization.validateEnvironment(create.request.environment)
        try DroneAuthorization.validateEnvironmentReferences(create.request.environmentReferences)
        if let workspaceKey = create.request.workspaceKey {
            do {
                try DroneToolValidation.validate(workspaceId: workspaceKey)
            } catch {
                throw DroneJobError.invalidRequest
            }
        }
        if let harvest = create.request.harvest {
            do {
                try DroneToolValidation.validate(harvest: harvest)
            } catch DroneProtocolError.resourceLimit {
                throw DroneJobError.resourceLimit
            } catch {
                throw DroneJobError.invalidRequest
            }
        }
        let hasEnvReferences = create.request.environmentReferences?.isEmpty == false
        switch create.request.operation {
        case .process(let operation):
            try validate(operation, limits: limits)
        case .readFile(let operation):
            try requireNoEnvironment(create.request.environment, hasReferences: hasEnvReferences)
            guard operation.maximumBytes >= 0,
                  operation.maximumBytes <= limits.maximumFileBytes
            else { throw DroneJobError.resourceLimit }
            if let offset = operation.offset {
                guard offset <= DroneLimits.maxToolReadOffset else { throw DroneJobError.resourceLimit }
            }
        case .writeFile(let operation):
            try requireNoEnvironment(create.request.environment, hasReferences: hasEnvReferences)
            guard operation.data.count <= limits.maximumFileBytes else {
                throw DroneJobError.resourceLimit
            }
        case .conditionalEdit(let operation):
            try requireNoEnvironment(create.request.environment, hasReferences: hasEnvReferences)
            guard !operation.oldData.isEmpty,
                  operation.oldData.count <= limits.maximumFileBytes,
                  operation.newData.count <= limits.maximumFileBytes,
                  operation.maximumBytes > 0,
                  operation.maximumBytes <= limits.maximumFileBytes
            else { throw DroneJobError.resourceLimit }
            if let digest = operation.expectedSHA256 {
                guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else {
                    throw DroneJobError.invalidRequest
                }
            }
        case .listDirectory(let operation):
            try requireNoEnvironment(create.request.environment, hasReferences: hasEnvReferences)
            guard operation.maximumEntries > 0,
                  operation.maximumEntries <= limits.maximumDirectoryEntries
            else { throw DroneJobError.resourceLimit }
        case .gitStatus(let operation):
            guard !hasEnvReferences else { throw DroneJobError.unauthorized }
            try validateGit(
                timeoutMilliseconds: operation.timeoutMilliseconds,
                outputLimit: operation.outputLimit,
                limits: limits
            )
        case .gitDiff(let operation):
            guard !hasEnvReferences else { throw DroneJobError.unauthorized }
            try validateGit(
                timeoutMilliseconds: operation.timeoutMilliseconds,
                outputLimit: operation.outputLimit,
                limits: limits
            )
            let paths = operation.effectiveRelativePaths
            if let single = operation.relativePath, !operation.relativePaths.isEmpty,
               operation.relativePaths != [single] {
                throw DroneJobError.invalidRequest
            }
            guard paths.count <= limits.maximumDiffPaths,
                  Set(paths).count == paths.count,
                  (0 ... limits.maximumDiffContextLines).contains(operation.contextLines)
            else { throw DroneJobError.resourceLimit }
        }
    }

    private static func validate(
        _ operation: DroneProcessOperation,
        limits: DroneJobEngineLimits
    ) throws {
        guard !operation.executablePath.isEmpty,
              operation.executablePath.utf8.count <= limits.maximumPathBytes,
              !operation.executablePath.utf8.contains(0),
              (operation.executablePath as NSString).isAbsolutePath,
              operation.timeoutMilliseconds > 0,
              operation.timeoutMilliseconds <= limits.maximumProcessTimeoutMilliseconds,
              operation.standardOutputLimit >= 0,
              operation.standardOutputLimit <= limits.maximumProcessOutputBytes,
              operation.standardErrorLimit >= 0,
              operation.standardErrorLimit <= limits.maximumProcessOutputBytes
        else { throw DroneJobError.resourceLimit }
        if let stdinData = operation.stdinData, stdinData.count > limits.maximumFileBytes {
            throw DroneJobError.resourceLimit
        }
        if let graceMs = operation.cancellationGracePeriodMilliseconds,
           !(0 ... limits.maximumCancellationGracePeriodMilliseconds).contains(graceMs) {
            throw DroneJobError.resourceLimit
        }
        do {
            try DroneToolValidation.validate(
                processArguments: operation.arguments,
                maxArguments: limits.maximumProcessArguments,
                maxArgumentBytes: limits.maximumArgumentBytes,
                maxTotalBytes: limits.maximumTotalArgumentBytes
            )
        } catch {
            throw DroneJobError.resourceLimit
        }
    }

    private static func validateGit(
        timeoutMilliseconds: Int,
        outputLimit: Int,
        limits: DroneJobEngineLimits
    ) throws {
        guard timeoutMilliseconds > 0,
              timeoutMilliseconds <= limits.maximumProcessTimeoutMilliseconds,
              outputLimit >= 0,
              outputLimit <= limits.maximumProcessOutputBytes
        else { throw DroneJobError.resourceLimit }
    }

    private static func requireNoEnvironment(
        _ environment: [String: String],
        hasReferences: Bool = false
    ) throws {
        guard environment.isEmpty, !hasReferences else { throw DroneJobError.invalidRequest }
    }
}

enum DroneJobEnvironment {
    static func make(requested: [String: String]) throws -> [String: String] {
        try DroneAuthorization.validateEnvironment(requested)
        return DroneEnvironmentPolicy.sanitizedBaseEnvironment(requested: requested)
    }
}

enum DroneWorkspaceOperations {
    static var activeMutationLockCount: Int {
        DroneWorkspaceMutationLocks.shared.activeEntryCount
    }

    static func readFile(
        workspace: DroneWorkspaceRegistry,
        workspaceID: UUID,
        workspaceKey: String? = nil,
        operation: DroneReadFileOperation
    ) throws -> Data {
        let url = try workspace.resolve(
            operation.relativePath,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey
        )
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ELOOP || errno == EACCES { throw DroneJobError.unauthorized }
            throw DroneJobError.invalidRequest
        }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
            throw DroneJobError.invalidRequest
        }
        let fileSize = UInt64(info.st_size)
        if let offset = operation.offset {
            guard offset <= fileSize else { return Data() }
            let available = fileSize - offset
            let toRead = Int(min(UInt64(max(0, operation.maximumBytes)), available))
            guard let startOffset = off_t(exactly: offset) else { throw DroneJobError.resourceLimit }
            return try preadExact(from: fd, offset: startOffset, count: toRead)
        }
        guard fileSize <= UInt64(max(0, operation.maximumBytes)) else {
            throw DroneJobError.resourceLimit
        }
        let toRead = Int(fileSize)
        return try preadExact(from: fd, offset: 0, count: toRead)
    }

    static func writeFile(
        workspace: DroneWorkspaceRegistry,
        workspaceID: UUID,
        workspaceKey: String? = nil,
        operation: DroneWriteFileOperation
    ) throws -> Int {
        guard operation.relativePath != "." else { throw DroneJobError.invalidRequest }
        let targetURL = try workspace.resolve(
            operation.relativePath,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            allowMissingLeaf: true
        )
        return try DroneWorkspaceMutationLocks.shared.withLock(canonicalPath: targetURL.path) {
            try writeFileUnlocked(
                workspace: workspace,
                workspaceID: workspaceID,
                workspaceKey: workspaceKey,
                operation: operation
            )
        }
    }

    static func conditionalEdit(
        workspace: DroneWorkspaceRegistry,
        workspaceID: UUID,
        workspaceKey: String? = nil,
        operation: DroneConditionalEditOperation
    ) throws -> DroneFileEditResult {
        guard operation.relativePath != "." else { throw DroneJobError.invalidRequest }
        let targetURL = try workspace.resolve(
            operation.relativePath,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            allowMissingLeaf: true
        )
        return try DroneWorkspaceMutationLocks.shared.withLock(canonicalPath: targetURL.path) {
            try rejectLeafSymlink(atPath: targetURL.path)
            let data = try readFile(
                workspace: workspace,
                workspaceID: workspaceID,
                workspaceKey: workspaceKey,
                operation: DroneReadFileOperation(
                    relativePath: operation.relativePath,
                    maximumBytes: operation.maximumBytes
                )
            )
            if let expected = operation.expectedSHA256 {
                guard digest(data) == expected.lowercased() else { throw DroneProtocolError.invalidState }
            }
            guard let range = data.range(of: operation.oldData),
                  data.range(of: operation.oldData, in: range.upperBound..<data.endIndex) == nil
            else { throw DroneProtocolError.invalidState }
            var updated = data
            updated.replaceSubrange(range, with: operation.newData)
            guard updated.count <= operation.maximumBytes else { throw DroneJobError.resourceLimit }
            _ = try writeFileUnlocked(
                workspace: workspace,
                workspaceID: workspaceID,
                workspaceKey: workspaceKey,
                operation: DroneWriteFileOperation(relativePath: operation.relativePath, data: updated)
            )
            return DroneFileEditResult(bytesWritten: updated.count, sha256: digest(updated))
        }
    }

    private static func writeFileUnlocked(
        workspace: DroneWorkspaceRegistry,
        workspaceID: UUID,
        workspaceKey: String? = nil,
        operation: DroneWriteFileOperation
    ) throws -> Int {
        guard operation.relativePath != "." else { throw DroneJobError.invalidRequest }
        let url = try workspace.resolve(
            operation.relativePath,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey,
            allowMissingLeaf: true
        )
        let existingMode = try existingRegularFileMode(atPath: url.path)
        let parentPath = url.deletingLastPathComponent().path
        let leafName = url.lastPathComponent
        let dirFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.close(dirFD) }

        let tempName = ".\(leafName).\(UUID().uuidString).tmp"
        let mode: mode_t = existingMode ?? 0o644
        let fd = Darwin.openat(dirFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var openFD = fd
        do {
            try writeAll(operation.data, to: openFD)
            if existingMode != nil { _ = Darwin.fchmod(openFD, mode) }
            guard Darwin.fsync(openFD) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            _ = Darwin.close(openFD)
            openFD = -1
            var checkInfo = stat()
            if Darwin.fstatat(dirFD, leafName, &checkInfo, AT_SYMLINK_NOFOLLOW) == 0 {
                if (checkInfo.st_mode & S_IFMT) == S_IFLNK { throw DroneJobError.unauthorized }
                guard (checkInfo.st_mode & S_IFMT) == S_IFREG else { throw DroneJobError.invalidRequest }
            } else if errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard Darwin.renameat(dirFD, tempName, dirFD, leafName) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            if openFD >= 0 { _ = Darwin.close(openFD) }
            _ = Darwin.unlinkat(dirFD, tempName, 0)
            throw error
        }
        return operation.data.count
    }

    private static func rejectLeafSymlink(atPath path: String) throws {
        var info = stat()
        if Darwin.lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
            throw DroneJobError.unauthorized
        }
    }

    private static func existingRegularFileMode(atPath path: String) throws -> mode_t? {
        var info = stat()
        if Darwin.lstat(path, &info) == 0 {
            let fileType = info.st_mode & S_IFMT
            if fileType == S_IFLNK { throw DroneJobError.unauthorized }
            guard fileType == S_IFREG else { throw DroneJobError.invalidRequest }
            return info.st_mode & 0o777
        }
        if errno == ENOENT { return nil }
        if errno == EACCES || errno == ELOOP { throw DroneJobError.unauthorized }
        throw DroneJobError.invalidRequest
    }

    private static func preadExact(from fd: Int32, offset: off_t, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        var totalRead = 0
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while totalRead < count {
                let bytesRead = Darwin.pread(
                    fd,
                    base.advanced(by: totalRead),
                    count - totalRead,
                    offset + off_t(totalRead)
                )
                if bytesRead > 0 {
                    totalRead += bytesRead
                } else if bytesRead == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        if totalRead < count { data.removeSubrange(totalRead ..< count) }
        return data
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var written = 0
            while written < data.count {
                let bytesWritten = Darwin.write(descriptor, base.advanced(by: written), data.count - written)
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

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func digest(_ data: Data) -> String {
        let hash = SHA256.hash(data: data)
        var utf8 = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in hash {
            utf8[index] = hexDigits[Int(byte >> 4)]
            utf8[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    static func listDirectory(
        workspace: DroneWorkspaceRegistry,
        workspaceID: UUID,
        workspaceKey: String? = nil,
        operation: DroneListDirectoryOperation
    ) throws -> [DroneDirectoryEntry] {
        let url = try workspace.resolve(
            operation.relativePath,
            workspaceID: workspaceID,
            workspaceKey: workspaceKey
        )
        let values = try url.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory == true else { throw DroneJobError.invalidRequest }
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [.skipsSubdirectoryDescendants]
        ) else { throw DroneJobError.invalidRequest }
        var entries: [DroneDirectoryEntry] = []
        for case let child as URL in enumerator {
            guard entries.count < operation.maximumEntries else {
                throw DroneJobError.resourceLimit
            }
            let values = try child.resourceValues(forKeys: Set(keys))
            let kind: DroneDirectoryEntry.Kind = if values.isRegularFile == true {
                .file
            } else if values.isDirectory == true {
                .directory
            } else if values.isSymbolicLink == true {
                .symbolicLink
            } else {
                .other
            }
            entries.append(DroneDirectoryEntry(
                name: child.lastPathComponent,
                kind: kind,
                size: values.fileSize.map(UInt64.init)
            ))
        }
        return entries.sorted { $0.name < $1.name }
    }
}
