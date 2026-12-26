import Darwin
import Foundation

/// Rejection reason returned when the unified drone machine gate refuses a sync or job.
enum DroneMachineGateError: Error, Equatable, Sendable {
    case workspaceLocked(activeJobId: String?, retryAfterMs: Int)
    case draining
    case invalidIdentifier

    /// Canonical wire error code matching `DroneWireErrorCode` in `Sources/Shared`.
    var wireErrorCode: String {
        switch self {
        case .workspaceLocked: "workspace_locked"
        case .draining: "drone_draining"
        case .invalidIdentifier: "invalid_identifier"
        }
    }

    /// Workspace locks are transient and retryable on this drone; draining requires rerouting.
    var isRetryable: Bool {
        switch self {
        case .workspaceLocked: true
        case .draining, .invalidIdentifier: false
        }
    }

    var retryAfterMs: Int? {
        switch self {
        case .workspaceLocked(_, let retryAfterMs): retryAfterMs
        case .draining, .invalidIdentifier: nil
        }
    }
}

/// Wire-exact heartbeat payload whose JSON matches `DroneHeartbeatBody`
/// (`{"status": "...", "active_job_id": "..."}`) while allowing `DroneSupport`
/// to compile independently of `Sources/Shared`.
struct DroneMachineHeartbeatPayload: Codable, Equatable, Sendable {
    let status: DroneControlMachineStatus
    let activeJobId: String?

    enum CodingKeys: String, CodingKey {
        case status
        case activeJobId = "active_job_id"
    }

    init(status: DroneControlMachineStatus, activeJobId: String? = nil) {
        self.status = status
        self.activeJobId = activeJobId
    }
}

/// Heartbeat snapshot produced on the 10-second machine heartbeat cadence (§7).
struct DroneMachineHeartbeatSnapshot: Codable, Equatable, Sendable {
    static let defaultIntervalSeconds: TimeInterval = 10
    static let defaultTimeoutSeconds: TimeInterval = 30

    let status: DroneControlMachineStatus
    let activeJobId: String?
    let drainRequested: Bool
    let lockedWorkspaceId: String?
    let timestamp: Date
    let nextHeartbeatAt: Date
    let intervalSeconds: TimeInterval

    private enum CodingKeys: String, CodingKey {
        case status
        case activeJobId = "active_job_id"
        case drainRequested = "drain_requested"
        case lockedWorkspaceId = "locked_workspace_id"
        case timestamp
        case nextHeartbeatAt = "next_heartbeat_at"
        case intervalSeconds = "interval_seconds"
    }

    var wirePayload: DroneMachineHeartbeatPayload {
        DroneMachineHeartbeatPayload(status: status, activeJobId: activeJobId)
    }
}

/// Point-in-time read-only snapshot of `DroneMachineStateGate`.
struct DroneMachineStateSnapshot: Equatable, Sendable {
    let status: DroneControlMachineStatus
    let activeJobId: String?
    let lockedWorkspaceId: String?
    let drainRequested: Bool
    let isAcceptingWork: Bool
    let operationStartedAt: Date?
    let lastTransitionAt: Date
    let lastHeartbeatAt: Date?
    let persistenceHealthy: Bool
}

/// On-disk schema for `machine-state.json` (`DronePaths.machineStateFile`).
/// Allows `drone status` to inspect persisted drain state and survives daemon restarts.
struct DronePersistedMachineState: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maximumFileBytes = 16 * 1_024

    let schemaVersion: Int
    let status: DroneControlMachineStatus
    let drainRequested: Bool
    let activeJobId: String?
    let lockedWorkspaceId: String?
    let updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case status
        case drainRequested = "drain_requested"
        case activeJobId = "active_job_id"
        case lockedWorkspaceId = "locked_workspace_id"
        case updatedAt = "updated_at"
    }

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        status: DroneControlMachineStatus,
        drainRequested: Bool,
        activeJobId: String? = nil,
        lockedWorkspaceId: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.status = status
        self.drainRequested = drainRequested
        self.activeJobId = activeJobId
        self.lockedWorkspaceId = lockedWorkspaceId
        self.updatedAt = updatedAt
    }

    func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw DroneWorkerError.invalidResponse
        }
        if let activeJobId {
            guard DroneMachineStateIdentifier.isValidJobId(activeJobId) else {
                throw DroneWorkerError.invalidResponse
            }
        }
        if let lockedWorkspaceId {
            guard DroneMachineStateIdentifier.isValidWorkspaceId(lockedWorkspaceId) else {
                throw DroneWorkerError.invalidResponse
            }
        }
        switch status {
        case .idle:
            guard !drainRequested, activeJobId == nil, lockedWorkspaceId == nil else {
                throw DroneWorkerError.invalidResponse
            }
        case .syncing:
            guard activeJobId == nil, lockedWorkspaceId != nil else {
                throw DroneWorkerError.invalidResponse
            }
        case .busy:
            guard activeJobId != nil, lockedWorkspaceId != nil else {
                throw DroneWorkerError.invalidResponse
            }
        case .draining:
            guard drainRequested, activeJobId == nil, lockedWorkspaceId == nil else {
                throw DroneWorkerError.invalidResponse
            }
        }
    }
}

