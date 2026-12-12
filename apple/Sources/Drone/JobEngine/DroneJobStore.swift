import Darwin
import Foundation

struct DroneStoredJob: Codable, Equatable {
    /// The record layout this build reads and writes. A record without a version
    /// predates versioning and uses layout 1. Any other version is quarantined.
    static let currentSchemaVersion = 1
    /// Ceiling for the event sequence and dropped-event counters. Records keep
    /// these at or below it, so `+ 1` on either never traps; a decoded record
    /// above it is quarantined rather than trusted (#440).
    static let maximumCounter = UInt64(Int64.max)

    var id: DroneJobID
    var controllerID: UUID
    var idempotencyKey: String
    var request: DroneJobRequest
    var state: DroneJobState
    var createdAt: TimeInterval
    var updatedAt: TimeInterval
    var result: DroneJobResult?
    var failure: DroneJobFailure?
    var latestSequence: UInt64
    var droppedEventCount: UInt64
    var cancellationRequested: Bool
    var events: [DroneJobEvent]
    var schemaVersion: Int? = DroneStoredJob.currentSchemaVersion
    /// Persisted before the leader runs so recovery can kill a group that a
    /// crashed worker left behind. Absent in records written before #441.
    var processGroup: DroneProcessGroupRecord?
    /// Persisted before the leader is spawned. With no `processGroup`, it
    /// means the worker died between the spawn and recording the group, so
    /// nothing identifies a leader that may still exist.
    var launching: Bool?
    /// Set when this job was recorded finished while its process group could
    /// not be confirmed gone, so the controller sees why. The evidence that
    /// keeps storage unhealthy lives in the worker's own ledger
    /// (`DroneUnverifiedProcessGroup`), so this record still expires and is
    /// deleted on revocation like any other finished record.
    var processGroupUnverified: Bool?
    var harvestArtifact: DroneHarvestArtifact?

    var snapshot: DroneJobSnapshot {
        snapshot(earliestRetainedSequence: events.first?.sequence ?? latestSequence + 1)
    }

    func snapshot(earliestRetainedSequence: UInt64) -> DroneJobSnapshot {
        DroneJobSnapshot(
            id: id,
            controllerID: controllerID,
            idempotencyKey: idempotencyKey,
            request: request,
            state: state,
            createdAt: createdAt,
            updatedAt: updatedAt,
            result: result,
            failure: failure,
            latestSequence: latestSequence,
            earliestRetainedSequence: earliestRetainedSequence,
            droppedEventCount: droppedEventCount,
            cancellationRequested: cancellationRequested,
            harvestArtifact: harvestArtifact
        )
    }

    /// Decoded counters and history are untrusted. A record whose counters
    /// exceed `maximumCounter`, whose timestamps are not finite, or whose
    /// events are out of order or ahead of `latestSequence` is not loaded.
    var hasConsistentHistory: Bool {
        guard latestSequence <= Self.maximumCounter,
              droppedEventCount <= Self.maximumCounter,
              createdAt.isFinite, updatedAt.isFinite
        else { return false }
        var previous: UInt64 = 0
        for event in events {
            guard event.sequence > previous, event.sequence <= latestSequence else { return false }
            previous = event.sequence
        }
        return true
    }
}

/// Worker-owned evidence that a job's process group could not be confirmed
/// gone (#441). Stored apart from the controller's job record, under
/// `unverified-groups/`, and holding nothing a controller supplied or can
/// read: deleting the job record on expiry or revocation, and reusing its
/// idempotency key, never discards this evidence. Each entry keeps storage
/// unhealthy until a recovery confirms the group gone, or an owner removes it.
struct DroneUnverifiedProcessGroup: Codable, Equatable {
    static let maximumStoredBytes = 4 * 1_024

    var jobID: DroneJobID
    var processGroup: DroneProcessGroupRecord?
    /// The job was spawning (or about to) with no recorded group: nothing
    /// identifies a leader that may still exist, so only an owner can clear it.
    var launching: Bool
    var recordedAt: TimeInterval
}

final class DroneJobStore: @unchecked Sendable {
    private static let sidecarSuffix = ".events.bin"
    private static let maxOpenSidecars = 64
    private static let sidecarFrameHeaderBytes = 24
    private static let sidecarFrameFooterBytes = 6

    fileprivate struct JobKey: Hashable {
        var controllerID: UUID
        var idempotencyKey: String
    }

    fileprivate struct RollbackState {
        var job: DroneStoredJob
        var eventsHead: Int
        var outputBytes: Int
    }

    fileprivate final class LiveJob {
        var job: DroneStoredJob
        var eventsHead: Int = 0
        var outputBytes: Int
        var sidecarFD: Int32 = -1
        var sidecarBytes: Int = 0
        var hasSidecarFile: Bool = false

        init(job: DroneStoredJob) {
            self.job = job
            var bytes = 0
            for event in job.events {
                if case .output(let output) = event.payload { bytes += output.data.count }
            }
            self.outputBytes = bytes
        }

        var liveEventCount: Int { job.events.count - eventsHead }

        var earliestRetainedSequence: UInt64 {
            eventsHead < job.events.count ? job.events[eventsHead].sequence : job.latestSequence + 1
        }

        var snapshot: DroneJobSnapshot {
            job.snapshot(earliestRetainedSequence: earliestRetainedSequence)
        }

        func compactEventsIfNeeded(force: Bool = false) {
            guard eventsHead > 0 else { return }
            if force || (eventsHead >= 256 && eventsHead * 2 >= job.events.count) {
                job.events.removeFirst(eventsHead)
                eventsHead = 0
            }
        }

        func closeSidecar() {
            if sidecarFD >= 0 {
                _ = Darwin.close(sidecarFD)
                sidecarFD = -1
            }
        }
    }

