#if os(macOS)
import Darwin
import Foundation

/// Guarded runtime lookup for macOS TCC responsibility disclaiming so spawned
/// shells, build jobs, pipes, and agent harnesses are attributed independently
/// of `droned` without breaking linking if the symbol is absent.
enum DroneProcessSpawnSecurity {
    private typealias ResponsibilityDisclaimFn = @convention(c) (
        UnsafeMutablePointer<posix_spawnattr_t?>, Int32
    ) -> Int32

    private static let disclaimFunction: ResponsibilityDisclaimFn? = {
        // RTLD_DEFAULT on Darwin is `((void *) -2)`.
        guard let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2),
              let symbol = dlsym(rtldDefault, "responsibility_spawnattrs_setdisclaim")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsibilityDisclaimFn.self)
    }()

    static var isTCCDisclaimAvailable: Bool { disclaimFunction != nil }

    @discardableResult
    static func applyTCCDisclaim(to attributes: inout posix_spawnattr_t?) -> Bool {
        guard let disclaimFunction else { return false }
        return disclaimFunction(&attributes, 1) == 0
    }
}

/// Enumerates only listeners beneath a child retained by the worker. Birth stamps
/// and parent links must still match after reading the descriptors.
enum DronePortDiscovery {
    struct ProcessIdentity: Equatable, Sendable {
        let pid: pid_t
        let parent: pid_t
        let seconds: UInt64
        let microseconds: UInt64
    }

    struct Listener: Codable, Hashable, Sendable {
        let sessionID: UUID
        let port: UInt16
        let bindFamily: String
        let pid: pid_t
        let processName: String
    }

    static func identify(_ pid: pid_t) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let bytes = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, bytes) == bytes,
              info.pbi_pid == UInt32(pid), info.pbi_uid == getuid(), info.pbi_ruid == getuid() else { return nil }
        return .init(pid: pid, parent: pid_t(info.pbi_ppid), seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    static func contains(_ child: ProcessIdentity, beneath root: ProcessIdentity) -> Bool {
        var current = child
        var visited: [ProcessIdentity] = []
        for _ in 0..<256 {
            guard identify(current.pid) == current else { return false }
            visited.append(current)
            if current == root { return visited.allSatisfy { identify($0.pid) == $0 } }
            guard current.parent > 1, let parent = identify(current.parent), parent.pid != current.pid else { return false }
            current = parent
        }
        return false
    }

    static func listeners(root: ProcessIdentity, session: UUID) -> [Listener] {
        guard identify(root.pid) == root else { return [] }
        var tree = [root.pid: root]
        var queue = [root]
        var offset = 0
        var result = Set<Listener>()
        var descriptorBudget = 4096
        while offset < queue.count, descriptorBudget > 0, result.count < 64 {
            let process = queue[offset]
            offset += 1
            guard identify(process.pid) == process else { continue }
            let children = childIDs(process.pid, limit: 256 - queue.count)
            for child in children where tree[child] == nil {
                guard let identity = identify(child), identity.parent == process.pid else { continue }
                tree[child] = identity
                queue.append(identity)
            }
            let found = socketListeners(process.pid, session: session, budget: &descriptorBudget)
            var node = process
            var depth = 0
            while identify(node.pid) == node {
                if node == root { result.formUnion(found.prefix(64 - result.count)); break }
                guard let parent = tree[node.parent], depth < queue.count else { break }
                node = parent
                depth += 1
            }
        }
        return result.sorted { ($0.port, $0.pid, $0.bindFamily) < ($1.port, $1.pid, $1.bindFamily) }
    }

    private static func childIDs(_ pid: pid_t, limit: Int) -> [pid_t] {
        guard limit > 0 else { return [] }
        var buffer = [pid_t](repeating: 0, count: limit)
        let count = buffer.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
        return Array(buffer.prefix(max(0, min(limit, Int(count)))).filter { $0 > 0 })
    }

    private static func reachableOnLoopback(_ local: in_sockinfo, family: Int32) -> Bool {
        if family == AF_INET {
            let address = UInt32(bigEndian: local.insi_laddr.ina_46.i46a_addr4.s_addr)
            return address == 0 || address == 0x7f00_0001
        }
        return withUnsafeBytes(of: local.insi_laddr.ina_6) { octets in
            guard octets.count == 16 else { return false }
            let isAnyOrLoopback = octets.prefix(15).allSatisfy { $0 == 0 } && (octets[15] == 0 || octets[15] == 1)
            let isMappedLoopback = octets.prefix(10).allSatisfy { $0 == 0 }
                && octets[10] == 0xFF && octets[11] == 0xFF
                && octets[12] == 127 && octets[13] == 0 && octets[14] == 0 && octets[15] == 1
            return isAnyOrLoopback || isMappedLoopback
        }
    }

    private static func socketListeners(_ pid: pid_t, session: UUID, budget: inout Int) -> [Listener] {
        let capacity = min(512, budget)
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let bytes = descriptors.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard bytes > 0 else { return [] }
        let count = min(capacity, Int(bytes) / MemoryLayout<proc_fdinfo>.stride)
        budget -= count
        var name = [UInt8](repeating: 0, count: 64)
        _ = proc_name(pid, &name, UInt32(name.count))
        let label = String(decoding: name.prefix { $0 != 0 }, as: UTF8.self)
            .unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !$0.properties.isDefaultIgnorableCodePoint }
        return descriptors.prefix(count).compactMap { descriptor in
            guard descriptor.proc_fdtype == PROX_FDTYPE_SOCKET else { return nil }
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout.size(ofValue: socket))
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size else { return nil }
            let info = socket.psi
            guard info.soi_kind == SOCKINFO_TCP, info.soi_protocol == IPPROTO_TCP,
                  info.soi_family == AF_INET || info.soi_family == AF_INET6 else { return nil }
            let tcp = info.soi_proto.pri_tcp
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            guard tcp.tcpsi_state == TSI_S_LISTEN, port > 0, reachableOnLoopback(tcp.tcpsi_ini, family: info.soi_family) else { return nil }
            return Listener(sessionID: session, port: port, bindFamily: info.soi_family == AF_INET ? "ipv4" : "ipv6", pid: pid, processName: String(label))
        }
    }
}