private enum DroneMachineStateIdentifier {
    static let maxIdentifierBytes = 128

    static func isValidWorkspaceId(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1 ... maxIdentifierBytes).contains(bytes.count),
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !value.contains("..")
        else { return false }
        return bytes.allSatisfy { isASCIIAlphaNum($0) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    static func isValidJobId(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1 ... maxIdentifierBytes).contains(bytes.count),
              !bytes.contains(0)
        else { return false }
        return bytes.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }
}

/// Thread-safe unified machine state machine and workspace-lock gate for a Drone worker (§7).
///
/// Serializes conflicting work on each workspace. Drain blocks new work across the machine.
final class DroneMachineStateGate: @unchecked Sendable {
    static let heartbeatIntervalSeconds: TimeInterval = 10
    static let heartbeatTimeoutSeconds: TimeInterval = 30
    static let defaultSyncRetryAfterMs = 2_000
    static let defaultJobRetryAfterMs = 5_000
    static let maxRetryAfterMs = 3_600_000

    let heartbeatIntervalSeconds: TimeInterval

    private struct Reservation {
        let workspace: String
        let job: String?
        let began: Date
        let isWorkspaceAccess: Bool
    }
    private var reservations: [Reservation] = []
    private let maximumOperations: Int
    private let persistenceQueue = DispatchQueue(label: "app.blau.drone.machine-state")
    private var pendingPersistence: DronePersistedMachineState?
    private let lock = NSLock()
    private let persistenceURL: URL?
    private let syncRetryAfterMs: Int
    private let jobRetryAfterMs: Int

    private var currentStatus: DroneControlMachineStatus
    private var currentActiveJobId: String?
    private var currentLockedWorkspaceId: String?
    private var drainRequested: Bool
    private var operationStartedAt: Date?
    private var lastTransitionAt: Date
    private var lastHeartbeatAt: Date?
    private var persistenceHealthy = true

    init(
        persistenceURL: URL? = nil,
        drainRequested: Bool = false,
        maximumOperations: Int = 32,
        syncRetryAfterMs: Int = DroneMachineStateGate.defaultSyncRetryAfterMs,
        jobRetryAfterMs: Int = DroneMachineStateGate.defaultJobRetryAfterMs,
        heartbeatIntervalSeconds: TimeInterval = DroneMachineStateGate.heartbeatIntervalSeconds,
        now: Date = Date()
    ) {
        self.maximumOperations = min(32, max(1, maximumOperations))
        self.persistenceURL = persistenceURL?.standardizedFileURL
        self.syncRetryAfterMs = Self.clampedRetryAfterMs(syncRetryAfterMs)
        self.jobRetryAfterMs = Self.clampedRetryAfterMs(jobRetryAfterMs)
        self.heartbeatIntervalSeconds = Self.clampedHeartbeatInterval(heartbeatIntervalSeconds)
        self.drainRequested = drainRequested
        self.currentStatus = drainRequested ? .draining : .idle
        self.lastTransitionAt = now
    }

    /// Loads persisted drain state from `persistenceURL` (if present), recovers into a clean
    /// `.idle` or `.draining` state (never carrying stale locks from a prior process), and
    /// atomically persists the recovered state.
    static func restore(
        persistenceURL: URL,
        syncRetryAfterMs: Int = defaultSyncRetryAfterMs,
        jobRetryAfterMs: Int = defaultJobRetryAfterMs,
        heartbeatIntervalSeconds: TimeInterval = heartbeatIntervalSeconds,
        now: Date = Date()
    ) throws -> DroneMachineStateGate {
        let persisted = try readPersistedState(at: persistenceURL)
        let shouldDrain = persisted?.drainRequested ?? false
        let gate = DroneMachineStateGate(
            persistenceURL: persistenceURL,
            drainRequested: shouldDrain,
            syncRetryAfterMs: syncRetryAfterMs,
            jobRetryAfterMs: jobRetryAfterMs,
            heartbeatIntervalSeconds: heartbeatIntervalSeconds,
            now: now
        )
        try gate.persist()
        return gate
    }

