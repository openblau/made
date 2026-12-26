import Darwin
import Foundation

struct DroneProcessRunOutcome {
    var exitCode: Int32?
    var signal: Int32?
    var standardOutputTruncated: Bool
    var standardErrorTruncated: Bool
    var wasCancelled: Bool
    var deadlineExceeded: Bool
    var keventWakeupCount: Int = 0
    var resourceUsage: DroneProcessResourceUsage?
}

/// Guarded runtime lookup for macOS TCC responsibility disclaiming so spawned
/// build jobs, pipes, and agent harnesses are attributed independently of
/// `droned` without breaking linking if the symbol is absent.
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

/// Dedicated bounded OS thread pool for blocking process loops, file I/O, and
/// `tmux` control subprocesses, keeping them completely off both Swift's
/// cooperative pool and `DispatchQueue.global(qos: .utility)`.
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

/// Identifies a job's process group across a worker restart. The leader's
/// start time distinguishes the original group from a later reuse of its PID.
struct DroneProcessGroupRecord: Codable, Equatable, Sendable {
    var groupID: Int32
    var leaderStartSeconds: UInt64
    var leaderStartMicroseconds: UInt64

    static func capture(leader pid: pid_t) -> DroneProcessGroupRecord? {
        guard let entry = DroneProcessTable.entry(pid), entry.groupID == pid else { return nil }
        return DroneProcessGroupRecord(
            groupID: pid,
            leaderStartSeconds: entry.startSeconds,
            leaderStartMicroseconds: entry.startMicroseconds
        )
    }

    fileprivate func startedNoLaterThan(_ entry: DroneProcessTable.Entry) -> Bool {
        (leaderStartSeconds, leaderStartMicroseconds) <= (entry.startSeconds, entry.startMicroseconds)
    }

    fileprivate func isLeader(_ entry: DroneProcessTable.Entry) -> Bool {
        leaderStartSeconds == entry.startSeconds && leaderStartMicroseconds == entry.startMicroseconds
    }
}

/// Lists the members of a process group that are still running (zombies
/// excluded), or nil when the group cannot be listed. Injectable so proofs can
/// model a member that outlives SIGKILL: another user's setuid descendant, or
/// one blocked in uninterruptible I/O.
typealias DroneProcessGroupMembers = @Sendable (pid_t) -> [pid_t]?

enum DroneProcessTable {
    /// `SZOMB` in `<sys/proc.h>`: exited, waiting for its parent to reap it.
    private static let zombieStatus: UInt32 = 5

    struct Entry {
        var groupID: pid_t
        var userID: uid_t
        var status: UInt32
        var startSeconds: UInt64
        var startMicroseconds: UInt64

        var isZombie: Bool { status == DroneProcessTable.zombieStatus }
    }

    /// Reads a process through `sysctl(KERN_PROC_PID)`, which, unlike
    /// `proc_pidinfo(PROC_PIDTBSDINFO)`, also describes a zombie (that call
    /// fails with ESRCH once a process has exited, even before it is reaped).
    /// The start time is the same value `proc_pidinfo` reports, so records
    /// written by either read compare equal. Nil means no such process.
    static func entry(_ pid: pid_t) -> Entry? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard Darwin.sysctl(&name, u_int(name.count), &info, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.size,
              info.kp_proc.p_pid == pid
        else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec >= 0, start.tv_usec >= 0 else { return nil }
        return Entry(
            groupID: info.kp_eproc.e_pgid,
            userID: info.kp_eproc.e_ucred.cr_uid,
            status: UInt32(UInt8(bitPattern: info.kp_proc.p_stat)),
            startSeconds: UInt64(start.tv_sec),
            startMicroseconds: UInt64(start.tv_usec)
        )
    }

