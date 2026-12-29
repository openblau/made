import CryptoKit
import Darwin
import Foundation

final class DroneJobStore: @unchecked Sendable {
    private static let sidecarSuffix = ".events.bin"
    private static let maxOpenSidecars = 64
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    fileprivate struct JobKey: Hashable {
        var controllerID: UUID
        var idempotencyKey: String
    }

    fileprivate struct ToolRequestKey: Hashable {
        var controllerID: UUID
        var requestID: UUID
    }

    fileprivate final class CreateReservation: @unchecked Sendable {
        private let condition = NSCondition()
        private var done = false

        func wait() {
            condition.lock()
            while !done { condition.wait() }
            condition.unlock()
        }

        func complete() {
            condition.lock()
            done = true
            condition.broadcast()
            condition.unlock()
        }
    }

    fileprivate final class LiveJob: @unchecked Sendable {
        /// Outer per-job lock serializing disk I/O for this job only.
        /// Lock hierarchy: `entry.ioLock` -> (`indexLock` | `ioMetaLock`).
        /// Never acquire `entry.ioLock` while holding `indexLock`.
        let ioLock = NSLock()
        let storageStem: String
        var job: DroneStoredJob
        var eventsHead = 0
        var outputBytes: Int
        var sidecarIndex: DroneJobSidecarIndex
        var sidecarFD: Int32 = -1
        var sidecarBytes = 0
        var hasSidecarFile = false
        var removed = false

        init(job: DroneStoredJob) {
            self.job = job
            self.storageStem = DroneJobStore.storageStem(for: job.idempotencyKey)
            self.outputBytes = DroneJobStore.computeOutputBytes(job.events)
            self.sidecarIndex = DroneJobSidecarIndex(job: job)
        }

        var liveEventCount: Int { job.events.count - eventsHead }
        var earliestRetainedSequence: UInt64 {
            eventsHead < job.events.count ? job.events[eventsHead].sequence : job.latestSequence + 1
        }
        var earliestAvailableSequence: UInt64 {
            let ram = earliestRetainedSequence
            return min(ram, sidecarIndex.earliestSidecarJobSequence ?? ram)
        }
        var snapshot: DroneJobSnapshot { job.snapshot(earliestRetainedSequence: earliestAvailableSequence) }

        func compactEventsIfNeeded(force: Bool = false) {
            guard eventsHead > 0 else { return }
            if force || (eventsHead >= 256 && eventsHead * 2 >= job.events.count) {
                job.events.removeFirst(eventsHead)
                eventsHead = 0
            }
        }

        func compactedJobCopy() -> DroneStoredJob {
            var copy = job
            if eventsHead > 0 { copy.events.removeFirst(eventsHead) }
            return copy
        }
    }

