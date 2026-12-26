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
        let canonicalRoot: String
        let canonicalGitDir: String
        let onRootInvalidated: (@Sendable () -> Void)?
        let lock: OSAllocatedUnfairLock<(generation: UInt64, matcher: IgnoreMatcher)>

        init(canonicalRoot: String, canonicalGitDir: String, onRootInvalidated: (@Sendable () -> Void)?) {
            self.canonicalRoot = canonicalRoot
            self.canonicalGitDir = canonicalGitDir
            self.onRootInvalidated = onRootInvalidated
            let matcher = IgnoreMatcher.load(
                root: URL(fileURLWithPath: canonicalRoot, isDirectory: true),
                gitDirectory: URL(fileURLWithPath: canonicalGitDir, isDirectory: true)
            )
            lock = OSAllocatedUnfairLock(initialState: (1, matcher))
        }

        func handleEvents(paths: [String], flags: [FSEventStreamEventFlags]) {
            var bumped = false
            var reloadIgnore = false
            var rootInvalidated = false
            let matcher = lock.withLock { $0.matcher }
            let count = min(paths.count, flags.count)

            for idx in 0 ..< count {
                let flag = flags[idx]
                if (flag & DroneProjectWatcher.failSafeFlags) != 0 {
                    bumped = true
                    reloadIgnore = true
                    if (flag & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUnmount)) != 0 {
                        rootInvalidated = true
                    }
                    break
                }
                let path = paths[idx]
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
            if reloadIgnore {
                let fresh = IgnoreMatcher.load(
                    root: URL(fileURLWithPath: canonicalRoot, isDirectory: true),
                    gitDirectory: URL(fileURLWithPath: canonicalGitDir, isDirectory: true)
                )
                lock.withLock {
                    $0.matcher = fresh
                    if didBump { $0.generation &+= 1 }
                }
            } else if didBump {
                lock.withLock { $0.generation &+= 1 }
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
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalGitDir = gitDirectory.standardizedFileURL.resolvingSymlinksInPath()
        self.root = canonicalRoot
        self.gitDirectory = canonicalGitDir
        state = State(canonicalRoot: canonicalRoot.path, canonicalGitDir: canonicalGitDir.path, onRootInvalidated: onRootInvalidated)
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
                target.lock.withLock { $0.generation &+= 1 }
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
        state.lock.withLock { $0.generation }
    }

    var isActive: Bool {
        activeLock.withLock { $0 }
    }

    func invalidate() {
        state.lock.withLock { $0.generation &+= 1 }
    }

    /// Synchronously flushes pending FSEvents off Swift's cooperative pool and
    /// drains the watcher's serial event queue before returning the latest generation.
    func flush() async -> UInt64 {
        let box = streamBox
        return await withCheckedContinuation { continuation in
            flushQueue.async { [box, eventQueue, state] in
                guard let activeStream = box.stream else {
                    let next = state.lock.withLock { current -> UInt64 in
                        current.generation &+= 1
                        return current.generation
                    }
                    continuation.resume(returning: next)
                    return
                }
                FSEventStreamFlushSync(activeStream)
                eventQueue.sync {}
                continuation.resume(returning: state.lock.withLock { $0.generation })
            }
        }
    }

    /// Deterministic test hook for exercising overflow and path-filtering logic.
    func handleSimulatedEvents(paths: [String], flags: [FSEventStreamEventFlags]) {
        eventQueue.sync {
            state.handleEvents(paths: paths, flags: flags)
        }
    }

    func stop() {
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