    /// Bounded: a group larger than `limit` is reported only partially. Nil
    /// means the kernel could not list the group, which never proves it empty.
    static func members(ofGroup groupID: pid_t, limit: Int = 4_096) -> [pid_t]? {
        guard groupID > 0, limit > 0 else { return nil }
        let initialCapacity = min(limit, 32)
        var pids = [pid_t](repeating: 0, count: initialCapacity)
        errno = 0
        var bytes = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(
                UInt32(PROC_PGRP_ONLY),
                UInt32(bitPattern: groupID),
                buffer.baseAddress,
                Int32(clamping: buffer.count)
            )
        }
        guard var count = listedCount(bytes: bytes, error: errno, limit: initialCapacity) else { return nil }
        if count == initialCapacity && initialCapacity < limit {
            pids = [pid_t](repeating: 0, count: limit)
            errno = 0
            bytes = pids.withUnsafeMutableBytes { buffer in
                proc_listpids(
                    UInt32(PROC_PGRP_ONLY),
                    UInt32(bitPattern: groupID),
                    buffer.baseAddress,
                    Int32(clamping: buffer.count)
                )
            }
            guard let fullCount = listedCount(bytes: bytes, error: errno, limit: limit) else { return nil }
            count = fullCount
        }
        return pids.prefix(count).filter { $0 > 0 }
    }

    /// Interprets a `proc_listpids` result. libproc maps a failed listing to
    /// 0 (not -1) and leaves errno set, so with errno cleared before the call
    /// only errno tells a failure apart from an empty group.
    static func listedCount(bytes: Int32, error: Int32, limit: Int) -> Int? {
        guard bytes >= 0, bytes > 0 || error == 0 else { return nil }
        return min(limit, Int(bytes) / MemoryLayout<pid_t>.stride)
    }

    /// Members that are still running; a zombie never runs again and is never
    /// counted. A listed PID that cannot be read but still exists (`kill(pid,
    /// 0)` succeeds or is denied) counts, so an unreadable process is never
    /// mistaken for an exited one.
    static func liveMembers(ofGroup groupID: pid_t) -> [pid_t]? {
        Self.members(ofGroup: groupID)?.filter { pid in
            if let member = Self.entry(pid) { return !member.isZombie && member.groupID == groupID }
            return Darwin.kill(pid, 0) == 0 || errno == EPERM
        }
    }

    /// Polls until no member of `groupID` is still running, or `timeout`
    /// passes. `unreapedLeader` is a child of this process that is still
    /// waiting to be reaped: it counts as gone once it has exited, because a
    /// zombie never runs again and its PID (the group ID) stays reserved until
    /// the caller reaps it. `resignal` runs on every poll that still finds a
    /// member running, so a child forked while an earlier SIGKILL was being
    /// delivered is signalled again. False means a member was still running,
    /// or the group could not be listed, when the wait gave up.
    static func waitForGroupExit(
        _ groupID: pid_t,
        unreapedLeader: pid_t? = nil,
        timeout: TimeInterval,
        liveMembers: DroneProcessGroupMembers = { DroneProcessTable.liveMembers(ofGroup: $0) },
        resignal: ((pid_t) -> Void)? = nil
    ) -> Bool {
        let bounded = timeout.isFinite ? max(0, min(timeout, 10)) : 0
        let deadline = ContinuousClock.now + .seconds(bounded)
        var sleepMicros: useconds_t = 200
        while true {
            if let members = liveMembers(groupID),
               members.allSatisfy({ $0 == unreapedLeader }),
               unreapedLeader.map(childHasExited) ?? true {
                return true
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            resignal?(groupID)
            let secondsMicros = UInt64(max(0, remaining.components.seconds)) * 1_000_000
            let fracMicros = UInt64(max(0, remaining.components.attoseconds)) / 1_000_000_000_000
            let remainingMicros = max(UInt64(1), secondsMicros + fracMicros)
            usleep(useconds_t(min(UInt64(sleepMicros), remainingMicros)))
            if sleepMicros < 10_000 {
                sleepMicros = min(10_000, sleepMicros * 2)
            }
        }
    }

    private static func childHasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        let result = Darwin.waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
        if result == 0 { return info.si_pid == pid }
        return errno == ECHILD
    }

    /// Kills a group that a crashed worker left behind, then waits a bounded
    /// time for it to disappear, signalling it again on every poll while it
    /// still matches the record. Returns true only when nothing of the
    /// recorded group can still be running; recovery treats false as an
    /// unverified group (#441) and never silently finalizes it.
    static func killOrphanedGroup(_ record: DroneProcessGroupRecord, timeout: TimeInterval = 1) -> Bool {
        let groupID = pid_t(record.groupID)
        guard groupID > 1, groupID != getpid(), groupID != getpgrp() else { return false }
        switch orphanedGroupState(record) {
        case .gone: return true
        case .unsafe: return false
        case .killable: break
        }
        guard Darwin.kill(-groupID, SIGKILL) == 0 else { return errno == ESRCH }
        return waitForGroupExit(groupID, timeout: timeout, resignal: { groupID in
            // The leader is not this process's child, so the group ID is only
            // known to be the recorded one while the group still matches.
            if case .killable = orphanedGroupState(record) { _ = Darwin.kill(-groupID, SIGKILL) }
        })
    }

    private enum OrphanedGroupState {
        /// Nothing of the recorded group is still running.
        case gone
        /// Every running member provably belongs to the recorded group.
        case killable
        /// A member that cannot be attributed to the record, or no listing.
        case unsafe
    }

    /// Classifies a recorded group without signalling it. A live or zombie
    /// leader with another start time means the recorded group is gone (a PID
    /// is never reused while its process group exists). With the leader
    /// already reaped, every running member must belong to this user and have
    /// started no earlier than the recorded leader. Zombies never block: they
    /// have exited and are only waiting for a parent to reap them.
    private static func orphanedGroupState(_ record: DroneProcessGroupRecord) -> OrphanedGroupState {
        let groupID = pid_t(record.groupID)
        if let leader = Self.entry(groupID) {
            return record.isLeader(leader) ? .killable : .gone
        }
        guard let survivors = Self.liveMembers(ofGroup: groupID) else { return .unsafe }
        var running = false
        for pid in survivors {
            guard let member = Self.entry(pid) else {
                // Exited since the listing, or unreadable: only the latter blocks.
                if Darwin.kill(pid, 0) == 0 || errno == EPERM { return .unsafe }
                continue
            }
            // Exited or left the group since the listing.
            if member.isZombie || member.groupID != groupID { continue }
            guard member.userID == getuid(), record.startedNoLaterThan(member) else { return .unsafe }
            running = true
        }
        return running ? .killable : .gone
    }
}