/// Dedicated bounded OS thread pool for blocking process loops, file I/O,
/// process-group reaping, and opt-in `tmux` control subprocesses, keeping them
/// completely off both Swift's cooperative pool and `DispatchQueue.global(qos: .utility)`.
final class DroneProcessWorkerPool: @unchecked Sendable {
    static let jobs = DroneProcessWorkerPool(
        name: "app.blau.drone.job-worker",
        maxWorkers: DroneLimits.maxConcurrentJobs + 4
    )
    static let io = DroneProcessWorkerPool(
        name: "app.blau.drone.io-worker",
        maxWorkers: 12
    )

    private let name: String
    private let maxWorkers: Int
    private let idleTimeout: TimeInterval
    private let condition = NSCondition()
    private var queue: [@Sendable () -> Void] = []
    private var queueHead = 0
    private var activeWorkers = 0
    private var idleWorkers = 0
    private var nextWorkerID: UInt64 = 0

    init(name: String, maxWorkers: Int, idleTimeout: TimeInterval = 15) {
        self.name = name
        self.maxWorkers = max(1, maxWorkers)
        self.idleTimeout = max(0.5, idleTimeout)
    }

    func submit(_ work: @escaping @Sendable () -> Void) {
        condition.lock()
        queue.append(work)
        let shouldSpawn = idleWorkers == 0 && activeWorkers < maxWorkers
        if shouldSpawn {
            activeWorkers += 1
            nextWorkerID &+= 1
            let workerID = nextWorkerID
            condition.signal()
            condition.unlock()
            spawnWorker(id: workerID)
        } else {
            condition.signal()
            condition.unlock()
        }
    }

    func runAsync<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            submit {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func runAsync<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            submit {
                continuation.resume(returning: work())
            }
        }
    }

    private func spawnWorker(id: UInt64) {
        let thread = Thread { [self] in
            workerLoop()
        }
        thread.name = "\(name)-\(id)"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func workerLoop() {
        while true {
            condition.lock()
            while queueHead >= queue.count {
                idleWorkers += 1
                let signaled = condition.wait(until: Date().addingTimeInterval(idleTimeout))
                idleWorkers -= 1
                if !signaled, queueHead >= queue.count {
                    activeWorkers -= 1
                    condition.unlock()
                    return
                }
            }
            let task = queue[queueHead]
            queueHead += 1
            if queueHead == queue.count {
                queue.removeAll(keepingCapacity: true)
                queueHead = 0
            } else if queueHead >= 64 && queueHead * 2 >= queue.count {
                queue.removeFirst(queueHead)
                queueHead = 0
            }
            condition.unlock()
            autoreleasepool {
                task()
            }
        }
    }
}