    private final class WaiterSlot: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Never>?
        var completed = false
    }

    fileprivate enum DecodedRecoveryRecord {
        case loaded(job: DroneStoredJob, hadReplayedEvents: Bool, jsonPath: String, sidecarPath: String?)
        case inconsistent(baseJob: DroneStoredJob, jsonPath: String, sidecarPath: String?)
        case corrupt(jsonPath: String, sidecarPath: String?)
    }

    private final class RecoveryDecodeSlots: @unchecked Sendable {
        private let buffer: UnsafeMutableBufferPointer<DecodedRecoveryRecord?>
        init(count: Int) {
            buffer = .allocate(capacity: count)
            buffer.initialize(repeating: nil)
        }
        deinit {
            buffer.deinitialize()
            buffer.deallocate()
        }
        func set(_ value: DecodedRecoveryRecord, at index: Int) { buffer[index] = value }
        func collect() -> [DecodedRecoveryRecord] { buffer.compactMap { $0 } }
    }

    private let lock = NSLock()
    private let stateURL: URL
    private let controllersPath: String
    private let unverifiedGroupsPath: String
    private let limits: DroneJobEngineLimits
    private let now: @Sendable () -> TimeInterval
    private let reapOrphanedGroup: @Sendable (DroneProcessGroupRecord) -> Bool
    private var jobs: [DroneJobID: LiveJob] = [:]
    private var keys: [JobKey: DroneJobID] = [:]
    private var controllerJobCounts: [UUID: Int] = [:]
    private var controllerTerminalJobs: [UUID: Set<DroneJobID>] = [:]
    private var controllerActiveJobs: [UUID: Set<DroneJobID>] = [:]
    private var activeJobCount = 0
    private var openSidecarOrder: [DroneJobID] = []
    private var ensuredDirectories: Set<String> = []
    private var tempFileCounter: UInt64 = 0
    private let jsonEncoder: JSONEncoder
    private let jsonDecoder = JSONDecoder()
    private var quarantinedEntries = 0
    private var unverifiedGroups: [DroneJobID: DroneUnverifiedProcessGroup] = [:]
    private var waiters: [DroneJobID: [UUID: WaiterSlot]] = [:]
    /// Records that existed when their controller was revoked and are not yet
    /// deleted: jobs still running then, or finished ones whose removal failed.
    /// Each is removed by the first purge after it finishes, and `remove(_:)`
    /// drops its ID, so the set never outgrows the live records. Retiring
    /// records rather than controllers lets a controller that re-pairs with the
    /// same peer ID keep its new records for the full idempotency lifetime.
    /// In memory only: after a restart, any record left behind still expires
    /// through `purgeExpired()`.
    private var retiredJobs: Set<DroneJobID> = []

    init(
        stateURL: URL,
        limits: DroneJobEngineLimits,
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
        reapOrphanedGroup: @escaping @Sendable (DroneProcessGroupRecord) -> Bool = {
            DroneProcessTable.killOrphanedGroup($0)
        }
    ) throws {
        let standardized = stateURL.standardizedFileURL
        self.stateURL = standardized
        self.controllersPath = standardized.appendingPathComponent("controllers", isDirectory: true).path
        self.unverifiedGroupsPath = standardized.appendingPathComponent("unverified-groups", isDirectory: true).path
        self.limits = limits
        self.now = now
        self.reapOrphanedGroup = reapOrphanedGroup
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.jsonEncoder = encoder
        try Self.ensurePrivateDirectoryPOSIX(atPath: standardized.path)
        ensuredDirectories.insert(standardized.path)
        try recover()
    }

    deinit {
        lock.lock()
        for entry in jobs.values { entry.closeSidecar() }
        var pending: [CheckedContinuation<Void, Never>] = []
        for slots in waiters.values {
            for slot in slots.values where !slot.completed {
                slot.completed = true
                if let continuation = slot.continuation {
                    slot.continuation = nil
                    pending.append(continuation)
                }
            }
        }
        waiters.removeAll()
        lock.unlock()
        for continuation in pending { continuation.resume() }
    }

    /// Records set aside because this build could not decode or trust them,
    /// plus expired records recovery could neither delete nor move aside.
    /// Nonzero means storage is unhealthy until an owner inspects the directory.
    var quarantinedEntryCount: Int {
        lock.withLock { quarantinedEntries }
    }

    /// Ledger entries for process groups that could not be confirmed gone,
    /// whether or not their job records still exist. Nonzero means storage is
    /// unhealthy (#441).
    var unverifiedProcessGroupCount: Int {
        lock.withLock { unverifiedGroups.count }
    }

    func create(_ create: DroneJobCreate) throws -> (snapshot: DroneJobSnapshot, isNew: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let key = JobKey(controllerID: create.controllerID, idempotencyKey: create.idempotencyKey)
        if let existingID = keys[key], let existing = jobs[existingID] {
            if now() - existing.job.createdAt >= limits.idempotencyLifetime,
               existing.job.state.isTerminal {
                try remove(existing)
            } else {
                guard existing.job.request == create.request else {
                    throw DroneJobError.idempotencyConflict
                }
                return (existing.snapshot, false)
            }
        }
        try purgeExpired(controllerID: create.controllerID)
        guard controllerJobCounts[create.controllerID, default: 0] < limits.maximumJobsPerController,
              activeJobCount < limits.maximumConcurrentJobs
        else { throw DroneJobError.resourceLimit }

        let timestamp = now()
        let id = DroneJobID()
        let event = DroneJobEvent(sequence: 1, timestamp: timestamp, payload: .state(.accepted))
        let job = DroneStoredJob(
            id: id,
            controllerID: create.controllerID,
            idempotencyKey: create.idempotencyKey,
            request: create.request,
            state: .accepted,
            createdAt: timestamp,
            updatedAt: timestamp,
            result: nil,
            failure: nil,
            latestSequence: 1,
            droppedEventCount: 0,
            cancellationRequested: false,
            events: [event]
        )
        try persistCanonical(job)
        let entry = LiveJob(job: job)
        insertLiveJob(entry, key: key)
        return (entry.snapshot, true)
    }

    func snapshot(id: DroneJobID, controllerID: UUID) throws -> DroneJobSnapshot {
        try lock.withLock { try authorizedJob(id: id, controllerID: controllerID).snapshot }
    }

    func snapshot(controllerID: UUID, idempotencyKey: String) throws -> DroneJobSnapshot {
        try lock.withLock {
            let key = JobKey(controllerID: controllerID, idempotencyKey: idempotencyKey)
            guard let id = keys[key], let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            return entry.snapshot
        }
    }

    func controllerID(for id: DroneJobID) throws -> UUID {
        try lock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            return entry.job.controllerID
        }
    }

    func operation(for id: DroneJobID) throws -> DroneJobOperation {
        try lock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            return entry.job.request.operation
        }
    }

    func events(
        id: DroneJobID,
        controllerID: UUID,
        afterSequence: UInt64,
        maximumEvents: Int = 256
    ) throws -> DroneJobEventPage {
        lock.lock()
        defer { lock.unlock() }
        let entry = try authorizedJob(id: id, controllerID: controllerID)
        let job = entry.job
        guard maximumEvents > 0, maximumEvents <= 256,
              afterSequence <= job.latestSequence
        else { throw DroneJobError.invalidRequest }
        let earliest = entry.earliestRetainedSequence
        if afterSequence < job.latestSequence + 1, afterSequence + 1 < earliest {
            throw DroneJobError.outputGap
        }
        var selected: [DroneJobEvent] = []
        let start = firstEventIndex(in: entry, afterSequence: afterSequence)
        let remaining = job.events.count - start
        if remaining > 0 { selected.reserveCapacity(min(maximumEvents, remaining)) }
        var outputBytes = 0
        var index = start
        while index < job.events.count && selected.count < maximumEvents {
            let event = job.events[index]
            if case .output(let output) = event.payload {
                guard outputBytes + output.data.count <= DroneLimits.maxReconnectQueueBytes else { break }
                outputBytes += output.data.count
            }
            selected.append(event)
            index += 1
        }
        return DroneJobEventPage(
            events: selected,
            latestSequence: job.latestSequence,
            droppedEventCount: job.droppedEventCount
        )
    }

    /// Suspends until the job emits an event after `afterSequence`, reaches a
    /// terminal state, disappears, or the calling task is cancelled.
    func waitForChange(id: DroneJobID, controllerID: UUID, afterSequence: UInt64) async {
        let slot = WaiterSlot()
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                let ready: Bool
                if slot.completed {
                    ready = true
                } else if let entry = jobs[id], entry.job.controllerID == controllerID {
                    ready = entry.job.state.isTerminal || entry.job.latestSequence > afterSequence
                } else {
                    ready = true
                }
                if ready {
                    slot.completed = true
                    lock.unlock()
                    continuation.resume()
                } else {
                    slot.continuation = continuation
                    waiters[id, default: [:]][token] = slot
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let continuation: CheckedContinuation<Void, Never>?
            if !slot.completed {
                slot.completed = true
                continuation = slot.continuation
                slot.continuation = nil
                waiters[id]?.removeValue(forKey: token)
                if waiters[id]?.isEmpty == true { waiters.removeValue(forKey: id) }
            } else {
                continuation = nil
            }
            lock.unlock()
            continuation?.resume()
        }
    }

    func markRunning(id: DroneJobID) throws {
        let toResume: [CheckedContinuation<Void, Never>] = try lock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            guard entry.job.state == .accepted else { return [] }
            try appendEventViaSidecar(.state(.running), newState: .running, timestamp: now(), to: entry)
            return drainWaitersLocked(for: id)
        }
        resumeWaiters(toResume)
    }

    /// Transitions an accepted job to running and returns its current snapshot
    /// in a single lock acquisition for `DroneJobEngine`.
    func beginExecution(id: DroneJobID) throws -> DroneJobSnapshot {
        let result: (DroneJobSnapshot, [CheckedContinuation<Void, Never>]) = try lock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            if entry.job.state == .accepted {
                try appendEventViaSidecar(.state(.running), newState: .running, timestamp: now(), to: entry)
                return (entry.snapshot, drainWaitersLocked(for: id))
            }
            return (entry.snapshot, [])
        }
        resumeWaiters(result.1)
        return result.0
    }

    func markLaunching(id: DroneJobID) throws {
        try updateCanonical(id: id) { entry in
            guard entry.job.launching != true else { return false }
            entry.job.launching = true
            return true
        }
    }

    func recordProcessGroup(id: DroneJobID, group: DroneProcessGroupRecord) throws {
        try updateCanonical(id: id) { entry in
            guard entry.job.processGroup != group else { return false }
            entry.job.processGroup = group
            return true
        }
    }

    func appendOutput(id: DroneJobID, stream: DroneJobStream, data: Data) throws {
        guard !data.isEmpty else { return }
        let toResume: [CheckedContinuation<Void, Never>] = try lock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            guard !entry.job.state.isTerminal else { return [] }
            try appendEventViaSidecar(
                .output(DroneJobOutput(stream: stream, data: data)),
                newState: nil,
                timestamp: now(),
                to: entry
            )
            return drainWaitersLocked(for: id)
        }
        resumeWaiters(toResume)
    }

    func appendTruncation(id: DroneJobID, stream: DroneJobStream) throws {
        let toResume: [CheckedContinuation<Void, Never>] = try lock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            guard !entry.job.state.isTerminal else { return [] }
            try appendEventViaSidecar(.truncated(stream), newState: nil, timestamp: now(), to: entry)
            return drainWaitersLocked(for: id)
        }
        resumeWaiters(toResume)
    }

    func requestCancellation(id: DroneJobID, controllerID: UUID) throws -> DroneJobSnapshot {
        let result: (DroneJobSnapshot, [CheckedContinuation<Void, Never>]) = try lock.withLock {
            let entry = try authorizedJob(id: id, controllerID: controllerID)
            guard !entry.job.state.isTerminal else { return (entry.snapshot, []) }
            let previousCancel = entry.job.cancellationRequested
            let previousUpdatedAt = entry.job.updatedAt
            entry.job.cancellationRequested = true
            entry.job.updatedAt = now()
            do {
                try compactAndPersistLocked(entry)
            } catch {
                entry.job.cancellationRequested = previousCancel
                entry.job.updatedAt = previousUpdatedAt
                throw error
            }
            return (entry.snapshot, drainWaitersLocked(for: id))
        }
        resumeWaiters(result.1)
        return result.0
    }

    func finish(
        id: DroneJobID,
        state: DroneJobState,
        result: DroneJobResult?,
        failure: DroneJobFailure?,
        processGroupSurvived: Bool = false,
        harvestArtifact: DroneHarvestArtifact? = nil
    ) throws {
        // Write the worker-owned evidence before the record turns terminal,
        // so no later deletion of the record can lose it.
        if processGroupSurvived { try recordUnverifiedGroup(id: id) }
        let toResume: [CheckedContinuation<Void, Never>] = try lock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            guard !entry.job.state.isTerminal else { return [] }
            let backup = snapshotRollbackState(of: entry)
            let timestamp = now()
            do {
                if processGroupSurvived { try markProcessGroupUnverified(entry, timestamp: timestamp) }
                let finalState = entry.job.cancellationRequested ? DroneJobState.cancelled : state
                entry.job.state = finalState
                entry.job.result = result
                entry.job.failure = finalState == .failed ? failure : nil
                entry.job.harvestArtifact = harvestArtifact
                try appendEventInMemory(.state(finalState), timestamp: timestamp, to: entry)
                entry.job.updatedAt = timestamp
                try compactAndPersistLocked(entry)
            } catch {
                restoreRollbackState(backup, to: entry)
                throw error
            }
            markJobTerminalLocked(entry)
            return drainWaitersLocked(for: id)
        }
        resumeWaiters(toResume)
    }

    /// Removes every finished record past the idempotency lifetime, for all
    /// controllers, plus retired jobs that have since finished. Running jobs
    /// are never removed; they become eligible once they reach a final state.
    @discardableResult
    func purgeExpired() throws -> Int {
        let result: (Int, [CheckedContinuation<Void, Never>]) = try lock.withLock {
            let current = now()
            var expired: [LiveJob] = []
            for terminalSet in controllerTerminalJobs.values {
                for id in terminalSet {
                    guard let entry = jobs[id] else { continue }
                    if current - entry.job.createdAt >= limits.idempotencyLifetime || retiredJobs.contains(id) {
                        expired.append(entry)
                    }
                }
            }
            var toResume: [CheckedContinuation<Void, Never>] = []
            try removeEach(expired, resuming: &toResume)
            return (expired.count, toResume)
        }
        resumeWaiters(result.1)
        return result.0
    }

    /// Deletes a revoked controller's finished records now and retires its
    /// in-flight records so the next purge after they finish deletes them.
    /// Records created later (after re-pairing) are not affected.
    @discardableResult
    func removeFinishedJobs(controllerID: UUID) throws -> Int {
        let result: (Int, [CheckedContinuation<Void, Never>]) = try lock.withLock {
            if let activeIDs = controllerActiveJobs[controllerID] { retiredJobs.formUnion(activeIDs) }
            let finishedIDs = controllerTerminalJobs[controllerID] ?? []
            retiredJobs.formUnion(finishedIDs)
            let finished = finishedIDs.compactMap { jobs[$0] }
            var toResume: [CheckedContinuation<Void, Never>] = []
            try removeEach(finished, resuming: &toResume)
            return (finished.count, toResume)
        }
        resumeWaiters(result.1)
        return result.0
    }
}