    /// Safely reads `machine-state.json` for inspection (e.g. `drone status`).
    /// Returns `nil` when the file does not exist; throws on symlinks, bad ownership/permissions,
    /// oversized files, or schema/invariant violations.
    static func readPersistedState(at url: URL) throws -> DronePersistedMachineState? {
        let standardized = url.standardizedFileURL
        var linkInfo = stat()
        if lstat(standardized.path, &linkInfo) != 0 {
            if errno == ENOENT { return nil }
            throw DroneWorkerError.unsafeFile
        }
        guard (linkInfo.st_mode & S_IFMT) == S_IFREG,
              linkInfo.st_uid == getuid(),
              (linkInfo.st_mode & 0o077) == 0,
              linkInfo.st_size > 0,
              linkInfo.st_size <= DronePersistedMachineState.maximumFileBytes
        else { throw DroneWorkerError.unsafeFile }

        let descriptor = open(standardized.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw DroneWorkerError.unsafeFile
        }
        defer { _ = Darwin.close(descriptor) }

        var openInfo = stat()
        guard fstat(descriptor, &openInfo) == 0,
              (openInfo.st_mode & S_IFMT) == S_IFREG,
              openInfo.st_uid == getuid(),
              (openInfo.st_mode & 0o077) == 0,
              openInfo.st_size > 0,
              openInfo.st_size <= DronePersistedMachineState.maximumFileBytes
        else { throw DroneWorkerError.unsafeFile }

        let expectedBytes = Int(openInfo.st_size)
        var data = Data()
        data.reserveCapacity(expectedBytes)
        var buffer = [UInt8](repeating: 0, count: min(4_096, expectedBytes))
        while data.count <= DronePersistedMachineState.maximumFileBytes {
            let remaining = DronePersistedMachineState.maximumFileBytes + 1 - data.count
            let bytesRead = Darwin.read(descriptor, &buffer, min(buffer.count, remaining))
            if bytesRead < 0, errno == EINTR { continue }
            guard bytesRead >= 0 else { throw DroneWorkerError.operationFailed }
            if bytesRead == 0 { break }
            data.append(contentsOf: buffer.prefix(bytesRead))
        }
        guard !data.isEmpty, data.count <= DronePersistedMachineState.maximumFileBytes else {
            throw DroneWorkerError.unsafeFile
        }
        let decoded: DronePersistedMachineState
        do {
            decoded = try JSONDecoder().decode(DronePersistedMachineState.self, from: data)
        } catch {
            throw DroneWorkerError.invalidResponse
        }
        try decoded.validate()
        return decoded
    }

    var status: DroneControlMachineStatus {
        lock.withLock { currentStatus }
    }

    var activeJobId: String? {
        lock.withLock { currentActiveJobId }
    }

    var lockedWorkspaceId: String? {
        lock.withLock { currentLockedWorkspaceId }
    }

    var isDrainRequested: Bool {
        lock.withLock { drainRequested }
    }

    var isAcceptingWork: Bool {
        lock.withLock { isAcceptingWorkLocked }
    }

    var isPersistenceHealthy: Bool {
        lock.withLock { persistenceHealthy }
    }

    func snapshot() -> DroneMachineStateSnapshot {
        lock.withLock { snapshotLocked() }
    }

    func tryBeginSync(workspaceId: String, now: Date = Date()) -> Result<DroneMachineStateSnapshot, DroneMachineGateError> {
        reserve(workspace: workspaceId, job: nil, now: now)
    }

    @discardableResult
    func finishSync(workspaceId: String, now: Date = Date()) -> Bool {
        finish(now: now) { Self.sameWorkspace($0.workspace, workspaceId) && $0.job == nil }
    }

    func tryBeginJob(jobId: String, workspaceId: String, now: Date = Date()) -> Result<DroneMachineStateSnapshot, DroneMachineGateError> {
        guard DroneMachineStateIdentifier.isValidJobId(jobId) else { return .failure(.invalidIdentifier) }
        return reserve(workspace: workspaceId, job: jobId, now: now)
    }

    @discardableResult
    func finishJob(jobId: String, now: Date = Date()) -> Bool {
        finish(now: now) { $0.job == jobId }
    }

