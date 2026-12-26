import CryptoKit
import Darwin
import Foundation

/// Owns file descriptors and reservations for terminal uploads. Only the worker selects the destination directory.
actor DroneFileTransferEngine {
    struct Owner: Hashable, Sendable {
        let pairing: UUID
        let session: UUID
    }

    private final class Destination {
        let fd: Int32
        let path: String

        init(root: URL, directory: URL, stash: Bool) throws {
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
                    guard next >= 0 else { throw DroneTerminalError.invalidState }
                    close(current)
                    current = next
                }
                if stash {
                    let name = ".drone-uploads"
                    guard mkdirat(current, name, 0o700) == 0 || errno == EEXIST else { throw DroneTerminalError.persistenceFailed }
                    let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                    guard next >= 0 else { throw DroneTerminalError.unauthorized }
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
        var hasher = SHA256()
        var written: Int64 = 0
        var lastUsed = ContinuousClock.now

        init(owner: Owner, directory: Destination, name: String, bytes: Int64, stash: Bool) throws {
            self.owner = owner
            self.directory = directory
            self.name = name
            self.byteCount = bytes
            self.stashed = stash
            temporary = ".drone-upload-" + UUID().uuidString.lowercased()
            fd = openat(directory.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw DroneTerminalError.persistenceFailed }
        }

        deinit {
            if fd >= 0 {
                unlinkat(directory.fd, temporary, 0)
                close(fd)
            }
        }
    }

    private struct Receipt {
        let root: URL
        let name: String
        let bytes: Int64
        let device: dev_t
        let inode: ino_t
        let modified: timespec
        let stashed: Bool
    }

    private let quota: Int64
    private let freeFloor: UInt64
    private var uploads: [UUID: Upload] = [:]
    private var receipts: [Owner: [Receipt]] = [:]
    private var roots: [UUID: URL] = [:]
    private var sweep: Task<Void, Never>?

    init(quota: Int64 = 2 * 1024 * 1024 * 1024, freeFloor: UInt64 = 2 * 1024 * 1024 * 1024) {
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

    func begin(owner: Owner, root: URL, directory: URL, stash: Bool, name: String, bytes: Int64) throws -> UUID {
        guard (0...quota).contains(bytes), uploads.count < 64, uploads.values.filter({ $0.owner == owner }).count < 8 else { throw DroneTerminalError.resourceLimit }
        let filename = try Self.filename(name)
        let destination = try Destination(root: root, directory: stash ? root : directory, stash: stash)
        try makeRoom(owner: owner, bytes: bytes)
        let reserved = uploads.values.reduce(UInt64(0)) { $0 + UInt64($1.byteCount - $1.written) }
        try checkFreeSpace(fd: destination.fd, needed: reserved + UInt64(bytes))
        let id = UUID()
        uploads[id] = try Upload(owner: owner, directory: destination, name: filename, bytes: bytes, stash: stash)
        roots[id] = root
        if sweep == nil {
            sweep = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    guard await self?.expireIdle() == true else { return }
                }
            }
        }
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
        let original = upload.name as NSString
        for index in 0..<1024 {
            let suffix = original.pathExtension
            let numbered = original.deletingPathExtension + " (" + String(index) + ")" + (suffix.isEmpty ? "" : "." + suffix)
            let name = index == 0 ? upload.name : numbered
            if linkat(upload.directory.fd, upload.temporary, upload.directory.fd, name, 0) == 0 {
                receipts[owner, default: []].append(.init(root: root, name: name, bytes: upload.byteCount,
                                                           device: info.st_dev, inode: info.st_ino, modified: info.st_mtimespec, stashed: upload.stashed))
                return upload.directory.path + "/" + name
            }
            guard errno == EEXIST else { throw DroneTerminalError.persistenceFailed }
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
        uploads.removeValue(forKey: id)
        roots.removeValue(forKey: id)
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

    private func makeRoom(owner: Owner, bytes: Int64) throws {
        let reserved = uploads.values.filter { $0.owner == owner }.reduce(Int64(0)) { $0 + $1.byteCount }
        var previous = receipts[owner] ?? []
        var used = previous.reduce(reserved) { $0 + $1.bytes }
        while used > quota - bytes || previous.count >= 1024 {
            guard let index = previous.firstIndex(where: { $0.stashed }) else { throw DroneTerminalError.resourceLimit }
            let receipt = previous[index]
            let dir = try Destination(root: receipt.root, directory: receipt.root, stash: true)
            var info = stat()
            if fstatat(dir.fd, receipt.name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                if info.st_dev == receipt.device, info.st_ino == receipt.inode, info.st_mtimespec.tv_sec == receipt.modified.tv_sec,
                   info.st_mtimespec.tv_nsec == receipt.modified.tv_nsec, info.st_size == receipt.bytes {
                    guard unlinkat(dir.fd, receipt.name, 0) == 0 || errno == ENOENT else { throw DroneTerminalError.persistenceFailed }
                }
            } else if errno != ENOENT { throw DroneTerminalError.persistenceFailed }
            used -= receipt.bytes
            previous.remove(at: index)
            receipts[owner] = previous
        }
    }
}
