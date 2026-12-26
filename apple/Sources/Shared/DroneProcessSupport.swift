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
        let leaderAlreadyReaped: Bool
        let markReaped: @Sendable (Int32) -> Void

        init(
            leaderPID: pid_t,
            groupID: pid_t,
            leaderAlreadyReaped: Bool = false,
            markReaped: @escaping @Sendable (Int32) -> Void
        ) {
            self.leaderPID = leaderPID
            self.groupID = groupID
            self.leaderAlreadyReaped = leaderAlreadyReaped
            self.markReaped = markReaped
        }
    }

    static func liveSessionMembers(sessionID: pid_t, groupID: pid_t, limit: Int = 8_192) -> [(pid: pid_t, pgid: pid_t)] {
        guard sessionID > 1, groupID > 1 else { return [] }
        let selfPID = getpid()
        let selfPGRP = getpgrp()
        var discovered: [pid_t: pid_t] = [:]

        // 1. Direct process-group lookup.
        for pid in listPIDs(type: UInt32(PROC_PGRP_ONLY), typeinfo: UInt32(bitPattern: groupID), limit: limit) {
            if pid > 1 && pid != selfPID,
               let pgid = liveMemberPGID(
                   pid: pid,
                   leaderPID: sessionID,
                   expectedSession: nil,
                   expectedGroup: groupID
               ),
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
            if let pgid = liveMemberPGID(
                pid: pid,
                leaderPID: sessionID,
                expectedSession: sessionID,
                expectedGroup: nil
            ),
               pgid != selfPGRP {
                discovered[pid] = pgid
            }
        }
        return discovered.map { (pid: $0.key, pgid: $0.value) }
    }

    private static func listPIDs(type: UInt32, typeinfo: UInt32, limit: Int) -> [pid_t] {
        let estimatedBytes = proc_listpids(type, typeinfo, nil, 0)
        guard estimatedBytes > 0 else { return [] }
        let estimatedCount = Int(estimatedBytes) / MemoryLayout<pid_t>.stride
        let capacity = min(limit, max(64, estimatedCount + 128))
        var pids = [pid_t](repeating: 0, count: capacity)
        errno = 0
        let bytes = pids.withUnsafeMutableBytes { buf in
            proc_listpids(type, typeinfo, buf.baseAddress, Int32(clamping: buf.count))
        }
        guard bytes > 0 else { return [] }
        let count = min(capacity, Int(bytes) / MemoryLayout<pid_t>.stride)
        return Array(pids.prefix(count).filter { $0 > 1 })
    }

    private static func liveMemberPGID(
        pid: pid_t,
        leaderPID: pid_t,
        expectedSession: pid_t?,
        expectedGroup: pid_t?
    ) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        if Darwin.sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0,
           size == MemoryLayout<kinfo_proc>.size,
           info.kp_proc.p_pid == pid {
            let status = UInt8(bitPattern: info.kp_proc.p_stat)
            // Only the session leader is intentionally held as an unreaped zombie
            // (via WNOWAIT) until its session drains; non-leader zombies are still
            // awaiting launchd reap (so kill(pid, 0) still returns 0) and should
            // remain visible until completely reaped.
            if pid == leaderPID, status == zombieStatus { return nil }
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

        var pending = valid.map {
            PendingGroup(
                target: $0,
                leaderExited: $0.leaderAlreadyReaped,
                leaderReaped: $0.leaderAlreadyReaped
            )
        }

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
        // When the session leader was already reaped before teardown, avoid signaling
        // leaderPID directly in case the kernel reused the PID; only signal verified
        // live session/group members returned by `liveSessionMembers`.
        if !target.leaderAlreadyReaped, target.leaderPID > 1 && target.leaderPID != selfPID {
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