    private final class WaiterSlot: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Never>?
        var completed = false
    }

    fileprivate enum DecodedRecoveryRecord {
        case loaded(
            job: DroneStoredJob, hadReplayedEvents: Bool, needsFilenameMigration: Bool,
            jsonPath: String, sidecarPath: String?
        )
        case inconsistent(baseJob: DroneStoredJob, jsonPath: String, sidecarPath: String?)
        case corrupt(jsonPath: String, sidecarPath: String?)
    }

    private final class RecoveryDecodeSlots: @unchecked Sendable {
        private let buffer: UnsafeMutableBufferPointer<DecodedRecoveryRecord?>
        init(count: Int) { buffer = .allocate(capacity: count); buffer.initialize(repeating: nil) }
        deinit { buffer.deinitialize(); buffer.deallocate() }
        func set(_ value: DecodedRecoveryRecord, at index: Int) { buffer[index] = value }
        func collect() -> [DecodedRecoveryRecord] { buffer.compactMap { $0 } }
    }

    /// Inner leaf lock guarding in-memory indexes only. Never held across
    /// `JSONEncoder.encode`, `fsync`, disk unlink, `now()`, or waiter resumes.
    private let indexLock = NSLock()
    /// Inner leaf lock guarding directory cache, temp counter, open sidecar count,
    /// and I/O counters. Never held across syscalls.
    private let ioMetaLock = NSLock()
    private let stateURL: URL
    private var recoveryResumeHints: [DroneResumeJobScope: DroneJobResumeHint]
    private let controllersPath: String
    private let unverifiedGroupsPath: String
    private let editReceiptsRootPath: String
    private let limits: DroneJobEngineLimits
    private let now: @Sendable () -> TimeInterval
    private let reapOrphanedGroup: @Sendable (DroneProcessGroupRecord) -> Bool
    private var jobs: [DroneJobID: LiveJob] = [:]
    private var keys: [JobKey: DroneJobID] = [:]
    private var toolRequestIDs: [ToolRequestKey: DroneJobID] = [:]
    private var inFlightCreates: [JobKey: CreateReservation] = [:]
    private var controllerJobCounts: [UUID: Int] = [:]
    private var controllerTerminalJobs: [UUID: Set<DroneJobID>] = [:]
    private var controllerActiveJobs: [UUID: Set<DroneJobID>] = [:]
    private var activeJobCount = 0
    private var editReceipts: [JobKey: DroneEditReceipt] = [:]
    private var controllerEditReceiptKeys: [UUID: Set<JobKey>] = [:]
    private var ensuredDirectories: Set<String> = []
    private var tempFileCounter: UInt64 = 0
    private var openSidecarCount = 0
    private var canonicalWrites = 0
    private var sidecarOpens = 0
    private var sidecarBarrierFsyncs = 0
    private var quarantinedEntries = 0
    private var unverifiedGroups: [DroneJobID: DroneUnverifiedProcessGroup] = [:]
    private var waiters: [DroneJobID: [UUID: WaiterSlot]] = [:]
    private var retiredJobs: Set<DroneJobID> = []

    init(
        stateURL: URL,
        limits: DroneJobEngineLimits,
        resumeHints: [DroneResumeJobScope: DroneJobResumeHint] = [:],
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
        reapOrphanedGroup: @escaping @Sendable (DroneProcessGroupRecord) -> Bool = {
            DroneProcessTable.killOrphanedGroup($0)
        }
    ) throws {
        let standardized = stateURL.standardizedFileURL
        recoveryResumeHints = resumeHints
        self.stateURL = standardized
        self.controllersPath = standardized.appendingPathComponent("controllers", isDirectory: true).path
        self.unverifiedGroupsPath = standardized.appendingPathComponent("unverified-groups", isDirectory: true).path
        self.editReceiptsRootPath = standardized.appendingPathComponent("edit-receipts", isDirectory: true).path
        self.limits = limits
        self.now = now
        self.reapOrphanedGroup = reapOrphanedGroup
        try Self.ensurePrivateDirectoryPOSIX(atPath: standardized.path)
        ensuredDirectories.insert(standardized.path)
        try recover()
        recoveryResumeHints.removeAll()
    }

    deinit {
        for entry in indexLock.withLock({ Array(jobs.values) }) {
            entry.ioLock.withLock { closeSidecar(for: entry) }
        }
        let pending: [CheckedContinuation<Void, Never>] = indexLock.withLock {
            var list: [CheckedContinuation<Void, Never>] = []
            for slots in waiters.values {
                for slot in slots.values where !slot.completed {
                    slot.completed = true
                    if let continuation = slot.continuation { slot.continuation = nil; list.append(continuation) }
                }
            }
            waiters.removeAll()
            return list
        }
        resumeWaiters(pending)
    }

    static func storageStem(for idempotencyKey: String) -> String {
        let hash = SHA256.hash(data: Data(idempotencyKey.utf8))
        var utf8 = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in hash {
            utf8[index] = hexDigits[Int(byte >> 4)]
            utf8[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    static func encodeSidecarFrame(_ event: DroneJobEvent, version: UInt8 = DroneJobSidecarCodec.versionV2) -> Data {
        DroneJobSidecarCodec.encodeEvent(event, version: version)
    }

    static func crc32c(_ base: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        DroneJobSidecarCodec.crc32c(base, count: count)
    }

    static func replaySidecar(
        atPath path: String, onto baseJob: DroneStoredJob, limits: DroneJobEngineLimits
    ) -> (job: DroneStoredJob, replayedAny: Bool)? {
        guard let data = readBoundedRegularFile(atPath: path, maximumBytes: limits.maximumStoredRecordBytes) else {
            return nil
        }
        let result = DroneJobSidecarCodec.replay(data: data, onto: baseJob, limits: limits)
        return result.corrupt ? nil : (result.job, result.replayedAny)
    }

    var quarantinedEntryCount: Int { indexLock.withLock { quarantinedEntries } }
    var unverifiedProcessGroupCount: Int { indexLock.withLock { unverifiedGroups.count } }
    var jobCount: Int { indexLock.withLock { jobs.count } }
    var canonicalWriteCount: Int { ioMetaLock.withLock { canonicalWrites } }
    var sidecarOpenCount: Int { ioMetaLock.withLock { sidecarOpens } }
    var sidecarBarrierFsyncCount: Int { ioMetaLock.withLock { sidecarBarrierFsyncs } }

    func create(_ create: DroneJobCreate) throws -> (snapshot: DroneJobSnapshot, isNew: Bool) {
        let key = JobKey(controllerID: create.controllerID, idempotencyKey: create.idempotencyKey)
        let reservation: CreateReservation
        while true {
            let decision: CreateStep = indexLock.withLock {
                if let inFlight = inFlightCreates[key] { return .wait(inFlight) }
                if let existingID = keys[key], let existing = jobs[existingID] { return .existing(existing) }
                return .candidates(controllerTerminalJobs[create.controllerID]?.compactMap { jobs[$0] } ?? [])
            }
            switch decision {
            case .wait(let inFlight):
                inFlight.wait(); continue
            case .existing(let existing):
                let snapshot = indexLock.withLock { existing.snapshot }
                if snapshot.state.isTerminal, now() - snapshot.createdAt >= limits.idempotencyLifetime {
                    _ = try removeEntryFromDiskAndIndex(existing); continue
                }
                guard snapshot.request.isIdempotentlyEquivalent(to: create.request) else {
                    throw DroneJobError.idempotencyConflict
                }
                return (snapshot, false)
            case .candidates(let terminalEntries):
                if !terminalEntries.isEmpty {
                    let currentTime = now()
                    let expired = terminalEntries.filter { entry in
                        indexLock.withLock {
                            !entry.removed && entry.job.state.isTerminal
                                && currentTime - entry.job.createdAt >= limits.idempotencyLifetime
                        }
                    }
                    for entry in expired { _ = try removeEntryFromDiskAndIndex(entry) }
                }
            }

            let reserved: CreateReserveResult = indexLock.withLock {
                if let inFlight = inFlightCreates[key] { return .retry(inFlight) }
                if keys[key] != nil { return .retry(nil) }
                guard controllerJobCounts[create.controllerID, default: 0] < limits.maximumJobsPerController,
                      activeJobCount < limits.maximumConcurrentJobs
                else { return .limitExceeded }
                controllerJobCounts[create.controllerID, default: 0] += 1
                activeJobCount += 1
                let token = CreateReservation()
                inFlightCreates[key] = token
                return .reserved(token)
            }
            switch reserved {
            case .retry(let inFlight): inFlight?.wait(); continue
            case .limitExceeded: throw DroneJobError.resourceLimit
            case .reserved(let token): reservation = token
            }
            break
        }

        do {
            let timestamp = now()
            let job = DroneStoredJob(
                id: DroneJobID(), controllerID: create.controllerID, idempotencyKey: create.idempotencyKey,
                request: create.request, state: .accepted, createdAt: timestamp, updatedAt: timestamp,
                result: nil, failure: nil, latestSequence: 1, droppedEventCount: 0, cancellationRequested: false,
                events: [DroneJobEvent(sequence: 1, timestamp: timestamp, payload: .state(.accepted))]
            )
            try persistCanonical(job)
            let entry = LiveJob(job: job)
            let snap: DroneJobSnapshot = indexLock.withLock {
                inFlightCreates.removeValue(forKey: key)
                insertLiveJobLocked(entry, key: key, countsPreReserved: true)
                return entry.snapshot
            }
            reservation.complete()
            return (snap, true)
        } catch {
            indexLock.withLock {
                inFlightCreates.removeValue(forKey: key)
                activeJobCount -= 1
                decrementControllerJobCountLocked(create.controllerID)
            }
            reservation.complete()
            throw error
        }
    }

    func liveProcessGroup(id: DroneJobID, controllerID: UUID) throws -> DroneProcessGroupRecord? {
        try indexLock.withLock {
            let entry = try authorizedJobLocked(id: id, controllerID: controllerID)
            return entry.job.state.isTerminal ? nil : entry.job.processGroup
        }
    }

    func snapshot(id: DroneJobID, controllerID: UUID) throws -> DroneJobSnapshot {
        try indexLock.withLock { try authorizedJobLocked(id: id, controllerID: controllerID).snapshot }
    }

    func snapshot(controllerID: UUID, idempotencyKey: String) throws -> DroneJobSnapshot {
        try indexLock.withLock {
            let key = JobKey(controllerID: controllerID, idempotencyKey: idempotencyKey)
            guard let id = keys[key], let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            return entry.snapshot
        }
    }

    func snapshot(controllerID: UUID, toolRequestID: UUID) throws -> DroneJobSnapshot {
        try indexLock.withLock {
            let key = ToolRequestKey(controllerID: controllerID, requestID: toolRequestID)
            guard let id = toolRequestIDs[key], let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            return entry.snapshot
        }
    }

    func controllerID(for id: DroneJobID) throws -> UUID {
        try indexLock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            return entry.job.controllerID
        }
    }

    func operation(for id: DroneJobID) throws -> DroneJobOperation {
        try indexLock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            return entry.job.request.operation
        }
    }

    func isCancellationRequested(id: DroneJobID) -> Bool {
        indexLock.withLock { jobs[id]?.job.cancellationRequested ?? false }
    }

    func seekOutputCursor(
        id: DroneJobID,
        controllerID: UUID,
        outputSequence: UInt64,
        offsets: DroneToolStreamOffsets,
        outputLimit: Int,
        isDiff: Bool,
        allowTailResync: Bool
    ) throws -> DroneJobCursorSeekResult {
        try indexLock.withLock {
            let entry = try authorizedJobLocked(id: id, controllerID: controllerID)
            return try entry.sidecarIndex.seekOutputCursor(
                requestedSequence: outputSequence,
                requestedOffsets: offsets,
                outputLimit: outputLimit,
                isDiff: isDiff,
                latestJobSequence: entry.job.latestSequence,
                allowTailResync: allowTailResync
            )
        }
    }

    func events(
        id: DroneJobID, controllerID: UUID, afterSequence: UInt64, maximumEvents: Int = 256
    ) throws -> DroneJobEventPage {
        enum EventsFetch {
            case page(DroneJobEventPage)
            case spill(LiveJob)
        }
        let initial: EventsFetch = try indexLock.withLock {
            let entry = try authorizedJobLocked(id: id, controllerID: controllerID)
            guard maximumEvents > 0, maximumEvents <= 256, afterSequence <= entry.job.latestSequence else {
                throw DroneJobError.invalidRequest
            }
            if afterSequence < entry.job.latestSequence + 1, afterSequence + 1 < entry.earliestAvailableSequence {
                throw DroneJobError.outputGap
            }
            if afterSequence + 1 >= entry.earliestRetainedSequence {
                return .page(readRAMEventsLocked(from: entry, afterSequence: afterSequence, maximumEvents: maximumEvents))
            }
            return .spill(entry)
        }
        switch initial {
        case .page(let page): return page
        case .spill(let entry):
            return try readSpilledEventsHoldingIOLock(
                entry: entry, controllerID: controllerID, afterSequence: afterSequence, maximumEvents: maximumEvents
            )
        }
    }

    func waitForChange(id: DroneJobID, controllerID: UUID, afterSequence: UInt64) async {
        let slot = WaiterSlot()
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                indexLock.lock()
                let ready: Bool
                if slot.completed {
                    ready = true
                } else if let entry = jobs[id], entry.job.controllerID == controllerID {
                    ready = entry.job.state.isTerminal || entry.job.latestSequence > afterSequence
                } else {
                    ready = true
                }
                if ready {
                    slot.completed = true; indexLock.unlock(); continuation.resume()
                } else {
                    slot.continuation = continuation; waiters[id, default: [:]][token] = slot; indexLock.unlock()
                }
            }
        } onCancel: {
            indexLock.lock()
            let continuation: CheckedContinuation<Void, Never>?
            if !slot.completed {
                slot.completed = true; continuation = slot.continuation; slot.continuation = nil
                waiters[id]?.removeValue(forKey: token)
                if waiters[id]?.isEmpty == true { waiters.removeValue(forKey: id) }
            } else { continuation = nil }
            indexLock.unlock()
            continuation?.resume()
        }
    }

    func markRunning(id: DroneJobID) throws { _ = try beginExecution(id: id) }

    func beginExecution(id: DroneJobID) throws -> DroneJobSnapshot {
        let entry = try lookupJob(id: id)
        let result: (DroneJobSnapshot, [CheckedContinuation<Void, Never>]) = try entry.ioLock.withLock {
            guard let stateInfo = indexLock.withLock({ entry.removed ? nil : (entry.job.state, entry.snapshot) }) else {
                throw DroneJobError.jobNotFound
            }
            guard stateInfo.0 == .accepted else { return (stateInfo.1, []) }
            return try appendEventHoldingIOLock(.state(.running), newState: .running, timestamp: now(), to: entry)
        }
        resumeWaiters(result.1)
        return result.0
    }

    func markLaunching(id: DroneJobID) throws {
        let entry = try lookupJob(id: id)
        let toResume: [CheckedContinuation<Void, Never>] = try entry.ioLock.withLock {
            guard try indexLock.withLock({ guard !entry.removed else { throw DroneJobError.jobNotFound }; return entry.job.launching != true })
            else { return [] }
            let timestamp = now()
            let frame = DroneJobSidecarCodec.encodeBarrier(kind: DroneJobSidecarCodec.barrierKindLaunching, timestamp: timestamp)
            return try persistBarrierHoldingIOLock(frame: frame, timestamp: timestamp, to: entry) { $0.launching = true }
        }
        resumeWaiters(toResume)
    }

    func recordProcessGroup(id: DroneJobID, group: DroneProcessGroupRecord) throws {
        let entry = try lookupJob(id: id)
        let toResume: [CheckedContinuation<Void, Never>] = try entry.ioLock.withLock {
            guard try indexLock.withLock({ guard !entry.removed else { throw DroneJobError.jobNotFound }; return entry.job.processGroup != group })
            else { return [] }
            let timestamp = now()
            let frame = DroneJobSidecarCodec.encodeProcessGroupBarrier(group, timestamp: timestamp)
            return try persistBarrierHoldingIOLock(frame: frame, timestamp: timestamp, to: entry) { $0.processGroup = group }
        }
        resumeWaiters(toResume)
    }

    /// Coalesces `launching` + `processGroup` durability barriers into a single
    /// write + single `F_BARRIERFSYNC` when both transitions can be recorded together.
    func recordLaunchAndProcessGroup(id: DroneJobID, group: DroneProcessGroupRecord) throws {
        let entry = try lookupJob(id: id)
        let toResume: [CheckedContinuation<Void, Never>] = try entry.ioLock.withLock {
            let needs: (launching: Bool, group: Bool) = try indexLock.withLock {
                guard !entry.removed else { throw DroneJobError.jobNotFound }
                return (entry.job.launching != true, entry.job.processGroup != group)
            }
            guard needs.launching || needs.group else { return [] }
            let timestamp = now()
            var combined = Data()
            if needs.launching {
                combined.append(DroneJobSidecarCodec.encodeBarrier(kind: DroneJobSidecarCodec.barrierKindLaunching, timestamp: timestamp))
            }
            if needs.group { combined.append(DroneJobSidecarCodec.encodeProcessGroupBarrier(group, timestamp: timestamp)) }
            return try persistBarrierHoldingIOLock(frame: combined, timestamp: timestamp, to: entry) {
                if needs.launching { $0.launching = true }
                if needs.group { $0.processGroup = group }
            }
        }
        resumeWaiters(toResume)
    }

    func appendOutput(id: DroneJobID, stream: DroneJobStream, data: Data) throws {
        guard !data.isEmpty else { return }
        let entry = try lookupJob(id: id)
        let toResume: [CheckedContinuation<Void, Never>] = try entry.ioLock.withLock {
            guard try indexLock.withLock({
                guard !entry.removed else { throw DroneJobError.jobNotFound }
                return !entry.job.state.isTerminal
            }) else { return [] }
            return try appendEventHoldingIOLock(
                .output(DroneJobOutput(stream: stream, data: data)), newState: nil, timestamp: now(), to: entry
            ).1
        }
        resumeWaiters(toResume)
    }

    func appendTruncation(id: DroneJobID, stream: DroneJobStream) throws {
        let entry = try lookupJob(id: id)
        let toResume: [CheckedContinuation<Void, Never>] = try entry.ioLock.withLock {
            guard try indexLock.withLock({
                guard !entry.removed else { throw DroneJobError.jobNotFound }
                return !entry.job.state.isTerminal
            }) else { return [] }
            return try appendEventHoldingIOLock(.truncated(stream), newState: nil, timestamp: now(), to: entry).1
        }
        resumeWaiters(toResume)
    }

    func requestCancellation(id: DroneJobID, controllerID: UUID) throws -> DroneJobSnapshot {
        let entry = try indexLock.withLock { try authorizedJobLocked(id: id, controllerID: controllerID) }
        let result: (DroneJobSnapshot, [CheckedContinuation<Void, Never>]) = try entry.ioLock.withLock {
            let check: (Bool, Bool, DroneJobSnapshot) = try indexLock.withLock {
                guard !entry.removed else { throw DroneJobError.jobNotFound }
                return (entry.job.state.isTerminal, entry.job.cancellationRequested, entry.snapshot)
            }
            guard !check.0, !check.1 else { return (check.2, []) }
            let timestamp = now()
            let frame = DroneJobSidecarCodec.encodeBarrier(
                kind: DroneJobSidecarCodec.barrierKindCancellationRequested, timestamp: timestamp
            )
            let toResume = try persistBarrierHoldingIOLock(frame: frame, timestamp: timestamp, to: entry) {
                $0.cancellationRequested = true
            }
            return (indexLock.withLock { entry.snapshot }, toResume)
        }
        resumeWaiters(result.1)
        return result.0
    }

    func finish(
        id: DroneJobID, state: DroneJobState, result: DroneJobResult?, failure: DroneJobFailure?,
        processGroupSurvived: Bool = false, harvestArtifact: DroneHarvestArtifact? = nil
    ) throws {
        let entry = try lookupJob(id: id)
        let toResume: [CheckedContinuation<Void, Never>] = try entry.ioLock.withLock {
            if processGroupSurvived {
                let target: DroneStoredJob? = indexLock.withLock {
                    (!entry.removed && !entry.job.state.isTerminal) ? entry.job : nil
                }
                if let target { try recordUnverifiedGroupOutsideIndexLock(of: target) }
            }
            let timestamp = now()
            let prepared: (
                candidate: DroneStoredJob,
                terminalEvents: [DroneJobEvent],
                preserveSpilledSidecar: Bool,
                baseIndex: DroneJobSidecarIndex
            )? = try indexLock.withLock {
                guard !entry.removed else { throw DroneJobError.jobNotFound }
                guard !entry.job.state.isTerminal else { return nil }
                var candidate = entry.compactedJobCopy()
                var outputBytes = entry.outputBytes
                var addedEvents: [DroneJobEvent] = []
                if processGroupSurvived, candidate.processGroupUnverified != true {
                    candidate.processGroupUnverified = true
                    try Self.appendEvent(
                        .notice(.processGroupUnverified), timestamp: timestamp,
                        to: &candidate, outputBytes: &outputBytes, limits: limits
                    )
                    if let last = candidate.events.last { addedEvents.append(last) }
                }
                let finalState = candidate.cancellationRequested ? DroneJobState.cancelled : state
                candidate.state = finalState
                candidate.result = result
                candidate.failure = finalState == .failed ? failure : nil
                candidate.harvestArtifact = harvestArtifact
                try Self.appendEvent(
                    .state(finalState), timestamp: timestamp,
                    to: &candidate, outputBytes: &outputBytes, limits: limits
                )
                if let last = candidate.events.last { addedEvents.append(last) }
                candidate.updatedAt = timestamp
                let minCandidateSeq = candidate.events.first?.sequence ?? (candidate.latestSequence + 1)
                let preserveSpill = entry.hasSidecarFile && entry.sidecarIndex.hasFramesOlderThan(minCandidateSeq)
                return (candidate, addedEvents, preserveSpill, entry.sidecarIndex)
            }
            guard let prepared else { return [] }
            var candidate = prepared.candidate
            let terminalFrames = prepared.terminalEvents.map { DroneJobSidecarCodec.encodeEvent($0) }
            let terminalBytes = terminalFrames.reduce(0) { $0 + $1.count }
            if prepared.preserveSpilledSidecar,
               entry.sidecarBytes + terminalBytes <= limits.maximumStoredRecordBytes {
                var writtenLocations: [(UInt64, Int64, UInt32)] = []
                for (event, frame) in zip(prepared.terminalEvents, terminalFrames) {
                    let offset = Int64(entry.sidecarBytes)
                    try writeSidecarFrameHoldingIOLock(frame, fsync: false, for: entry)
                    writtenLocations.append((event.sequence, offset, UInt32(frame.count)))
                }
                closeSidecar(for: entry)
                prepared.baseIndex.applyCounters(to: &candidate)
                try persistCanonical(candidate)
                return indexLock.withLock {
                    for loc in writtenLocations {
                        entry.sidecarIndex.recordSidecarLocationOnly(
                            jobSequence: loc.0, fileOffset: loc.1, frameLength: loc.2
                        )
                    }
                    entry.job = candidate; entry.eventsHead = 0
                    entry.outputBytes = Self.computeOutputBytes(candidate.events)
                    markJobTerminalLocked(entry)
                    return drainWaitersLocked(for: id)
                }
            }
            var compactedIndex = prepared.baseIndex
            compactedIndex.compactToRetainedEvents(candidate.events)
            compactedIndex.applyCounters(to: &candidate)
            try compactAndPersistHoldingIOLock(candidate, entry: entry)
            return indexLock.withLock {
                entry.sidecarIndex = compactedIndex
                entry.job = candidate; entry.eventsHead = 0
                entry.outputBytes = Self.computeOutputBytes(candidate.events)
                markJobTerminalLocked(entry)
                return drainWaitersLocked(for: id)
            }
        }
        resumeWaiters(toResume)
    }

    @discardableResult
    func purgeExpired() throws -> Int {
        let current = now()
        let (candidates, expiredReceipts): ([LiveJob], [JobKey]) = indexLock.withLock {
            var jobList: [LiveJob] = []
            for terminalSet in controllerTerminalJobs.values {
                for id in terminalSet {
                    guard let entry = jobs[id] else { continue }
                    if current - entry.job.createdAt >= limits.idempotencyLifetime || retiredJobs.contains(id) {
                        jobList.append(entry)
                    }
                }
            }
            let receiptKeys = editReceipts.compactMap { key, receipt in
                current - receipt.createdAt >= limits.idempotencyLifetime ? key : nil
            }
            return (jobList, receiptKeys)
        }
        for key in expiredReceipts { removeEditReceiptFromDiskAndIndex(key) }
        return try removeEach(candidates)
    }

    @discardableResult
    func removeFinishedJobs(controllerID: UUID) throws -> Int {
        let (finished, receiptKeys): ([LiveJob], [JobKey]) = indexLock.withLock {
            if let activeIDs = controllerActiveJobs[controllerID] { retiredJobs.formUnion(activeIDs) }
            let finishedIDs = controllerTerminalJobs[controllerID] ?? []
            retiredJobs.formUnion(finishedIDs)
            return (finishedIDs.compactMap { jobs[$0] }, Array(controllerEditReceiptKeys[controllerID] ?? []))
        }
        for key in receiptKeys { removeEditReceiptFromDiskAndIndex(key) }
        return try removeEach(finished)
    }

    func editReceipt(controllerID: UUID, idempotencyKey: String, now currentTime: TimeInterval? = nil) -> DroneEditReceipt? {
        let key = JobKey(controllerID: controllerID, idempotencyKey: idempotencyKey)
        guard let receipt = indexLock.withLock({ editReceipts[key] }) else { return nil }
        if (currentTime ?? now()) - receipt.createdAt >= limits.idempotencyLifetime {
            removeEditReceiptFromDiskAndIndex(key)
            return nil
        }
        return receipt
    }

    func storeEditReceipt(_ receipt: DroneEditReceipt) throws {
        let key = JobKey(controllerID: receipt.controllerID, idempotencyKey: receipt.idempotencyKey)
        let evictKeys: [JobKey] = indexLock.withLock {
            let existing = controllerEditReceiptKeys[receipt.controllerID] ?? []
            guard existing.count >= limits.maximumJobsPerController, !existing.contains(key) else { return [] }
            let expired = existing.filter {
                guard let item = editReceipts[$0] else { return true }
                return receipt.createdAt - item.createdAt >= limits.idempotencyLifetime
            }
            if !expired.isEmpty { return Array(expired) }
            if let oldest = existing.min(by: {
                (editReceipts[$0]?.createdAt ?? .infinity) < (editReceipts[$1]?.createdAt ?? .infinity)
            }) { return [oldest] }
            return []
        }
        for oldKey in evictKeys { removeEditReceiptFromDiskAndIndex(oldKey) }
        let data = try Self.makeEncoder().encode(receipt)
        guard data.count <= DroneEditReceipt.maximumStoredBytes else { throw DroneJobError.resourceLimit }
        let dirPath = editReceiptsPath(for: receipt.controllerID)
        try writeAtomically(data, to: editReceiptPath(controllerID: receipt.controllerID, idempotencyKey: receipt.idempotencyKey), in: dirPath)
        indexLock.withLock {
            editReceipts[key] = receipt
            controllerEditReceiptKeys[receipt.controllerID, default: []].insert(key)
        }
    }
}