final class DroneProcessGroupControl: @unchecked Sendable {
    enum StopReason {
        case cancelled
        case deadline
        case aborted
    }

    private static let escalationQueue = DispatchQueue(
        label: "app.blau.drone.process-escalation",
        qos: .userInitiated
    )

    private let lock = NSLock()
    private var gracePeriod: TimeInterval
    private var initialSignal: Int32
    private var groupID: pid_t?
    private var stopReason: StopReason?
    private var wake: (() -> Void)?
    private var escalationTimer: (any DispatchSourceTimer)?
    private var finished = false
    private var survived = false
    private let exitTimeout: TimeInterval
    private let liveMembers: DroneProcessGroupMembers

    /// `exitTimeout` bounds how long `finish()` waits for the killed group to
    /// disappear before the job may be recorded finished.
    init(
        gracePeriod: TimeInterval,
        initialSignal: Int32 = SIGTERM,
        exitTimeout: TimeInterval = 2,
        liveMembers: @escaping DroneProcessGroupMembers = { DroneProcessTable.liveMembers(ofGroup: $0) }
    ) {
        self.gracePeriod = Self.clampGracePeriod(gracePeriod)
        self.initialSignal = Self.sanitizeSignal(initialSignal)
        self.exitTimeout = exitTimeout
        self.liveMembers = liveMembers
    }

    var cancellationGracePeriod: TimeInterval {
        lock.withLock { gracePeriod }
    }

    func configure(gracePeriod: TimeInterval? = nil, signal: Int32? = nil) {
        lock.withLock {
            if let gracePeriod { self.gracePeriod = Self.clampGracePeriod(gracePeriod) }
            if let signal { self.initialSignal = Self.sanitizeSignal(signal) }
        }
    }

    /// True once `finish()` gave up with a group member still running (for
    /// example another user's setuid descendant, which this user cannot
    /// kill). The job must then be recorded as leaving an unverified group.
    var processGroupSurvived: Bool {
        lock.lock()
        defer { lock.unlock() }
        return survived
    }

    var requestedStop: StopReason? {
        lock.lock()
        defer { lock.unlock() }
        return stopReason
    }

    func cancel(signal: Int32? = nil) {
        requestStop(.cancelled, signal: signal)
    }

    func setWakeHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        wake = handler
    }

    func register(groupID: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        self.groupID = groupID
        if stopReason != nil, !finished { terminateThenKillLocked(groupID, signal: initialSignal) }
    }

    func requestStop(_ reason: StopReason, signal: Int32? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        if stopReason == nil {
            stopReason = reason
            let effectiveSignal = Self.sanitizeSignal(signal ?? initialSignal)
            initialSignal = effectiveSignal
            if let groupID { terminateThenKillLocked(groupID, signal: effectiveSignal) }
            wake?()
        } else if let signal, let groupID {
            let effectiveSignal = Self.sanitizeSignal(signal)
            if effectiveSignal != initialSignal {
                initialSignal = effectiveSignal
                _ = Darwin.kill(-groupID, effectiveSignal)
            }
        }
    }

    /// Kills the group and waits, bounded by `exitTimeout`, until none of it
    /// is still running. Returns false (and latches `processGroupSurvived`)
    /// when a member outlived the wait.
    @discardableResult
    func finish() -> Bool {
        lock.lock()
        // The runner retains the unreaped group leader until after this
        // returns, so its PID (and therefore the group ID) cannot be recycled.
        // Kill the group on every exit path, not only after a stop request: a
        // leader that exits normally can leave descendants that redirected
        // their output, and nothing else would ever signal them (#441).
        let groupID = self.groupID
        if let groupID { _ = Darwin.kill(-groupID, SIGKILL) }
        escalationTimer?.cancel()
        escalationTimer = nil
        finished = true
        self.groupID = nil
        lock.unlock()
        guard let groupID else { return true }
        // SIGKILL is asynchronous: confirm the group is gone before the
        // caller records the job finished. Wait outside the lock so a
        // concurrent cancel never blocks behind it.
        // Re-send SIGKILL on every poll: a member forking at the moment of
        // the first signal can create a child that signal missed. The
        // unreaped leader reserves the group ID, so this never reaches
        // another group (#441).
        let gone = DroneProcessTable.waitForGroupExit(
            groupID,
            unreapedLeader: groupID,
            timeout: exitTimeout,
            liveMembers: liveMembers,
            resignal: { _ = Darwin.kill(-$0, SIGKILL) }
        )
        if !gone {
            lock.lock()
            survived = true
            lock.unlock()
        }
        return gone
    }

    private func terminateThenKillLocked(_ groupID: pid_t, signal: Int32) {
        _ = Darwin.kill(-groupID, signal)
        guard gracePeriod > 0 else {
            _ = Darwin.kill(-groupID, SIGKILL)
            return
        }
        escalationTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: Self.escalationQueue)
        timer.schedule(deadline: .now() + gracePeriod)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.escalationTimer = nil
            if !self.finished, self.groupID == groupID {
                _ = Darwin.kill(-groupID, SIGKILL)
            }
        }
        escalationTimer = timer
        timer.resume()
    }

    private static func sanitizeSignal(_ signal: Int32) -> Int32 {
        switch signal {
        case SIGINT, SIGTERM, SIGHUP: signal
        default: SIGTERM
        }
    }

    private static func clampGracePeriod(_ value: TimeInterval) -> TimeInterval {
        value.isFinite ? max(0, min(value, 30)) : 0.25
    }
}

