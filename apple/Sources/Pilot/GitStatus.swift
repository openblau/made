import Darwin
import Foundation

/// Lightweight, on-demand git working-tree status for a directory. The terminal
/// tab header uses it to show whether the shell's current repo is Clean or
/// Dirty, and the sidebar uses `currentBranch` via direct `.git/HEAD` reads.
enum GitStatus {
    /// Hard read ceiling for `.git` pointer files, `commondir`, and `HEAD`.
    private static let maximumGitMetaBytes = 4_096
    private static let maximumWorkTreeWalkDepth = 128

    /// `true` if the work tree at `directory` has uncommitted changes (modified,
    /// staged, or untracked), `false` if it's clean, `nil` if `directory` isn't a
    /// git work tree or git can't be run.
    static func isDirty(directory: String) async -> Bool? {
        let dir = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir.isEmpty else { return nil }
        if isOnLocalVolume(path: dir) && findWorkTreeRoot(from: dir) == nil {
            return nil
        }
        let invocation = ProcessInvocation.developerTool(
            "git",
            arguments: ["--no-optional-locks", "-C", dir, "status", "--porcelain"],
            timeout: .seconds(10),
            standardOutputLimit: 2 * 1_024 * 1_024
        )
        guard let result = try? await ProcessRunner.run(invocation) else { return nil }
        let output = result.standardOutputString
        return !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Current branch for the work tree at `directory`, or nil when it isn't a
    /// git work tree. Reads `.git/HEAD` directly in Swift (with a stat-validated
    /// cache and linked-worktree `gitdir:` support) to avoid spawning `git`,
    /// falling back to `git` only for non-standard/unreadable layouts or remote
    /// volumes.
    static func currentBranch(directory: String) async -> String? {
        let dir = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir.isEmpty else { return nil }

        if isOnLocalVolume(path: dir) {
            let standardized = standardizedPath(dir)
            var dirInfo = stat()
            guard stat(standardized, &dirInfo) == 0,
                  (dirInfo.st_mode & S_IFMT) == S_IFDIR else {
                return nil
            }
            if let root = findWorkTreeRoot(fromStandardizedLocalPath: standardized) {
                if let gitDir = resolveGitDir(forWorkTreeRoot: root) {
                    switch readBranchFromHead(gitDir: gitDir) {
                    case .resolved(let branch):
                        return branch
                    case .fallback:
                        break
                    }
                }
            } else {
                // Non-git local directory: only fall back if it looks like a bare repo.
                var headInfo = stat()
                guard stat(standardized + "/HEAD", &headInfo) == 0 else {
                    return nil
                }
            }
        }

        return await currentBranchViaGit(directory: dir)
    }

    private static func currentBranchViaGit(directory dir: String) async -> String? {
        let branchInvocation = ProcessInvocation.developerTool(
            "git",
            arguments: ["--no-optional-locks", "-C", dir, "branch", "--show-current"],
            timeout: .seconds(10),
            standardOutputLimit: 64 * 1_024
        )
        guard let result = try? await ProcessRunner.run(branchInvocation) else { return nil }
        let branch = result.standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !branch.isEmpty { return sanitizedReference(branch) }

        // Empty output means either a detached HEAD or not a repository at all;
        // rev-parse distinguishes them.
        let headInvocation = ProcessInvocation.developerTool(
            "git",
            arguments: ["--no-optional-locks", "-C", dir, "rev-parse", "--short", "HEAD"],
            timeout: .seconds(10),
            standardOutputLimit: 64 * 1_024
        )
        guard let headResult = try? await ProcessRunner.run(headInvocation) else { return nil }
        let head = headResult.standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? nil : sanitizedReference(head)
    }

    /// Branch names come from the repository, not from Pilot, and land directly
    /// in a sidebar row — strip control characters and bound the length.
    static func sanitizedReference(_ raw: String) -> String? {
        let cleaned = UntrustedText.sanitized(raw, limit: 60)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Nearest ancestor of `directory` (including itself) containing a `.git`
    /// entry, or `nil` when none does. A `.git` regular file counts as a root
    /// marker — linked worktrees and submodules mark theirs with a gitdir
    /// pointer file — matching `git rev-parse --show-toplevel`. Walks
    /// in-process so main-actor callers never block on a subprocess. Each
    /// step of the walk is a blocking stat, and a network/FUSE mount whose
    /// server has died blocks a stat until the mount's own timeout — minutes,
    /// with no kill the old 10s-bounded subprocess had — so directories off
    /// a local volume are never walked and resolve to `nil`; callers that
    /// want to preserve prior state instead should check `isOnLocalVolume`
    /// themselves first.
    static func findWorkTreeRoot(from directory: String) -> String? {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let standardized = standardizedPath(trimmed)
        guard MountTableCache.shared.isLocal(standardizedPath: standardized) else { return nil }
        return findWorkTreeRoot(fromStandardizedLocalPath: standardized)
    }

    /// `true` when `path` sits on a local volume according to the kernel's
    /// cached mount table. `getmntinfo_r_np` with `MNT_NOWAIT` never contacts
    /// a volume's server, and the path itself is never stat'd, so this cannot
    /// hang on a dead network mount. The deepest mount point containing the
    /// path decides; a path matching no mount conservatively reads non-local.
    static func isOnLocalVolume(path: String) -> Bool {
        let standardized = standardizedPath(path)
        return MountTableCache.shared.isLocal(standardizedPath: standardized)
    }

    // MARK: - Internal Git Metadata Helpers

    /// Fast path standardization avoiding `URL` allocations when `path` is
    /// already a clean normalized absolute path.
    static func standardizedPath(_ path: String) -> String {
        let clean: Bool = path.utf8.withContiguousStorageIfAvailable { buf in
            let length = buf.count
            guard length > 0, buf[0] == 47 else { return false }
            if length == 1 { return true }
            if buf[length - 1] == 47 { return false }
            for index in 0..<(length - 1) {
                let byte = buf[index]
                let next = buf[index + 1]
                if byte == 47 && (next == 47 || next == 46) {
                    return false
                }
            }
            return true
        } ?? false
        if clean { return path }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }

    /// Resolves the actual git directory for a worktree root, handling both
    /// standard `.git/` directories and linked-worktree/submodule `.git` files
    /// containing `gitdir: <path>`. Bounded to 4 KiB and local volumes only.
    static func resolveGitDir(forWorkTreeRoot root: String) -> String? {
        let dotGitPath = root == "/" ? "/.git" : (root + "/.git")
        var info = stat()
        guard stat(dotGitPath, &info) == 0 else { return nil }
        let kind = info.st_mode & S_IFMT
        if kind == S_IFDIR {
            return dotGitPath
        }
        guard kind == S_IFREG,
              let data = readBoundedFile(at: dotGitPath, maxBytes: maximumGitMetaBytes),
              !data.contains(0) else {
            return nil
        }
        let text = String(decoding: data, as: UTF8.self)
        let firstLine = text.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: {
            $0 == "\n" || $0 == "\r"
        }).first.map(String.init) ?? ""
        guard firstLine.hasPrefix("gitdir:") else { return nil }
        let rawPath = firstLine.dropFirst("gitdir:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPath.isEmpty, isSafePathString(rawPath) else { return nil }

        let resolved: String
        if rawPath.hasPrefix("/") {
            resolved = standardizedPath(rawPath)
        } else {
            resolved = URL(
                fileURLWithPath: rawPath,
                relativeTo: URL(fileURLWithPath: root, isDirectory: true)
            ).standardizedFileURL.path
        }
        guard MountTableCache.shared.isLocal(standardizedPath: resolved) else { return nil }
        return resolved
    }

    /// Resolves `commondir` for linked worktrees (so `.git/config` is read from
    /// the shared main git directory). Returns `gitDir` unchanged for standard repos.
    static func resolveCommonGitDir(forGitDir gitDir: String) -> String {
        let commonDirFile = gitDir == "/" ? "/commondir" : (gitDir + "/commondir")
        guard let data = readBoundedFile(at: commonDirFile, maxBytes: maximumGitMetaBytes),
              !data.contains(0) else {
            return gitDir
        }
        let raw = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, isSafePathString(raw) else { return gitDir }
        let resolved: String
        if raw.hasPrefix("/") {
            resolved = standardizedPath(raw)
        } else {
            resolved = URL(
                fileURLWithPath: raw,
                relativeTo: URL(fileURLWithPath: gitDir, isDirectory: true)
            ).standardizedFileURL.path
        }
        guard MountTableCache.shared.isLocal(standardizedPath: resolved) else { return gitDir }
        return resolved
    }

    /// Reads a regular file safely with a strict upper byte ceiling enforced
    /// before and during reading so untrusted/oversized files cannot exhaust memory.
    static func readBoundedFile(at path: String, maxBytes: Int) -> Data? {
        guard maxBytes >= 0 else { return nil }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= off_t(maxBytes) else {
            return nil
        }

        var result = Data()
        result.reserveCapacity(Int(info.st_size))
        let chunkCapacity = min(max(Int(info.st_size) + 1, 256), 16 * 1_024)
        var exceeded = false
        var failed = false
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: chunkCapacity) { scratch in
            guard let base = scratch.baseAddress else {
                failed = true
                return
            }
            while true {
                let bytesRead = Darwin.read(fd, base, scratch.count)
                if bytesRead == 0 { break }
                if bytesRead < 0 {
                    if errno == EINTR { continue }
                    failed = true
                    break
                }
                if result.count + bytesRead > maxBytes {
                    exceeded = true
                    break
                }
                result.append(base, count: bytesRead)
            }
        }
        guard !failed, !exceeded else { return nil }
        return result
    }

    // MARK: - Private Implementation

    private enum HeadReadOutcome {
        case resolved(String?)
        case fallback
    }

    private static func readBranchFromHead(gitDir: String) -> HeadReadOutcome {
        let headPath = gitDir == "/" ? "/HEAD" : (gitDir + "/HEAD")
        var headInfo = stat()
        guard stat(headPath, &headInfo) == 0,
              (headInfo.st_mode & S_IFMT) == S_IFREG,
              headInfo.st_size > 0,
              headInfo.st_size <= off_t(maximumGitMetaBytes) else {
            return .fallback
        }

        let stamp = FileStatStamp(headInfo)
        if let cached = BranchCache.shared.lookup(headPath: headPath, stamp: stamp) {
            return .resolved(cached)
        }

        guard let data = readBoundedFile(at: headPath, maxBytes: maximumGitMetaBytes),
              !data.contains(0) else {
            return .fallback
        }

        let text = String(decoding: data, as: UTF8.self)
        let firstLine = text.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: {
            $0 == "\n" || $0 == "\r"
        }).first.map(String.init) ?? ""
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return .fallback }