private extension DroneJobStore {
    enum CreateStep { case wait(CreateReservation), existing(LiveJob), candidates([LiveJob]) }
    enum CreateReserveResult { case reserved(CreateReservation), retry(CreateReservation?), limitExceeded }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func computeOutputBytes(_ events: [DroneJobEvent]) -> Int {
        events.reduce(0) { acc, event in
            if case .output(let output) = event.payload { return acc + output.data.count }
            return acc
        }
    }

    func lookupJob(id: DroneJobID) throws -> LiveJob {
        guard let entry = indexLock.withLock({ jobs[id] }) else { throw DroneJobError.jobNotFound }
        return entry
    }

    func authorizedJobLocked(id: DroneJobID, controllerID: UUID) throws -> LiveJob {
        guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
        guard entry.job.controllerID == controllerID else { throw DroneJobError.unauthorized }
        return entry
    }

    func appendEventHoldingIOLock(
        _ payload: DroneJobEventPayload, newState: DroneJobState?, timestamp: TimeInterval, to entry: LiveJob
    ) throws -> (DroneJobSnapshot, [CheckedContinuation<Void, Never>]) {
        let nextSequence: UInt64 = try indexLock.withLock {
            guard !entry.removed else { throw DroneJobError.jobNotFound }
            guard entry.job.latestSequence < DroneStoredJob.maximumCounter else { throw DroneJobError.resourceLimit }
            return entry.job.latestSequence + 1
        }
        let event = DroneJobEvent(sequence: nextSequence, timestamp: timestamp, payload: payload)
        let frame = DroneJobSidecarCodec.encodeEvent(event)
        if entry.sidecarBytes + frame.count > limits.maximumStoredRecordBytes {
            let (candidate, compactedIndex): (DroneStoredJob, DroneJobSidecarIndex) = try indexLock.withLock {
                var copy = entry.compactedJobCopy(); var outputBytes = entry.outputBytes
                if let newState { copy.state = newState }
                try Self.appendEvent(payload, timestamp: timestamp, to: &copy, outputBytes: &outputBytes, limits: limits)
                copy.updatedAt = timestamp
                var nextIndex = entry.sidecarIndex
                nextIndex.compactToRetainedEvents(copy.events)
                nextIndex.applyCounters(to: &copy)
                return (copy, nextIndex)
            }
            try compactAndPersistHoldingIOLock(candidate, entry: entry)
            return indexLock.withLock {
                entry.sidecarIndex = compactedIndex
                entry.job = candidate; entry.eventsHead = 0
                entry.outputBytes = Self.computeOutputBytes(candidate.events)
                return (entry.snapshot, drainWaitersLocked(for: entry.job.id))
            }
        }
        let frameOffset = Int64(entry.sidecarBytes)
        try writeSidecarFrameHoldingIOLock(frame, fsync: false, for: entry)
        return indexLock.withLock {
            if let newState { entry.job.state = newState }
            entry.job.latestSequence = nextSequence; entry.job.events.append(event)
            entry.sidecarIndex.recordSidecarAppend(event: event, fileOffset: frameOffset, frameLength: UInt32(frame.count))
            if case .output(let output) = payload { entry.outputBytes += output.data.count }
            trimHistoryLocked(of: entry); entry.job.updatedAt = timestamp
            return (entry.snapshot, drainWaitersLocked(for: entry.job.id))
        }
    }