enum DroneProcessRunner {
    static func run(
        operation: DroneProcessOperation,
        currentDirectory: URL,
        environment: [String: String],
        control: DroneProcessGroupControl,
        outputScrubber: DroneSecretScrubber? = nil,
        beforeLaunch: () throws -> Void = {},
        onLaunch: (DroneProcessGroupRecord) throws -> Void = { _ in },
        onOutput: @escaping (DroneJobStream, Data) throws -> Void,
        onTruncated: @escaping (DroneJobStream) throws -> Void
    ) throws -> DroneProcessRunOutcome {
        if control.requestedStop != nil {
            return DroneProcessRunOutcome(
                exitCode: nil,
                signal: nil,
                standardOutputTruncated: false,
                standardErrorTruncated: false,
                wasCancelled: control.requestedStop == .cancelled,
                deadlineExceeded: control.requestedStop == .deadline
            )
        }
        let stdoutPipe = try NonblockingPipe()
        defer { stdoutPipe.closeAll() }
        let stderrPipe = try NonblockingPipe()
        defer { stderrPipe.closeAll() }
        let stdinPipe = try operation.stdinData != nil ? NonblockingPipe(nonblockingWriter: true) : nil
        defer { stdinPipe?.closeAll() }
        let waker = try DroneProcessWaker()
        // Mark the job as launching before any process exists. The PID is
        // unknown until posix_spawn returns, so a worker that dies between the
        // spawn and `onLaunch` leaves only this marker: recovery then reports
        // the group as unverified instead of finalizing silently (#441). The
        // leader in that window is still suspended and has run nothing.
        try beforeLaunch()
        let pid = try spawn(
            operation: operation,
            currentDirectory: currentDirectory,
            environment: environment,
            stdin: stdinPipe?.readDescriptor,
            stdout: stdoutPipe.writeDescriptor,
            stderr: stderrPipe.writeDescriptor
        )
        stdinPipe?.closeReader()
        stdoutPipe.closeWriter()
        stderrPipe.closeWriter()
        control.register(groupID: pid)
        var cleanedUp = false
        defer {
            if !cleanedUp {
                control.finish()
                _ = reap(pid)
            }
        }
        // The leader starts suspended. Persist its group identity before it
        // runs a single instruction, so a worker crash at any later point
        // leaves a record that recovery can match and kill (#441). A failure
        // here kills the still-suspended group through the deferred finish.
        guard let group = DroneProcessGroupRecord.capture(leader: pid) else {
            throw POSIXError(.ESRCH)
        }
        try onLaunch(group)
        guard Darwin.kill(pid, SIGCONT) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ESRCH)
        }
        control.setWakeHandler { waker.signal() }
        defer { control.setWakeHandler {} }
        var stdinRemaining = operation.stdinData ?? Data()
        var stdinOffset = 0
        var stdinWriteActive = false
        if let stdinPipe {
            if stdinRemaining.isEmpty {
                stdinPipe.closeWriter()
            } else {
                stdinWriteActive = true
            }
        }
        waker.register(
            stdoutDescriptor: stdoutPipe.readDescriptor,
            stderrDescriptor: stderrPipe.readDescriptor,
            stdinWriteDescriptor: stdinWriteActive ? stdinPipe?.writeDescriptor : nil,
            childPID: pid
        )

        let activeScrubber = outputScrubber?.hasPatterns == true ? outputScrubber : nil
        let stdout = DroneProcessOutputCapture(
            stream: .standardOutput,
            limit: operation.standardOutputLimit,
            scrubber: activeScrubber?.makeStreamingScrubber(),
            onOutput: onOutput,
            onTruncated: onTruncated
        )
        let stderr = DroneProcessOutputCapture(
            stream: .standardError,
            limit: operation.standardErrorLimit,
            scrubber: activeScrubber?.makeStreamingScrubber(),
            onOutput: onOutput,
            onTruncated: onTruncated
        )
        let started = ContinuousClock.now
        let deadline = started + .milliseconds(operation.timeoutMilliseconds)
        var waitStatus: Int32?
        var handlerError: Error?
        var forcedStopDeadline: ContinuousClock.Instant?
        var stdoutRemovedFromWatch = false
        var stderrRemovedFromWatch = false

        while true {
            if waitStatus == nil {
                var info = siginfo_t()
                let result = Darwin.waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
                if result == 0, info.si_pid == pid {
                    waitStatus = info.si_code == CLD_EXITED ? info.si_status << 8 : info.si_status & 0x7F
                }
            }
            if ContinuousClock.now >= deadline { control.requestStop(.deadline) }
            if control.requestedStop != nil, forcedStopDeadline == nil {
                forcedStopDeadline = .now + .seconds(control.cancellationGracePeriod + 1.5)
            }
            if stdinWriteActive, let stdinPipe {
                if waitStatus != nil || control.requestedStop != nil {
                    waker.removeWriteDescriptor(stdinPipe.writeDescriptor)
                    stdinPipe.closeWriter()
                    stdinWriteActive = false
                    stdinRemaining = Data()
                } else if drainStdin(stdinPipe.writeDescriptor, data: stdinRemaining, offset: &stdinOffset) {
                    waker.removeWriteDescriptor(stdinPipe.writeDescriptor)
                    stdinPipe.closeWriter()
                    stdinWriteActive = false
                    stdinRemaining = Data()
                }
            }
            do {
                try stdout.drain(stdoutPipe.readDescriptor)
                try stderr.drain(stderrPipe.readDescriptor)
            } catch {
                handlerError = error
                control.requestStop(.aborted)
            }
            if stdout.reachedEOF && !stdoutRemovedFromWatch {
                waker.removeReadDescriptor(stdoutPipe.readDescriptor)
                stdoutRemovedFromWatch = true
            }
            if stderr.reachedEOF && !stderrRemovedFromWatch {
                waker.removeReadDescriptor(stderrPipe.readDescriptor)
                stderrRemovedFromWatch = true
            }
            let pipesClosed = stdout.reachedEOF && stderr.reachedEOF
            if waitStatus != nil && pipesClosed { break }
            if let forcedStopDeadline, ContinuousClock.now >= forcedStopDeadline { break }

            let nextDeadline = forcedStopDeadline ?? deadline
            let wait = ContinuousClock.now.duration(to: nextDeadline)
            if wait > .zero {
                waker.wait(timeout: wait)
            }
        }
        if handlerError == nil {
            do {
                try stdout.flush()
                try stderr.flush()
            } catch {
                handlerError = error
            }
        }
        if let handlerError { throw handlerError }
        // Kill any surviving descendants while the unreaped leader still reserves the PGID (#441),
        // then reap via wait4 to collect authoritative rusage without blocking on stuck zombies.
        control.finish()
        let reaped = reap(pid)
        cleanedUp = true
        let effectiveWaitStatus = waitStatus ?? reaped.status
        guard let effectiveWaitStatus else {
            return DroneProcessRunOutcome(
                exitCode: nil,
                signal: nil,
                standardOutputTruncated: stdout.truncated,
                standardErrorTruncated: stderr.truncated,
                wasCancelled: control.requestedStop == .cancelled,
                deadlineExceeded: control.requestedStop == .deadline,
                keventWakeupCount: waker.wakeupCount,
                resourceUsage: reaped.resourceUsage
            )
        }
        let termination = decodeWaitStatus(effectiveWaitStatus)
        return DroneProcessRunOutcome(
            exitCode: termination.exitCode,
            signal: termination.signal,
            standardOutputTruncated: stdout.truncated,
            standardErrorTruncated: stderr.truncated,
            wasCancelled: control.requestedStop == .cancelled,
            deadlineExceeded: control.requestedStop == .deadline,
            keventWakeupCount: waker.wakeupCount,
            resourceUsage: reaped.resourceUsage
        )
    }

    private static func drainStdin(_ descriptor: Int32, data: Data, offset: inout Int) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            while offset < data.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    return false
                } else {
                    return true
                }
            }
            return true
        }
    }

    @discardableResult
    private static func reap(_ pid: pid_t) -> (status: Int32?, resourceUsage: DroneProcessResourceUsage?) {
        var status: Int32 = 0
        var usage = rusage()
        var result: pid_t
        repeat {
            result = Darwin.wait4(pid, &status, WNOHANG, &usage)
        } while result < 0 && errno == EINTR
        if result == pid {
            return (status, makeResourceUsage(from: usage))
        }
        if result == 0 {
            // A forced-stop deadline must not block the caller indefinitely,
            // but the owned child still needs a waiter to prevent a zombie.
            DroneProcessWorkerPool.io.submit {
                var backgroundStatus: Int32 = 0
                while Darwin.waitpid(pid, &backgroundStatus, 0) < 0, errno == EINTR {}
            }
        }
        return (nil, nil)
    }

    private static func makeResourceUsage(from usage: rusage) -> DroneProcessResourceUsage {
        let userSec = UInt64(max(0, usage.ru_utime.tv_sec))
        let userUsec = UInt64(max(0, usage.ru_utime.tv_usec))
        let sysSec = UInt64(max(0, usage.ru_stime.tv_sec))
        let sysUsec = UInt64(max(0, usage.ru_stime.tv_usec))
        // On Darwin/macOS, `ru_maxrss` is reported directly in bytes.
        let peakRss = UInt64(max(0, usage.ru_maxrss))
        return DroneProcessResourceUsage(
            userCpuMicros: userSec.multipliedReportingOverflow(by: 1_000_000).partialValue + userUsec,
            sysCpuMicros: sysSec.multipliedReportingOverflow(by: 1_000_000).partialValue + sysUsec,
            peakRssBytes: peakRss
        )
    }

    private static func decodeWaitStatus(_ status: Int32) -> (exitCode: Int32?, signal: Int32?) {
        let signal = status & 0x7F
        if signal == 0 { return ((status >> 8) & 0xFF, nil) }
        return (nil, signal)
    }

    private static func spawn(
        operation: DroneProcessOperation,
        currentDirectory: URL,
        environment: [String: String],
        stdin: Int32?,
        stdout: Int32,
        stderr: Int32
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw POSIXError(.EIO)
        }
        defer { posix_spawnattr_destroy(&attributes) }
        // Start every job with no blocked signals and default dispositions:
        // a spawning Swift concurrency thread blocks SIGTERM, SIGHUP, SIGINT,
        // and more, and droned ignores SIGTERM/SIGINT. Both survive exec, so
        // without this a job would never see the group SIGTERM that cancels it.
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        guard posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawnattr_setsigmask(&attributes, &unblocked) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setflags(
                  &attributes,
                  Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                      | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
                      | POSIX_SPAWN_START_SUSPENDED)
              ) == 0
        else { throw POSIXError(.EIO) }
        DroneProcessSpawnSecurity.applyTCCDisclaim(to: &attributes)

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw POSIXError(.EIO)
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        var nullDescriptor: Int32 = -1
        defer { if nullDescriptor >= 0 { _ = Darwin.close(nullDescriptor) } }
        let effectiveStdin: Int32
        if let stdin {
            effectiveStdin = stdin
        } else {
            nullDescriptor = Darwin.open("/dev/null", O_RDWR | O_CLOEXEC)
            guard nullDescriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            effectiveStdin = nullDescriptor
        }
        guard posix_spawn_file_actions_adddup2(&fileActions, effectiveStdin, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, stdout, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, stderr, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addchdir(&fileActions, currentDirectory.path) == 0
        else { throw POSIXError(.EIO) }

        let values = [operation.executablePath] + operation.arguments
        let environmentValues = environment.map { "\($0.key)=\($0.value)" }
        let arguments = values.map { strdup($0) }
        let childEnvironment = environmentValues.map { strdup($0) }
        defer {
            for value in arguments { free(value) }
            for value in childEnvironment {
                if let value {
                    let length = strlen(value)
                    if length > 0 {
                        _ = memset_s(value, length, 0, length)
                    }
                    free(value)
                }
            }
        }
        var argumentPointers = arguments
        argumentPointers.append(nil)
        var environmentPointers = childEnvironment
        environmentPointers.append(nil)
        var pid = pid_t()
        let result = operation.executablePath.withCString { executable in
            posix_spawn(
                &pid,
                executable,
                &fileActions,
                &attributes,
                &argumentPointers,
                &environmentPointers
            )
        }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
        }
        return pid
    }
}

