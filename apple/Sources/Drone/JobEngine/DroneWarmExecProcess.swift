#if os(macOS)
import CoreServices
import Darwin
import Foundation
import os

// MARK: - Fail-Closed Gitignore Matcher (Shared Between Drone Copy Watcher & Pilot)

struct DroneGitIgnoreMatcher: Sendable {
    private struct Rule: Sendable {
        let pattern: String
        let directoryOnly: Bool
        let anchored: Bool
        let hasSlash: Bool
    }

    private let rules: [Rule]
    private let failClosed: Bool

    static func load(root: URL, gitDirectory: URL) -> DroneGitIgnoreMatcher {
        var combined = ""
        for file in [
            root.appendingPathComponent(".gitignore"),
            gitDirectory.appendingPathComponent("info/exclude"),
        ] {
            if let data = Self.readSmallFile(file, maxBytes: 256 * 1_024),
               let text = String(data: data, encoding: .utf8) {
                combined += text + "\n"
            }
        }
        return DroneGitIgnoreMatcher(content: combined)
    }

    init(content: String) {
        var parsed: [Rule] = []
        var unsafe = false
        for rawLine in content.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("!") {
                // Negation rules can re-include files inside ignored directories; fail closed.
                unsafe = true
                break
            }
            var pattern = line
            let directoryOnly = pattern.hasSuffix("/")
            if directoryOnly { pattern.removeLast() }
            let anchored = pattern.hasPrefix("/")
            if anchored { pattern.removeFirst() }
            guard !pattern.isEmpty else { continue }
            if pattern.contains("**") {
                // Multi-segment globs can cross nested rules; fail closed if ambiguous.
                unsafe = true
                break
            }
            parsed.append(Rule(
                pattern: pattern,
                directoryOnly: directoryOnly,
                anchored: anchored,
                hasSlash: pattern.contains("/")
            ))
        }
        rules = parsed
        failClosed = unsafe
    }

    /// Returns `true` only when `relativePath` is guaranteed gitignored with no negation ambiguity.
    func isGuaranteedIgnored(relativePath: String, isDirectory: Bool) -> Bool {
        guard !failClosed, !rules.isEmpty else { return false }
        let clean = relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
        guard !clean.isEmpty else { return false }
        let components = clean.split(separator: "/").map(String.init)
        guard !components.isEmpty else { return false }
        for rule in rules {
            if matches(rule, relativePath: clean, components: components, isDirectory: isDirectory) {
                return true
            }
        }
        return false
    }

    private func matches(_ rule: Rule, relativePath: String, components: [String], isDirectory: Bool) -> Bool {
        if rule.anchored || rule.hasSlash {
            if rule.directoryOnly {
                var prefix = ""
                for (idx, part) in components.enumerated() {
                    prefix = prefix.isEmpty ? part : "\(prefix)/\(part)"
                    let partIsDir = idx < components.count - 1 || isDirectory
                    if partIsDir && Self.globMatch(pattern: rule.pattern, text: prefix) { return true }
                }
                return false
            }
            if Self.globMatch(pattern: rule.pattern, text: relativePath) { return true }
            var prefix = ""
            for part in components.dropLast() {
                prefix = prefix.isEmpty ? part : "\(prefix)/\(part)"
                if Self.globMatch(pattern: rule.pattern, text: prefix) { return true }
            }
            return false
        }
        for (idx, part) in components.enumerated() {
            let partIsDir = idx < components.count - 1 || isDirectory
            if rule.directoryOnly && !partIsDir { continue }
            if Self.globMatch(pattern: rule.pattern, text: part) { return true }
        }
        return false
    }

    private static func globMatch(pattern: String, text: String) -> Bool {
        let p = Array(pattern.utf8), t = Array(text.utf8)
        var pi = 0, ti = 0, starIdx = -1, matchIdx = 0
        while ti < t.count {
            if pi < p.count && (p[pi] == 63 || p[pi] == t[ti]) { // ? or exact
                pi += 1; ti += 1
            } else if pi < p.count && p[pi] == 42 { // *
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

// MARK: - Remote Copy FSEvents Watcher

final class DroneRemoteCopyWatcher: @unchecked Sendable {
    private static let failSafeFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped
            | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagMount
            | kFSEventStreamEventFlagUnmount
    )

    private final class State: @unchecked Sendable {
        private struct Locked {
            var generation: UInt64 = 1
            var matcher = DroneGitIgnoreMatcher(content: "")
            var stopped = false
            var fenceWaiters: [String: CheckedContinuation<UInt64, Never>] = [:]
        }

        let canonicalRoot: String
        let gitRoot: String
        let fenceDir: String
        private let lock = OSAllocatedUnfairLock<Locked>(initialState: Locked())

        init(canonicalRoot: String) {
            self.canonicalRoot = canonicalRoot
            gitRoot = canonicalRoot + "/.git"
            fenceDir = gitRoot + "/blau-fence"
            let matcher = DroneGitIgnoreMatcher.load(
                root: URL(fileURLWithPath: canonicalRoot, isDirectory: true),
                gitDirectory: URL(fileURLWithPath: gitRoot, isDirectory: true)
            )
            lock.withLock { $0.matcher = matcher }
        }

        var generation: UInt64 {
            lock.withLock { $0.generation }
        }

        func bumpGeneration() {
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
            guard Darwin.lstat(gitRoot, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return false }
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

        func handleEvents(paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>) {
            var bumped = false
            var reloadIgnore = false
            var failSafe = false
            var matchedFences: [String] = []
            let fencePrefix = fenceDir + "/"
            let matcher = lock.withLock { $0.matcher }
            for idx in 0 ..< paths.count {
                let flag = flags[idx]
                if (flag & DroneRemoteCopyWatcher.failSafeFlags) != 0 {
                    bumped = true
                    reloadIgnore = true
                    failSafe = true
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
                if path == canonicalRoot || path == gitRoot {
                    bumped = true
                    continue
                }
                guard path.hasPrefix(canonicalRoot + "/") else { continue }
                let relative = String(path.dropFirst(canonicalRoot.count + 1))
                if relative == ".git" || relative.hasPrefix(".git/") {
                    if Self.isRelevantGitPath(relative) {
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
            let freshMatcher: DroneGitIgnoreMatcher? = reloadIgnore
                ? DroneGitIgnoreMatcher.load(
                    root: URL(fileURLWithPath: canonicalRoot, isDirectory: true),
                    gitDirectory: URL(fileURLWithPath: gitRoot, isDirectory: true)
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
        }

        private static func isRelevantGitPath(_ relative: String) -> Bool {
            relative == ".git/HEAD"
                || relative == ".git/index"
                || relative == ".git/packed-refs"
                || relative == ".git/blau-synced"
                || relative == ".git/info/exclude"
                || relative.hasPrefix(".git/refs/heads/")
                || relative.hasPrefix(".git/refs/tags/")
        }
    }

    private final class StreamBox: @unchecked Sendable {
        var stream: FSEventStreamRef?
    }

    let canonicalRoot: String
    private let state: State
    private let eventQueue: DispatchQueue
    private let flushQueue: DispatchQueue
    private let streamBox = StreamBox()

    init(canonicalRoot: String) {
        let resolved: String
        if let raw = realpath(canonicalRoot, nil) {
            defer { free(raw) }
            resolved = String(cString: raw)
        } else {
            resolved = canonicalRoot
        }
        self.canonicalRoot = resolved
        state = State(canonicalRoot: resolved)
        state.ensureFenceDirectory()
        let suffix = UUID().uuidString.prefix(8)
        eventQueue = DispatchQueue(label: "app.blau.drone.warm-exec.fsevents.\(suffix)")
        flushQueue = DispatchQueue(label: "app.blau.drone.warm-exec.fsevents.flush.\(suffix)")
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
        let paths = [resolved] as CFArray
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
            target.handleEvents(paths: Array(array.prefix(numEvents)), flags: eventFlags)
        }
        if let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05, flags
        ) {
            FSEventStreamSetDispatchQueue(created, eventQueue)
            if FSEventStreamStart(created) {
                streamBox.stream = created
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

    func bumpGeneration() {
        state.bumpGeneration()
    }

    func flush() async -> UInt64 {
        let token = UUID().uuidString
        let box = streamBox
        return await withCheckedContinuation { continuation in
            flushQueue.async { [box, eventQueue, state] in
                guard let activeStream = box.stream else {
                    // Watcher failed to start or stopped; fail closed by bumping generation every probe.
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
                // Establish an XNU `/dev/fsevents` FIFO cookie barrier so writes that just
                // finished in a fast child process are guaranteed delivered before returning.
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

    func stop() {
        state.markStoppedAndFailWaiters()
        flushQueue.sync {
            guard let activeStream = streamBox.stream else { return }
            streamBox.stream = nil
            FSEventStreamStop(activeStream)
            FSEventStreamInvalidate(activeStream)
            FSEventStreamRelease(activeStream)
        }
    }
}

// MARK: - Direct posix_spawn + openpty / pipe Process Host

final class DroneWarmExecProcess: @unchecked Sendable {
    struct ExitOutcome: Sendable {
        let exitCode: Int32
        let signal: Int32?
        let cwd: String?
    }

    private static let maxQueuedWriteBytes = 512 * 1_024
    private static let maxCWDBytes = 4_096
    static let outputCoalesceWindow: Duration = .milliseconds(10)
    private static let outputCoalesceWindowNanos: Int64 = 10_000_000
    private static let streamHighWaterBytes = 512 * 1_024
    private static let streamLowWaterBytes = 256 * 1_024

    let childPID: pid_t
    let isTTY: Bool

    private let queue: DispatchQueue
    private let lock = NSLock()
    private let onOutput: @Sendable (DroneExecStream, Data) -> Void
    private let onExit: @Sendable (ExitOutcome) -> Void

    private var masterFD: Int32 = -1
    private var activeMasterSources = 0
    private var masterReadSource: DispatchSourceRead?
    private var masterWriteSource: DispatchSourceWrite?
    private var writeSourceSuspended = true
    private var writeQueue: [Data] = []
    private var writeHead = 0
    private var writeHeadOffset = 0
    private var queuedWriteBytes = 0

    private var stdoutReadSource: DispatchSourceRead?
    private var stderrReadSource: DispatchSourceRead?
    private var cwdReadSource: DispatchSourceRead?
    private var processSource: DispatchSourceProcess?

    // Single reusable 64 KiB read buffer + 10 ms leading-edge coalescing (accessed on `queue`).
    private var readBuffer: [UInt8] = []
    private var coalesceBuffer = Data()
    private var coalesceStream: DroneExecStream?
    private var lastEmitInstant: ContinuousClock.Instant?
    private var coalesceFlushWorkItem: DispatchWorkItem?
    private var outputSourcesSuspended = false
    private var inFlightOutputBytes = 0

    private var openStreams = 0
    private var cwdBuffer = Data()
    private var processExited = false
    private var childReaped = false
    private var rawStatus: Int32 = 0
    private var closed = false
    private var exitNotified = false
    private var postExitScheduled = false

    init(
        shell: String,
        command: String,
        workingDirectory: String,
        environment: [String: String],
        tty: Bool,
        columns: UInt16,
        rows: UInt16,
        xpixel: UInt16,
        ypixel: UInt16,
        captureCWD: Bool,
        onOutput: @escaping @Sendable (DroneExecStream, Data) -> Void,
        onExit: @escaping @Sendable (ExitOutcome) -> Void
    ) throws {
        isTTY = tty
        self.onOutput = onOutput
        self.onExit = onExit
        queue = DispatchQueue(label: "app.blau.drone.warm-exec.proc.\(UUID().uuidString.prefix(8))")

        var cwdPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&cwdPipe) == 0 else { throw DroneTerminalError.processFailed }
        _ = fcntl(cwdPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(cwdPipe[1], F_SETFD, FD_CLOEXEC)
        // Guarantee cwdPipe[1] is never FD 8: under POSIX_SPAWN_CLOEXEC_DEFAULT,
        // adddup2(8, 8) is a no-op that leaves FD_CLOEXEC set and closes FD 8 on exec.
        if cwdPipe[1] == 8 {
            let moved = fcntl(cwdPipe[1], F_DUPFD_CLOEXEC, 9)
            guard moved >= 9 else {
                Darwin.close(cwdPipe[0]); Darwin.close(cwdPipe[1])
                throw DroneTerminalError.processFailed
            }
            Darwin.close(cwdPipe[1])
            cwdPipe[1] = moved
        }
        _ = fcntl(cwdPipe[0], F_SETFL, O_NONBLOCK)

        if tty {
            var master: Int32 = -1
            var slave: Int32 = -1
            var slaveName = [CChar](repeating: 0, count: 256)
            var window = winsize(ws_row: rows, ws_col: columns, ws_xpixel: xpixel, ws_ypixel: ypixel)
            guard openpty(&master, &slave, &slaveName, nil, &window) == 0, master >= 0, slave >= 0 else {
                Darwin.close(cwdPipe[0]); Darwin.close(cwdPipe[1])
                if master >= 0 { Darwin.close(master) }
                if slave >= 0 { Darwin.close(slave) }
                throw DroneTerminalError.processFailed
            }
            _ = fcntl(master, F_SETFD, FD_CLOEXEC)
            _ = fcntl(slave, F_SETFD, FD_CLOEXEC)
            var term = termios()
            if tcgetattr(slave, &term) == 0 {
                term.c_iflag |= tcflag_t(IUTF8)
                _ = tcsetattr(slave, TCSANOW, &term)
            }
            let flags = fcntl(master, F_GETFL)
            guard flags >= 0, fcntl(master, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                Darwin.close(master); Darwin.close(slave)
                Darwin.close(cwdPipe[0]); Darwin.close(cwdPipe[1])
                throw DroneTerminalError.processFailed
            }
            let slavePath = slaveName.withUnsafeBufferPointer { ptr -> String in
                guard let base = ptr.baseAddress else { return "" }
                return String(cString: base)
            }
            guard slavePath.hasPrefix("/dev/ttys"), !slavePath.utf8.contains(0) else {
                Darwin.close(master); Darwin.close(slave)
                Darwin.close(cwdPipe[0]); Darwin.close(cwdPipe[1])
                throw DroneTerminalError.processFailed
            }
            let script = captureCWD
                ? "trap '_pilot_ec=$?; pwd -P >&8 2>/dev/null; exit $_pilot_ec' EXIT\n" + command
                : command
            let pid: pid_t
            do {
                pid = try Self.spawnTTY(
                    shell: shell, script: script, slavePath: slavePath,
                    slaveFD: slave, cwdWriteFD: cwdPipe[1],
                    workingDirectory: workingDirectory, environment: environment
                )
            } catch {
                Darwin.close(master); Darwin.close(slave)
                Darwin.close(cwdPipe[0]); Darwin.close(cwdPipe[1])
                throw error
            }
            Darwin.close(slave)
            Darwin.close(cwdPipe[1])
            childPID = pid
            masterFD = master
            activeMasterSources = 2
            openStreams = 2 // master PTY + cwd pipe
            setupTTYHandlers(master: master, cwdRead: cwdPipe[0], pid: pid)
        } else {
            var stdoutPipe: [Int32] = [-1, -1]
            var stderrPipe: [Int32] = [-1, -1]
            guard Darwin.pipe(&stdoutPipe) == 0 else {
                Darwin.close(cwdPipe[0]); Darwin.close(cwdPipe[1])
                throw DroneTerminalError.processFailed
            }
            guard Darwin.pipe(&stderrPipe) == 0 else {
                Darwin.close(stdoutPipe[0]); Darwin.close(stdoutPipe[1])
                Darwin.close(cwdPipe[0]); Darwin.close(cwdPipe[1])
                throw DroneTerminalError.processFailed
            }
            for fd in stdoutPipe + stderrPipe { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            _ = fcntl(stdoutPipe[0], F_SETFL, O_NONBLOCK)
            _ = fcntl(stderrPipe[0], F_SETFL, O_NONBLOCK)
            let script = captureCWD
                ? "trap '_pilot_ec=$?; pwd -P >&8 2>/dev/null; exit $_pilot_ec' EXIT\n" + command
                : command
            let pid: pid_t
            do {
                pid = try Self.spawnPipes(
                    shell: shell, script: script,
                    stdoutWriteFD: stdoutPipe[1], stderrWriteFD: stderrPipe[1], cwdWriteFD: cwdPipe[1],
                    workingDirectory: workingDirectory, environment: environment
                )
            } catch {
                for fd in stdoutPipe + stderrPipe + cwdPipe { Darwin.close(fd) }
                throw error
            }
            Darwin.close(stdoutPipe[1])
            Darwin.close(stderrPipe[1])
            Darwin.close(cwdPipe[1])
            childPID = pid
            openStreams = 3 // stdout + stderr + cwd
            setupPipeHandlers(stdoutRead: stdoutPipe[0], stderrRead: stderrPipe[0], cwdRead: cwdPipe[0], pid: pid)
        }
    }

    deinit {
        _ = beginTeardown()
    }

    func write(_ data: Data) throws {
        guard isTTY, !data.isEmpty else { return }
        try lock.withLock {
            guard !closed, masterFD >= 0 else { throw DroneTerminalError.invalidState }
            guard queuedWriteBytes + data.count <= Self.maxQueuedWriteBytes else {
                throw DroneTerminalError.resourceLimit
            }
            if writeHead >= writeQueue.count {
                let immediate = try attemptImmediateWriteLocked(data)
                if immediate >= data.count { return }
                let remainder = immediate == 0 ? data : Data(data.dropFirst(immediate))
                writeQueue.append(remainder)
                queuedWriteBytes += remainder.count
            } else {
                writeQueue.append(data)
                queuedWriteBytes += data.count
            }
            if writeSourceSuspended {
                writeSourceSuspended = false
                masterWriteSource?.resume()
            }
        }
    }

    func resize(columns: UInt16, rows: UInt16, xpixel: UInt16, ypixel: UInt16) throws {
        guard isTTY else { return }
        var window = winsize(ws_row: rows, ws_col: columns, ws_xpixel: xpixel, ws_ypixel: ypixel)
        let rc: Int32 = lock.withLock {
            guard !closed, masterFD >= 0 else { return -1 }
            return ioctl(masterFD, TIOCSWINSZ, &window)
        }
        guard rc == 0 else { throw DroneTerminalError.processFailed }
    }

    func didConsumeOutput(bytes: Int) {
        lock.withLock {
            inFlightOutputBytes = max(0, inFlightOutputBytes - max(0, bytes))
            if outputSourcesSuspended, inFlightOutputBytes <= Self.streamLowWaterBytes, !closed {
                outputSourcesSuspended = false
                masterReadSource?.resume()
                stdoutReadSource?.resume()
                stderrReadSource?.resume()
            }
        }
    }

    func cancelAndReap() async {
        guard let target = beginTeardown() else { return }
        await DroneProcessWorkerPool.io.runAsync {
            DroneProcessGroupReaper.reapInParallel([target], initialSignal: self.isTTY ? SIGHUP : SIGTERM)
        }
        notifyExitIfNeeded()
    }

    func cancelDetached() {
        guard let target = beginTeardown() else { return }
        let sig = isTTY ? SIGHUP : SIGTERM
        _ = Darwin.kill(-target.groupID, sig)
        _ = Darwin.kill(target.leaderPID, sig)
        DroneProcessWorkerPool.io.submit {
            DroneProcessGroupReaper.reapInParallel([target], initialSignal: sig)
            self.notifyExitIfNeeded()
        }
    }

    // MARK: - Dispatch Sources

    private func setupTTYHandlers(master: Int32, cwdRead: Int32, pid: pid_t) {
        let reader = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        let writer = DispatchSource.makeWriteSource(fileDescriptor: master, queue: queue)
        let cwdSource = DispatchSource.makeReadSource(fileDescriptor: cwdRead, queue: queue)
        let proc = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)

        reader.setEventHandler { [weak self] in self?.drainOutputFD(master, stream: .stdout, source: reader, isMaster: true) }
        reader.setCancelHandler { [weak self] in self?.releaseMasterSource() }
        writer.setEventHandler { [weak self] in self?.handleMasterWritable() }
        writer.setCancelHandler { [weak self] in self?.releaseMasterSource() }
        cwdSource.setEventHandler { [weak self] in self?.drainCWDFD(cwdRead, source: cwdSource) }
        cwdSource.setCancelHandler { Darwin.close(cwdRead) }
        proc.setEventHandler { [weak self] in self?.handleProcessExit() }

        masterReadSource = reader
        masterWriteSource = writer
        cwdReadSource = cwdSource
        processSource = proc

        proc.resume()
        cwdSource.resume()
        reader.resume()
    }

    private func setupPipeHandlers(stdoutRead: Int32, stderrRead: Int32, cwdRead: Int32, pid: pid_t) {
        let outSource = DispatchSource.makeReadSource(fileDescriptor: stdoutRead, queue: queue)
        let errSource = DispatchSource.makeReadSource(fileDescriptor: stderrRead, queue: queue)
        let cwdSource = DispatchSource.makeReadSource(fileDescriptor: cwdRead, queue: queue)
        let proc = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)

        outSource.setEventHandler { [weak self] in self?.drainOutputFD(stdoutRead, stream: .stdout, source: outSource, isMaster: false) }
        outSource.setCancelHandler { Darwin.close(stdoutRead) }
        errSource.setEventHandler { [weak self] in self?.drainOutputFD(stderrRead, stream: .stderr, source: errSource, isMaster: false) }
        errSource.setCancelHandler { Darwin.close(stderrRead) }
        cwdSource.setEventHandler { [weak self] in self?.drainCWDFD(cwdRead, source: cwdSource) }
        cwdSource.setCancelHandler { Darwin.close(cwdRead) }
        proc.setEventHandler { [weak self] in self?.handleProcessExit() }

        stdoutReadSource = outSource
        stderrReadSource = errSource
        cwdReadSource = cwdSource
        processSource = proc

        proc.resume()
        cwdSource.resume()
        errSource.resume()
        outSource.resume()
    }

    private func drainOutputFD(_ fd: Int32, stream: DroneExecStream, source: DispatchSourceRead, isMaster: Bool) {
        let maxChunk = DroneLimits.maxOutputChunkBytes
        if readBuffer.count < maxChunk {
            readBuffer = [UInt8](repeating: 0, count: maxChunk)
        }
        var hitEOF = false
        while true {
            var total = 0
            readBuffer.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                while total < maxChunk {
                    let n = Darwin.read(fd, base.advanced(by: total), maxChunk - total)
                    if n > 0 {
                        total += n
                    } else if n == 0 {
                        hitEOF = true
                        break
                    } else if errno == EINTR {
                        continue
                    } else if errno == EAGAIN || errno == EWOULDBLOCK {
                        break
                    } else {
                        // On macOS, a PTY master returns EIO once all slave FDs close.
                        hitEOF = true
                        break
                    }
                }
            }
            if total > 0 {
                let chunk = readBuffer.withUnsafeBytes { raw -> Data in
                    guard let base = raw.baseAddress else { return Data() }
                    return Data(bytes: base, count: total)
                }
                let throttled = ingestCoalescedOnQueue(stream: stream, chunk: chunk, maxChunk: maxChunk, forceFlush: hitEOF)
                if throttled && !hitEOF { break }
            }
            if total < maxChunk || hitEOF { break }
        }
        if hitEOF {
            flushCoalesceBufferOnQueue()
            finishOutputSource(source, isMaster: isMaster, isStdout: stream == .stdout)
        }
    }

    private func ingestCoalescedOnQueue(
        stream: DroneExecStream,
        chunk: Data,
        maxChunk: Int,
        forceFlush: Bool
    ) -> Bool {
        if let pendingStream = coalesceStream, pendingStream != stream, !coalesceBuffer.isEmpty {
            flushCoalesceBufferOnQueue()
        }
        let now = ContinuousClock.now
        let isLeadingEdge = coalesceBuffer.isEmpty
            && (forceFlush || chunk.count >= maxChunk || lastEmitInstant == nil
                || lastEmitInstant!.duration(to: now) >= Self.outputCoalesceWindow)
        if isLeadingEdge {
            return emitOutputOnQueue(stream: stream, data: chunk, at: now)
        }
        coalesceStream = stream
        coalesceBuffer.append(chunk)
        var throttled = false
        while coalesceBuffer.count >= maxChunk {
            let piece: Data
            if coalesceBuffer.count == maxChunk {
                piece = coalesceBuffer
                coalesceBuffer = Data()
            } else {
                let split = coalesceBuffer.startIndex + maxChunk
                piece = Data(coalesceBuffer[coalesceBuffer.startIndex ..< split])
                coalesceBuffer = Data(coalesceBuffer[split ..< coalesceBuffer.endIndex])
            }
            throttled = emitOutputOnQueue(stream: stream, data: piece, at: now)
            if throttled && !forceFlush { break }
        }
        if coalesceBuffer.isEmpty {
            coalesceStream = nil
            cancelCoalesceTimerLocked()
        } else if forceFlush {
            flushCoalesceBufferOnQueue()
        } else {
            armCoalesceTimerOnQueue(now: now)
        }
        return throttled
    }

    @discardableResult
    private func emitOutputOnQueue(stream: DroneExecStream, data: Data, at now: ContinuousClock.Instant) -> Bool {
        guard !data.isEmpty else { return false }
        lastEmitInstant = now
        let throttled: Bool = lock.withLock {
            guard !closed else { return true }
            inFlightOutputBytes += data.count
            if inFlightOutputBytes >= Self.streamHighWaterBytes && !outputSourcesSuspended {
                outputSourcesSuspended = true
                masterReadSource?.suspend()
                stdoutReadSource?.suspend()
                stderrReadSource?.suspend()
                return true
            }
            return outputSourcesSuspended
        }
        onOutput(stream, data)
        return throttled
    }

    private func cancelCoalesceTimerLocked() {
        lock.withLock {
            coalesceFlushWorkItem?.cancel()
            coalesceFlushWorkItem = nil
        }
    }

    private func armCoalesceTimerOnQueue(now: ContinuousClock.Instant) {
        let alreadyArmed = lock.withLock { coalesceFlushWorkItem != nil }
        guard !alreadyArmed else { return }
        let elapsed = lastEmitInstant.map { $0.duration(to: now) } ?? .zero
        let elapsedNanos = elapsed.components.seconds * 1_000_000_000 + elapsed.components.attoseconds / 1_000_000_000
        let remainingNanos = max(1_000_000, Self.outputCoalesceWindowNanos - elapsedNanos)
        let work = DispatchWorkItem { [weak self] in
            self?.handleCoalesceTimerOnQueue()
        }
        let scheduled: Bool = lock.withLock {
            guard !closed, coalesceFlushWorkItem == nil else { return false }
            coalesceFlushWorkItem = work
            return true
        }
        guard scheduled else { return }
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: remainingNanos)), execute: work)
    }

    private func handleCoalesceTimerOnQueue() {
        lock.withLock { coalesceFlushWorkItem = nil }
        flushCoalesceBufferOnQueue()
    }

    private func flushCoalesceBufferOnQueue() {
        cancelCoalesceTimerLocked()
        guard let stream = coalesceStream, !coalesceBuffer.isEmpty else {
            coalesceStream = nil
            return
        }
        let data = coalesceBuffer
        coalesceBuffer = Data()
        coalesceStream = nil
        emitOutputOnQueue(stream: stream, data: data, at: .now)
    }

    private func finishOutputSource(_ source: DispatchSourceRead, isMaster: Bool, isStdout: Bool) {
        let state: (owned: Bool, wasSuspended: Bool, shouldComplete: Bool) = lock.withLock {
            let owned: Bool
            if isMaster {
                owned = masterReadSource != nil
                masterReadSource = nil
            } else if isStdout {
                owned = stdoutReadSource != nil
                stdoutReadSource = nil
            } else {
                owned = stderrReadSource != nil
                stderrReadSource = nil
            }
            guard owned else { return (false, false, false) }
            let wasSuspended = outputSourcesSuspended
            openStreams = max(0, openStreams - 1)
            return (true, wasSuspended, openStreams == 0 && processExited)
        }
        guard state.owned else { return }
        source.cancel()
        if state.wasSuspended { source.resume() }
        if state.shouldComplete { finishNormally() }
    }

    private func drainCWDFD(_ fd: Int32, source: DispatchSourceRead) {
        var buffer = [UInt8](repeating: 0, count: 1_024)
        var hitEOF = false
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                lock.withLock {
                    let remaining = Self.maxCWDBytes - cwdBuffer.count
                    if remaining > 0 { cwdBuffer.append(contentsOf: buffer.prefix(min(n, remaining))) }
                }
            } else if n == 0 {
                hitEOF = true
                break
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                hitEOF = true
                break
            }
        }
        if hitEOF {
            source.cancel()
            markStreamFinished(isMaster: false, isStdout: false, isCWD: true)
        }
    }

    private func markStreamFinished(isMaster: Bool, isStdout: Bool, isCWD: Bool = false) {
        let shouldComplete: Bool = lock.withLock {
            if isMaster { masterReadSource = nil } else if isCWD { cwdReadSource = nil } else if isStdout { stdoutReadSource = nil } else { stderrReadSource = nil }
            openStreams = max(0, openStreams - 1)
            return openStreams == 0 && processExited
        }
        if shouldComplete {
            finishNormally()
        }
    }

    private func handleProcessExit() {
        reapLeaderNonBlocking()
        let (doneNow, scheduleDrain): (Bool, Bool) = lock.withLock {
            processExited = true
            processSource?.cancel()
            processSource = nil
            if openStreams == 0 { return (true, false) }
            guard !postExitScheduled else { return (false, false) }
            postExitScheduled = true
            return (false, true)
        }
        if doneNow {
            finishNormally()
        } else if scheduleDrain {
            // Drain residual bytes if a detached grandchild inherited an FD, without polling.
            queue.asyncAfter(deadline: .now() + .milliseconds(35)) { [weak self] in
                self?.forceFinishAfterProcessExit()
            }
        }
    }

    private func forceFinishAfterProcessExit() {
        flushCoalesceBufferOnQueue()
        let state: (DispatchSourceRead?, DispatchSourceRead?, DispatchSourceRead?, DispatchSourceRead?, Bool) = lock.withLock {
            guard !exitNotified else { return (nil, nil, nil, nil, false) }
            let wasSuspended = outputSourcesSuspended
            outputSourcesSuspended = false
            let m = masterReadSource; masterReadSource = nil
            let o = stdoutReadSource; stdoutReadSource = nil
            let e = stderrReadSource; stderrReadSource = nil
            let c = cwdReadSource; cwdReadSource = nil
            return (m, o, e, c, wasSuspended)
        }
        if let s = state.0 { s.cancel(); if state.4 { s.resume() } }
        if let s = state.1 { s.cancel(); if state.4 { s.resume() } }
        if let s = state.2 { s.cancel(); if state.4 { s.resume() } }
        if let s = state.3 { s.cancel() }
        finishNormally()
    }

    private func finishNormally() {
        flushCoalesceBufferOnQueue()
        let state: (proceed: Bool, needReap: Bool, writeSource: DispatchSourceWrite?, wasSuspended: Bool) = lock.withLock {
            guard !closed else { return (false, false, nil, false) }
            closed = true
            coalesceFlushWorkItem?.cancel()
            coalesceFlushWorkItem = nil
            readBuffer.removeAll(keepingCapacity: false)
            let w = masterWriteSource
            masterWriteSource = nil
            let wasSuspended = writeSourceSuspended
            writeSourceSuspended = false
            return (true, !childReaped, w, wasSuspended)
        }
        guard state.proceed else { return }
        if let w = state.writeSource {
            w.cancel()
            if state.wasSuspended { w.resume() }
        }
        if state.needReap {
            reapLeaderAfterExit()
        }
        notifyExitIfNeeded()
    }

    private func notifyExitIfNeeded() {
        let outcome: ExitOutcome? = lock.withLock {
            guard !exitNotified else { return nil }
            exitNotified = true
            let sig = rawStatus & 0x7F
            let code: Int32 = sig == 0 ? ((rawStatus >> 8) & 0xFF) : (128 + sig)
            let rawCWD = String(decoding: cwdBuffer, as: UTF8.self)
                .trimmingCharacters(in: CharacterSet.newlines)
            return ExitOutcome(exitCode: code, signal: sig == 0 ? nil : sig, cwd: rawCWD.isEmpty ? nil : rawCWD)
        }
        if let outcome {
            onExit(outcome)
        }
    }

    private func beginTeardown() -> DroneProcessGroupReaper.Target? {
        let shouldReap: Bool = lock.withLock {
            guard !closed else { return false }
            closed = true
            coalesceFlushWorkItem?.cancel()
            coalesceFlushWorkItem = nil
            let wasOutputSuspended = outputSourcesSuspended
            outputSourcesSuspended = false
            writeQueue.removeAll(keepingCapacity: false)
            writeHead = 0
            writeHeadOffset = 0
            queuedWriteBytes = 0

            if let m = masterReadSource {
                masterReadSource = nil
                m.cancel()
                if wasOutputSuspended { m.resume() }
            }
            if let w = masterWriteSource {
                masterWriteSource = nil
                w.cancel()
                if writeSourceSuspended {
                    writeSourceSuspended = false
                    w.resume()
                }
            }
            if let s = stdoutReadSource {
                stdoutReadSource = nil
                s.cancel()
                if wasOutputSuspended { s.resume() }
            }
            if let s = stderrReadSource {
                stderrReadSource = nil
                s.cancel()
                if wasOutputSuspended { s.resume() }
            }
            cwdReadSource?.cancel(); cwdReadSource = nil
            processSource?.cancel(); processSource = nil
            return !childReaped
        }
        guard shouldReap else { return nil }
        return DroneProcessGroupReaper.Target(leaderPID: childPID, groupID: childPID) { [weak self] status in
            guard let self else { return }
            self.lock.withLock {
                if !self.childReaped {
                    self.rawStatus = status
                    self.childReaped = true
                }
            }
        }
    }

    private func releaseMasterSource() {
        let fdToClose: Int32? = lock.withLock {
            activeMasterSources -= 1
            guard activeMasterSources == 0, masterFD >= 0 else { return nil }
            let fd = masterFD
            masterFD = -1
            return fd
        }
        if let fdToClose { Darwin.close(fdToClose) }
    }

    private func attemptImmediateWriteLocked(_ data: Data) throws -> Int {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.count }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(masterFD, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    return offset
                } else {
                    throw DroneTerminalError.processFailed
                }
            }
            return offset
        }
    }

    private func handleMasterWritable() {
        lock.withLock {
            guard !closed, masterFD >= 0 else { return }
            while writeHead < writeQueue.count {
                let chunk = writeQueue[writeHead]
                let remaining = chunk.count - writeHeadOffset
                if remaining <= 0 {
                    writeHead += 1; writeHeadOffset = 0
                    continue
                }
                let n = chunk.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.write(masterFD, base.advanced(by: writeHeadOffset), remaining)
                }
                if n > 0 {
                    writeHeadOffset += n
                    queuedWriteBytes -= n
                    if writeHeadOffset >= chunk.count { writeHead += 1; writeHeadOffset = 0 }
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    return
                } else {
                    writeQueue.removeAll(keepingCapacity: false)
                    writeHead = 0; writeHeadOffset = 0; queuedWriteBytes = 0
                    break
                }
            }
            if writeHead >= writeQueue.count {
                writeQueue.removeAll(keepingCapacity: false)
                writeHead = 0; writeHeadOffset = 0
                if !writeSourceSuspended {
                    writeSourceSuspended = true
                    masterWriteSource?.suspend()
                }
            }
        }
    }

    private func reapLeaderNonBlocking() {
        guard lock.withLock({ !closed && !childReaped }) else { return }
        var status: Int32 = 0
        var rc: pid_t
        repeat {
            rc = Darwin.waitpid(childPID, &status, WNOHANG)
        } while rc < 0 && errno == EINTR
        lock.withLock {
            if rc == childPID {
                rawStatus = status
                childReaped = true
            } else if rc < 0 && errno == ECHILD {
                childReaped = true
            }
        }
    }

    /// Reaps `childPID` after `NOTE_EXIT` has already fired. On XNU, `NOTE_EXIT`
    /// can be delivered microseconds before `waitpid(WNOHANG)` sees `SZOMB`.
    private func reapLeaderAfterExit() {
        let deadline = ContinuousClock.now + .milliseconds(200)
        var spins = 0
        while true {
            var status: Int32 = 0
            var rc: pid_t
            repeat {
                rc = Darwin.waitpid(childPID, &status, WNOHANG)
            } while rc < 0 && errno == EINTR
            if rc == childPID {
                lock.withLock { rawStatus = status; childReaped = true }
                return
            }
            if rc < 0 && errno == ECHILD {
                lock.withLock { childReaped = true }
                return
            }
            if ContinuousClock.now >= deadline { return }
            spins += 1
            if spins < 16 { sched_yield() } else { usleep(1_000) }
        }
    }

    // MARK: - posix_spawn Helpers

    private static func spawnTTY(
        shell: String, script: String, slavePath: String,
        slaveFD: Int32, cwdWriteFD: Int32,
        workingDirectory: String, environment: [String: String]
    ) throws -> pid_t {
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { throw DroneTerminalError.processFailed }
        defer { posix_spawnattr_destroy(&attr) }

        var unblocked = sigset_t(); sigemptyset(&unblocked)
        var defaults = sigset_t(); sigfillset(&defaults); sigdelset(&defaults, SIGKILL); sigdelset(&defaults, SIGSTOP)
        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        guard posix_spawnattr_setsigmask(&attr, &unblocked) == 0,
              posix_spawnattr_setsigdefault(&attr, &defaults) == 0,
              posix_spawnattr_setflags(&attr, flags) == 0
        else { throw DroneTerminalError.processFailed }
        DroneProcessSpawnSecurity.applyTCCDisclaim(to: &attr)

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw DroneTerminalError.processFailed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard addDup2OrInherit(&actions, from: slaveFD, to: STDIN_FILENO) == 0,
              addDup2OrInherit(&actions, from: slaveFD, to: STDOUT_FILENO) == 0,
              addDup2OrInherit(&actions, from: slaveFD, to: STDERR_FILENO) == 0,
              addDup2OrInherit(&actions, from: cwdWriteFD, to: 8) == 0,
              posix_spawn_file_actions_addchdir(&actions, workingDirectory) == 0
        else { throw DroneTerminalError.processFailed }

        // Open `slavePath` via `/bin/sh` inside the new session (`POSIX_SPAWN_SETSID`)
        // so Darwin assigns it as the controlling terminal (`TIOCSCTTY`) — `/bin/zsh`
        // opens `<>` with `O_NOCTTY` and would never receive `SIGWINCH` on `TIOCSWINSZ`.
        let bootstrap = #"exec <>"$1" >&0 2>&0; shift; exec "$@""#
        return try spawn(
            executable: "/bin/sh",
            arguments: ["/bin/sh", "-c", bootstrap, "_", slavePath, shell, "-c", script],
            fileActions: &actions, attributes: &attr, environment: environment
        )
    }

    private static func spawnPipes(
        shell: String, script: String,
        stdoutWriteFD: Int32, stderrWriteFD: Int32, cwdWriteFD: Int32,
        workingDirectory: String, environment: [String: String]
    ) throws -> pid_t {
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { throw DroneTerminalError.processFailed }
        defer { posix_spawnattr_destroy(&attr) }

        var unblocked = sigset_t(); sigemptyset(&unblocked)
        var defaults = sigset_t(); sigfillset(&defaults); sigdelset(&defaults, SIGKILL); sigdelset(&defaults, SIGSTOP)
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
        guard posix_spawnattr_setpgroup(&attr, 0) == 0,
              posix_spawnattr_setsigmask(&attr, &unblocked) == 0,
              posix_spawnattr_setsigdefault(&attr, &defaults) == 0,
              posix_spawnattr_setflags(&attr, flags) == 0
        else { throw DroneTerminalError.processFailed }
        DroneProcessSpawnSecurity.applyTCCDisclaim(to: &attr)

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw DroneTerminalError.processFailed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              addDup2OrInherit(&actions, from: stdoutWriteFD, to: STDOUT_FILENO) == 0,
              addDup2OrInherit(&actions, from: stderrWriteFD, to: STDERR_FILENO) == 0,
              addDup2OrInherit(&actions, from: cwdWriteFD, to: 8) == 0,
              posix_spawn_file_actions_addchdir(&actions, workingDirectory) == 0
        else { throw DroneTerminalError.processFailed }

        return try spawn(executable: shell, arguments: [shell, "-c", script],
                         fileActions: &actions, attributes: &attr, environment: environment)
    }

    private static func addDup2OrInherit(_ actions: inout posix_spawn_file_actions_t?, from src: Int32, to dst: Int32) -> Int32 {
        src == dst
            ? posix_spawn_file_actions_addinherit_np(&actions, dst)
            : posix_spawn_file_actions_adddup2(&actions, src, dst)
    }

    private static func spawn(
        executable: String, arguments: [String],
        fileActions: inout posix_spawn_file_actions_t?, attributes: inout posix_spawnattr_t?,
        environment: [String: String]
    ) throws -> pid_t {
        let argvC = arguments.map { strdup($0) }
        let envC = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            for ptr in argvC { free(ptr) }
            for case let ptr? in envC {
                let len = strlen(ptr)
                if len > 0 { _ = memset_s(ptr, len, 0, len) }
                free(ptr)
            }
        }
        var argv = argvC + [nil]
        var envp = envC + [nil]
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable, &fileActions, &attributes, &argv, &envp) == 0, pid > 0 else {
            throw DroneTerminalError.processFailed
        }
        return pid
    }
}

#endif