    func persistBarrierHoldingIOLock(
        frame: Data, timestamp: TimeInterval, to entry: LiveJob, mutate: (inout DroneStoredJob) -> Void
    ) throws -> [CheckedContinuation<Void, Never>] {
        if entry.sidecarBytes + frame.count > limits.maximumStoredRecordBytes {
            let (candidate, compactedIndex): (DroneStoredJob, DroneJobSidecarIndex) = indexLock.withLock {
                var copy = entry.compactedJobCopy(); mutate(&copy); copy.updatedAt = timestamp
                var nextIndex = entry.sidecarIndex
                nextIndex.compactToRetainedEvents(copy.events)
                nextIndex.applyCounters(to: &copy)
                return (copy, nextIndex)
            }
            try compactAndPersistHoldingIOLock(candidate, entry: entry)
            return indexLock.withLock {
                entry.sidecarIndex = compactedIndex
                entry.job = candidate; entry.eventsHead = 0
                entry.outputBytes = Self.computeOutputBytes(candidate.events)
                return drainWaitersLocked(for: entry.job.id)
            }
        }
        try writeSidecarFrameHoldingIOLock(frame, fsync: true, for: entry)
        return indexLock.withLock {
            mutate(&entry.job); entry.job.updatedAt = timestamp
            return drainWaitersLocked(for: entry.job.id)
        }
    }