private extension DroneJobStore {
    func snapshotRollbackState(of entry: LiveJob) -> RollbackState {
        RollbackState(job: entry.job, eventsHead: entry.eventsHead, outputBytes: entry.outputBytes)
    }

    func restoreRollbackState(_ backup: RollbackState, to entry: LiveJob) {
        entry.job = backup.job
        entry.eventsHead = backup.eventsHead
        entry.outputBytes = backup.outputBytes
    }

    func markProcessGroupUnverified(_ entry: LiveJob, timestamp: TimeInterval) throws {
        guard entry.job.processGroupUnverified != true else { return }
        entry.job.processGroupUnverified = true
        try appendEventInMemory(.notice(.processGroupUnverified), timestamp: timestamp, to: entry)
    }

    func recordUnverifiedGroup(id: DroneJobID) throws {
        try lock.withLock {
            guard let entry = jobs[id], !entry.job.state.isTerminal else { return }
            try recordUnverifiedGroup(of: entry.job)
        }
    }

    /// Caller holds `lock` (or is recovering). Kept in memory even when the
    /// write fails, so health reports it for the life of this process.
    func recordUnverifiedGroup(of job: DroneStoredJob) throws {
        guard unverifiedGroups[job.id] == nil else { return }
        let entry = DroneUnverifiedProcessGroup(
            jobID: job.id,
            processGroup: job.processGroup,
            launching: job.launching == true,
            recordedAt: now()
        )
        unverifiedGroups[job.id] = entry
        let data = try jsonEncoder.encode(entry)
        try writeAtomically(data, to: unverifiedGroupPath(for: job.id), in: unverifiedGroupsPath)
    }