    /// A terminal open or file operation may accompany an existing job. A sync
    /// must wait until every operation using the same checkout has released it.
    func tryBeginWorkspaceAccess(id: UUID, workspaceId: String, now: Date = Date()) -> Result<DroneMachineStateSnapshot, DroneMachineGateError> {
        reserve(workspace: workspaceId, job: id.uuidString, now: now, isWorkspaceAccess: true)
    }

    private func reserve(workspace: String, job: String?, now: Date, isWorkspaceAccess: Bool = false, adopting: Bool = false) -> Result<DroneMachineStateSnapshot, DroneMachineGateError> {
        guard DroneMachineStateIdentifier.isValidWorkspaceId(workspace) else { return .failure(.invalidIdentifier) }
        return transition {
            if drainRequested && !adopting { return .failure(.draining) }
            let conflict = reservations.first { existing in
                if job != nil && existing.job == job { return true }
                guard Self.sameWorkspace(existing.workspace, workspace) else { return false }
                if existing.job == nil || job == nil { return true }
                return !isWorkspaceAccess && !existing.isWorkspaceAccess
            }
            if let blocker = conflict ?? (reservations.count >= maximumOperations ? reservations.first : nil) {
                return .failure(.workspaceLocked(activeJobId: blocker.job, retryAfterMs: blocker.job == nil ? syncRetryAfterMs : jobRetryAfterMs))
            }
            reservations.append(Reservation(workspace: workspace, job: job, began: now, isWorkspaceAccess: isWorkspaceAccess))
            recompute(now: now)
            return .success(snapshotLocked())
        }
    }

    func adoptExistingJob(jobId: String, workspaceId: String) throws {
        guard DroneMachineStateIdentifier.isValidJobId(jobId) else { throw DroneMachineGateError.invalidIdentifier }
        _ = try reserve(workspace: workspaceId, job: jobId, now: Date(), adopting: true).get()
    }

    private static func sameWorkspace(_ lhs: String, _ rhs: String) -> Bool {
        lhs == rhs || (UUID(uuidString: lhs) != nil && lhs.caseInsensitiveCompare(rhs) == .orderedSame)
    }

    private func finish(now: Date, matching predicate: (Reservation) -> Bool) -> Bool {
        transition {
            guard let index = reservations.firstIndex(where: predicate) else { return false }
            reservations.remove(at: index)
            recompute(now: now)
            return true
        }
    }

    private func recompute(now: Date) {
        let primary = reservations.first(where: { $0.job != nil }) ?? reservations.first
        currentActiveJobId = primary?.job
        currentLockedWorkspaceId = primary?.workspace
        operationStartedAt = primary?.began
        currentStatus = primary.map { $0.job == nil ? .syncing : .busy } ?? (drainRequested ? .draining : .idle)
        lastTransitionAt = now
        persistBestEffortLocked(updatedAt: now)
    }

    var activeJobIDs: [String] { lock.withLock { reservations.compactMap(\.job) } }
    var occupiedWorkspaces: [String] { lock.withLock { reservations.map(\.workspace) } }

    /// Requests maintenance drain.
    /// - If currently `.idle`, transitions immediately to `.draining`.
    /// - If currently `.busy` or `.syncing`, remains active until the current work finishes
    ///   and then transitions directly to `.draining`, while immediately refusing all new work.
    @discardableResult
    func drain(now: Date = Date()) -> DroneMachineStateSnapshot {
        transition {
            drainRequested = true
            if currentStatus == .idle {
                currentStatus = .draining
                lastTransitionAt = now
            }
            persistBestEffortLocked(updatedAt: now)
            return snapshotLocked()
        }
    }

    /// Clears a maintenance drain request.
    /// If currently `.draining`, transitions back to `.idle`.
    @discardableResult
    func resume(now: Date = Date()) -> DroneMachineStateSnapshot {
        transition {
            drainRequested = false
            if currentStatus == .draining {
                currentStatus = .idle
                lastTransitionAt = now
            }
            persistBestEffortLocked(updatedAt: now)
            return snapshotLocked()
        }
    }

    /// Produces a heartbeat snapshot carrying `status` and `activeJobId` on the configured
    /// 10-second cadence and updates the last-heartbeat timestamp.
    func heartbeatSnapshot(now: Date = Date()) -> DroneMachineHeartbeatSnapshot {
        lock.withLock {
            lastHeartbeatAt = now
            return DroneMachineHeartbeatSnapshot(
                status: currentStatus,
                activeJobId: currentActiveJobId,
                drainRequested: drainRequested,
                lockedWorkspaceId: currentLockedWorkspaceId,
                timestamp: now,
                nextHeartbeatAt: now.addingTimeInterval(heartbeatIntervalSeconds),
                intervalSeconds: heartbeatIntervalSeconds
            )
        }
    }

