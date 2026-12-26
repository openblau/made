import Foundation
#if os(Linux)
import Dispatch
import Glibc
#else
import Darwin
#endif
#if canImport(DronePOSIX)
import DronePOSIX
#endif

/// Wire-compatible process resource usage (`DroneProcessResourceUsage`).
public struct DronePortableResourceUsage: Codable, Equatable, Sendable {
    public let userCpuMicros: UInt64
    public let sysCpuMicros: UInt64
    public let peakRssBytes: UInt64

    public init(userCpuMicros: UInt64, sysCpuMicros: UInt64, peakRssBytes: UInt64) {
        self.userCpuMicros = userCpuMicros
        self.sysCpuMicros = sysCpuMicros
        self.peakRssBytes = peakRssBytes
    }
}

/// Pure parsers and configuration resolution for per-job Linux `systemd --user`
/// cgroup v2 scopes (`MemoryMax` + `OOMPolicy=kill`) and `memory.peak`/`cpu.stat`
/// resource accounting. Compiles and tests on both macOS and Linux.
public enum DroneLinuxCgroupScope {
    public static let defaultMaxAgentMemoryBytes: Int64 = 4 * 1_024 * 1_024 * 1_024
    public static let maxAgentMemoryBytesCeiling: Int64 = 64 * 1_024 * 1_024 * 1_024

    private struct HarnessCapsFile: Decodable {
        struct ResourceCaps: Decodable {
            let maxAgentMemoryBytes: Int64?

            private enum CodingKeys: String, CodingKey {
                case maxAgentMemoryBytes = "max_agent_memory_bytes"
            }
        }

        let defaultCaps: ResourceCaps?
        let resourceCaps: ResourceCaps?
        let maxAgentMemoryBytes: Int64?

        private enum CodingKeys: String, CodingKey {
            case defaultCaps = "default_caps"
            case resourceCaps = "resource_caps"
            case maxAgentMemoryBytes = "max_agent_memory_bytes"
        }
    }