/// Shared parallel process-group & POSIX-session reaper for terminal and agent PTY
/// teardown. Signals every process group in each PTY's session with `SIGHUP` in
/// parallel, waits one shared grace window, escalates any survivors (including
/// job-controlled background jobs and `SIGHUP`-ignoring / `nohup` grandchildren)
/// to `SIGKILL` in parallel, and reaps every leader `EINTR`-safely within a
/// bounded total deadline (<= 1.5s across all sessions).
enum DroneProcessGroupReaper {
    private static let zombieStatus: UInt8 = 5

    struct Target: Sendable {
        let leaderPID: pid_t
        let groupID: pid_t
        let markReaped: @Sendable (Int32) -> Void
    }

    static func liveSessionMembers(sessionID: pid_t, groupID: pid_t, limit: Int = 2_048) -> [(pid: pid_t, pgid: pid_t)] {
        guard sessionID > 1, groupID > 1 else { return [] }
        let selfPID = getpid()
        let selfPGRP = getpgrp()
        var discovered: [pid_t: pid_t] = [:]

        // 1. Direct process-group lookup.
        for pid in listPIDs(type: UInt32(PROC_PGRP_ONLY), typeinfo: UInt32(bitPattern: groupID), limit: limit) {
            if pid > 1 && pid != selfPID, let pgid = liveMemberPGID(pid: pid, expectedSession: nil, expectedGroup: groupID),
               pgid != selfPGRP {
                discovered[pid] = pgid
            }
        }

        // 2. Full POSIX-session scan for current UID (catches interactive-shell job-control
        //    children and `nohup` grandchildren whose PGID != sessionID).
        let uid = getuid()
        for pid in listPIDs(type: UInt32(PROC_UID_ONLY), typeinfo: uid, limit: limit) {
            guard pid > 1, pid != selfPID, discovered[pid] == nil else { continue }
            guard getsid(pid) == sessionID else { continue }
            if let pgid = liveMemberPGID(pid: pid, expectedSession: sessionID, expectedGroup: nil),
               pgid != selfPGRP {
                discovered[pid] = pgid
            }
        }
        return discovered.map { (pid: $0.key, pgid: $0.value) }
    }

    private static func listPIDs(type: UInt32, typeinfo: UInt32, limit: Int) -> [pid_t] {
        var capacity = min(limit, 64)
        var pids = [pid_t](repeating: 0, count: capacity)
        errno = 0
        var bytes = pids.withUnsafeMutableBytes { buf in
            proc_listpids(type, typeinfo, buf.baseAddress, Int32(clamping: buf.count))
        }
        guard bytes > 0 else { return [] }
        var count = min(capacity, Int(bytes) / MemoryLayout<pid_t>.stride)
        if count == capacity && capacity < limit {
            capacity = limit
            pids = [pid_t](repeating: 0, count: capacity)
            errno = 0
            bytes = pids.withUnsafeMutableBytes { buf in
                proc_listpids(type, typeinfo, buf.baseAddress, Int32(clamping: buf.count))
            }
            guard bytes > 0 else { return [] }
            count = min(capacity, Int(bytes) / MemoryLayout<pid_t>.stride)
        }
        return Array(pids.prefix(count).filter { $0 > 1 })
    }