    /// Kills what a dead worker may have left of a process group.
    /// True only when nothing of the group can still be running.
    func reapLeftoverGroup(_ group: DroneProcessGroupRecord?, launching: Bool) -> Bool {
        if let group { return reapOrphanedGroup(group) }
        return !launching
    }

    func updateCanonical(id: DroneJobID, mutation: (LiveJob) throws -> Bool) throws {
        let toResume: [CheckedContinuation<Void, Never>] = try lock.withLock {
            guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
            let backup = snapshotRollbackState(of: entry)
            let changed: Bool
            do {
                changed = try mutation(entry)
            } catch {
                restoreRollbackState(backup, to: entry)
                throw error
            }
            guard changed else { return [] }
            entry.job.updatedAt = now()
            do {
                try compactAndPersistLocked(entry)
            } catch {
                restoreRollbackState(backup, to: entry)
                throw error
            }
            return drainWaitersLocked(for: id)
        }
        resumeWaiters(toResume)
    }

    /// Appends a single binary event frame to `<key>.events.bin` in O(event size)
    /// without re-encoding prior events or calling `fsync()` per chunk. If the
    /// sidecar would exceed `maximumStoredRecordBytes`, compacts into `<key>.json`.
    func appendEventViaSidecar(
        _ payload: DroneJobEventPayload,
        newState: DroneJobState?,
        timestamp: TimeInterval,
        to entry: LiveJob
    ) throws {
        guard entry.job.latestSequence < DroneStoredJob.maximumCounter else {
            throw DroneJobError.resourceLimit
        }
        let nextSequence = entry.job.latestSequence + 1
        let event = DroneJobEvent(sequence: nextSequence, timestamp: timestamp, payload: payload)
        let frame = Self.encodeSidecarFrame(event)

        if entry.sidecarBytes + frame.count > limits.maximumStoredRecordBytes {
            let backup = snapshotRollbackState(of: entry)
            if let newState { entry.job.state = newState }
            entry.job.latestSequence = nextSequence
            entry.job.events.append(event)
            if case .output(let output) = payload { entry.outputBytes += output.data.count }
            trimHistory(of: entry)
            entry.job.updatedAt = timestamp
            do {
                try compactAndPersistLocked(entry)
            } catch {
                restoreRollbackState(backup, to: entry)
                throw error
            }
            return
        }

        let fd = try openSidecarLocked(for: entry)
        try Self.writeAll(frame, to: fd)
        entry.sidecarBytes += frame.count
        entry.hasSidecarFile = true

        if let newState { entry.job.state = newState }
        entry.job.latestSequence = nextSequence
        entry.job.events.append(event)
        if case .output(let output) = payload { entry.outputBytes += output.data.count }
        trimHistory(of: entry)
        entry.job.updatedAt = timestamp
    }