    public static func resolveMemoryLimitBytes(
        requestedBytes: Int64? = nil,
        configDirectory: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Int64 {
        var effective = defaultMaxAgentMemoryBytes
        if let configDirectory,
           let configured = configuredMemoryLimit(in: configDirectory) {
            effective = min(effective, configured)
        }
        if let rawEnv = environment["BLAU_DRONE_MAX_AGENT_MEMORY_BYTES"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawEnv.isEmpty {
            guard let parsed = Int64(rawEnv), (1 ... maxAgentMemoryBytesCeiling).contains(parsed) else {
                throw DroneWorkerError.invalidArguments
            }
            effective = parsed
        }
        if let requestedBytes {
            guard (1 ... maxAgentMemoryBytesCeiling).contains(requestedBytes), requestedBytes <= effective else {
                throw DroneWorkerError.invalidArguments
            }
            return requestedBytes
        }
        return effective
    }

    public static func configuredMemoryLimit(in configDirectory: URL) -> Int64? {
        let harnessesURL = configDirectory.appendingPathComponent("harnesses.json")
        guard let data = try? DroneFileSystem.readPrivateRegularFile(at: harnessesURL, maxBytes: 256 * 1_024, requirePrivateMode: false),
              let parsed = try? JSONDecoder().decode(HarnessCapsFile.self, from: data)
        else { return nil }
        let candidate = parsed.defaultCaps?.maxAgentMemoryBytes
            ?? parsed.resourceCaps?.maxAgentMemoryBytes
            ?? parsed.maxAgentMemoryBytes
        guard let candidate, (1 ... maxAgentMemoryBytesCeiling).contains(candidate) else { return nil }
        return candidate
    }

    /// Extracts the unified cgroup v2 relative path (`0::<relpath>`) from `/proc/self/cgroup`.
    public static func parseUnifiedCgroupPath(_ procCgroupText: String) -> String? {
        for line in procCgroupText.split(separator: "\n") where line.hasPrefix("0::/") {
            let relative = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
            return relative
        }
        return nil
    }

    public static func controllersContainMemory(_ controllersText: String) -> Bool {
        controllersText.split(whereSeparator: \.isWhitespace).contains("memory")
    }

    public static func parseMemoryPeak(_ text: String) -> UInt64? {
        UInt64(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func parseCPUStat(_ text: String) -> (userMicros: UInt64?, sysMicros: UInt64?) {
        var user: UInt64?
        var sys: UInt64?
        for line in text.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count == 2, let count = UInt64(parts[1]) else { continue }
            if parts[0] == "user_usec" { user = count }
            if parts[0] == "system_usec" { sys = count }
        }
        return (user, sys)
    }

    /// Checks whether per-job `systemd --user` cgroup v2 memory scopes are delegated
    /// and executable for the current user. Degrades cleanly to `false` inside
    /// unprivileged containers without cgroup delegation or a user systemd bus.
    public static func isDelegatedScopeAvailable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        uid: UInt32 = UInt32(getuid()),
        systemdRunPath: String = "/usr/bin/systemd-run",
        cgroupRoot: String = "/sys/fs/cgroup",
        procSelfCgroupPath: String = "/proc/self/cgroup"
    ) -> Bool {
        let runtime = environment["XDG_RUNTIME_DIR"] ?? "/run/user/\(uid)"
        guard FileManager.default.fileExists(atPath: runtime + "/systemd/private"),
              FileManager.default.isExecutableFile(atPath: systemdRunPath),
              let procCgroup = try? String(contentsOfFile: procSelfCgroupPath, encoding: .utf8),
              let relative = parseUnifiedCgroupPath(procCgroup)
        else { return false }

        // Check memory controller delegation on the user's own cgroup or its parent slice
        // (not just root `/sys/fs/cgroup/cgroup.controllers`, which may list memory even
        // when unprivileged containers or non-delegated user slices cannot use it).
        var current = relative
        while !current.isEmpty {
            let controllersFile = cgroupRoot + current + "/cgroup.controllers"
            if let text = try? String(contentsOfFile: controllersFile, encoding: .utf8) {
                return controllersContainMemory(text)
            }
            if current == "/" { break }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
        return false
    }

    public static func systemdRunArguments(
        unitID: String,
        memoryMaxBytes: Int64,
        command: [String]
    ) -> [String] {
        [
            "--user",
            "--scope",
            "--quiet",
            "--unit=blau-drone-job-\(unitID)",
            "--property=MemoryMax=\(memoryMaxBytes)",
            "--property=OOMPolicy=kill",
            "--",
        ] + command
    }

    public static func readScopeResourceUsage(
        unitID: String,
        fallback: DronePortableResourceUsage,
        cgroupRoot: String = "/sys/fs/cgroup",
        procSelfCgroupPath: String = "/proc/self/cgroup"
    ) -> DronePortableResourceUsage {
        guard let membership = try? String(contentsOfFile: procSelfCgroupPath, encoding: .utf8),
              let relative = parseUnifiedCgroupPath(membership),
              relative.hasSuffix("/blau-drone-job-\(unitID).scope")
        else { return fallback }
        let scopeDir = cgroupRoot + relative
        var peakBytes = fallback.peakRssBytes
        var userMicros = fallback.userCpuMicros
        var sysMicros = fallback.sysCpuMicros
        if let peakText = try? String(contentsOfFile: scopeDir + "/memory.peak", encoding: .utf8),
           let parsed = parseMemoryPeak(peakText) {
            peakBytes = parsed
        }
        if let cpuText = try? String(contentsOfFile: scopeDir + "/cpu.stat", encoding: .utf8) {
            let parsed = parseCPUStat(cpuText)
            if let u = parsed.userMicros { userMicros = u }
            if let s = parsed.sysMicros { sysMicros = s }
        }
        return DronePortableResourceUsage(
            userCpuMicros: userMicros,
            sysCpuMicros: sysMicros,
            peakRssBytes: peakBytes
        )
    }
}

#if canImport(DronePOSIX)

/// Linux `#441` PID-reuse-safe process identity table backed by
/// `/proc/<pid>/stat` (field 22 `starttime`) + UID verification + `pidfd_open`.
public enum DronePortableProcessTable {
    public struct Entry: Equatable, Sendable {
        public let pid: pid_t
        public let parent: pid_t
        public let group: pid_t
        public let session: pid_t
        public let uid: uid_t
        public let state: CChar
        public let startTicks: UInt64

        public init(
            pid: pid_t,
            parent: pid_t,
            group: pid_t,
            session: pid_t,
            uid: uid_t,
            state: CChar,
            startTicks: UInt64
        ) {
            self.pid = pid
            self.parent = parent
            self.group = group
            self.session = session
            self.uid = uid
            self.state = state
            self.startTicks = startTicks
        }

        public var isZombie: Bool { state == CChar(UInt8(ascii: "Z")) }
    }

    public static var pageSize: Int {
        Int(drone_page_size())
    }

    public static func entry(_ pid: pid_t) -> Entry? {
        var raw = drone_process_identity()
        guard drone_read_process_identity(pid, &raw) == 0 else { return nil }
        return Entry(
            pid: raw.pid,
            parent: raw.parent,
            group: raw.group,
            session: raw.session,
            uid: raw.uid,
            state: raw.state,
            startTicks: raw.start_ticks
        )
    }

    public static func liveMembers(ofGroup groupID: pid_t, limit: Int = 256) -> [pid_t]? {
        guard groupID > 1, limit > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: limit)
        let count = pids.withUnsafeMutableBufferPointer { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return Int(drone_list_group_members(groupID, base, buf.count))
        }
        guard count >= 0 else { return nil }
        return Array(pids.prefix(count))
    }

    public static func killOrphanedGroup(_ expected: Entry, timeoutMilliseconds: Int32 = 1_000) -> Bool {
        var raw = drone_process_identity(
            pid: expected.pid,
            parent: expected.parent,
            group: expected.group,
            session: expected.session,
            uid: expected.uid,
            state: expected.state,
            start_ticks: expected.startTicks
        )
        return drone_kill_orphaned_group(&raw, timeoutMilliseconds) == 0
    }
}

/// Cross-platform raw-PTY process host backed by `DronePOSIX` (`posix_openpt` +
/// `TIOCSWINSZ` + `IUTF8` + `setsid` + `TIOCSCTTY` + `close_range` + `pidfd_open`
/// + `epoll` on Linux; POSIX PTY on Darwin).
public final class DronePortablePTY: @unchecked Sendable {
    public let childPID: pid_t
    public let slavePath: String
    private let masterFD: Int32
    private let pidFD: Int32
    private let lock = NSLock()
    private var closed = false
    private var reaped = false
    private var exitStatus: Int32?

    public init(
        executable: String,
        arguments: [String] = [],
        workingDirectory: String? = nil,
        environment: [String: String],
        columns: UInt16 = 80,
        rows: UInt16 = 24
    ) throws {
        guard !executable.isEmpty, !executable.utf8.contains(0),
              FileManager.default.isExecutableFile(atPath: executable)
        else { throw DroneWorkerError.invalidArguments }

        var master: Int32 = -1
        var slave: Int32 = -1
        var nameBuf = [CChar](repeating: 0, count: 256)
        guard drone_pty_open(&master, &slave, columns, rows, &nameBuf, nameBuf.count) == 0 else {
            throw DroneWorkerError.operationFailed
        }
        defer { if slave >= 0 { _ = close(slave) } }

        let argvStrings = ([executable] + arguments).map { strdup($0) } + [nil]
        let envStrings = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for ptr in argvStrings where ptr != nil { free(ptr) }
            for ptr in envStrings {
                if let ptr {
                    DroneSecretZeroizer.zero(ptr, count: strlen(ptr))
                    free(ptr)
                }
            }
        }

        var pid: pid_t = -1
        var pfd: Int32 = -1
        let rc: Int32 = argvStrings.withUnsafeBufferPointer { argvBuf in
            envStrings.withUnsafeBufferPointer { envBuf in
                if let workingDirectory {
                    return workingDirectory.withCString { cwdPtr in
                        executable.withCString { exePtr in
                            drone_pty_spawn(slave, exePtr, argvBuf.baseAddress, envBuf.baseAddress, cwdPtr, &pid, &pfd)
                        }
                    }
                } else {
                    return executable.withCString { exePtr in
                        drone_pty_spawn(slave, exePtr, argvBuf.baseAddress, envBuf.baseAddress, nil, &pid, &pfd)
                    }
                }
            }
        }
        guard rc == 0, pid > 0 else {
            _ = close(master)
            if pfd >= 0 { _ = close(pfd) }
            throw DroneWorkerError.operationFailed
        }
        masterFD = master
        childPID = pid
        pidFD = pfd
        slavePath = String(decoding: nameBuf.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    deinit {
        closeAndReap()
    }

    public func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let fd = lock.withLock { closed ? Int32(-1) : masterFD }
        guard fd >= 0 else { throw DroneWorkerError.operationFailed }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = DarwinOrGlibc.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&pfd, 1, 250)
                } else {
                    throw DroneWorkerError.operationFailed
                }
            }
        }
    }

    public func readChunk(timeoutMilliseconds: Int32 = 500, maxBytes: Int = 65_536) -> Data? {
        let fd = lock.withLock { closed ? Int32(-1) : masterFD }
        guard fd >= 0 else { return nil }
        #if os(Linux)
        let epfd = drone_epoll_create()
        if epfd >= 0 {
            defer { _ = close(epfd) }
            if drone_epoll_add(epfd, fd, drone_epoll_readable_events()) == 0 {
                var ready = drone_epoll_ready(fd: -1, events: 0)
                let count = drone_epoll_wait(epfd, &ready, 1, timeoutMilliseconds)
                guard count > 0 else { return nil }
            }
        }
        #else
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, timeoutMilliseconds)
        guard ready > 0 else { return nil }
        #endif
        var buffer = [UInt8](repeating: 0, count: max(4096, min(maxBytes, 65_536)))
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return DarwinOrGlibc.read(fd, base, raw.count)
            }
            if n > 0 { return Data(buffer.prefix(n)) }
            if n < 0 && errno == EINTR { continue }
            return nil
        }
    }

    public func resize(columns: UInt16, rows: UInt16) throws {
        let fd = lock.withLock { closed ? Int32(-1) : masterFD }
        guard fd >= 0, drone_pty_resize(fd, columns, rows) == 0 else {
            throw DroneWorkerError.operationFailed
        }
    }

    public var foregroundProcessGroup: pid_t? {
        let fd = lock.withLock { closed ? Int32(-1) : masterFD }
        guard fd >= 0 else { return nil }
        let pgrp = drone_pty_foreground_pgrp(fd)
        return pgrp > 0 ? pgrp : nil
    }

    public func waitForExit(timeoutMilliseconds: Int32 = 5_000) -> Int32? {
        if let already = lock.withLock({ reaped ? exitStatus : nil }) { return already }
        #if os(Linux)
        if pidFD >= 0 {
            _ = drone_process_exited(pidFD, max(0, timeoutMilliseconds))
        }
        #else
        let deadline = ContinuousClock.now + .milliseconds(Int(max(0, timeoutMilliseconds)))
        while ContinuousClock.now < deadline {
            var status: Int32 = 0
            let waited = waitpid(childPID, &status, WNOHANG)
            if waited == childPID {
                let code = decodeExit(status)
                lock.withLock { reaped = true; exitStatus = code }
                return code
            }
            if waited < 0 && errno == ECHILD { return lock.withLock { exitStatus } }
            usleep(5_000)
        }
        #endif
        var status: Int32 = 0
        let waited = waitpid(childPID, &status, WNOHANG)
        if waited == childPID {
            let code = decodeExit(status)
            lock.withLock { reaped = true; exitStatus = code }
            return code
        }
        return nil
    }

    public func closeAndReap() {
        let needsClose = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard needsClose else { return }
        _ = kill(-childPID, SIGHUP)
        _ = kill(childPID, SIGHUP)
        _ = waitForExit(timeoutMilliseconds: 300)
        if !lock.withLock({ reaped }) {
            _ = kill(-childPID, SIGKILL)
            _ = kill(childPID, SIGKILL)
            var status: Int32 = 0
            while waitpid(childPID, &status, 0) < 0 && errno == EINTR {}
            lock.withLock {
                reaped = true
                exitStatus = decodeExit(status)
            }
        }
        _ = close(masterFD)
        if pidFD >= 0 { _ = close(pidFD) }
    }

    private func decodeExit(_ status: Int32) -> Int32 {
        let sig = status & 0x7F
        if sig == 0 { return (status >> 8) & 0xFF }
        return 128 + sig
    }
}