    private static func liveMemberPGID(pid: pid_t, expectedSession: pid_t?, expectedGroup: pid_t?) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        if Darwin.sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0,
           size == MemoryLayout<kinfo_proc>.size,
           info.kp_proc.p_pid == pid {
            let status = UInt8(bitPattern: info.kp_proc.p_stat)
            guard status != zombieStatus else { return nil }
            let pgid = info.kp_eproc.e_pgid
            if let expectedGroup, pgid != expectedGroup { return nil }
            if let expectedSession, getsid(pid) != expectedSession { return nil }
            return pgid
        }
        return nil
    }

    /// Reaps all targets in parallel on the caller's thread (intended for `DroneProcessWorkerPool.io`).
    /// Keeps each leader unreaped (reserving its SID/PGID) until its entire POSIX
    /// session is empty, then reaps every leader cleanly within <= 1.2s total wall time.
    static func reapInParallel(
        _ targets: [Target],
        initialSignal: Int32 = SIGHUP,
        gracePeriod: TimeInterval = 0.5,
        killWaitTimeout: TimeInterval = 0.55
    ) {
        let valid = targets.filter { $0.leaderPID > 1 && $0.groupID > 1 }
        guard !valid.isEmpty else { return }

        var pending = valid.map { PendingGroup(target: $0) }

        // Phase 1: Send initial signal (SIGHUP) to every session's process groups in parallel.
        for item in pending {
            signalSession(item.target, signal: initialSignal)
        }

        // Phase 2: Shared grace wait while leaders & session jobs exit cleanly.
        let boundedGrace = gracePeriod.isFinite ? max(0, min(gracePeriod, 0.9)) : 0.5
        waitGroups(&pending, timeout: boundedGrace, resignalWith: nil)

        // Phase 3: Escalate every surviving session (including SIGHUP-ignoring / nohup grandchildren) to SIGKILL.
        var anyRemaining = false
        for item in pending where !item.isDone {
            anyRemaining = true
            signalSession(item.target, signal: SIGKILL)
        }
        if anyRemaining {
            let boundedKill = killWaitTimeout.isFinite ? max(0, min(killWaitTimeout, 0.7)) : 0.55
            waitGroups(&pending, timeout: boundedKill, resignalWith: SIGKILL)
        }

        // Final non-blocking reap of all leaders now that their sessions have been killed.
        for index in pending.indices where !pending[index].leaderReaped {
            reapLeaderNow(&pending[index])
        }
    }

    private struct PendingGroup {
        let target: Target
        var leaderExited = false
        var leaderReaped = false
        var sessionEmpty = false
        var isDone: Bool { leaderExited && sessionEmpty }
    }

    private static func signalSession(_ target: Target, signal: Int32) {
        let selfPID = getpid()
        let selfPGRP = getpgrp()
        let members = liveSessionMembers(sessionID: target.leaderPID, groupID: target.groupID)
        var signaledGroups = Set<pid_t>()
        if target.groupID > 1 && target.groupID != selfPGRP {
            signaledGroups.insert(target.groupID)
            _ = Darwin.kill(-target.groupID, signal)
        }
        for member in members {
            if member.pgid > 1 && member.pgid != selfPGRP && signaledGroups.insert(member.pgid).inserted {
                _ = Darwin.kill(-member.pgid, signal)
            }
            if member.pid > 1 && member.pid != selfPID {
                _ = Darwin.kill(member.pid, signal)
            }
        }
        if target.leaderPID > 1 && target.leaderPID != selfPID {
            _ = Darwin.kill(target.leaderPID, signal)
        }
    }

    private static func checkLeaderExitedWithoutReaping(_ item: inout PendingGroup) {
        guard !item.leaderExited else { return }
        var info = siginfo_t()
        let result = Darwin.waitid(P_PID, id_t(item.target.leaderPID), &info, WEXITED | WNOHANG | WNOWAIT)
        if result == 0 && info.si_pid == item.target.leaderPID {
            item.leaderExited = true
        } else if result < 0 && errno == ECHILD {
            item.leaderExited = true
            item.leaderReaped = true
        }
    }

    private static func reapLeaderNow(_ item: inout PendingGroup) {
        guard !item.leaderReaped else { return }
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = Darwin.waitpid(item.target.leaderPID, &status, WNOHANG)
        } while result < 0 && errno == EINTR
        if result == item.target.leaderPID {
            item.leaderExited = true
            item.leaderReaped = true
            item.target.markReaped(status)
        } else if result < 0 && errno == ECHILD {
            item.leaderExited = true
            item.leaderReaped = true
        }
    }

    private static func waitGroups(
        _ pending: inout [PendingGroup],
        timeout: TimeInterval,
        resignalWith signal: Int32?
    ) {
        let deadline = ContinuousClock.now + .seconds(timeout)
        var sleepMicros: useconds_t = 1_000
        while true {
            var remainingCount = 0
            for index in pending.indices where !pending[index].isDone {
                checkLeaderExitedWithoutReaping(&pending[index])
                let alive = liveSessionMembers(
                    sessionID: pending[index].target.leaderPID,
                    groupID: pending[index].target.groupID
                )
                if alive.isEmpty && pending[index].leaderExited {
                    pending[index].sessionEmpty = true
                    reapLeaderNow(&pending[index])
                } else {
                    remainingCount += 1
                    if let signal {
                        signalSession(pending[index].target, signal: signal)
                    }
                }
            }
            if remainingCount == 0 { return }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return }
            let secondsMicros = UInt64(max(0, remaining.components.seconds)) * 1_000_000
            let fracMicros = UInt64(max(0, remaining.components.attoseconds)) / 1_000_000_000_000
            let remainingMicros = max(UInt64(1), secondsMicros + fracMicros)
            usleep(useconds_t(min(UInt64(sleepMicros), remainingMicros)))
            if sleepMicros < 10_000 {
                sleepMicros = min(10_000, sleepMicros * 2)
            }
        }
    }
}
#endif
