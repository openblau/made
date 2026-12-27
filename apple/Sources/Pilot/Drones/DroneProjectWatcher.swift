import CoreServices
import Darwin
import Foundation
import os

/// Debounced macOS FSEvents watcher for a local Git project on Pilot.
/// Runs on a dedicated serial dispatch queue off `@MainActor`, tracks `.git/HEAD`
/// and `.git/index` alongside non-gitignored working-tree files, and fails closed
/// on `kFSEventStreamEventFlagMustScanSubDirs` or event-stream overflow flags.
final class DroneProjectWatcher: @unchecked Sendable {
    private static let failSafeFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped
            | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount
    )

    private struct IgnoreRule: Sendable {
        let pattern: String
        let directoryOnly: Bool
        let anchored: Bool
        let hasSlash: Bool
    }

    private struct IgnoreMatcher: Sendable {
        let rules: [IgnoreRule]
        let failClosed: Bool

        static func load(root: URL, gitDirectory: URL) -> IgnoreMatcher {
            var combined = ""
            for file in [
                root.appendingPathComponent(".gitignore"),
                gitDirectory.appendingPathComponent("info/exclude"),
            ] {
                if let data = readSmallFile(file, maxBytes: 256 * 1_024),
                   let text = String(data: data, encoding: .utf8) {
                    combined += text + "\n"
                }
            }
            return IgnoreMatcher(content: combined)
        }

        init(content: String) {
            var parsed: [IgnoreRule] = []
            var unsafe = false
            for rawLine in content.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                if line.isEmpty || line.hasPrefix("#") { continue }
                if line.hasPrefix("!") || line.contains("**") {
                    unsafe = true
                    break
                }
                var pattern = line
                let directoryOnly = pattern.hasSuffix("/")
                if directoryOnly { pattern.removeLast() }
                let anchored = pattern.hasPrefix("/")
                if anchored { pattern.removeFirst() }
                guard !pattern.isEmpty else { continue }
                parsed.append(IgnoreRule(
                    pattern: pattern,
                    directoryOnly: directoryOnly,
                    anchored: anchored,
                    hasSlash: pattern.contains("/")
                ))
            }
            rules = parsed
            failClosed = unsafe
        }

        func isGuaranteedIgnored(relativePath: String, isDirectory: Bool) -> Bool {
            guard !failClosed, !rules.isEmpty else { return false }
            let clean = relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
            guard !clean.isEmpty else { return false }
            let components = clean.split(separator: "/").map(String.init)
            guard !components.isEmpty else { return false }
            for rule in rules {
                if rule.anchored || rule.hasSlash {
                    if rule.directoryOnly {
                        var prefix = ""
                        for (idx, part) in components.enumerated() {
                            prefix = prefix.isEmpty ? part : "\(prefix)/\(part)"
                            if (idx < components.count - 1 || isDirectory) && Self.globMatch(rule.pattern, prefix) { return true }
                        }
                    } else {
                        if Self.globMatch(rule.pattern, clean) { return true }
                        var prefix = ""
                        for part in components.dropLast() {
                            prefix = prefix.isEmpty ? part : "\(prefix)/\(part)"
                            if Self.globMatch(rule.pattern, prefix) { return true }
                        }
                    }
                } else {
                    for (idx, part) in components.enumerated() {
                        let partIsDir = idx < components.count - 1 || isDirectory
                        if rule.directoryOnly && !partIsDir { continue }
                        if Self.globMatch(rule.pattern, part) { return true }
                    }
                }
            }
            return false
        }

        private static func globMatch(_ pattern: String, _ text: String) -> Bool {
            let p = Array(pattern.utf8), t = Array(text.utf8)
            var pi = 0, ti = 0, starIdx = -1, matchIdx = 0
            while ti < t.count {
                if pi < p.count && (p[pi] == 63 || p[pi] == t[ti]) {
                    pi += 1; ti += 1
                } else if pi < p.count && p[pi] == 42 {
                    starIdx = pi; matchIdx = ti; pi += 1
                } else if starIdx != -1 {
                    pi = starIdx + 1; matchIdx += 1; ti = matchIdx
                } else {
                    return false
                }
            }
            while pi < p.count && p[pi] == 42 { pi += 1 }
            return pi == p.count
        }

        private static func readSmallFile(_ url: URL, maxBytes: Int) -> Data? {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= maxBytes else {
                return nil
            }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 8_192)
            while data.count < maxBytes {
                let n = Darwin.read(fd, &buffer, min(buffer.count, maxBytes - data.count))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { break }
                data.append(contentsOf: buffer.prefix(n))
            }
            return data
        }
    }

    private final class State: @unchecked Sendable {
        private struct Locked {
            var generation: UInt64 = 1
            var matcher: IgnoreMatcher
            var stopped = false
            var fenceWaiters: [String: CheckedContinuation<UInt64, Never>] = [:]
        }

        let canonicalRoot: String
        let canonicalGitDir: String
        let fenceDir: String
        let onRootInvalidated: (@Sendable () -> Void)?
        private let lock: OSAllocatedUnfairLock<Locked>

        init(canonicalRoot: String, canonicalGitDir: String, onRootInvalidated: (@Sendable () -> Void)?) {
            self.canonicalRoot = canonicalRoot
            self.canonicalGitDir = canonicalGitDir
            fenceDir = canonicalGitDir + "/blau-fence"
            self.onRootInvalidated = onRootInvalidated
            let matcher = IgnoreMatcher.load(
                root: URL(fileURLWithPath: canonicalRoot, isDirectory: true),
                gitDirectory: URL(fileURLWithPath: canonicalGitDir, isDirectory: true)
            )
            lock = OSAllocatedUnfairLock(initialState: Locked(matcher: matcher))
        }

        var generation: UInt64 {
            lock.withLock { $0.generation }
        }

        func invalidate() {
            lock.withLock { $0.generation &+= 1 }
        }

        func failClosedGeneration() -> UInt64 {
            lock.withLock { state in
                state.generation &+= 1
                return state.generation
            }
        }

        @discardableResult
        func ensureFenceDirectory() -> Bool {
            var info = stat()
            guard Darwin.lstat(canonicalGitDir, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return false }
            if Darwin.mkdir(fenceDir, 0o700) == 0 || errno == EEXIST {
                var fenceInfo = stat()
                return Darwin.lstat(fenceDir, &fenceInfo) == 0 && (fenceInfo.st_mode & S_IFMT) == S_IFDIR
            }
            return false
        }

        func registerFence(token: String, continuation: CheckedContinuation<UInt64, Never>) -> Bool {
            lock.withLock { state in
                guard !state.stopped else { return false }
                state.fenceWaiters[token] = continuation
                return true
            }
        }

        func failFence(token: String) {
            let pending: (CheckedContinuation<UInt64, Never>, UInt64)? = lock.withLock { state in
                guard let continuation = state.fenceWaiters.removeValue(forKey: token) else { return nil }
                state.generation &+= 1
                return (continuation, state.generation)
            }
            if let (continuation, generation) = pending {
                continuation.resume(returning: generation)
            }
        }

        func failAllFencesAndBump() {
            let pending: ([CheckedContinuation<UInt64, Never>], UInt64) = lock.withLock { state in
                state.generation &+= 1
                let list = Array(state.fenceWaiters.values)
                state.fenceWaiters.removeAll()
                return (list, state.generation)
            }
            for continuation in pending.0 {
                continuation.resume(returning: pending.1)
            }
        }

        func markStoppedAndFailWaiters() {
            let pending: ([CheckedContinuation<UInt64, Never>], UInt64) = lock.withLock { state in
                state.stopped = true
                if !state.fenceWaiters.isEmpty { state.generation &+= 1 }
                let list = Array(state.fenceWaiters.values)
                state.fenceWaiters.removeAll()
                return (list, state.generation)
            }
            for continuation in pending.0 {
                continuation.resume(returning: pending.1)
            }
        }

        func handleEvents(paths: [String], flags: [FSEventStreamEventFlags]) {
            var bumped = false
            var reloadIgnore = false
            var rootInvalidated = false
            var failSafe = false
            var matchedFences: [String] = []
            let fencePrefix = fenceDir + "/"
            let matcher = lock.withLock { $0.matcher }
            let count = min(paths.count, flags.count)

            for idx in 0 ..< count {
                let flag = flags[idx]
                if (flag & DroneProjectWatcher.failSafeFlags) != 0 {
                    bumped = true
                    reloadIgnore = true
                    failSafe = true
                    if (flag & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUnmount)) != 0 {
                        rootInvalidated = true
                    }
                    break
                }
                let path = paths[idx]
                if path.hasPrefix(fencePrefix) {
                    matchedFences.append(String(path.dropFirst(fencePrefix.count)))
                    continue
                }
                if path == fenceDir {
                    continue
                }
                if path == canonicalRoot || path == canonicalGitDir {
                    bumped = true
                    continue
                }
                if path.hasPrefix(canonicalGitDir + "/") {
                    let relativeGit = String(path.dropFirst(canonicalGitDir.count + 1))
                    if Self.isRelevantGitEntry(relativeGit) {
                        if relativeGit == "info/exclude" { reloadIgnore = true }
                        bumped = true
                    }
                    continue
                }
                guard path.hasPrefix(canonicalRoot + "/") else { continue }
                let relative = String(path.dropFirst(canonicalRoot.count + 1))
                if relative == ".git" || relative.hasPrefix(".git/") {
                    if relative == ".git" {
                        bumped = true
                        rootInvalidated = true
                    } else if Self.isRelevantGitEntry(String(relative.dropFirst(5))) {
                        if relative == ".git/info/exclude" { reloadIgnore = true }
                        bumped = true
                    }
                    continue
                }
                if relative == ".gitignore" || relative.hasSuffix("/.gitignore") {
                    reloadIgnore = true
                    bumped = true
                    continue
                }
                let isDir = (flag & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
                if matcher.isGuaranteedIgnored(relativePath: relative, isDirectory: isDir) {
                    continue
                }
                bumped = true
            }

            let didBump = bumped
            let didFailSafe = failSafe
            let fences = matchedFences
            let freshMatcher: IgnoreMatcher? = reloadIgnore
                ? IgnoreMatcher.load(
                    root: URL(fileURLWithPath: canonicalRoot, isDirectory: true),
                    gitDirectory: URL(fileURLWithPath: canonicalGitDir, isDirectory: true)
                )
                : nil
            let wakeups: ([CheckedContinuation<UInt64, Never>], UInt64) = lock.withLock { state in
                if let freshMatcher { state.matcher = freshMatcher }
                if didBump { state.generation &+= 1 }
                var list: [CheckedContinuation<UInt64, Never>] = []
                if didFailSafe {
                    list.append(contentsOf: state.fenceWaiters.values)
                    state.fenceWaiters.removeAll()
                } else {
                    for token in fences {
                        if let continuation = state.fenceWaiters.removeValue(forKey: token) {
                            list.append(continuation)
                        }
                    }
                }
                return (list, state.generation)
            }
            for continuation in wakeups.0 {
                continuation.resume(returning: wakeups.1)
            }
            if rootInvalidated {
                onRootInvalidated?()
            }
        }

        private static func isRelevantGitEntry(_ relative: String) -> Bool {
            relative == "HEAD"
                || relative == "index"
                || relative == "packed-refs"
                || relative == "info/exclude"
                || relative.hasPrefix("refs/heads/")
                || relative.hasPrefix("refs/tags/")
        }
    }

    private final class StreamBox: @unchecked Sendable {
        var stream: FSEventStreamRef?
    }

    let root: URL
    let gitDirectory: URL
    private let state: State
    private let eventQueue: DispatchQueue
    private let flushQueue: DispatchQueue
    private let streamBox = StreamBox()
    private let activeLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    init(root: URL, gitDirectory: URL, latency: CFTimeInterval = 0.05, onRootInvalidated: (@Sendable () -> Void)? = nil) {
        let canonicalRoot = URL(fileURLWithPath: Self.canonicalPath(of: root), isDirectory: true)
        let canonicalGitDir = URL(fileURLWithPath: Self.canonicalPath(of: gitDirectory), isDirectory: true)
        self.root = canonicalRoot
        self.gitDirectory = canonicalGitDir
        state = State(canonicalRoot: canonicalRoot.path, canonicalGitDir: canonicalGitDir.path, onRootInvalidated: onRootInvalidated)
        state.ensureFenceDirectory()
        let suffix = UUID().uuidString.prefix(8)
        eventQueue = DispatchQueue(label: "app.blau.pilot.project-watcher.events.\(suffix)")
        flushQueue = DispatchQueue(label: "app.blau.pilot.project-watcher.flush.\(suffix)")

        var watchedPaths = [canonicalRoot.path]
        if !canonicalGitDir.path.hasPrefix(canonicalRoot.path + "/") && canonicalGitDir.path != canonicalRoot.path {
            watchedPaths.append(canonicalGitDir.path)
        }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(state).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<State>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                guard let pointer else { return }
                Unmanaged<State>.fromOpaque(pointer).release()
            },
            copyDescription: nil
        )
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagNoDefer
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info, numEvents > 0 else { return }
            let target = Unmanaged<State>.fromOpaque(info).takeUnretainedValue()
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            guard let array = cfPaths as? [String], array.count >= numEvents else {
                target.failAllFencesAndBump()
                return
            }
            let flagsArray = Array(UnsafeBufferPointer(start: eventFlags, count: numEvents))
            target.handleEvents(paths: Array(array.prefix(numEvents)), flags: flagsArray)
        }
        if let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, watchedPaths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags
        ) {
            FSEventStreamSetDispatchQueue(created, eventQueue)
            if FSEventStreamStart(created) {
                streamBox.stream = created
                activeLock.withLock { $0 = true }
            } else {
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
            }
        }
    }

    deinit {
        stop()
    }

    var generation: UInt64 {
        state.generation
    }

    var isActive: Bool {
        activeLock.withLock { $0 }
    }

    func invalidate() {
        state.invalidate()
    }

    /// Flushes pending FSEvents through a kernel-ordered cookie barrier off Swift's
    /// cooperative pool before returning the latest generation.
    func flush() async -> UInt64 {
        let token = UUID().uuidString
        let box = streamBox
        return await withCheckedContinuation { continuation in
            flushQueue.async { [box, eventQueue, state] in
                guard let activeStream = box.stream else {
                    continuation.resume(returning: state.failClosedGeneration())
                    return
                }
                guard state.registerFence(token: token, continuation: continuation) else {
                    continuation.resume(returning: state.failClosedGeneration())
                    return
                }
                eventQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { [state] in
                    state.failFence(token: token)
                }
                let fencePath = state.fenceDir + "/" + token
                var fd = Darwin.open(fencePath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                if fd < 0 && errno == ENOENT && state.ensureFenceDirectory() {
                    fd = Darwin.open(fencePath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                }
                if fd >= 0 {
                    _ = Darwin.close(fd)
                    _ = Darwin.unlink(fencePath)
                    FSEventStreamFlushAsync(activeStream)
                } else {
                    state.failFence(token: token)
                }
            }
        }
    }

    /// Deterministic test hook for exercising overflow and path-filtering logic.
    func handleSimulatedEvents(paths: [String], flags: [FSEventStreamEventFlags]) {
        eventQueue.sync {
            state.handleEvents(paths: paths, flags: flags)
        }
    }

    private static func canonicalPath(of url: URL) -> String {
        if let resolved = realpath(url.path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        var current = url.standardized
        var tail: [String] = []
        while current.path != "/" {
            tail.append(current.lastPathComponent)
            current = current.deletingLastPathComponent()
            if let resolved = realpath(current.path, nil) {
                defer { free(resolved) }
                var base = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
                for component in tail.reversed() {
                    base.appendPathComponent(component)
                }
                return base.path
            }
        }
        return url.standardized.path
    }

    func stop() {
        state.markStoppedAndFailWaiters()
        flushQueue.sync {
            guard let activeStream = streamBox.stream else { return }
            streamBox.stream = nil
            activeLock.withLock { $0 = false }
            FSEventStreamStop(activeStream)
            FSEventStreamInvalidate(activeStream)
            FSEventStreamRelease(activeStream)
        }
    }
}