    func openSidecarLocked(for entry: LiveJob) throws -> Int32 {
        if entry.sidecarFD >= 0 { return entry.sidecarFD }
        while openSidecarOrder.count >= Self.maxOpenSidecars {
            let victimID = openSidecarOrder.removeFirst()
            jobs[victimID]?.closeSidecar()
        }
        let dirPath = controllerJobsPath(for: entry.job.controllerID)
        try ensurePrivateDirectory(at: dirPath)
        let path = sidecarPath(for: entry.job)
        var fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        if fd < 0, errno == ENOENT {
            ensuredDirectories.remove(dirPath)
            try ensurePrivateDirectory(at: dirPath)
            fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        entry.sidecarFD = fd
        entry.hasSidecarFile = true
        openSidecarOrder.append(entry.job.id)
        return fd
    }

    func compactAndPersistLocked(_ entry: LiveJob) throws {
        entry.compactEventsIfNeeded(force: true)
        try persistCanonical(entry.job)
        entry.closeSidecar()
        openSidecarOrder.removeAll { $0 == entry.job.id }
        if entry.hasSidecarFile {
            _ = Darwin.unlink(sidecarPath(for: entry.job))
            entry.hasSidecarFile = false
            entry.sidecarBytes = 0
        }
    }

    func appendEventInMemory(_ payload: DroneJobEventPayload, timestamp: TimeInterval, to entry: LiveJob) throws {
        guard entry.job.latestSequence < DroneStoredJob.maximumCounter else {
            throw DroneJobError.resourceLimit
        }
        entry.job.latestSequence += 1
        entry.job.events.append(DroneJobEvent(
            sequence: entry.job.latestSequence,
            timestamp: timestamp,
            payload: payload
        ))
        if case .output(let output) = payload { entry.outputBytes += output.data.count }
        trimHistory(of: entry)
    }

    func trimHistory(of entry: LiveJob) {
        while entry.liveEventCount > 1,
              entry.liveEventCount > limits.maximumHistoryEvents
                || entry.outputBytes > limits.maximumHistoryOutputBytes {
            let removed = entry.job.events[entry.eventsHead]
            entry.eventsHead += 1
            if case .output(let output) = removed.payload { entry.outputBytes -= output.data.count }
            if entry.job.droppedEventCount < DroneStoredJob.maximumCounter {
                entry.job.droppedEventCount += 1
            }
        }
        entry.compactEventsIfNeeded()
    }

    func firstEventIndex(in entry: LiveJob, afterSequence: UInt64) -> Int {
        let events = entry.job.events
        let head = entry.eventsHead
        let count = events.count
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
        var low = head
        var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if events[mid].sequence <= afterSequence { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func authorizedJob(id: DroneJobID, controllerID: UUID) throws -> LiveJob {
        guard let entry = jobs[id] else { throw DroneJobError.jobNotFound }
        guard entry.job.controllerID == controllerID else { throw DroneJobError.unauthorized }
        return entry
    }

    func insertLiveJob(_ entry: LiveJob, key: JobKey) {
        let id = entry.job.id
        let controllerID = entry.job.controllerID
        jobs[id] = entry
        keys[key] = id
        controllerJobCounts[controllerID, default: 0] += 1
        if entry.job.state.isTerminal {
            controllerTerminalJobs[controllerID, default: []].insert(id)
        } else {
            activeJobCount += 1
            controllerActiveJobs[controllerID, default: []].insert(id)
        }
    }

    func markJobTerminalLocked(_ entry: LiveJob) {
        let id = entry.job.id
        let controllerID = entry.job.controllerID
        if controllerActiveJobs[controllerID]?.remove(id) != nil {
            activeJobCount -= 1
            if controllerActiveJobs[controllerID]?.isEmpty == true {
                controllerActiveJobs.removeValue(forKey: controllerID)
            }
        }
        controllerTerminalJobs[controllerID, default: []].insert(id)
    }

    func removeEach(_ records: [LiveJob], resuming toResume: inout [CheckedContinuation<Void, Never>]) throws {
        var firstFailure: (any Error)?
        for entry in records {
            do {
                try remove(entry)
                toResume.append(contentsOf: drainWaitersLocked(for: entry.job.id))
            } catch {
                firstFailure = firstFailure ?? error
            }
        }
        if let firstFailure { throw firstFailure }
    }

    func purgeExpired(controllerID: UUID) throws {
        guard let terminalIDs = controllerTerminalJobs[controllerID], !terminalIDs.isEmpty else { return }
        var expired: [LiveJob] = []
        for id in terminalIDs {
            guard let entry = jobs[id] else { continue }
            if now() - entry.job.createdAt >= limits.idempotencyLifetime { expired.append(entry) }
        }
        for entry in expired { try remove(entry) }
    }

    func remove(_ entry: LiveJob) throws {
        let job = entry.job
        let key = JobKey(controllerID: job.controllerID, idempotencyKey: job.idempotencyKey)
        try FileManager.default.removeItem(atPath: filePath(for: job))
        entry.closeSidecar()
        openSidecarOrder.removeAll { $0 == job.id }
        if entry.hasSidecarFile {
            _ = Darwin.unlink(sidecarPath(for: job))
            entry.hasSidecarFile = false
        }
        jobs.removeValue(forKey: job.id)
        keys.removeValue(forKey: key)
        retiredJobs.remove(job.id)
        if let count = controllerJobCounts[job.controllerID] {
            if count <= 1 {
                controllerJobCounts.removeValue(forKey: job.controllerID)
            } else {
                controllerJobCounts[job.controllerID] = count - 1
            }
        }
        if job.state.isTerminal {
            controllerTerminalJobs[job.controllerID]?.remove(job.id)
            if controllerTerminalJobs[job.controllerID]?.isEmpty == true {
                controllerTerminalJobs.removeValue(forKey: job.controllerID)
            }
        } else if controllerActiveJobs[job.controllerID]?.remove(job.id) != nil {
            activeJobCount -= 1
            if controllerActiveJobs[job.controllerID]?.isEmpty == true {
                controllerActiveJobs.removeValue(forKey: job.controllerID)
            }
        }
    }

    func drainWaitersLocked(for id: DroneJobID) -> [CheckedContinuation<Void, Never>] {
        guard let slots = waiters.removeValue(forKey: id) else { return [] }
        var continuations: [CheckedContinuation<Void, Never>] = []
        continuations.reserveCapacity(slots.count)
        for slot in slots.values where !slot.completed {
            slot.completed = true
            if let continuation = slot.continuation {
                slot.continuation = nil
                continuations.append(continuation)
            }
        }
        return continuations
    }

    func resumeWaiters(_ continuations: [CheckedContinuation<Void, Never>]) {
        for continuation in continuations { continuation.resume() }
    }

    func recover() throws {
        let carried = try loadUnverifiedGroups()
        try Self.ensurePrivateDirectoryPOSIX(atPath: controllersPath)
        ensuredDirectories.insert(controllersPath)
        guard let controllerNames = Self.listVisibleEntries(atPath: controllersPath) else {
            throw DroneJobError.storeCorrupted
        }
        var unremovableExpiredRecords = 0
        var loaded: [(
            job: DroneStoredJob,
            hadReplayedEvents: Bool,
            key: JobKey,
            jsonPath: String,
            sidecarPath: String?
        )] = []
        var loadedIDs: Set<DroneJobID> = []
        var loadedKeys: Set<JobKey> = []

        for controllerName in controllerNames {
            let controllerPath = "\(controllersPath)/\(controllerName)"
            let jobsPath = "\(controllerPath)/jobs"
            guard let controllerID = UUID(uuidString: controllerName),
                  Self.isDirectory(atPath: controllerPath),
                  let jobEntries = Self.listVisibleEntries(atPath: jobsPath)
            else {
                try quarantine(path: controllerPath)
                continue
            }
            ensuredDirectories.insert(jobsPath)

            var jsonKeys: [String: String] = [:]
            var sidecarKeys: [String: String] = [:]
            var strayPaths: [String] = []
            for name in jobEntries {
                let entryPath = "\(jobsPath)/\(name)"
                if name.hasSuffix(Self.sidecarSuffix) {
                    sidecarKeys[String(name.dropLast(Self.sidecarSuffix.count))] = entryPath
                } else if name.hasSuffix(".json") {
                    jsonKeys[String(name.dropLast(5))] = entryPath
                } else {
                    strayPaths.append(entryPath)
                }
            }
            for stray in strayPaths { try quarantine(path: stray) }
            for (key, sidecarPath) in sidecarKeys where jsonKeys[key] == nil {
                try quarantine(path: sidecarPath)
            }

            let orderedPairs: [(key: String, jsonPath: String, sidecarPath: String?)] = jsonKeys.keys.sorted().compactMap { key in
                guard let jsonPath = jsonKeys[key] else { return nil }
                return (key, jsonPath, sidecarKeys[key])
            }
            let decoded = decodeRecords(orderedPairs, controllerID: controllerID)

            var controllerCount = 0
            for item in decoded {
                switch item {
                case .corrupt(let jsonPath, let sidecarPath):
                    try quarantine(path: jsonPath, sidecarPath: sidecarPath)
                case .inconsistent(let baseJob, let jsonPath, let sidecarPath):
                    try reapOrRecordLeftoverGroup(of: baseJob)
                    try quarantine(path: jsonPath, sidecarPath: sidecarPath)
                case .loaded(let job, let hadReplayedEvents, let jsonPath, let sidecarPath):
                    guard controllerCount < limits.maximumJobsPerController else {
                        try quarantine(path: jsonPath, sidecarPath: sidecarPath)
                        continue
                    }
                    let key = JobKey(controllerID: job.controllerID, idempotencyKey: job.idempotencyKey)
                    guard !loadedIDs.contains(job.id), !loadedKeys.contains(key) else {
                        try quarantine(path: jsonPath, sidecarPath: sidecarPath)
                        continue
                    }
                    try reapOrRecordLeftoverGroup(of: job)
                    if now() - job.createdAt >= limits.idempotencyLifetime {
                        if Darwin.unlink(jsonPath) == 0 {
                            if let sidecarPath { _ = Darwin.unlink(sidecarPath) }
                        } else {
                            do {
                                try quarantine(path: jsonPath, sidecarPath: sidecarPath)
                            } catch {
                                unremovableExpiredRecords += 1
                            }
                        }
                        continue
                    }
                    controllerCount += 1
                    loadedIDs.insert(job.id)
                    loadedKeys.insert(key)
                    loaded.append((job, hadReplayedEvents, key, jsonPath, sidecarPath))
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
        for (stored, hadReplayedEvents, key, jsonPath, sidecarPath) in loaded {
            let entry: LiveJob
            do {
                entry = try recovered(stored, hadReplayedEvents: hadReplayedEvents, sidecarPath: sidecarPath)
            } catch {
                try quarantine(path: jsonPath, sidecarPath: sidecarPath)
                continue
            }
            insertLiveJob(entry, key: key)
        }
        quarantinedEntries = Self.entryCount(in: quarantineURL) + unremovableExpiredRecords
    }

    func decodeRecords(
        _ pairs: [(key: String, jsonPath: String, sidecarPath: String?)],
        controllerID: UUID
    ) -> [DecodedRecoveryRecord] {
        guard !pairs.isEmpty else { return [] }
        let limits = self.limits
        if pairs.count < 32 {
            return pairs.map {
                Self.decodeSingleRecord(
                    expectedKey: $0.key, jsonPath: $0.jsonPath, sidecarPath: $0.sidecarPath,
                    controllerID: controllerID, limits: limits, decoder: jsonDecoder
                )
            }
        }
        let slots = RecoveryDecodeSlots(count: pairs.count)
        let pairCount = pairs.count
        let workerCount = min(4, max(2, pairCount / 32))
        let strideSize = (pairCount + workerCount - 1) / workerCount
        DispatchQueue.concurrentPerform(iterations: workerCount) { workerIndex in
            let start = workerIndex * strideSize
            let end = min(start + strideSize, pairCount)
            guard start < end else { return }
            let decoder = JSONDecoder()
            for index in start ..< end {
                let pair = pairs[index]
                slots.set(
                    Self.decodeSingleRecord(
                        expectedKey: pair.key, jsonPath: pair.jsonPath, sidecarPath: pair.sidecarPath,
                        controllerID: controllerID, limits: limits, decoder: decoder
                    ),
                    at: index
                )
            }
        }
        return slots.collect()
    }

    static func decodeSingleRecord(
        expectedKey: String, jsonPath: String, sidecarPath: String?,
        controllerID: UUID, limits: DroneJobEngineLimits, decoder: JSONDecoder
    ) -> DecodedRecoveryRecord {
        guard let data = readBoundedRegularFile(atPath: jsonPath, maximumBytes: limits.maximumStoredRecordBytes),
              let baseJob = try? decoder.decode(DroneStoredJob.self, from: data),
              (baseJob.schemaVersion ?? 1) == DroneStoredJob.currentSchemaVersion,
              baseJob.controllerID == controllerID,
              expectedKey == baseJob.idempotencyKey
        else { return .corrupt(jsonPath: jsonPath, sidecarPath: sidecarPath) }
        guard baseJob.hasConsistentHistory else {
            return .inconsistent(baseJob: baseJob, jsonPath: jsonPath, sidecarPath: sidecarPath)
        }
        guard let sidecarPath else {
            return .loaded(job: baseJob, hadReplayedEvents: false, jsonPath: jsonPath, sidecarPath: nil)
        }
        guard let replayed = replaySidecar(atPath: sidecarPath, onto: baseJob, limits: limits),
              replayed.job.hasConsistentHistory
        else { return .inconsistent(baseJob: baseJob, jsonPath: jsonPath, sidecarPath: sidecarPath) }
        return .loaded(job: replayed.job, hadReplayedEvents: replayed.replayedAny, jsonPath: jsonPath, sidecarPath: sidecarPath)
    }

    private static let sidecarStates: [DroneJobState] = [.accepted, .running, .completed, .failed, .cancelled]
    private static let sidecarNotices: [DroneJobNotice] = [.outputTruncated, .recoveredAfterRestart, .processGroupUnverified]

    static func encodeSidecarFrame(_ event: DroneJobEvent) -> Data {
        let kindByte: UInt8
        let payloadData: Data
        var singleByte: UInt8 = 0
        var usesSingleByte = false
        switch event.payload {
        case .state(let state):
            kindByte = 1
            usesSingleByte = true
            singleByte = UInt8((sidecarStates.firstIndex(of: state) ?? 0) + 1)
            payloadData = Data()
        case .output(let output):
            kindByte = output.stream == .standardOutput ? 2 : 3
            payloadData = output.data
        case .truncated(let stream):
            kindByte = stream == .standardOutput ? 4 : 5
            payloadData = Data()
        case .notice(let notice):
            kindByte = 6
            usesSingleByte = true
            singleByte = UInt8((sidecarNotices.firstIndex(of: notice) ?? 0) + 1)
            payloadData = Data()
        }
        let payloadLength = usesSingleByte ? 1 : payloadData.count
        let totalBytes = sidecarFrameHeaderBytes + payloadLength + sidecarFrameFooterBytes
        var frame = Data(count: totalBytes)
        frame.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self)
            dst[0] = 0x44; dst[1] = 0x4A; dst[2] = 1; dst[3] = kindByte
            writeBE64(event.sequence, to: dst, at: 4)
            writeBE64(event.timestamp.bitPattern, to: dst, at: 12)
            writeBE32(UInt32(payloadLength), to: dst, at: 20)
            if usesSingleByte {
                dst[24] = singleByte
            } else if payloadLength > 0 {
                payloadData.withUnsafeBytes { src in
                    if let srcBase = src.baseAddress, let dstBase = raw.baseAddress {
                        memcpy(dstBase.advanced(by: 24), srcBase, payloadLength)
                    }
                }
            }
            let bodyEnd = 24 + payloadLength
            let checksum = dst.baseAddress.map { fnv1a32($0, count: bodyEnd) } ?? 0
            writeBE32(checksum, to: dst, at: bodyEnd)
            dst[bodyEnd + 4] = 0x0A
            dst[bodyEnd + 5] = 0x45
        }
        return frame
    }

    static func replaySidecar(
        atPath path: String, onto baseJob: DroneStoredJob, limits: DroneJobEngineLimits
    ) -> (job: DroneStoredJob, replayedAny: Bool)? {
        guard let data = readBoundedRegularFile(atPath: path, maximumBytes: limits.maximumStoredRecordBytes) else {
            return nil
        }
        var job = baseJob
        var outputBytes = 0
        for event in job.events {
            if case .output(let output) = event.payload { outputBytes += output.data.count }
        }
        var replayedAny = false
        var lastSidecarSequence: UInt64 = 0
        let totalLength = data.count
        let parsedOK: Bool = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let basePtr = bytes.baseAddress else { return totalLength == 0 }
            var offset = 0
            while offset < totalLength {
                let remaining = totalLength - offset
                if remaining < sidecarFrameHeaderBytes + sidecarFrameFooterBytes { break }
                guard bytes[offset] == 0x44, bytes[offset + 1] == 0x4A, bytes[offset + 2] == 1 else { return false }
                let kindByte = bytes[offset + 3]
                let sequence = readBE64(bytes, at: offset + 4)
                let timestamp = TimeInterval(bitPattern: readBE64(bytes, at: offset + 12))
                let payloadLength = Int(readBE32(bytes, at: offset + 20))
                let frameLength = sidecarFrameHeaderBytes + payloadLength + sidecarFrameFooterBytes
                guard payloadLength <= limits.maximumStoredRecordBytes else { return false }
                if remaining < frameLength { break }
                let bodyEnd = offset + sidecarFrameHeaderBytes + payloadLength
                guard bytes[bodyEnd + 4] == 0x0A, bytes[bodyEnd + 5] == 0x45,
                      fnv1a32(basePtr.advanced(by: offset), count: sidecarFrameHeaderBytes + payloadLength)
                        == readBE32(bytes, at: bodyEnd),
                      sequence > lastSidecarSequence, sequence <= DroneStoredJob.maximumCounter, timestamp.isFinite
                else { return false }
                lastSidecarSequence = sequence
                let payloadStart = offset + sidecarFrameHeaderBytes
                offset += frameLength
                guard let payload = decodeSidecarPayload(
                    kindByte: kindByte, bytes: bytes, start: payloadStart, length: payloadLength
                ) else { return false }
                if sequence <= job.latestSequence { continue }
                guard !job.state.isTerminal else { return false }
                job.latestSequence = sequence
                job.events.append(DroneJobEvent(sequence: sequence, timestamp: timestamp, payload: payload))
                if timestamp > job.updatedAt { job.updatedAt = timestamp }
                switch payload {
                case .state(let nextState):
                    if nextState == .running && job.state == .accepted { job.state = .running }
                case .output(let output):
                    outputBytes += output.data.count
                case .truncated, .notice:
                    break
                }
                while job.events.count > 1,
                      job.events.count > limits.maximumHistoryEvents
                        || outputBytes > limits.maximumHistoryOutputBytes {
                    let removed = job.events.removeFirst()
                    if case .output(let output) = removed.payload { outputBytes -= output.data.count }
                    if job.droppedEventCount < DroneStoredJob.maximumCounter { job.droppedEventCount += 1 }
                }
                replayedAny = true
            }
            return true
        }
        guard parsedOK else { return nil }
        return (job, replayedAny)
    }

    static func decodeSidecarPayload(
        kindByte: UInt8, bytes: UnsafeBufferPointer<UInt8>, start: Int, length: Int
    ) -> DroneJobEventPayload? {
        switch kindByte {
        case 1:
            guard length == 1 else { return nil }
            let index = Int(bytes[start]) - 1
            return (0 ..< sidecarStates.count).contains(index) ? .state(sidecarStates[index]) : nil
        case 2, 3:
            guard length > 0, length <= DroneLimits.maxOutputChunkBytes, let base = bytes.baseAddress else { return nil }
            let stream: DroneJobStream = kindByte == 2 ? .standardOutput : .standardError
            return .output(DroneJobOutput(stream: stream, data: Data(bytes: base.advanced(by: start), count: length)))
        case 4:
            return length == 0 ? .truncated(.standardOutput) : nil
        case 5:
            return length == 0 ? .truncated(.standardError) : nil
        case 6:
            guard length == 1 else { return nil }
            let index = Int(bytes[start]) - 1
            return (0 ..< sidecarNotices.count).contains(index) ? .notice(sidecarNotices[index]) : nil
        default:
            return nil
        }
    }

    func reapOrRecordLeftoverGroup(of job: DroneStoredJob) throws {
        let needsReap = !job.state.isTerminal || job.processGroupUnverified == true
        if needsReap, unverifiedGroups[job.id] == nil,
           !reapLeftoverGroup(job.processGroup, launching: job.launching == true) {
            try recordUnverifiedGroup(of: job)
        }
    }

    func recovered(_ original: DroneStoredJob, hadReplayedEvents: Bool, sidecarPath: String?) throws -> LiveJob {
        let entry = LiveJob(job: original)
        var modified = hadReplayedEvents
        if entry.job.schemaVersion != DroneStoredJob.currentSchemaVersion {
            entry.job.schemaVersion = DroneStoredJob.currentSchemaVersion
            modified = true
        }
        let unverified = unverifiedGroups[entry.job.id] != nil
        if !entry.job.state.isTerminal {
            let timestamp = now()
            if unverified { try markProcessGroupUnverified(entry, timestamp: timestamp) }
            try appendEventInMemory(.notice(.recoveredAfterRestart), timestamp: timestamp, to: entry)
            entry.job.state = entry.job.cancellationRequested ? .cancelled : .failed
            if !entry.job.cancellationRequested {
                entry.job.failure = DroneJobFailure(
                    code: .workerRestarted,
                    message: "The worker restarted before this job reached a final state."
                )
            }
            modified = true
        } else if unverified {
            if entry.job.processGroupUnverified != true {
                try markProcessGroupUnverified(entry, timestamp: now())
                modified = true
            }
        } else if entry.job.processGroupUnverified != nil {
            entry.job.processGroupUnverified = nil
            modified = true
        }
        if modified {
            entry.compactEventsIfNeeded(force: true)
            entry.job.updatedAt = now()
            try persistCanonical(entry.job)
        }
        if let sidecarPath { _ = Darwin.unlink(sidecarPath) }
        return entry
    }

    func unverifiedGroupPath(for id: DroneJobID) -> String { "\(unverifiedGroupsPath)/\(id.rawValue.uuidString).json" }

    func loadUnverifiedGroups() throws -> [DroneJobID] {
        try Self.ensurePrivateDirectoryPOSIX(atPath: unverifiedGroupsPath)
        ensuredDirectories.insert(unverifiedGroupsPath)
        guard let names = Self.listVisibleEntries(atPath: unverifiedGroupsPath) else {
            throw DroneJobError.storeCorrupted
        }
        for name in names {
            let path = "\(unverifiedGroupsPath)/\(name)"
            guard name.hasSuffix(".json"),
                  let data = Self.readBoundedRegularFile(atPath: path, maximumBytes: DroneUnverifiedProcessGroup.maximumStoredBytes),
                  let entry = try? jsonDecoder.decode(DroneUnverifiedProcessGroup.self, from: data),
                  name == "\(entry.jobID.rawValue.uuidString).json",
                  unverifiedGroups[entry.jobID] == nil
            else {
                try quarantine(path: path)
                continue
            }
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
                try? FileManager.default.moveItem(at: sidecarURL, to: destination.appendingPathComponent(sidecarURL.lastPathComponent))
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw DroneJobError.storeCorrupted
        }
    }

    static func entryCount(in directory: URL) -> Int { listVisibleEntries(atPath: directory.path)?.count ?? 0 }

    func persistCanonical(_ job: DroneStoredJob) throws {
        let data = try jsonEncoder.encode(job)
        guard data.count <= limits.maximumStoredRecordBytes else { throw DroneJobError.resourceLimit }
        let dirPath = controllerJobsPath(for: job.controllerID)
        try writeAtomically(data, to: "\(dirPath)/\(job.idempotencyKey).json", in: dirPath)
    }

    func writeAtomically(_ data: Data, to destinationPath: String, in directoryPath: String) throws {
        try ensurePrivateDirectory(at: directoryPath)
        tempFileCounter &+= 1
        let temporaryPath = "\(directoryPath)/.\(tempFileCounter).tmp"
        var fd = Darwin.open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        if fd < 0, errno == ENOENT {
            ensuredDirectories.remove(directoryPath)
            try ensurePrivateDirectory(at: directoryPath)
            fd = Darwin.open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            try Self.writeAll(data, to: fd)
            _ = Darwin.fsync(fd)
            _ = Darwin.close(fd)
            fd = -1
            guard Darwin.rename(temporaryPath, destinationPath) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            if fd >= 0 { _ = Darwin.close(fd) }
            _ = Darwin.unlink(temporaryPath)
            throw error
        }
    }

    func ensurePrivateDirectory(at path: String) throws {
        if ensuredDirectories.contains(path) { return }
        try Self.ensurePrivateDirectoryPOSIX(atPath: path)
        ensuredDirectories.insert(path)
    }

    func controllerJobsPath(for controllerID: UUID) -> String {
        "\(controllersPath)/\(controllerID.uuidString)/jobs"
    }

    func filePath(for job: DroneStoredJob) -> String {
        "\(controllerJobsPath(for: job.controllerID))/\(job.idempotencyKey).json"
    }

    func sidecarPath(for job: DroneStoredJob) -> String {
        "\(controllerJobsPath(for: job.controllerID))/\(job.idempotencyKey)\(Self.sidecarSuffix)"
    }

    static func ensurePrivateDirectoryPOSIX(atPath path: String) throws {
        var info = stat()
        if stat(path, &info) == 0 {
            if (info.st_mode & S_IFMT) == S_IFDIR {
                if (info.st_mode & 0o7777) != 0o700 {
                    guard Darwin.chmod(path, 0o700) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
                return
            }
        }
        if Darwin.mkdir(path, 0o700) == 0 { return }
        if errno == ENOENT {
            let parent = (path as NSString).deletingLastPathComponent
            if !parent.isEmpty, parent != path,
               Darwin.mkdir(parent, 0o700) == 0 || errno == EEXIST,
               Darwin.mkdir(path, 0o700) == 0 {
                return
            }
        }
        try createPrivateDirectory(at: URL(fileURLWithPath: path, isDirectory: true))
    }

    static func createPrivateDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var written = 0
            while written < data.count {
                let bytesWritten = Darwin.write(descriptor, base.advanced(by: written), data.count - written)
                if bytesWritten > 0 {
                    written += bytesWritten
                } else if bytesWritten < 0, errno == EINTR {
                    continue
                } else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }

    static func isDirectory(atPath path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    static func listVisibleEntries(atPath path: String) -> [String]? {
        guard let dir = Darwin.opendir(path) else { return nil }
        defer { _ = Darwin.closedir(dir) }
        var names: [String] = []
        while let entry = Darwin.readdir(dir) {
            let nameLength = Int(entry.pointee.d_namlen)
            guard nameLength > 0 else { continue }
            let name: String = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: nameLength) { bytes in
                    if bytes[0] == 0x2E { return "" }
                    return String(decoding: UnsafeBufferPointer(start: bytes, count: nameLength), as: UTF8.self)
                }
            }
            if !name.isEmpty { names.append(name) }
        }
        return names
    }

    static func readBoundedRegularFile(atPath path: String, maximumBytes: Int) -> Data? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= Int64(maximumBytes)
        else { return nil }
        let expectedSize = Int(info.st_size)
        if expectedSize == 0 { return Data() }
        var data = Data(count: expectedSize)
        var offset = 0
        let readOK = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while offset < expectedSize {
                let bytesRead = Darwin.read(fd, base.advanced(by: offset), expectedSize - offset)
                if bytesRead > 0 {
                    offset += bytesRead
                } else if bytesRead == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard readOK else { return nil }
        if offset < expectedSize { data.removeSubrange(offset ..< expectedSize) }
        return data
    }

    static func writeBE32(_ value: UInt32, to dst: UnsafeMutableBufferPointer<UInt8>, at offset: Int) {
        dst[offset] = UInt8((value >> 24) & 0xFF)
        dst[offset + 1] = UInt8((value >> 16) & 0xFF)
        dst[offset + 2] = UInt8((value >> 8) & 0xFF)
        dst[offset + 3] = UInt8(value & 0xFF)
    }

    static func writeBE64(_ value: UInt64, to dst: UnsafeMutableBufferPointer<UInt8>, at offset: Int) {
        writeBE32(UInt32((value >> 32) & 0xFFFF_FFFF), to: dst, at: offset)
        writeBE32(UInt32(value & 0xFFFF_FFFF), to: dst, at: offset + 4)
    }

    static func readBE32(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }

    static func readBE64(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt64 {
        (UInt64(readBE32(bytes, at: offset)) << 32) | UInt64(readBE32(bytes, at: offset + 4))
    }

    static func fnv1a32(_ base: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        var hash: UInt32 = 0x811C_9DC5
        for index in 0 ..< count {
            hash ^= UInt32(base[index])
            hash = hash &* 0x0100_0193
        }
        return hash
    }
}