    /// Returns `true` when no heartbeat has been emitted yet or the 10-second interval has elapsed.
    func isHeartbeatDue(now: Date = Date()) -> Bool {
        lock.withLock {
            guard let lastHeartbeatAt else { return true }
            return now.timeIntervalSince(lastHeartbeatAt) >= heartbeatIntervalSeconds
        }
    }

    /// Time remaining until the next heartbeat should be emitted (`0` when immediately due).
    func nextHeartbeatDelay(now: Date = Date()) -> TimeInterval {
        lock.withLock {
            guard let lastHeartbeatAt else { return 0 }
            let remaining = lastHeartbeatAt
                .addingTimeInterval(heartbeatIntervalSeconds)
                .timeIntervalSince(now)
            return min(heartbeatIntervalSeconds, max(0, remaining))
        }
    }

    /// Explicitly persists the current machine state atomically to disk when configured.
    func persist(now: Date = Date()) throws {
        guard let persistenceURL else { return }
        try persistenceQueue.sync {
            let record = lock.withLock { persistedSnapshot(now) }
            do {
                try Self.write(record, to: persistenceURL)
                lock.withLock { persistenceHealthy = true }
            } catch {
                lock.withLock { persistenceHealthy = false }
                throw error
            }
        }
    }

    private var isAcceptingWorkLocked: Bool { !drainRequested && reservations.count < maximumOperations }

    private func transition<T>(_ mutate: () -> T) -> T {
        guard let persistenceURL else { return lock.withLock(mutate) }
        return persistenceQueue.sync {
            let (result, record) = lock.withLock {
                let result = mutate()
                defer { pendingPersistence = nil }
                return (result, pendingPersistence)
            }
            if let record {
                let succeeded = (try? Self.write(record, to: persistenceURL)) != nil
                lock.withLock { persistenceHealthy = succeeded }
            }
            return result
        }
    }

    private func snapshotLocked() -> DroneMachineStateSnapshot {
        DroneMachineStateSnapshot(
            status: currentStatus,
            activeJobId: currentActiveJobId,
            lockedWorkspaceId: currentLockedWorkspaceId,
            drainRequested: drainRequested,
            isAcceptingWork: isAcceptingWorkLocked,
            operationStartedAt: operationStartedAt,
            lastTransitionAt: lastTransitionAt,
            lastHeartbeatAt: lastHeartbeatAt,
            persistenceHealthy: persistenceHealthy
        )
    }

    private func persistBestEffortLocked(updatedAt: Date) {
        if persistenceURL != nil { pendingPersistence = persistedSnapshot(updatedAt) }
    }

    private func persistedSnapshot(_ now: Date) -> DronePersistedMachineState {
        DronePersistedMachineState(status: currentStatus, drainRequested: drainRequested, activeJobId: currentActiveJobId,
                                   lockedWorkspaceId: currentLockedWorkspaceId, updatedAt: now)
    }

    private static func write(_ persisted: DronePersistedMachineState, to url: URL) throws {
        let parent = url.deletingLastPathComponent()
        var parentInfo = stat()
        if lstat(parent.path, &parentInfo) == 0 {
            guard (parentInfo.st_mode & S_IFMT) == S_IFDIR, parentInfo.st_uid == getuid() else {
                throw DroneWorkerError.unsafeFile
            }
        } else if errno == ENOENT {
            try DroneFileSystem.ensurePrivateDirectory(parent)
        } else {
            throw DroneWorkerError.unsafeFile
        }

        var existingInfo = stat()
        if lstat(url.path, &existingInfo) == 0 {
            guard (existingInfo.st_mode & S_IFMT) == S_IFREG, existingInfo.st_uid == getuid() else {
                throw DroneWorkerError.unsafeFile
            }
        } else if errno != ENOENT {
            throw DroneWorkerError.unsafeFile
        }

        let record = persisted
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record)
        guard data.count <= DronePersistedMachineState.maximumFileBytes else {
            throw DroneWorkerError.invalidResponse
        }
        try DroneFileSystem.writeAtomically(data, to: url, mode: 0o600)
    }

    private static func clampedRetryAfterMs(_ value: Int) -> Int {
        min(maxRetryAfterMs, max(1, value))
    }

    private static func clampedHeartbeatInterval(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite, value > 0 else { return heartbeatIntervalSeconds }
        return min(300, max(1, value))
    }
}