    func readRAMEventsLocked(from entry: LiveJob, afterSequence: UInt64, maximumEvents: Int) -> DroneJobEventPage {
        let job = entry.job
        var selected: [DroneJobEvent] = []
        let start = firstEventIndex(in: entry, afterSequence: afterSequence)
        let remaining = job.events.count - start
        if remaining > 0 { selected.reserveCapacity(min(maximumEvents, remaining)) }
        var outputBytes = 0; var index = start
        while index < job.events.count && selected.count < maximumEvents {
            let event = job.events[index]
            if case .output(let output) = event.payload {
                guard outputBytes + output.data.count <= DroneLimits.maxReconnectQueueBytes else { break }
                outputBytes += output.data.count
            }
            selected.append(event); index += 1
        }
        return DroneJobEventPage(events: selected, latestSequence: job.latestSequence, droppedEventCount: job.droppedEventCount)
    }

    func readSpilledEventsHoldingIOLock(
        entry: LiveJob, controllerID: UUID, afterSequence: UInt64, maximumEvents: Int
    ) throws -> DroneJobEventPage {
        try entry.ioLock.withLock {
            let plan: (
                ramPage: DroneJobEventPage?,
                locations: [DroneJobFrameLocation],
                path: String,
                ramEarliest: UInt64,
                latestSequence: UInt64,
                droppedEventCount: UInt64
            ) = try indexLock.withLock {
                guard !entry.removed else { throw DroneJobError.jobNotFound }
                guard entry.job.controllerID == controllerID else { throw DroneJobError.unauthorized }
                guard afterSequence <= entry.job.latestSequence else { throw DroneJobError.invalidRequest }
                if afterSequence < entry.job.latestSequence + 1, afterSequence + 1 < entry.earliestAvailableSequence {
                    throw DroneJobError.outputGap
                }
                if afterSequence + 1 >= entry.earliestRetainedSequence {
                    let page = readRAMEventsLocked(from: entry, afterSequence: afterSequence, maximumEvents: maximumEvents)
                    return (page, [], "", entry.earliestRetainedSequence, entry.job.latestSequence, entry.job.droppedEventCount)
                }
                let ramEarliest = entry.earliestRetainedSequence
                let locs = entry.sidecarIndex.sidecarLocations(
                    afterSequence: afterSequence, beforeSequence: ramEarliest, maximumEvents: maximumEvents
                )
                let path = sidecarPath(controllerID: entry.job.controllerID, stem: entry.storageStem)
                return (nil, locs, path, ramEarliest, entry.job.latestSequence, entry.job.droppedEventCount)
            }
            if let ramPage = plan.ramPage { return ramPage }
            var selected = try DroneJobSidecarIndex.readFramesFromSidecar(
                atPath: plan.path, locations: plan.locations,
                maxPayloadBytes: limits.maximumStoredRecordBytes,
                maxOutputBytes: DroneLimits.maxReconnectQueueBytes
            )
            let lastSeq = selected.last?.sequence ?? afterSequence
            if selected.count < maximumEvents && lastSeq + 1 >= plan.ramEarliest {
                let usedOutputBytes = selected.reduce(0) { acc, event in
                    if case .output(let out) = event.payload { return acc + out.data.count }
                    return acc
                }
                let ramTail: (events: [DroneJobEvent], latest: UInt64, dropped: UInt64) = indexLock.withLock {
                    guard !entry.removed else { return ([], plan.latestSequence, plan.droppedEventCount) }
                    let budget = DroneLimits.maxReconnectQueueBytes - usedOutputBytes
                    let start = firstEventIndex(in: entry, afterSequence: lastSeq)
                    var extra: [DroneJobEvent] = []
                    var extraBytes = 0
                    var idx = start
                    while idx < entry.job.events.count && (selected.count + extra.count) < maximumEvents {
                        let event = entry.job.events[idx]
                        if case .output(let out) = event.payload {
                            guard extraBytes + out.data.count <= budget else { break }
                            extraBytes += out.data.count
                        }
                        extra.append(event)
                        idx += 1
                    }
                    return (extra, entry.job.latestSequence, entry.job.droppedEventCount)
                }
                selected.append(contentsOf: ramTail.events)
                return DroneJobEventPage(
                    events: selected, latestSequence: ramTail.latest, droppedEventCount: ramTail.dropped
                )
            }
            return DroneJobEventPage(
                events: selected, latestSequence: plan.latestSequence, droppedEventCount: plan.droppedEventCount
            )
        }
    }

    func writeSidecarFrameHoldingIOLock(_ frame: Data, fsync: Bool, for entry: LiveJob) throws {
        let controllerID = indexLock.withLock { entry.job.controllerID }
        let (fd, transient) = try openSidecarHoldingIOLock(for: entry, controllerID: controllerID)
        defer { if transient { _ = Darwin.close(fd) } }
        try Self.writeAll(frame, to: fd)
        if fsync {
            try Self.syncDescriptor(fd, preferBarrier: true)
            ioMetaLock.withLock { sidecarBarrierFsyncs += 1 }
        }
        entry.sidecarBytes += frame.count
        entry.hasSidecarFile = true
    }