private final class NonblockingPipe {
    let readDescriptor: Int32
    let writeDescriptor: Int32
    private var closed = Set<Int32>()

    init(nonblockingWriter: Bool = false) throws {
        var descriptors: [Int32] = [-1, -1]
        guard Darwin.pipe(&descriptors) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        readDescriptor = descriptors[0]
        writeDescriptor = descriptors[1]
        guard fcntl(readDescriptor, F_SETFD, FD_CLOEXEC) >= 0,
              fcntl(writeDescriptor, F_SETFD, FD_CLOEXEC) >= 0
        else {
            let error = errno
            Darwin.close(readDescriptor)
            Darwin.close(writeDescriptor)
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
        // Only the worker-owned end is nonblocking. Child ends keep normal
        // pipe backpressure instead of failing with EAGAIN.
        let targetFD = nonblockingWriter ? writeDescriptor : readDescriptor
        let flags = fcntl(targetFD, F_GETFL)
        guard flags >= 0, fcntl(targetFD, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            let error = errno
            Darwin.close(readDescriptor)
            Darwin.close(writeDescriptor)
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
        if nonblockingWriter {
            _ = fcntl(writeDescriptor, F_SETNOSIGPIPE, 1)
        }
    }

    func closeReader() {
        guard !closed.contains(readDescriptor) else { return }
        Darwin.close(readDescriptor)
        closed.insert(readDescriptor)
    }

    func closeWriter() {
        guard !closed.contains(writeDescriptor) else { return }
        Darwin.close(writeDescriptor)
        closed.insert(writeDescriptor)
    }

    func closeAll() {
        for descriptor in [readDescriptor, writeDescriptor] where !closed.contains(descriptor) {
            Darwin.close(descriptor)
            closed.insert(descriptor)
        }
    }
}

private final class DroneProcessOutputCapture {
    let stream: DroneJobStream
    private let limit: Int
    private var scrubber: DroneStreamingSecretScrubber?
    private var flushedScrubber = false
    private let onOutput: (DroneJobStream, Data) throws -> Void
    private let onTruncated: (DroneJobStream) throws -> Void
    private var buffer = [UInt8](repeating: 0, count: 4_096)
    private var retainedBytes = 0
    private(set) var truncated = false
    private(set) var reachedEOF = false

    init(
        stream: DroneJobStream,
        limit: Int,
        scrubber: DroneStreamingSecretScrubber? = nil,
        onOutput: @escaping (DroneJobStream, Data) throws -> Void,
        onTruncated: @escaping (DroneJobStream) throws -> Void
    ) {
        self.stream = stream
        self.limit = limit
        self.scrubber = scrubber
        self.onOutput = onOutput
        self.onTruncated = onTruncated
    }

    func drain(_ descriptor: Int32) throws {
        guard !reachedEOF else { return }
        let maxChunk = Int(DroneLimits.maxOutputChunkBytes)
        var chunksDelivered = 0
        var coalescedLength = 0

        func flushCoalesced() throws {
            guard coalescedLength > 0 else { return }
            let count = coalescedLength
            coalescedLength = 0
            guard !truncated else { return }
            if scrubber != nil {
                let rawChunk = buffer.withUnsafeBytes { raw -> Data in
                    guard let base = raw.baseAddress else { return Data() }
                    return Data(bytes: base, count: count)
                }
                let scrubbed = scrubber?.scrub(rawChunk) ?? rawChunk
                if !scrubbed.isEmpty { try deliver(scrubbed) }
            } else {
                let remaining = max(0, limit - retainedBytes)
                let retainedCount = min(count, remaining)
                if retainedCount > 0 {
                    let chunk = buffer.withUnsafeBytes { raw -> Data in
                        guard let base = raw.baseAddress else { return Data() }
                        return Data(bytes: base, count: retainedCount)
                    }
                    try onOutput(stream, chunk)
                    retainedBytes += retainedCount
                }
                if count > remaining {
                    truncated = true
                    try onTruncated(stream)
                }
            }
        }

        while chunksDelivered < 4 {
            let capacity = buffer.count - coalescedLength
            if capacity == 0 {
                if buffer.count < maxChunk {
                    buffer.append(contentsOf: repeatElement(0, count: maxChunk - buffer.count))
                    continue
                }
                try flushCoalesced()
                chunksDelivered += 1
                continue
            }
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(descriptor, base.advanced(by: coalescedLength), capacity)
            }
            if bytesRead > 0 {
                if truncated {
                    coalescedLength = 0
                    chunksDelivered += 1
                } else {
                    coalescedLength += bytesRead
                    if coalescedLength == buffer.count && buffer.count < maxChunk {
                        buffer.append(contentsOf: repeatElement(0, count: maxChunk - buffer.count))
                    } else if coalescedLength >= maxChunk {
                        try flushCoalesced()
                        chunksDelivered += 1
                    }
                }
            } else if bytesRead == 0 {
                try flushCoalesced()
                reachedEOF = true
                try flush()
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                try flushCoalesced()
                return
            } else {
                try flushCoalesced()
                reachedEOF = true
                try flush()
                return
            }
        }
        try flushCoalesced()
    }

    func flush() throws {
        guard !flushedScrubber else { return }
        flushedScrubber = true
        guard !truncated, let tail = scrubber?.finish(), !tail.isEmpty else { return }
        try deliver(tail)
    }

    private func deliver(_ data: Data) throws {
        guard !truncated else { return }
        let remaining = max(0, limit - retainedBytes)
        let retainedCount = min(data.count, remaining)
        if retainedCount > 0 {
            let slice = retainedCount == data.count ? data : Data(data.prefix(retainedCount))
            try onOutput(stream, slice)
            retainedBytes += retainedCount
        }
        if data.count > remaining {
            truncated = true
            try onTruncated(stream)
        }
    }
}

private final class DroneProcessWaker {
    private let readDescriptor: Int32
    private let writeDescriptor: Int32
    private let kqueueDescriptor: Int32
    private var drainBuffer = [UInt8](repeating: 0, count: 64)
    private var eventsBuffer: [Darwin.kevent] = Array(repeating: .init(), count: 6)
    private(set) var wakeupCount = 0