/// Cross-platform plain-pipe process host (stdin/stdout byte-protocol) using
/// `pipe2(O_CLOEXEC)` + `close_range` + `epoll` + `pidfd_open` on Linux.
public final class DronePortablePipeProcess: @unchecked Sendable {
    public let childPID: pid_t
    private let pidFD: Int32
    private let stdinFD: Int32
    private let stdoutFD: Int32
    private let lock = NSLock()
    private var stdinClosed = false
    private var closed = false
    private var reaped = false

    public init(command: String, workingDirectory: URL, environment: [String: String]) throws {
        guard !command.isEmpty, !command.utf8.contains(0) else { throw DroneWorkerError.invalidArguments }
        let envStrings = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for ptr in envStrings {
                if let ptr {
                    DroneSecretZeroizer.zero(ptr, count: strlen(ptr))
                    free(ptr)
                }
            }
        }
        var pid: pid_t = -1
        var pfd: Int32 = -1
        var inFD: Int32 = -1
        var outFD: Int32 = -1
        let rc: Int32 = envStrings.withUnsafeBufferPointer { envBuf in
            command.withCString { cmdPtr in
                workingDirectory.path.withCString { cwdPtr in
                    drone_pipe_spawn(cmdPtr, cwdPtr, envBuf.baseAddress, &pid, &pfd, &inFD, &outFD)
                }
            }
        }
        guard rc == 0, pid > 0, inFD >= 0, outFD >= 0 else {
            throw DroneWorkerError.operationFailed
        }
        childPID = pid
        pidFD = pfd
        stdinFD = inFD
        stdoutFD = outFD
    }

    deinit {
        closeAndReap()
    }

    public func writeInput(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let fd = lock.withLock { (closed || stdinClosed) ? Int32(-1) : stdinFD }
        guard fd >= 0 else { throw DroneWorkerError.operationFailed }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = DarwinOrGlibc.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&pfd, 1, 250)
                } else {
                    throw DroneWorkerError.operationFailed
                }
            }
        }
    }

    public func closeInput() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !stdinClosed else { return false }
            stdinClosed = true
            return true
        }
        if shouldClose { _ = close(stdinFD) }
    }

    public func readOutput(timeoutMilliseconds: Int32 = 500, maxBytes: Int = 65_536) -> (data: Data, eof: Bool) {
        let fd = lock.withLock { closed ? Int32(-1) : stdoutFD }
        guard fd >= 0 else { return (Data(), true) }
        #if os(Linux)
        let epfd = drone_epoll_create()
        if epfd >= 0 {
            defer { _ = close(epfd) }
            if drone_epoll_add(epfd, fd, drone_epoll_readable_events()) == 0 {
                var ready = drone_epoll_ready(fd: -1, events: 0)
                let count = drone_epoll_wait(epfd, &ready, 1, timeoutMilliseconds)
                guard count > 0 else { return (Data(), false) }
            }
        }
        #else
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&pfd, 1, timeoutMilliseconds)
        guard ready > 0 else { return (Data(), false) }
        #endif
        var buffer = [UInt8](repeating: 0, count: max(4096, min(maxBytes, 65_536)))
        while true {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return DarwinOrGlibc.read(fd, base, raw.count)
            }
            if n > 0 { return (Data(buffer.prefix(n)), false) }
            if n == 0 { return (Data(), true) }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return (Data(), false) }
            return (Data(), true)
        }
    }

    public func closeAndReap() {
        let needsClose = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            return true
        }
        guard needsClose else { return }
        closeInput()
        _ = kill(-childPID, SIGTERM)
        #if os(Linux)
        if pidFD >= 0 { _ = drone_process_exited(pidFD, 300) }
        #else
        usleep(100_000)
        #endif
        if !lock.withLock({ reaped }) {
            _ = kill(-childPID, SIGKILL)
            var status: Int32 = 0
            while waitpid(childPID, &status, 0) < 0 && errno == EINTR {}
            lock.withLock { reaped = true }
        }
        _ = close(stdoutFD)
        if pidFD >= 0 { _ = close(pidFD) }
    }
}

private enum DarwinOrGlibc {
    static func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ count: Int) -> Int {
        #if os(Linux)
        return Glibc.read(fd, buf, count)
        #else
        return Darwin.read(fd, buf, count)
        #endif
    }

    static func write(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int) -> Int {
        #if os(Linux)
        return Glibc.write(fd, buf, count)
        #else
        return Darwin.write(fd, buf, count)
        #endif
    }
}
#endif