        if trimmed.hasPrefix("ref:") {
            let target = trimmed.dropFirst(4).trimmingCharacters(in: .whitespaces)
            guard target.hasPrefix("refs/heads/") else { return .fallback }
            let rawBranch = String(target.dropFirst("refs/heads/".count))
            // Git's reftable backend writes `ref: refs/heads/.invalid` as a
            // placeholder in HEAD; fall back to `git` so reftable repos work.
            guard !rawBranch.isEmpty, rawBranch != ".invalid" else { return .fallback }
            let branch = sanitizedReference(rawBranch)
            BranchCache.shared.store(headPath: headPath, stamp: stamp, branch: branch)
            return .resolved(branch)
        }

        if isFullObjectID(trimmed) {
            let shortHash = sanitizedReference(String(trimmed.prefix(7)).lowercased())
            BranchCache.shared.store(headPath: headPath, stamp: stamp, branch: shortHash)
            return .resolved(shortHash)
        }

        return .fallback
    }

    private static func isFullObjectID(_ value: String) -> Bool {
        let len = value.utf8.count
        guard len == 40 || len == 64 else { return false }
        for byte in value.utf8 {
            let hex = (byte >= 48 && byte <= 57)
                || (byte >= 97 && byte <= 102)
                || (byte >= 65 && byte <= 70)
            if !hex { return false }
        }
        return true
    }

    private static func isSafePathString(_ value: String) -> Bool {
        for byte in value.utf8 {
            if byte < 0x20 || byte == 0x7F { return false }
        }
        return true
    }

    private static func findWorkTreeRoot(fromStandardizedLocalPath standardized: String) -> String? {
        var current = standardized
        var steps = 0
        while steps < maximumWorkTreeWalkDepth {
            steps += 1
            let probe = current == "/" ? "/.git" : (current + "/.git")
            var info = stat()
            if stat(probe, &info) == 0 {
                return current
            }
            guard current != "/" else { return nil }
            guard let slashIndex = current.lastIndex(of: "/") else { return nil }
            if slashIndex == current.startIndex {
                current = "/"
            } else {
                current = String(current[..<slashIndex])
            }
        }
        return nil
    }

    private struct FileStatStamp: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: off_t

        init(_ info: stat) {
            dev = info.st_dev
            ino = info.st_ino
            mtimeSec = info.st_mtimespec.tv_sec
            mtimeNsec = info.st_mtimespec.tv_nsec
            size = info.st_size
        }
    }

    private final class BranchCache: @unchecked Sendable {
        static let shared = BranchCache()

        private struct Entry {
            let stamp: FileStatStamp
            let branch: String?
        }

        private static let maximumEntries = 256
        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func lookup(headPath: String, stamp: FileStatStamp) -> String?? {
            lock.lock()
            defer { lock.unlock() }
            guard let entry = entries[headPath], entry.stamp == stamp else { return nil }
            return .some(entry.branch)
        }

        func store(headPath: String, stamp: FileStatStamp, branch: String?) {
            lock.lock()
            defer { lock.unlock() }
            if entries.count >= Self.maximumEntries {
                entries.removeAll(keepingCapacity: true)
            }
            entries[headPath] = Entry(stamp: stamp, branch: branch)
        }
    }

    /// Caches the kernel's `getmntinfo_r_np` mount table for 5 seconds under an
    /// `NSLock`, sorted deepest-mount-first so local-volume checks return on the
    /// first matching prefix with zero syscalls on cache hits.
    private final class MountTableCache: @unchecked Sendable {
        static let shared = MountTableCache()

        private struct MountEntry {
            let mountPoint: String
            let prefixWithSlash: String
            let depth: Int
            let isLocal: Bool
        }

        private static let ttlNanoseconds: UInt64 = 5_000_000_000
        private let lock = NSLock()
        private var entries: [MountEntry] = []
        private var expiresAtNanos: UInt64 = 0

        func isLocal(standardizedPath: String) -> Bool {
            let snapshot = currentEntries()
            for entry in snapshot {
                if standardizedPath == entry.mountPoint
                    || standardizedPath.hasPrefix(entry.prefixWithSlash) {
                    return entry.isLocal
                }
            }
            return false
        }

        private func currentEntries() -> [MountEntry] {
            let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            lock.lock()
            if now < expiresAtNanos, !entries.isEmpty {
                let snapshot = entries
                lock.unlock()
                return snapshot
            }
            lock.unlock()

            let refreshed = Self.loadMounts()
            let updatedExpiry = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &+ Self.ttlNanoseconds
            lock.lock()
            entries = refreshed
            expiresAtNanos = updatedExpiry
            lock.unlock()
            return refreshed
        }

        private static func loadMounts() -> [MountEntry] {
            var mountsPointer: UnsafeMutablePointer<statfs>?
            let mountCount = getmntinfo_r_np(&mountsPointer, MNT_NOWAIT)
            guard mountCount > 0, let mounts = mountsPointer else { return [] }
            defer { free(mounts) }

            var result: [MountEntry] = []
            result.reserveCapacity(Int(mountCount))
            for index in 0..<Int(mountCount) {
                let mountPoint = withUnsafeBytes(of: mounts[index].f_mntonname) { buffer in
                    String(decoding: buffer.prefix(while: { $0 != 0 }), as: UTF8.self)
                }
                let prefixWithSlash = mountPoint.hasSuffix("/") ? mountPoint : (mountPoint + "/")
                result.append(MountEntry(
                    mountPoint: mountPoint,
                    prefixWithSlash: prefixWithSlash,
                    depth: mountPoint.count,
                    isLocal: (mounts[index].f_flags & UInt32(MNT_LOCAL)) != 0
                ))
            }
            result.sort { $0.depth > $1.depth }
            return result
        }
    }
}

