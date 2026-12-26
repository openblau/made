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
/// Enforces a single atomic gate across syncing, job execution, and maintenance draining:
/// - `tryBeginSync` and `tryBeginJob` succeed ONLY when the drone is `.idle` and not draining.
/// - While `.busy` or `.syncing`, all competing syncs and jobs are rejected with `.workspaceLocked`
///   (or `.draining` if a drain has been requested).
/// - Calling `drain()` while `.idle` transitions immediately to `.draining`; calling `drain()`
///   while `.busy` or `.syncing` lets the active operation finish and then atomically transitions
///   directly to `.draining` without ever passing through `.idle`.
/// - Optionally persists state atomically to `machine-state.json` (`0o600`) so `drone status`
///   and daemon restarts observe drain state reliably.
final class DroneMachineStateGate: @unchecked Sendable {
    static let heartbeatIntervalSeconds: TimeInterval = 10
    static let heartbeatTimeoutSeconds: TimeInterval = 30
    static let defaultSyncRetryAfterMs = 2_000
    static let defaultJobRetryAfterMs = 5_000
    static let maxRetryAfterMs = 3_600_000

    let heartbeatIntervalSeconds: TimeInterval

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
        syncRetryAfterMs: Int = DroneMachineStateGate.defaultSyncRetryAfterMs,
        jobRetryAfterMs: Int = DroneMachineStateGate.defaultJobRetryAfterMs,
        heartbeatIntervalSeconds: TimeInterval = DroneMachineStateGate.heartbeatIntervalSeconds,
        now: Date = Date()
    ) {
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

    /// Acquires the unified gate for a `toolSync` operation.
    /// Succeeds ONLY when the machine is `.idle` and not draining.
    func tryBeginSync(
        workspaceId: String,
        now: Date = Date()
    ) -> Result<DroneMachineStateSnapshot, DroneMachineGateError> {
        guard DroneMachineStateIdentifier.isValidWorkspaceId(workspaceId) else {
            return .failure(.invalidIdentifier)
        }
        return lock.withLock {
            if let rejection = rejectionForNewWorkLocked() {
                return .failure(rejection)
            }
            currentStatus = .syncing
            currentActiveJobId = nil
            currentLockedWorkspaceId = workspaceId
            operationStartedAt = now
            lastTransitionAt = now
            persistBestEffortLocked(updatedAt: now)
            return .success(snapshotLocked())
        }
    }

    /// Releases the sync lock for `workspaceId`, transitioning `.syncing` -> `.idle`
    /// (or directly to `.draining` if `drain()` was requested mid-sync).
    @discardableResult
    func finishSync(workspaceId: String, now: Date = Date()) -> Bool {
        lock.withLock {
            guard currentStatus == .syncing, currentLockedWorkspaceId == workspaceId else {
                return false
            }
            currentLockedWorkspaceId = nil
            operationStartedAt = nil
            currentStatus = drainRequested ? .draining : .idle
            lastTransitionAt = now
            persistBestEffortLocked(updatedAt: now)
            return true
        }
    }

    /// Acquires the unified gate for an active job.
    /// Succeeds ONLY when the machine is `.idle` and not draining; atomically sets
    /// `status = .busy`, `activeJobId`, and `lockedWorkspaceId`.
    func tryBeginJob(
        jobId: String,
        workspaceId: String,
        now: Date = Date()
    ) -> Result<DroneMachineStateSnapshot, DroneMachineGateError> {
        guard DroneMachineStateIdentifier.isValidJobId(jobId),
              DroneMachineStateIdentifier.isValidWorkspaceId(workspaceId)
        else {
            return .failure(.invalidIdentifier)
        }
        return lock.withLock {
            if let rejection = rejectionForNewWorkLocked() {
                return .failure(rejection)
            }
            currentStatus = .busy
            currentActiveJobId = jobId
            currentLockedWorkspaceId = workspaceId
            operationStartedAt = now
            lastTransitionAt = now
            persistBestEffortLocked(updatedAt: now)
            return .success(snapshotLocked())
        }
    }

    /// A verified detached process owns its slot even while admissions are drained.
    func adoptExistingJob(jobId: String, workspaceId: String) throws {
        guard DroneMachineStateIdentifier.isValidJobId(jobId), DroneMachineStateIdentifier.isValidWorkspaceId(workspaceId) else {
            throw DroneMachineGateError.invalidIdentifier
        }
        try lock.withLock {
            guard currentStatus == .idle || currentStatus == .draining else {
                throw DroneMachineGateError.workspaceLocked(activeJobId: currentActiveJobId, retryAfterMs: Self.defaultSyncRetryAfterMs)
            }
            let now = Date()
            currentStatus = .busy
            currentActiveJobId = jobId
            currentLockedWorkspaceId = workspaceId
            operationStartedAt = now
            lastTransitionAt = now
            persistBestEffortLocked(updatedAt: now)
        }
    }

    /// Releases the active job and workspace lock for `jobId`, transitioning `.busy` -> `.idle`
    /// (or directly to `.draining` if `drain()` was requested while the job was running).
    @discardableResult
    func finishJob(jobId: String, now: Date = Date()) -> Bool {
        lock.withLock {
            guard currentStatus == .busy, currentActiveJobId == jobId else {
                return false
            }
            currentActiveJobId = nil
            currentLockedWorkspaceId = nil
            operationStartedAt = nil
            currentStatus = drainRequested ? .draining : .idle
            lastTransitionAt = now
            persistBestEffortLocked(updatedAt: now)
            return true
        }
    }

    /// Requests maintenance drain.
    /// - If currently `.idle`, transitions immediately to `.draining`.
    /// - If currently `.busy` or `.syncing`, remains active until the current work finishes
    ///   and then transitions directly to `.draining`, while immediately refusing all new work.
    @discardableResult
    func drain(now: Date = Date()) -> DroneMachineStateSnapshot {
        lock.withLock {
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
        lock.withLock {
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
        try lock.withLock {
            try persistLocked(updatedAt: now)
        }
    }

    // MARK: - Locked helpers

    private var isAcceptingWorkLocked: Bool {
        currentStatus == .idle
            && !drainRequested
            && currentActiveJobId == nil
            && currentLockedWorkspaceId == nil
    }

    private func rejectionForNewWorkLocked() -> DroneMachineGateError? {
        if drainRequested || currentStatus == .draining {
            return .draining
        }
        switch currentStatus {
        case .idle:
            guard currentActiveJobId == nil, currentLockedWorkspaceId == nil else {
                return .workspaceLocked(activeJobId: currentActiveJobId, retryAfterMs: jobRetryAfterMs)
            }
            return nil
        case .syncing:
            return .workspaceLocked(activeJobId: nil, retryAfterMs: syncRetryAfterMs)
        case .busy:
            return .workspaceLocked(activeJobId: currentActiveJobId, retryAfterMs: jobRetryAfterMs)
        case .draining:
            return .draining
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
        do {
            try persistLocked(updatedAt: updatedAt)
        } catch {
            persistenceHealthy = false
        }
    }

    private func persistLocked(updatedAt: Date) throws {
        guard let url = persistenceURL else { return }
        let parent = url.deletingLastPathComponent()
        var parentInfo = stat()
        if lstat(parent.path, &parentInfo) == 0 {
            guard (parentInfo.st_mode & S_IFMT) == S_IFDIR, parentInfo.st_uid == getuid() else {
                persistenceHealthy = false
                throw DroneWorkerError.unsafeFile
            }
        } else if errno == ENOENT {
            try DroneFileSystem.ensurePrivateDirectory(parent)
        } else {
            persistenceHealthy = false
            throw DroneWorkerError.unsafeFile
        }

        var existingInfo = stat()
        if lstat(url.path, &existingInfo) == 0 {
            guard (existingInfo.st_mode & S_IFMT) == S_IFREG, existingInfo.st_uid == getuid() else {
                persistenceHealthy = false
                throw DroneWorkerError.unsafeFile
            }
        } else if errno != ENOENT {
            persistenceHealthy = false
            throw DroneWorkerError.unsafeFile
        }

        let record = DronePersistedMachineState(
            status: currentStatus,
            drainRequested: drainRequested,
            activeJobId: currentActiveJobId,
            lockedWorkspaceId: currentLockedWorkspaceId,
            updatedAt: updatedAt
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(record)
        guard data.count <= DronePersistedMachineState.maximumFileBytes else {
            persistenceHealthy = false
            throw DroneWorkerError.invalidResponse
        }
        try DroneFileSystem.writeAtomically(data, to: url, mode: 0o600)
        persistenceHealthy = true
    }

    private static func clampedRetryAfterMs(_ value: Int) -> Int {
        min(maxRetryAfterMs, max(1, value))
    }

    private static func clampedHeartbeatInterval(_ value: TimeInterval) -> TimeInterval {
        guard value.isFinite, value > 0 else { return heartbeatIntervalSeconds }
        return min(300, max(1, value))
    }
}