    init() throws {
        var descriptors: [Int32] = [-1, -1]
        guard Darwin.pipe(&descriptors) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let kq = Darwin.kqueue()
        guard kq >= 0 else {
            let error = errno
            _ = Darwin.close(descriptors[0])
            _ = Darwin.close(descriptors[1])
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
        readDescriptor = descriptors[0]
        writeDescriptor = descriptors[1]
        kqueueDescriptor = kq
        _ = fcntl(kq, F_SETFD, FD_CLOEXEC)
        for descriptor in descriptors {
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        }
        var change: Darwin.kevent = .init(
            ident: UInt(readDescriptor),
            filter: Int16(EVFILT_READ),
            flags: UInt16(EV_ADD),
            fflags: 0,
            data: 0,
            udata: nil
        )
        _ = kevent(kqueueDescriptor, &change, 1, nil, 0, nil)
    }

    deinit {
        Darwin.close(kqueueDescriptor)
        Darwin.close(readDescriptor)
        Darwin.close(writeDescriptor)
    }

    func register(
        stdoutDescriptor: Int32,
        stderrDescriptor: Int32,
        stdinWriteDescriptor: Int32? = nil,
        childPID: pid_t
    ) {
        var changes: [Darwin.kevent] = [
            .init(
                ident: UInt(stdoutDescriptor),
                filter: Int16(EVFILT_READ),
                flags: UInt16(EV_ADD),
                fflags: 0,
                data: 0,
                udata: nil
            ),
            .init(
                ident: UInt(stderrDescriptor),
                filter: Int16(EVFILT_READ),
                flags: UInt16(EV_ADD),
                fflags: 0,
                data: 0,
                udata: nil
            ),
            .init(
                ident: UInt(childPID),
                filter: Int16(EVFILT_PROC),
                flags: UInt16(EV_ADD | EV_ONESHOT),
                fflags: UInt32(NOTE_EXIT),
                data: 0,
                udata: nil
            ),
        ]
        if let stdinWriteDescriptor {
            changes.append(.init(
                ident: UInt(stdinWriteDescriptor),
                filter: Int16(EVFILT_WRITE),
                flags: UInt16(EV_ADD),
                fflags: 0,
                data: 0,
                udata: nil
            ))
        }
        _ = kevent(kqueueDescriptor, &changes, Int32(changes.count), nil, 0, nil)
    }

    func removeReadDescriptor(_ descriptor: Int32) {
        var change: Darwin.kevent = .init(
            ident: UInt(descriptor),
            filter: Int16(EVFILT_READ),
            flags: UInt16(EV_DELETE),
            fflags: 0,
            data: 0,
            udata: nil
        )
        _ = kevent(kqueueDescriptor, &change, 1, nil, 0, nil)
    }

    func removeWriteDescriptor(_ descriptor: Int32) {
        var change: Darwin.kevent = .init(
            ident: UInt(descriptor),
            filter: Int16(EVFILT_WRITE),
            flags: UInt16(EV_DELETE),
            fflags: 0,
            data: 0,
            udata: nil
        )
        _ = kevent(kqueueDescriptor, &change, 1, nil, 0, nil)
    }

    func signal() {
        var token: UInt8 = 1
        _ = Darwin.write(writeDescriptor, &token, 1)
    }

    func wait(timeout: Duration) {
        var spec = timespecValue(timeout)
        _ = kevent(kqueueDescriptor, nil, 0, &eventsBuffer, Int32(eventsBuffer.count), &spec)
        wakeupCount += 1
        while Darwin.read(readDescriptor, &drainBuffer, drainBuffer.count) > 0 {}
    }

    private func timespecValue(_ duration: Duration) -> timespec {
        guard duration > .zero else { return timespec(tv_sec: 0, tv_nsec: 0) }
        let components = duration.components
        return timespec(
            tv_sec: min(Int(clamping: components.seconds), 86_400),
            tv_nsec: Int(components.attoseconds / 1_000_000_000)
        )
    }
}