/// Shares one working-tree dirty probe per worktree across callers. The
/// expanded terminal panes of a workspace usually share a repo, so without
/// sharing each tab badge would spawn an identical `git status` subprocess per
/// polling tick. Fresh entries are served from cache and overlapping callers
/// coalesce onto one in-flight probe, mirroring RepositoryPollingScheduler.
actor GitDirtyStateCache {
    typealias Prober = @Sendable (String) async -> Bool?
    typealias Now = @Sendable () -> Date

    static let shared = GitDirtyStateCache()

    private struct Entry {
        let value: Bool?
        let expiresAt: Date
    }

    /// Keys come from live shell cwds, which change with every `cd` — bound
    /// how many stale directories one run can pin.
    private static let maximumEntries = 128

    private let probe: Prober
    private let now: Now
    private let timeToLive: TimeInterval
    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<Bool?, Never>] = [:]

    init(
        timeToLive: TimeInterval = 4,
        now: @escaping Now = Date.init,
        probe: @escaping Prober = { await GitStatus.isDirty(directory: $0) }
    ) {
        self.timeToLive = timeToLive
        self.now = now
        self.probe = probe
    }

    func isDirty(directory: String) async -> Bool? {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let standardized = GitStatus.standardizedPath(trimmed)
        let key = GitStatus.findWorkTreeRoot(from: standardized) ?? standardized
        if let entry = entries[key], now() < entry.expiresAt {
            return entry.value
        }
        if let task = inFlight[key] {
            return await task.value
        }
        let task = Task { await perform(key: key) }
        inFlight[key] = task
        return await task.value
    }

    private func perform(key: String) async -> Bool? {
        defer { inFlight[key] = nil }
        let value = await probe(key)
        pruneIfNeeded()
        entries[key] = Entry(value: value, expiresAt: now().addingTimeInterval(timeToLive))
        return value
    }

    private func pruneIfNeeded() {
        guard entries.count >= Self.maximumEntries else { return }
        let current = now()
        entries = entries.filter { current < $0.value.expiresAt }
        if entries.count >= Self.maximumEntries {
            entries.removeAll()
        }
    }
}
