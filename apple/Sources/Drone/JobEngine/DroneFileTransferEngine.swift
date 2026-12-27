import CryptoKit
import Darwin
import Foundation

/// Owns file descriptors and reservations for terminal uploads. Only the worker selects the destination directory.
actor DroneFileTransferEngine {
    struct Owner: Hashable, Sendable {
        let pairing: UUID
        let session: UUID
    }

    struct PathInspection: Equatable, Sendable {
        let exists: Bool
        let isDirectory: Bool
        let bytes: Int64
        let entries: [String]?
    }

    private enum LookupFailure: Error { case missingDirectory }

    private final class Destination {
        let fd: Int32
        let path: String

        init(root: URL, directory: URL, stash: Bool, lookupOnly: Bool = false) throws {
            let spelling = root.standardizedFileURL.path
            guard let resolved = realpath(spelling, nil) else { throw DroneTerminalError.invalidState }
            defer { free(resolved) }
            let canonical = String(cString: resolved)
            let requested = directory.standardizedFileURL.path
            let base = requested == spelling || requested.hasPrefix(spelling + "/") ? spelling : canonical
            guard requested == base || requested.hasPrefix(base + "/") else { throw DroneTerminalError.unauthorized }
            let relative = requested.dropFirst(base.count)
            var current = open(canonical, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard current >= 0 else { throw DroneTerminalError.invalidState }
            do {
                let parts = relative.split(separator: "/")
                for part in parts {
                    guard part != ".", part != ".." else { throw DroneTerminalError.unauthorized }
                    let next = openat(current, String(part), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                    guard next >= 0 else {
                        let openErr = errno
                        if lookupOnly, openErr == ENOENT || openErr == ENOTDIR || openErr == ELOOP { throw LookupFailure.missingDirectory }
                        if openErr == ELOOP { throw DroneTerminalError.unauthorized }
                        var probe = stat()
                        if fstatat(current, String(part), &probe, AT_SYMLINK_NOFOLLOW) == 0, (probe.st_mode & S_IFMT) == S_IFLNK {
                            throw DroneTerminalError.unauthorized
                        }
                        throw DroneTerminalError.invalidState
                    }
                    close(current)
                    current = next
                }
                if stash {
                    let name = ".drone-uploads"
                    if !lookupOnly, mkdirat(current, name, 0o700) != 0 && errno != EEXIST { throw DroneTerminalError.persistenceFailed }
                    let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                    guard next >= 0 else {
                        if lookupOnly, errno == ENOENT || errno == ENOTDIR || errno == ELOOP { throw LookupFailure.missingDirectory }
                        throw DroneTerminalError.unauthorized
                    }
                    close(current)
                    current = next
                    var info = stat()
                    guard fstat(current, &info) == 0, info.st_uid == getuid(), (info.st_mode & 0o077) == 0 else { throw DroneTerminalError.unauthorized }
                }
                fd = current
                path = canonical + relative + (stash ? "/.drone-uploads" : "")
            } catch {
                close(current)
                throw error
            }
        }

        init(root: URL, components: [String], createMissing: Bool) throws {
            let spelling = root.standardizedFileURL.path
            guard let resolved = realpath(spelling, nil) else { throw DroneTerminalError.invalidState }
            defer { free(resolved) }
            let canonical = String(cString: resolved)
            var current = open(canonical, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard current >= 0 else { throw DroneTerminalError.invalidState }
            var built = canonical
            do {
                for part in components {
                    if createMissing, mkdirat(current, part, 0o700) != 0 && errno != EEXIST {
                        throw DroneTerminalError.persistenceFailed
                    }
                    let next = openat(current, part, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                    guard next >= 0 else {
                        let openErr = errno
                        if openErr == ELOOP { throw DroneTerminalError.unauthorized }
                        var probe = stat()
                        if fstatat(current, part, &probe, AT_SYMLINK_NOFOLLOW) == 0, (probe.st_mode & S_IFMT) == S_IFLNK {
                            throw DroneTerminalError.unauthorized
                        }
                        if !createMissing && openErr == ENOENT { throw LookupFailure.missingDirectory }
                        throw DroneTerminalError.invalidState
                    }
                    var info = stat()
                    guard fstat(next, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
                        close(next)
                        throw DroneTerminalError.unauthorized
                    }
                    close(current)
                    current = next
                    built += "/" + part
                }
                fd = current
                path = built
            } catch {
                close(current)
                throw error
            }
        }

        deinit { close(fd) }
    }

    private final class Upload {
        let owner: Owner
        let directory: Destination
        let name: String
        let temporary: String
        let fd: Int32
        let byteCount: Int64
        let stashed: Bool
        let replaceTarget: Bool
        var hasher = SHA256()
        var written: Int64 = 0
        var lastUsed = ContinuousClock.now

        init(
            id: UUID, owner: Owner, directory: Destination, name: String,
            bytes: Int64, stash: Bool, replaceTarget: Bool = false
        ) throws {
            self.owner = owner
            self.directory = directory
            self.name = name
            self.byteCount = bytes
            self.stashed = stash
            self.replaceTarget = replaceTarget
            temporary = ".drone-upload-" + id.uuidString.lowercased()
            fd = openat(directory.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw DroneTerminalError.persistenceFailed }
        }

        @discardableResult
        func discardStagingFile() -> Bool {
            var opened = stat(), named = stat()
            guard fstat(fd, &opened) == 0 else { return false }
            guard fstatat(directory.fd, temporary, &named, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
            guard opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else { return true }
            return unlinkat(directory.fd, temporary, 0) == 0 || errno == ENOENT
        }

        deinit {
            if fd >= 0 {
                discardStagingFile()
                close(fd)
            }
        }
    }

    private struct StagingRecord: Codable {
        let root: URL, parent: URL
        let stashed: Bool
        let device: dev_t, inode: ino_t
        let birthSeconds: Int, birthNanoseconds: Int
    }

    private struct Receipt: Codable {
        let root: URL
        let name: String
        let bytes: Int64
        let device: dev_t
        let inode: ino_t
        let directory: URL
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let stashed: Bool
    }

    private let journalDirectory: URL?
    private let quota: Int64
    private let freeFloor: UInt64
    private var uploads: [UUID: Upload] = [:]
    private var receipts: [Owner: [Receipt]] = [:]
    private var roots: [UUID: URL] = [:]
    private var sweep: Task<Void, Never>?

    init(journalDirectory: URL? = nil, quota: Int64 = 2 * 1024 * 1024 * 1024, freeFloor: UInt64 = 2 * 1024 * 1024 * 1024) {
        self.journalDirectory = journalDirectory
        self.quota = quota
        self.freeFloor = freeFloor
    }

    static func filename(_ original: String) throws -> String {
        var clean = ""
        for scalar in original.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: continue
            default: break
            }
            guard scalar != "/", scalar != "\\", clean.utf8.count + scalar.utf8.count <= 220 else { throw DroneTerminalError.malformedInput }
            clean.unicodeScalars.append(scalar)
        }
        guard !clean.isEmpty, clean != ".", clean != "..", !clean.hasPrefix(".drone-upload-") else { throw DroneTerminalError.malformedInput }
        return clean
    }

    static func relativeComponents(_ rawPath: String, allowEmpty: Bool = false) throws -> [String] {
        guard rawPath.utf8.count <= 1024, !rawPath.utf8.contains(0), !rawPath.hasPrefix("/") else {
            throw DroneTerminalError.malformedInput
        }
        let trimmed = rawPath.hasPrefix("./") ? String(rawPath.dropFirst(2)) : rawPath
        if trimmed.isEmpty || trimmed == "." {
            guard allowEmpty else { throw DroneTerminalError.malformedInput }
            return []
        }
        let rawParts = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var cleaned: [String] = []
        cleaned.reserveCapacity(rawParts.count)
        for (index, part) in rawParts.enumerated() {
            if part.isEmpty {
                if index == rawParts.count - 1 { continue }
                throw DroneTerminalError.malformedInput
            }
            guard part != ".", part != ".." else { throw DroneTerminalError.unauthorized }
            let sanitized = try filename(part)
            guard sanitized == part else { throw DroneTerminalError.malformedInput }
            cleaned.append(part)
        }
        guard cleaned.count <= 64 else { throw DroneTerminalError.resourceLimit }
        if cleaned.isEmpty {
            guard allowEmpty else { throw DroneTerminalError.malformedInput }
        }
        return cleaned
    }

    func beginPath(
        owner: Owner, root: URL, relativePath: String, bytes: Int64, makeDirectory: Bool
    ) throws -> (id: UUID, createdPath: String?) {
        guard (0...quota).contains(bytes), uploads.count < 64,
              uploads.values.filter({ $0.owner == owner }).count < 8 else { throw DroneTerminalError.resourceLimit }
        let parts = try Self.relativeComponents(relativePath, allowEmpty: makeDirectory)
        if parts.isEmpty {
            let destination = try Destination(root: root, components: [], createMissing: false)
            return (UUID(), destination.path)
        }
        let parentParts = Array(parts.dropLast())
        let leaf = parts[parts.count - 1]
        let destination = try Destination(root: root, components: parentParts, createMissing: true)
        var existing = stat()
        let exists = fstatat(destination.fd, leaf, &existing, AT_SYMLINK_NOFOLLOW) == 0
        if !exists, errno != ENOENT { throw DroneTerminalError.persistenceFailed }
        if exists {
            let fileType = existing.st_mode & S_IFMT
            guard fileType == S_IFREG || fileType == S_IFDIR, existing.st_uid == getuid() else {
                throw DroneTerminalError.unauthorized
            }
            if makeDirectory {
                guard fileType == S_IFDIR else { throw DroneTerminalError.invalidState }
                return (UUID(), destination.path + "/" + leaf)
            }
            guard fileType == S_IFREG else { throw DroneTerminalError.invalidState }
        } else if makeDirectory {
            guard mkdirat(destination.fd, leaf, 0o700) == 0 || errno == EEXIST else {
                throw DroneTerminalError.persistenceFailed
            }
            var created = stat()
            guard fstatat(destination.fd, leaf, &created, AT_SYMLINK_NOFOLLOW) == 0,
                  (created.st_mode & S_IFMT) == S_IFDIR, created.st_uid == getuid(),
                  fsync(destination.fd) == 0 else { throw DroneTerminalError.unauthorized }
            return (UUID(), destination.path + "/" + leaf)
        }
        let reserved = uploads.values.reduce(UInt64(0)) { $0 + UInt64($1.byteCount - $1.written) }
        try checkFreeSpace(fd: destination.fd, needed: reserved + UInt64(bytes))
        let id = UUID()
        let upload = try Upload(
            id: id, owner: owner, directory: destination, name: leaf,
            bytes: bytes, stash: false, replaceTarget: true
        )
        try writeStagingJournal(
            id: id, upload: upload, root: root,
            parent: URL(fileURLWithPath: destination.path, isDirectory: true), stashed: false
        )
        uploads[id] = upload
        roots[id] = root
        startSweepIfNeeded()
        return (id, nil)
    }

    func inspectPath(root: URL, relativePath: String) throws -> PathInspection {
        let parts = try Self.relativeComponents(relativePath, allowEmpty: true)
        let parent: Destination
        do {
            parent = try Destination(root: root, components: Array(parts.dropLast()), createMissing: false)
        } catch LookupFailure.missingDirectory {
            return PathInspection(exists: false, isDirectory: false, bytes: 0, entries: nil)
        }
        let targetFD: Int32
        var closesTarget = false
        var info = stat()
        if let leaf = parts.last {
            guard fstatat(parent.fd, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return PathInspection(exists: false, isDirectory: false, bytes: 0, entries: nil) }
                throw DroneTerminalError.persistenceFailed
            }
            let fileType = info.st_mode & S_IFMT
            if fileType == S_IFLNK || (fileType != S_IFREG && fileType != S_IFDIR) {
                throw DroneTerminalError.unauthorized
            }
            guard info.st_uid == getuid() else { throw DroneTerminalError.unauthorized }
            if fileType == S_IFREG {
                return PathInspection(exists: true, isDirectory: false, bytes: info.st_size, entries: nil)
            }
            targetFD = openat(parent.fd, leaf, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard targetFD >= 0 else { throw DroneTerminalError.unauthorized }
            closesTarget = true
        } else {
            targetFD = dup(parent.fd)
            guard targetFD >= 0 else { throw DroneTerminalError.persistenceFailed }
            closesTarget = true
        }
        guard let dir = fdopendir(targetFD) else {
            if closesTarget { close(targetFD) }
            throw DroneTerminalError.persistenceFailed
        }
        defer { closedir(dir) }
        var entries: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." || name.hasPrefix(".drone-upload-") { continue }
            var child = stat()
            guard fstatat(dirfd(dir), name, &child, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind = child.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFDIR else { continue }
            entries.append(name)
            if entries.count > 4096 { throw DroneTerminalError.resourceLimit }
        }
        return PathInspection(exists: true, isDirectory: true, bytes: 0, entries: entries.sorted())
    }

    func readPath(root: URL, relativePath: String, offset: Int64, maxBytes: Int) throws -> (data: Data, eof: Bool) {
        guard offset >= 0, (1...256 * 1024).contains(maxBytes) else { throw DroneTerminalError.malformedInput }
        let parts = try Self.relativeComponents(relativePath, allowEmpty: false)
        let parent: Destination
        do {
            parent = try Destination(root: root, components: Array(parts.dropLast()), createMissing: false)
        } catch LookupFailure.missingDirectory {
            throw DroneTerminalError.invalidState
        }
        let leaf = parts[parts.count - 1]
        let fd = openat(parent.fd, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw DroneTerminalError.unauthorized }
            throw DroneTerminalError.invalidState
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else {
            throw DroneTerminalError.unauthorized
        }
        guard offset <= info.st_size else { throw DroneTerminalError.invalidCursor }
        let remaining = info.st_size - offset
        let toRead = Int(min(Int64(maxBytes), remaining))
        if toRead == 0 { return (Data(), true) }
        var buffer = Data(count: toRead)
        var filled = 0
        try buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { throw DroneTerminalError.persistenceFailed }
            while filled < toRead {
                let n = pread(fd, base.advanced(by: filled), toRead - filled, off_t(offset) + off_t(filled))
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw DroneTerminalError.persistenceFailed }
                if n == 0 { break }
                filled += n
            }
        }
        if filled != toRead { buffer.count = filled }
        return (buffer, offset + Int64(filled) >= info.st_size)
    }

    private func startSweepIfNeeded() {
        if sweep == nil {
            sweep = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    guard await self?.expireIdle() == true else { return }
                }
            }
        }
    }

    func begin(owner: Owner, root: URL, directory: URL, stash: Bool, name: String, bytes: Int64) throws -> UUID {
        guard (0...quota).contains(bytes), uploads.count < 64, uploads.values.filter({ $0.owner == owner }).count < 8 else { throw DroneTerminalError.resourceLimit }
        let filename = try Self.filename(name)
        let destination = try Destination(root: root, directory: stash ? root : directory, stash: stash)
        try loadReceipts(owner: owner)
        try makeRoom(owner: owner, root: root, bytes: bytes)
        let reserved = uploads.values.reduce(UInt64(0)) { $0 + UInt64($1.byteCount - $1.written) }
        try checkFreeSpace(fd: destination.fd, needed: reserved + UInt64(bytes))
        let id = UUID()
        let upload = try Upload(id: id, owner: owner, directory: destination, name: filename, bytes: bytes, stash: stash)
        try writeStagingJournal(id: id, upload: upload, root: root, parent: stash ? root : directory, stashed: stash)
        uploads[id] = upload
        roots[id] = root
        startSweepIfNeeded()
        return id
    }

    func append(_ data: Data, offset: Int64, id: UUID, owner: Owner) throws -> Int64 {
        guard let upload = uploads[id], upload.owner == owner else { throw DroneTerminalError.unauthorized }
        do {
            guard offset == upload.written, !data.isEmpty, data.count <= 256 * 1024,
                  Int64(data.count) <= upload.byteCount - upload.written else { throw DroneTerminalError.malformedInput }
            try checkFreeSpace(fd: upload.fd, needed: UInt64(data.count))
            try data.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { throw DroneTerminalError.malformedInput }
                var index = 0
                while index < bytes.count {
                    let n = write(upload.fd, base.advanced(by: index), bytes.count - index)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw DroneTerminalError.persistenceFailed }
                    index += n
                }
            }
            upload.hasher.update(data: data)
            upload.written += Int64(data.count)
            upload.lastUsed = .now
            return upload.written
        } catch { remove(id); throw error }
    }

    func finish(id: UUID, owner: Owner, sha256: String) throws -> String {
        guard let upload = uploads[id], upload.owner == owner, let root = roots[id] else { throw DroneTerminalError.unauthorized }
        defer { remove(id) }
        let digest = upload.hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard upload.written == upload.byteCount, sha256 == digest else { throw DroneTerminalError.malformedInput }
        var info = stat()
        guard fsync(upload.fd) == 0, fstat(upload.fd, &info) == 0 else { throw DroneTerminalError.persistenceFailed }
        if upload.replaceTarget {
            var existing = stat()
            if fstatat(upload.directory.fd, upload.name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                guard (existing.st_mode & S_IFMT) == S_IFREG, existing.st_uid == getuid() else {
                    throw DroneTerminalError.unauthorized
                }
            } else if errno != ENOENT {
                throw DroneTerminalError.persistenceFailed
            }
            guard renameat(upload.directory.fd, upload.temporary, upload.directory.fd, upload.name) == 0,
                  fsync(upload.directory.fd) == 0 else { throw DroneTerminalError.persistenceFailed }
            return upload.directory.path + "/" + upload.name
        }
        let original = upload.name as NSString
        for index in 0..<1024 {
            let suffix = original.pathExtension
            let numbered = original.deletingPathExtension + " (" + String(index) + ")" + (suffix.isEmpty ? "" : "." + suffix)
            let name = index == 0 ? upload.name : numbered
            var existing = stat()
            if fstatat(upload.directory.fd, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 { continue }
            guard errno == ENOENT else { throw DroneTerminalError.persistenceFailed }
            let parent = upload.stashed ? root : URL(fileURLWithPath: upload.directory.path, isDirectory: true)
            let receipt = Receipt(root: root, name: name, bytes: upload.byteCount, device: info.st_dev, inode: info.st_ino,
                                  directory: parent, modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec, stashed: upload.stashed)
            // Commit the quota record first. On restart a missing or replaced final file
            // invalidates this record, while a completed link stays charged to its owner.
            let previous = receipts[owner] ?? []
            try save(previous + [receipt], for: owner)
            if linkat(upload.directory.fd, upload.temporary, upload.directory.fd, name, 0) == 0 {
                guard fsync(upload.directory.fd) == 0 else { throw DroneTerminalError.persistenceFailed }
                return upload.directory.path + "/" + name
            }
            let collision = errno == EEXIST
            try save(previous, for: owner)
            if !collision { throw DroneTerminalError.persistenceFailed }
        }
        throw DroneTerminalError.resourceLimit
    }

    func cancel(id: UUID, owner: Owner) throws {
        guard let upload = uploads[id] else { return }
        guard upload.owner == owner else { throw DroneTerminalError.unauthorized }
        remove(id)
    }

    func retire(pairing: UUID, session: UUID? = nil) {
        for (id, upload) in uploads where upload.owner.pairing == pairing && (session == nil || upload.owner.session == session) { remove(id) }
        receipts = receipts.filter { $0.key.pairing != pairing || (session != nil && $0.key.session != session) }
    }

    private func remove(_ id: UUID) {
        let upload = uploads.removeValue(forKey: id)
        roots.removeValue(forKey: id)
        if upload?.discardStagingFile() == true, let journal = stagingJournal(id) { try? FileManager.default.removeItem(at: journal) }
        if uploads.isEmpty { sweep?.cancel(); sweep = nil }
    }

    private func expireIdle() -> Bool {
        for (id, upload) in uploads where ContinuousClock.now - upload.lastUsed >= .seconds(60) { remove(id) }
        return !uploads.isEmpty
    }

    private func checkFreeSpace(fd: Int32, needed: UInt64) throws {
        var fs = statfs()
        guard fstatfs(fd, &fs) == 0 else { throw DroneTerminalError.persistenceFailed }
        let (available, overflow) = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        guard overflow || (available >= freeFloor && available - freeFloor >= needed) else { throw DroneTerminalError.resourceLimit }
    }

    private func stagingJournal(_ id: UUID) -> URL? {
        journalDirectory?.appendingPathComponent(id.uuidString.lowercased() + ".staging")
    }

    private func writeStagingJournal(id: UUID, upload: Upload, root: URL, parent: URL, stashed: Bool) throws {
        guard let journalDirectory, let journal = stagingJournal(id) else { return }
        try DroneFileSystem.ensurePrivateDirectory(journalDirectory)
        var info = stat()
        guard fstat(upload.fd, &info) == 0 else { throw DroneTerminalError.persistenceFailed }
        let record = StagingRecord(
            root: root, parent: parent, stashed: stashed,
            device: info.st_dev, inode: info.st_ino,
            birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec
        )
        try DroneFileSystem.writeAtomically(JSONEncoder().encode(record), to: journal, mode: 0o600)
    }

    /// Remove interrupted writes by their recorded birth identity. Another live
    /// worker holding the staging lock, or a replacement at the same name, is preserved.
    func recoverInterruptedWrites() throws {
        guard let journalDirectory else { return }
        try DroneFileSystem.ensurePrivateDirectory(journalDirectory)
        let files = try FileManager.default.contentsOfDirectory(at: journalDirectory, includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "staging" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), uploads[id] == nil,
                  let data = try DroneFileSystem.readPrivateRegularFile(at: file, maxBytes: 16_384) else { continue }
            let record = try JSONDecoder().decode(StagingRecord.self, from: data)
            guard record.root.isFileURL, record.parent.isFileURL else { throw DroneTerminalError.persistenceFailed }
            do {
                let directory = try Destination(root: record.root, directory: record.parent, stash: record.stashed, lookupOnly: true)
                let name = ".drone-upload-" + id.uuidString.lowercased()
                let fd = openat(directory.fd, name, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                if fd >= 0 {
                    defer { close(fd) }
                    var info = stat(), named = stat()
                    if fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
                       info.st_dev == record.device, info.st_ino == record.inode, info.st_birthtimespec.tv_sec == record.birthSeconds,
                       info.st_birthtimespec.tv_nsec == record.birthNanoseconds,
                       fstatat(directory.fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0, named.st_dev == info.st_dev, named.st_ino == info.st_ino {
                        guard unlinkat(directory.fd, name, 0) == 0, fsync(directory.fd) == 0 else { throw DroneTerminalError.persistenceFailed }
                    }
                } else if errno != ENOENT && errno != ELOOP { continue }
            } catch LookupFailure.missingDirectory { }
            try FileManager.default.removeItem(at: file)
        }
    }

    private func journal(_ owner: Owner) -> URL? {
        journalDirectory?.appendingPathComponent(owner.pairing.uuidString + "-" + owner.session.uuidString + ".json")
    }

    private func loadReceipts(owner: Owner) throws {
        guard receipts[owner] == nil, let file = journal(owner), let journalDirectory else { return }
        try DroneFileSystem.ensurePrivateDirectory(journalDirectory)
        guard let raw = try DroneFileSystem.readPrivateRegularFile(at: file, maxBytes: 4 * 1024 * 1024) else { receipts[owner] = []; return }
        let records = try JSONDecoder().decode([Receipt].self, from: raw)
        guard records.count <= 1024, records.allSatisfy({
            (0...quota).contains($0.bytes) && (try? Self.filename($0.name)) == $0.name && $0.root.isFileURL && $0.directory.isFileURL
        }) else { throw DroneTerminalError.persistenceFailed }
        receipts[owner] = records
    }

    private func save(_ records: [Receipt], for owner: Owner) throws {
        if let journalDirectory, let file = journal(owner) {
            try DroneFileSystem.ensurePrivateDirectory(journalDirectory)
            let raw = try JSONEncoder().encode(records)
            guard raw.count <= 4 * 1024 * 1024 else { throw DroneTerminalError.resourceLimit }
            try DroneFileSystem.writeAtomically(raw, to: file, mode: 0o600)
        }
        receipts[owner] = records
    }

    private func storedFile(_ receipt: Receipt, in root: URL) throws -> Destination? {
        guard receipt.root.standardizedFileURL == root.standardizedFileURL else { throw DroneTerminalError.unauthorized }
        let dir: Destination
        do {
            dir = try Destination(root: root, directory: receipt.directory, stash: receipt.stashed, lookupOnly: true)
        } catch LookupFailure.missingDirectory { return nil }
        var info = stat()
        if fstatat(dir.fd, receipt.name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw DroneTerminalError.persistenceFailed
        }
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(), info.st_dev == receipt.device,
              info.st_ino == receipt.inode, info.st_mtimespec.tv_sec == receipt.modifiedSeconds,
              info.st_mtimespec.tv_nsec == receipt.modifiedNanoseconds, info.st_size == receipt.bytes else { return nil }
        return dir
    }

    private func makeRoom(owner: Owner, root: URL, bytes: Int64) throws {
        let active = uploads.values.filter { $0.owner == owner }
        let reserved = active.reduce(Int64(0)) { $0 + $1.byteCount }
        var previous = receipts[owner] ?? []
        var used = previous.reduce(reserved) { $0 + $1.bytes }
        guard used > quota - bytes || previous.count + active.count >= 1024 else { return }
        // First release charges for artifacts the user moved, replaced, or removed.
        previous = try previous.filter { try storedFile($0, in: root) != nil }
        used = previous.reduce(reserved) { $0 + $1.bytes }
        try save(previous, for: owner)
        while used > quota - bytes || previous.count + active.count >= 1024 {
            guard let index = previous.firstIndex(where: { $0.stashed }) else { throw DroneTerminalError.resourceLimit }
            let receipt = previous[index]
            if let dir = try storedFile(receipt, in: root) {
                guard unlinkat(dir.fd, receipt.name, 0) == 0 || errno == ENOENT else { throw DroneTerminalError.persistenceFailed }
            }
            used -= receipt.bytes
            previous.remove(at: index)
            try save(previous, for: owner)
        }
    }
}