    func openSidecarHoldingIOLock(for entry: LiveJob, controllerID: UUID) throws -> (fd: Int32, transient: Bool) {
        if entry.sidecarFD >= 0 { return (entry.sidecarFD, false) }
        let dirPath = controllerJobsPath(for: controllerID)
        try ensurePrivateDirectory(at: dirPath)
        let path = sidecarPath(controllerID: controllerID, stem: entry.storageStem)
        var fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        if fd < 0, errno == ENOENT {
            ioMetaLock.withLock { _ = ensuredDirectories.remove(dirPath) }
            try ensurePrivateDirectory(at: dirPath)
            fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let cached: Bool = ioMetaLock.withLock {
            sidecarOpens += 1
            if openSidecarCount < Self.maxOpenSidecars { openSidecarCount += 1; return true }
            return false
        }
        entry.hasSidecarFile = true
        if cached { entry.sidecarFD = fd; return (fd, false) }
        return (fd, true)
    }

    func closeSidecar(for entry: LiveJob) {
        guard entry.sidecarFD >= 0 else { return }
        _ = Darwin.close(entry.sidecarFD)
        entry.sidecarFD = -1
        ioMetaLock.withLock { openSidecarCount = max(0, openSidecarCount - 1) }
    }

    func compactAndPersistHoldingIOLock(_ job: DroneStoredJob, entry: LiveJob) throws {
        try persistCanonical(job)
        closeSidecar(for: entry)
        if entry.hasSidecarFile {
            _ = Darwin.unlink(sidecarPath(controllerID: job.controllerID, stem: entry.storageStem))
            entry.hasSidecarFile = false; entry.sidecarBytes = 0
        }
    }

    static func appendEvent(
        _ payload: DroneJobEventPayload, timestamp: TimeInterval,
        to job: inout DroneStoredJob, outputBytes: inout Int, limits: DroneJobEngineLimits
    ) throws {
        guard job.latestSequence < DroneStoredJob.maximumCounter else { throw DroneJobError.resourceLimit }
        job.latestSequence += 1
        job.events.append(DroneJobEvent(sequence: job.latestSequence, timestamp: timestamp, payload: payload))
        if case .output(let output) = payload { outputBytes += output.data.count }
        var head = 0
        while (job.events.count - head) > 1,
              (job.events.count - head) > limits.maximumHistoryEvents
                || outputBytes > limits.maximumHistoryOutputBytes {
            let removed = job.events[head]; head += 1
            if case .output(let output) = removed.payload { outputBytes -= output.data.count }
            if job.droppedEventCount < DroneStoredJob.maximumCounter { job.droppedEventCount += 1 }
        }
        if head > 0 { job.events.removeFirst(head) }
    }

    func trimHistoryLocked(of entry: LiveJob) {
        while entry.liveEventCount > 1,
              entry.liveEventCount > limits.maximumHistoryEvents
                || entry.outputBytes > limits.maximumHistoryOutputBytes {
            let removed = entry.job.events[entry.eventsHead]; entry.eventsHead += 1
            if case .output(let output) = removed.payload { entry.outputBytes -= output.data.count }
            if entry.job.droppedEventCount < DroneStoredJob.maximumCounter { entry.job.droppedEventCount += 1 }
        }
        entry.compactEventsIfNeeded()
    }

    func firstEventIndex(in entry: LiveJob, afterSequence: UInt64) -> Int {
        let events = entry.job.events; let head = entry.eventsHead; let count = events.count
        guard head < count else { return count }
        if afterSequence == 0 || events[head].sequence > afterSequence { return head }
        if events[count - 1].sequence <= afterSequence { return count }
        let delta = afterSequence - events[head].sequence + 1
        if delta < UInt64(count - head) {
            let candidate = head + Int(delta)
            if events[candidate].sequence > afterSequence && events[candidate - 1].sequence <= afterSequence {
                return candidate
            }
        }
        var low = head; var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if events[mid].sequence <= afterSequence { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func insertLiveJobLocked(_ entry: LiveJob, key: JobKey, countsPreReserved: Bool = false) {
        let id = entry.job.id; let controllerID = entry.job.controllerID
        jobs[id] = entry; keys[key] = id
        if let requestID = entry.job.request.toolCorrelation?.requestID {
            toolRequestIDs[ToolRequestKey(controllerID: controllerID, requestID: requestID)] = id
        }
        if !countsPreReserved { controllerJobCounts[controllerID, default: 0] += 1 }
        if entry.job.state.isTerminal {
            controllerTerminalJobs[controllerID, default: []].insert(id)
        } else {
            if !countsPreReserved { activeJobCount += 1 }
            controllerActiveJobs[controllerID, default: []].insert(id)
        }
    }

    func decrementControllerJobCountLocked(_ controllerID: UUID) {
        if let count = controllerJobCounts[controllerID] {
            if count <= 1 { controllerJobCounts.removeValue(forKey: controllerID) } else {
                controllerJobCounts[controllerID] = count - 1
            }
        }
    }

    func markJobTerminalLocked(_ entry: LiveJob) {
        let id = entry.job.id; let controllerID = entry.job.controllerID
        if controllerActiveJobs[controllerID]?.remove(id) != nil {
            activeJobCount -= 1
            if controllerActiveJobs[controllerID]?.isEmpty == true { controllerActiveJobs.removeValue(forKey: controllerID) }
        }
        controllerTerminalJobs[controllerID, default: []].insert(id)
    }

    func removeEach(_ records: [LiveJob]) throws -> Int {
        var firstFailure: (any Error)?; var removedCount = 0
        for entry in records {
            do { if try removeEntryFromDiskAndIndex(entry) { removedCount += 1 } } catch {
                firstFailure = firstFailure ?? error
            }
        }
        if let firstFailure { throw firstFailure }
        return removedCount
    }

    @discardableResult
    func removeEntryFromDiskAndIndex(_ entry: LiveJob) throws -> Bool {
        let (didRemove, toResume): (Bool, [CheckedContinuation<Void, Never>]) = try entry.ioLock.withLock {
            let meta: (DroneJobID, UUID, JobKey, UUID?, Bool)? = indexLock.withLock {
                guard !entry.removed else { return nil }
                return (
                    entry.job.id, entry.job.controllerID,
                    JobKey(controllerID: entry.job.controllerID, idempotencyKey: entry.job.idempotencyKey),
                    entry.job.request.toolCorrelation?.requestID, entry.job.state.isTerminal
                )
            }
            guard let (id, controllerID, key, requestID, isTerminal) = meta else { return (false, []) }
            let path = filePath(controllerID: controllerID, stem: entry.storageStem)
            if Darwin.unlink(path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            closeSidecar(for: entry)
            if entry.hasSidecarFile {
                _ = Darwin.unlink(sidecarPath(controllerID: controllerID, stem: entry.storageStem))
                entry.hasSidecarFile = false; entry.sidecarBytes = 0
            }
            let waitersToResume: [CheckedContinuation<Void, Never>] = indexLock.withLock {
                entry.removed = true; jobs.removeValue(forKey: id)
                if keys[key] == id { keys.removeValue(forKey: key) }
                if let requestID {
                    let reqKey = ToolRequestKey(controllerID: controllerID, requestID: requestID)
                    if toolRequestIDs[reqKey] == id { toolRequestIDs.removeValue(forKey: reqKey) }
                }
                retiredJobs.remove(id); decrementControllerJobCountLocked(controllerID)
                if isTerminal {
                    controllerTerminalJobs[controllerID]?.remove(id)
                    if controllerTerminalJobs[controllerID]?.isEmpty == true { controllerTerminalJobs.removeValue(forKey: controllerID) }
                } else if controllerActiveJobs[controllerID]?.remove(id) != nil {
                    activeJobCount -= 1
                    if controllerActiveJobs[controllerID]?.isEmpty == true { controllerActiveJobs.removeValue(forKey: controllerID) }
                }
                return drainWaitersLocked(for: id)
            }
            return (true, waitersToResume)
        }
        resumeWaiters(toResume)
        return didRemove
    }

    func removeEditReceiptFromDiskAndIndex(_ key: JobKey) {
        _ = Darwin.unlink(editReceiptPath(controllerID: key.controllerID, idempotencyKey: key.idempotencyKey))
        indexLock.withLock {
            editReceipts.removeValue(forKey: key)
            controllerEditReceiptKeys[key.controllerID]?.remove(key)
            if controllerEditReceiptKeys[key.controllerID]?.isEmpty == true {
                controllerEditReceiptKeys.removeValue(forKey: key.controllerID)
            }
        }
    }

    func drainWaitersLocked(for id: DroneJobID) -> [CheckedContinuation<Void, Never>] {
        guard let slots = waiters.removeValue(forKey: id) else { return [] }
        var continuations: [CheckedContinuation<Void, Never>] = []
        continuations.reserveCapacity(slots.count)
        for slot in slots.values where !slot.completed {
            slot.completed = true
            if let continuation = slot.continuation { slot.continuation = nil; continuations.append(continuation) }
        }
        return continuations
    }

    func resumeWaiters(_ continuations: [CheckedContinuation<Void, Never>]) {
        for continuation in continuations { continuation.resume() }
    }

    func recordUnverifiedGroupOutsideIndexLock(of job: DroneStoredJob) throws {
        let timestamp = now()
        let entry: DroneUnverifiedProcessGroup? = indexLock.withLock {
            guard unverifiedGroups[job.id] == nil else { return nil }
            let record = DroneUnverifiedProcessGroup(
                jobID: job.id, processGroup: job.processGroup,
                launching: job.launching == true, recordedAt: timestamp
            )
            unverifiedGroups[job.id] = record
            return record
        }
        guard let entry else { return }
        try writeAtomically(
            try Self.makeEncoder().encode(entry), to: unverifiedGroupPath(for: job.id),
            in: unverifiedGroupsPath, preferBarrier: false
        )
    }

    func reapLeftoverGroup(_ group: DroneProcessGroupRecord?, launching: Bool) -> Bool {
        if let group { return reapOrphanedGroup(group) }
        return !launching
    }
}

// MARK: - Recovery & POSIX Storage Helpers

private extension DroneJobStore {
    func recover() throws {
        let carried = try loadUnverifiedGroups()
        try loadEditReceipts()
        try Self.ensurePrivateDirectoryPOSIX(atPath: controllersPath)
        ensuredDirectories.insert(controllersPath)
        guard let controllerNames = Self.listVisibleEntries(atPath: controllersPath) else {
            throw DroneJobError.storeCorrupted
        }
        var unremovableExpiredRecords = 0
        var loaded: [(DroneStoredJob, Bool, Bool, JobKey, String, String?)] = []
        var loadedIDs: Set<DroneJobID> = []
        var loadedKeys: Set<JobKey> = []

        for controllerName in controllerNames {
            let controllerPath = "\(controllersPath)/\(controllerName)"
            let jobsPath = "\(controllerPath)/jobs"
            guard let controllerID = UUID(uuidString: controllerName),
                  Self.isDirectory(atPath: controllerPath),
                  let jobEntries = Self.listVisibleEntries(atPath: jobsPath)
            else { try quarantine(path: controllerPath); continue }
            ensuredDirectories.insert(jobsPath)

            var jsonStems: [String: String] = [:]; var sidecarStems: [String: String] = [:]; var strayPaths: [String] = []
            for name in jobEntries {
                let entryPath = "\(jobsPath)/\(name)"
                if name.hasSuffix(Self.sidecarSuffix) {
                    sidecarStems[String(name.dropLast(Self.sidecarSuffix.count))] = entryPath
                } else if name.hasSuffix(".json") {
                    jsonStems[String(name.dropLast(5))] = entryPath
                } else { strayPaths.append(entryPath) }
            }
            for stray in strayPaths { try quarantine(path: stray) }
            for (stem, sidecarPath) in sidecarStems where jsonStems[stem] == nil { try quarantine(path: sidecarPath) }

            let orderedPairs: [(stem: String, jsonPath: String, sidecarPath: String?)] = jsonStems.keys.sorted()
                .compactMap { stem in jsonStems[stem].map { (stem, $0, sidecarStems[stem]) } }
            var controllerCount = 0
            for item in decodeRecords(orderedPairs, controllerID: controllerID) {
                switch item {
                case .corrupt(let jsonPath, let sidecarPath):
                    try quarantine(path: jsonPath, sidecarPath: sidecarPath)
                case .inconsistent(let baseJob, let jsonPath, let sidecarPath):
                    try reapOrRecordLeftoverGroup(of: baseJob)
                    try quarantine(path: jsonPath, sidecarPath: sidecarPath)
                case .loaded(let job, let hadReplayedEvents, let needsMigration, let jsonPath, let sidecarPath):
                    guard controllerCount < limits.maximumJobsPerController else {
                        try quarantine(path: jsonPath, sidecarPath: sidecarPath); continue
                    }
                    let key = JobKey(controllerID: job.controllerID, idempotencyKey: job.idempotencyKey)
                    guard !loadedIDs.contains(job.id), !loadedKeys.contains(key) else {
                        try quarantine(path: jsonPath, sidecarPath: sidecarPath); continue
                    }
                    try reapOrRecordLeftoverGroup(of: job)
                    if now() - job.createdAt >= limits.idempotencyLifetime {
                        if Darwin.unlink(jsonPath) == 0 {
                            if let sidecarPath { _ = Darwin.unlink(sidecarPath) }
                        } else {
                            do { try quarantine(path: jsonPath, sidecarPath: sidecarPath) } catch {
                                unremovableExpiredRecords += 1
                            }
                        }
                        continue
                    }
                    controllerCount += 1; loadedIDs.insert(job.id); loadedKeys.insert(key)
                    loaded.append((job, hadReplayedEvents, needsMigration, key, jsonPath, sidecarPath))
                }
            }
        }
        for id in carried {
            guard let entry = unverifiedGroups[id],
                  reapLeftoverGroup(entry.processGroup, launching: entry.launching)
            else { continue }
            try FileManager.default.removeItem(atPath: unverifiedGroupPath(for: id))
            unverifiedGroups.removeValue(forKey: id)
        }
        for (stored, hadReplayedEvents, needsMigration, key, jsonPath, sidecarPath) in loaded {
            let entry: LiveJob
            do {
                entry = try recovered(
                    stored, hadReplayedEvents: hadReplayedEvents,
                    needsFilenameMigration: needsMigration, jsonPath: jsonPath, sidecarPath: sidecarPath
                )
            } catch { try quarantine(path: jsonPath, sidecarPath: sidecarPath); continue }
            insertLiveJobLocked(entry, key: key)
        }
        quarantinedEntries = Self.entryCount(in: quarantineURL) + unremovableExpiredRecords
    }

    func decodeRecords(
        _ pairs: [(stem: String, jsonPath: String, sidecarPath: String?)], controllerID: UUID
    ) -> [DecodedRecoveryRecord] {
        guard !pairs.isEmpty else { return [] }
        let limits = self.limits
        if pairs.count < 32 {
            let decoder = JSONDecoder()
            return pairs.map {
                Self.decodeSingleRecord(
                    expectedStem: $0.stem, jsonPath: $0.jsonPath, sidecarPath: $0.sidecarPath,
                    controllerID: controllerID, limits: limits, decoder: decoder
                )
            }
        }
        let slots = RecoveryDecodeSlots(count: pairs.count)
        let pairCount = pairs.count
        let workerCount = min(4, max(2, pairCount / 32))
        let strideSize = (pairCount + workerCount - 1) / workerCount
        DispatchQueue.concurrentPerform(iterations: workerCount) { workerIndex in
            let start = workerIndex * strideSize; let end = min(start + strideSize, pairCount)
            guard start < end else { return }
            let decoder = JSONDecoder()
            for index in start ..< end {
                let pair = pairs[index]
                slots.set(Self.decodeSingleRecord(
                    expectedStem: pair.stem, jsonPath: pair.jsonPath, sidecarPath: pair.sidecarPath,
                    controllerID: controllerID, limits: limits, decoder: decoder
                ), at: index)
            }
        }
        return slots.collect()
    }

    static func decodeSingleRecord(
        expectedStem: String, jsonPath: String, sidecarPath: String?,
        controllerID: UUID, limits: DroneJobEngineLimits, decoder: JSONDecoder
    ) -> DecodedRecoveryRecord {
        guard let data = readBoundedRegularFile(atPath: jsonPath, maximumBytes: limits.maximumStoredRecordBytes),
              let baseJob = try? decoder.decode(DroneStoredJob.self, from: data),
              (baseJob.schemaVersion ?? 1) == DroneStoredJob.currentSchemaVersion,
              baseJob.controllerID == controllerID
        else { return .corrupt(jsonPath: jsonPath, sidecarPath: sidecarPath) }
        let hashedStem = storageStem(for: baseJob.idempotencyKey)
        guard expectedStem == hashedStem || expectedStem == baseJob.idempotencyKey else {
            return .corrupt(jsonPath: jsonPath, sidecarPath: sidecarPath)
        }
        let needsMigration = expectedStem != hashedStem
        guard baseJob.hasConsistentHistory else {
            return .inconsistent(baseJob: baseJob, jsonPath: jsonPath, sidecarPath: sidecarPath)
        }
        guard let sidecarPath else {
            return .loaded(
                job: baseJob, hadReplayedEvents: false, needsFilenameMigration: needsMigration,
                jsonPath: jsonPath, sidecarPath: nil
            )
        }
        guard let sidecarData = readBoundedRegularFile(atPath: sidecarPath, maximumBytes: limits.maximumStoredRecordBytes) else {
            return .inconsistent(baseJob: baseJob, jsonPath: jsonPath, sidecarPath: sidecarPath)
        }
        let replayed = DroneJobSidecarCodec.replay(data: sidecarData, onto: baseJob, limits: limits)
        guard !replayed.corrupt, replayed.job.hasConsistentHistory else {
            return .inconsistent(baseJob: replayed.job, jsonPath: jsonPath, sidecarPath: sidecarPath)
        }
        return .loaded(
            job: replayed.job, hadReplayedEvents: replayed.replayedAny,
            needsFilenameMigration: needsMigration, jsonPath: jsonPath, sidecarPath: sidecarPath
        )
    }

    func reapOrRecordLeftoverGroup(of job: DroneStoredJob) throws {
        let needsReap = !job.state.isTerminal || job.processGroupUnverified == true
        if needsReap, unverifiedGroups[job.id] == nil,
           !reapLeftoverGroup(job.processGroup, launching: job.launching == true) {
            try recordUnverifiedGroupOutsideIndexLock(of: job)
        }
    }

    func recovered(
        _ original: DroneStoredJob, hadReplayedEvents: Bool, needsFilenameMigration: Bool,
        jsonPath: String, sidecarPath: String?
    ) throws -> LiveJob {
        let entry = LiveJob(job: original)
        var modified = hadReplayedEvents || needsFilenameMigration
        let hint = original.request.toolCorrelation?.leaseJobID.flatMap { job in
            recoveryResumeHints[DroneResumeJobScope(controller: original.controllerID, workspace: original.request.workspaceID, job: job.rawValue)]
        }
        if entry.job.resumeHint != hint {
            entry.job.resumeHint = hint
            modified = true
        }
        if entry.job.schemaVersion != DroneStoredJob.currentSchemaVersion {
            entry.job.schemaVersion = DroneStoredJob.currentSchemaVersion; modified = true
        }
        let unverified = unverifiedGroups[entry.job.id] != nil
        if !entry.job.state.isTerminal {
            let timestamp = now(); var outputBytes = entry.outputBytes
            if unverified, entry.job.processGroupUnverified != true {
                entry.job.processGroupUnverified = true
                try Self.appendEvent(
                    .notice(.processGroupUnverified), timestamp: timestamp,
                    to: &entry.job, outputBytes: &outputBytes, limits: limits
                )
            }
            try Self.appendEvent(
                .notice(.recoveredAfterRestart), timestamp: timestamp,
                to: &entry.job, outputBytes: &outputBytes, limits: limits
            )
            entry.outputBytes = outputBytes
            entry.job.state = entry.job.cancellationRequested ? .cancelled : .failed
            if !entry.job.cancellationRequested {
                entry.job.failure = DroneJobFailure(
                    code: .workerRestarted, message: "The worker restarted before this job reached a final state."
                )
            }
            modified = true
        } else if unverified {
            if entry.job.processGroupUnverified != true {
                var outputBytes = entry.outputBytes; entry.job.processGroupUnverified = true
                try Self.appendEvent(
                    .notice(.processGroupUnverified), timestamp: now(),
                    to: &entry.job, outputBytes: &outputBytes, limits: limits
                )
                entry.outputBytes = outputBytes; modified = true
            }
        } else if entry.job.processGroupUnverified != nil {
            entry.job.processGroupUnverified = nil; modified = true
        }
        if modified {
            entry.compactEventsIfNeeded(force: true); entry.job.updatedAt = now()
            entry.sidecarIndex.compactToRetainedEvents(entry.job.events)
            entry.sidecarIndex.applyCounters(to: &entry.job)
            try persistCanonical(entry.job)
            if needsFilenameMigration, jsonPath != filePath(controllerID: entry.job.controllerID, stem: entry.storageStem) {
                _ = Darwin.unlink(jsonPath)
            }
            if let sidecarPath { _ = Darwin.unlink(sidecarPath) }
        } else if let sidecarPath {
            let minCanonicalSeq = entry.job.events.first?.sequence ?? (entry.job.latestSequence + 1)
            if let sidecarData = Self.readBoundedRegularFile(atPath: sidecarPath, maximumBytes: limits.maximumStoredRecordBytes),
               let scanned = DroneJobSidecarCodec.scanSidecarFrames(
                   data: sidecarData, maxPayloadBytes: limits.maximumStoredRecordBytes
               ),
               let firstSeq = scanned.first?.sequence, firstSeq < minCanonicalSeq {
                entry.sidecarIndex.attachRecoveredSidecar(
                    frames: scanned, canonicalEvents: entry.job.events, storedJob: entry.job
                )
                entry.hasSidecarFile = true
                entry.sidecarBytes = sidecarData.count
            } else {
                _ = Darwin.unlink(sidecarPath)
            }
        }
        return entry
    }

    func loadEditReceipts() throws {
        guard Self.isDirectory(atPath: editReceiptsRootPath),
              let controllerNames = Self.listVisibleEntries(atPath: editReceiptsRootPath) else { return }
        let decoder = JSONDecoder(); let currentTime = now()
        for controllerName in controllerNames {
            let dirPath = "\(editReceiptsRootPath)/\(controllerName)"
            guard let controllerID = UUID(uuidString: controllerName),
                  let entries = Self.listVisibleEntries(atPath: dirPath)
            else { try quarantine(path: dirPath); continue }
            ensuredDirectories.insert(dirPath)
            for name in entries {
                let path = "\(dirPath)/\(name)"
                guard name.hasSuffix(".json"),
                      let data = Self.readBoundedRegularFile(atPath: path, maximumBytes: DroneEditReceipt.maximumStoredBytes),
                      let receipt = try? decoder.decode(DroneEditReceipt.self, from: data),
                      receipt.schemaVersion == DroneEditReceipt.currentSchemaVersion,
                      receipt.controllerID == controllerID, receipt.createdAt.isFinite,
                      String(name.dropLast(5)) == Self.storageStem(for: receipt.idempotencyKey)
                else { try quarantine(path: path); continue }
                if currentTime - receipt.createdAt >= limits.idempotencyLifetime { _ = Darwin.unlink(path); continue }
                let key = JobKey(controllerID: receipt.controllerID, idempotencyKey: receipt.idempotencyKey)
                editReceipts[key] = receipt; controllerEditReceiptKeys[controllerID, default: []].insert(key)
            }
        }
    }

    func loadUnverifiedGroups() throws -> [DroneJobID] {
        try Self.ensurePrivateDirectoryPOSIX(atPath: unverifiedGroupsPath)
        ensuredDirectories.insert(unverifiedGroupsPath)
        guard let names = Self.listVisibleEntries(atPath: unverifiedGroupsPath) else { throw DroneJobError.storeCorrupted }
        let decoder = JSONDecoder()
        for name in names {
            let path = "\(unverifiedGroupsPath)/\(name)"
            guard name.hasSuffix(".json"),
                  let data = Self.readBoundedRegularFile(atPath: path, maximumBytes: DroneUnverifiedProcessGroup.maximumStoredBytes),
                  let entry = try? decoder.decode(DroneUnverifiedProcessGroup.self, from: data),
                  name == "\(entry.jobID.rawValue.uuidString).json", unverifiedGroups[entry.jobID] == nil
            else { try quarantine(path: path); continue }
            unverifiedGroups[entry.jobID] = entry
        }
        return Array(unverifiedGroups.keys)
    }

    var quarantineURL: URL { stateURL.appendingPathComponent("quarantine", isDirectory: true) }

    func quarantine(path: String, sidecarPath: String? = nil) throws {
        let url = URL(fileURLWithPath: path)
        let destination = quarantineURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try Self.createPrivateDirectory(at: destination)
            try FileManager.default.moveItem(at: url, to: destination.appendingPathComponent(url.lastPathComponent))
            if let sidecarPath {
                let sidecarURL = URL(fileURLWithPath: sidecarPath)
                try? FileManager.default.moveItem(
                    at: sidecarURL, to: destination.appendingPathComponent(sidecarURL.lastPathComponent)
                )
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw DroneJobError.storeCorrupted
        }
    }

    static func entryCount(in directory: URL) -> Int { listVisibleEntries(atPath: directory.path)?.count ?? 0 }

    func persistCanonical(_ job: DroneStoredJob) throws {
        let data = try Self.makeEncoder().encode(job)
        guard data.count <= limits.maximumStoredRecordBytes else { throw DroneJobError.resourceLimit }
        let dirPath = controllerJobsPath(for: job.controllerID)
        try writeAtomically(data, to: "\(dirPath)/\(Self.storageStem(for: job.idempotencyKey)).json", in: dirPath)
        ioMetaLock.withLock { canonicalWrites += 1 }
    }

    func writeAtomically(
        _ data: Data, to destinationPath: String, in directoryPath: String, preferBarrier: Bool = true
    ) throws {
        try ensurePrivateDirectory(at: directoryPath)
        let counter: UInt64 = ioMetaLock.withLock { tempFileCounter &+= 1; return tempFileCounter }
        let temporaryPath = "\(directoryPath)/.\(counter).tmp"
        var fd = Darwin.open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if fd < 0, errno == ENOENT {
            ioMetaLock.withLock { _ = ensuredDirectories.remove(directoryPath) }
            try ensurePrivateDirectory(at: directoryPath)
            fd = Darwin.open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            try Self.writeAll(data, to: fd)
            try Self.syncDescriptor(fd, preferBarrier: preferBarrier)
            _ = Darwin.close(fd); fd = -1
            guard Darwin.rename(temporaryPath, destinationPath) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            if fd >= 0 { _ = Darwin.close(fd) }; _ = Darwin.unlink(temporaryPath); throw error
        }
    }

    private static func syncDescriptor(_ fd: Int32, preferBarrier: Bool) throws {
        #if os(macOS)
        if preferBarrier {
            if Darwin.fcntl(fd, F_BARRIERFSYNC) == 0 { return }
            let err = errno
            guard err == ENOTSUP || err == EINVAL || err == ENOTTY || err == EOPNOTSUPP else { throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO) }
        }
        #endif
        guard Darwin.fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func ensurePrivateDirectory(at path: String) throws {
        if ioMetaLock.withLock({ ensuredDirectories.contains(path) }) { return }
        try Self.ensurePrivateDirectoryPOSIX(atPath: path)
        ioMetaLock.withLock { _ = ensuredDirectories.insert(path) }
    }

    func unverifiedGroupPath(for id: DroneJobID) -> String { "\(unverifiedGroupsPath)/\(id.rawValue.uuidString).json" }
    func controllerJobsPath(for controllerID: UUID) -> String { "\(controllersPath)/\(controllerID.uuidString)/jobs" }
    func filePath(controllerID: UUID, stem: String) -> String { "\(controllerJobsPath(for: controllerID))/\(stem).json" }
    func sidecarPath(controllerID: UUID, stem: String) -> String { "\(controllerJobsPath(for: controllerID))/\(stem)\(Self.sidecarSuffix)" }
    func editReceiptsPath(for controllerID: UUID) -> String { "\(editReceiptsRootPath)/\(controllerID.uuidString)" }
    func editReceiptPath(controllerID: UUID, idempotencyKey: String) -> String { "\(editReceiptsPath(for: controllerID))/\(Self.storageStem(for: idempotencyKey)).json" }
    static func ensurePrivateDirectoryPOSIX(atPath path: String) throws { try DroneJobStorePOSIX.ensurePrivateDirectory(atPath: path) }
    static func createPrivateDirectory(at url: URL) throws { try DroneJobStorePOSIX.createPrivateDirectory(at: url) }
    static func writeAll(_ data: Data, to descriptor: Int32) throws { try DroneJobStorePOSIX.writeAll(data, to: descriptor) }
    static func isDirectory(atPath path: String) -> Bool { DroneJobStorePOSIX.isDirectory(atPath: path) }
    static func listVisibleEntries(atPath path: String) -> [String]? { DroneJobStorePOSIX.listVisibleEntries(atPath: path) }
    static func readBoundedRegularFile(atPath path: String, maximumBytes: Int) -> Data? { DroneJobStorePOSIX.readBoundedRegularFile(atPath: path, maximumBytes: maximumBytes) }
}
