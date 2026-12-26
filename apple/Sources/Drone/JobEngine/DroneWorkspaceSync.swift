import CryptoKit
import Darwin
import Foundation

// MARK: - Errors

enum DroneWorkspaceSyncError: Error, Equatable, Sendable {
    case workspaceLocked(workspaceId: String, retryAfterMs: Int, activeJobId: String? = nil)
    case tipMismatch(expected: String, actual: String?)
    case bundleApplyFailed(reason: String)
    case syncRequired(workspaceId: String)
    case droneDraining
    case invalidRequest(reason: String)

    var wireErrorCode: String {
        switch self {
        case .workspaceLocked: DroneWireErrorCode.workspaceLocked
        case .tipMismatch: DroneWireErrorCode.tipMismatch
        case .bundleApplyFailed: DroneWireErrorCode.bundleApplyFailed
        case .syncRequired: DroneWireErrorCode.syncRequired
        case .droneDraining: DroneWireErrorCode.droneDraining
        case .invalidRequest: "malformedMessage"
        }
    }

    var isRetryable: Bool {
        switch self {
        case .workspaceLocked, .droneDraining: true
        case .tipMismatch, .bundleApplyFailed, .syncRequired, .invalidRequest: false
        }
    }

    var retryAfterMs: Int? {
        guard case .workspaceLocked(_, let retryAfterMs, _) = self else { return nil }
        return min(max(0, retryAfterMs), DroneLimits.maxRetryAfterMs)
    }

    var errorBody: DroneErrorBody {
        DroneErrorBody(code: wireErrorCode, retryable: isRetryable, retryAfterMs: retryAfterMs)
    }
}

// MARK: - Unified Lock & Busy Gate

enum DroneWorkspaceLockDecision: Equatable, Sendable {
    case acquired
    case locked(retryAfterMs: Int, activeJobId: String? = nil)
    case draining
}

protocol DroneWorkspaceLockGate: Sendable {
    func acquireSyncLock(for workspaceId: String) async -> DroneWorkspaceLockDecision
    func releaseSyncLock(for workspaceId: String) async
}

/// Single-gate actor backed by `DroneMachineStateMachine` (§7): workspace lock
/// and busy/syncing/draining flags are enforced atomically in one gate so a busy,
/// syncing, or draining drone never accepts overlapping syncs or jobs.
actor DroneMachineLockGate: DroneWorkspaceLockGate {
    private var machine: DroneMachineStateMachine
    private let retryAfterMs: Int

    init(
        initialState: DroneMachineStateMachine = DroneMachineStateMachine(),
        retryAfterMs: Int = DroneWorkspaceLockRetryPolicy.defaultRetryAfterMs
    ) {
        self.machine = initialState
        self.retryAfterMs = DroneWorkspaceLockRetryPolicy.clampRetryAfterMs(retryAfterMs)
    }

    var status: DroneMachineStatus { machine.status }
    var activeJobId: String? { machine.activeJobId }
    var lockedWorkspaceId: String? { machine.lockedWorkspaceId }
    var drainRequested: Bool { machine.drainRequested }
    var isAcceptingWork: Bool { machine.isAcceptingWork }
    var heartbeatBody: DroneHeartbeatBody { machine.heartbeatBody }
    var stateSnapshot: DroneMachineStateMachine { machine }

    func acquireSyncLock(for workspaceId: String) -> DroneWorkspaceLockDecision {
        if machine.drainRequested || machine.status == .draining { return .draining }
        guard machine.status == .idle, machine.activeJobId == nil, machine.lockedWorkspaceId == nil else {
            return .locked(retryAfterMs: retryAfterMs, activeJobId: machine.activeJobId)
        }
        do {
            try machine.beginSync(workspaceId: workspaceId)
            return .acquired
        } catch {
            return .locked(retryAfterMs: retryAfterMs, activeJobId: machine.activeJobId)
        }
    }

    func releaseSyncLock(for workspaceId: String) {
        guard machine.lockedWorkspaceId == workspaceId, machine.activeJobId == nil else { return }
        machine.finishSync()
    }

    func beginJob(jobId: String, workspaceId: String) throws {
        if machine.drainRequested || machine.status == .draining { throw DroneWorkspaceSyncError.droneDraining }
        guard machine.status == .idle, machine.activeJobId == nil, machine.lockedWorkspaceId == nil else {
            throw DroneWorkspaceSyncError.workspaceLocked(
                workspaceId: workspaceId, retryAfterMs: retryAfterMs, activeJobId: machine.activeJobId
            )
        }
        do {
            try machine.beginJob(jobId: jobId, workspaceId: workspaceId)
        } catch {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Invalid job or workspace identifier.")
        }
    }

    func finishJob(jobId: String) { machine.finishJob(jobId: jobId) }
    func drain() { machine.drain() }
    func resume() { machine.resume() }
}

/// Closure-backed workspace lock gate for callers with external job tracking.
struct DroneClosureWorkspaceLockGate: DroneWorkspaceLockGate {
    private let retryAfterMs: Int
    private let isDraining: @Sendable () async -> Bool
    private let lockProbe: @Sendable (String) async -> (locked: Bool, activeJobId: String?)

    init(
        retryAfterMs: Int = DroneWorkspaceLockRetryPolicy.defaultRetryAfterMs,
        isDraining: @escaping @Sendable () async -> Bool = { false },
        activeJobForWorkspace: @escaping @Sendable (String) async -> String?
    ) {
        self.retryAfterMs = DroneWorkspaceLockRetryPolicy.clampRetryAfterMs(retryAfterMs)
        self.isDraining = isDraining
        self.lockProbe = { workspaceId in
            let jobId = await activeJobForWorkspace(workspaceId)
            return (jobId != nil, jobId)
        }
    }

    init(
        retryAfterMs: Int = DroneWorkspaceLockRetryPolicy.defaultRetryAfterMs,
        isDraining: @escaping @Sendable () async -> Bool = { false },
        isLocked: @escaping @Sendable (String) async -> Bool
    ) {
        self.retryAfterMs = DroneWorkspaceLockRetryPolicy.clampRetryAfterMs(retryAfterMs)
        self.isDraining = isDraining
        self.lockProbe = { workspaceId in (await isLocked(workspaceId), nil) }
    }

    func acquireSyncLock(for workspaceId: String) async -> DroneWorkspaceLockDecision {
        if await isDraining() { return .draining }
        let probe = await lockProbe(workspaceId)
        if probe.locked { return .locked(retryAfterMs: retryAfterMs, activeJobId: probe.activeJobId) }
        return .acquired
    }

    func releaseSyncLock(for workspaceId: String) async {}
}

// MARK: - Retry Policy

struct DroneWorkspaceLockRetryPolicy: Equatable, Sendable {
    static let defaultRetryAfterMs = 1_000
    static let minRetryAfterMs = 500
    static let maxRetryAfterMs = 2_000
    static let `default` = DroneWorkspaceLockRetryPolicy()

    let maxAttempts: Int
    let initialDelayMs: Int
    let maxDelayMs: Int
    let backoffMultiplier: Double

    init(maxAttempts: Int = 5, initialDelayMs: Int = 500, maxDelayMs: Int = 2_000, backoffMultiplier: Double = 1.5) {
        self.maxAttempts = max(1, min(maxAttempts, 32))
        self.initialDelayMs = max(1, min(initialDelayMs, DroneLimits.maxRetryAfterMs))
        self.maxDelayMs = max(self.initialDelayMs, min(maxDelayMs, DroneLimits.maxRetryAfterMs))
        self.backoffMultiplier = backoffMultiplier.isFinite && backoffMultiplier >= 1.0
            ? min(backoffMultiplier, 4.0)
            : 1.0
    }

    static func clampRetryAfterMs(_ value: Int) -> Int {
        min(max(minRetryAfterMs, value), maxRetryAfterMs)
    }

    func delayMilliseconds(forAttempt attempt: Int, serverRetryAfterMs: Int?) -> Int {
        if let serverRetryAfterMs, serverRetryAfterMs > 0 {
            return min(serverRetryAfterMs, maxDelayMs)
        }
        let exponent = max(0, min(attempt, 20))
        let scaled = Double(initialDelayMs) * pow(backoffMultiplier, Double(exponent))
        guard scaled.isFinite else { return maxDelayMs }
        return min(max(initialDelayMs, Int(scaled.rounded())), maxDelayMs)
    }
}

// MARK: - Models & Configuration

struct DroneSyncedWorkspaceRecord: Codable, Equatable, Hashable, Sendable {
    let workspaceId: String
    let tip: String
    let syncedAt: Date
    let generation: UInt64
    let worktreeURL: URL
    let mirrorURL: URL
    let objectCount: Int

    private enum CodingKeys: String, CodingKey {
        case workspaceId = "workspace_id", tip, syncedAt = "synced_at", generation
        case worktreeURL = "worktree_url", mirrorURL = "mirror_url", objectCount = "object_count"
    }
}

enum DroneWorkspaceSyncResponse: Equatable, Sendable {
    case chunkAck(DroneToolSyncChunkAck)
    case completed(DroneToolSyncResult)
}

struct DroneWorkspaceSyncConfiguration: Equatable, Sendable {
    static let `default` = DroneWorkspaceSyncConfiguration()

    var gitExecutablePath: String
    var zstdExecutablePath: String?
    var maxBundleBytes: Int
    var subprocessTimeout: TimeInterval
    var pendingTransferTimeout: TimeInterval
    var maxPendingTransfers: Int
    var defaultRetryAfterMs: Int

    init(
        gitExecutablePath: String = "/usr/bin/git",
        zstdExecutablePath: String? = nil,
        maxBundleBytes: Int = DroneLimits.maxToolSyncTotalBytes,
        subprocessTimeout: TimeInterval = 120,
        pendingTransferTimeout: TimeInterval = 300,
        maxPendingTransfers: Int = 4,
        defaultRetryAfterMs: Int = DroneWorkspaceLockRetryPolicy.defaultRetryAfterMs
    ) {
        self.gitExecutablePath = gitExecutablePath
        self.zstdExecutablePath = zstdExecutablePath
        self.maxBundleBytes = max(1, min(maxBundleBytes, DroneLimits.maxToolSyncTotalBytes))
        self.subprocessTimeout = subprocessTimeout.isFinite ? max(1, min(subprocessTimeout, 600)) : 120
        self.pendingTransferTimeout = pendingTransferTimeout.isFinite
            ? max(5, min(pendingTransferTimeout, 3_600))
            : 300
        self.maxPendingTransfers = max(1, min(maxPendingTransfers, 16))
        self.defaultRetryAfterMs = DroneWorkspaceLockRetryPolicy.clampRetryAfterMs(defaultRetryAfterMs)
    }
}

// MARK: - DroneWorkspaceSyncEngine

actor DroneWorkspaceSyncEngine {
    private static let mirrorDirectoryName = "mirror.git"
    private static let worktreeDirectoryName = "worktree"
    private static let stagingDirectoryName = ".sync-tmp"

    private struct PendingTransfer {
        let transferId: UUID
        let workspaceId: String
        let tip: String
        let baseRef: String?
        let compression: DroneBundleCompression
        let totalChunks: Int
        let expectedTotalBytes: Int?
        let expectedSHA256: String?
        let stagingDirectory: URL
        let payloadFileURL: URL
        var nextChunkIndex = 0
        var receivedBytes = 0
        var hasher = SHA256()
        var updatedAt: Date
    }

    let workspacesRoot: URL
    let lockGate: any DroneWorkspaceLockGate
    let configuration: DroneWorkspaceSyncConfiguration

    private let now: @Sendable () -> Date
    private let onBeforeLockRelease: (@Sendable (DroneSyncedWorkspaceRecord) async -> Void)?
    private var synced: [String: DroneSyncedWorkspaceRecord] = [:]
    private var syncingWorkspaces: Set<String> = []
    private var pendingTransfers: [UUID: PendingTransfer] = [:]

    init(
        workspacesRoot: URL,
        lockGate: any DroneWorkspaceLockGate = DroneMachineLockGate(),
        configuration: DroneWorkspaceSyncConfiguration = .default,
        now: @escaping @Sendable () -> Date = { Date() },
        onBeforeLockRelease: (@Sendable (DroneSyncedWorkspaceRecord) async -> Void)? = nil
    ) throws {
        try DroneSyncFileSystem.ensurePrivateDirectory(workspacesRoot)
        let canonical = workspacesRoot.standardizedFileURL.resolvingSymlinksInPath()
        try DroneSyncFileSystem.ensurePrivateDirectory(
            canonical.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
        )
        self.workspacesRoot = canonical
        self.lockGate = lockGate
        self.configuration = configuration
        self.now = now
        self.onBeforeLockRelease = onBeforeLockRelease
    }

    init(
        workspacesRoot: URL,
        retryAfterMs: Int = DroneWorkspaceLockRetryPolicy.defaultRetryAfterMs,
        isWorkspaceLocked: @escaping @Sendable (String) async -> Bool,
        isDraining: @escaping @Sendable () async -> Bool = { false },
        configuration: DroneWorkspaceSyncConfiguration = .default,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        try self.init(
            workspacesRoot: workspacesRoot,
            lockGate: DroneClosureWorkspaceLockGate(
                retryAfterMs: retryAfterMs, isDraining: isDraining, isLocked: isWorkspaceLocked
            ),
            configuration: configuration,
            now: now
        )
    }

    // MARK: - Sync State & Job Ordering Gate

    var syncedWorkspaces: [String: DroneSyncedWorkspaceRecord] { synced }

    func syncedRecord(for workspaceId: String) -> DroneSyncedWorkspaceRecord? { synced[workspaceId] }

    func isSynced(workspaceId: String) -> Bool {
        guard let record = synced[workspaceId] else { return false }
        return FileManager.default.fileExists(atPath: record.worktreeURL.appendingPathComponent(".git").path)
    }

    /// Job ordering gate (§2): rejects job `create` with `sync_required` until a
    /// `toolSync` has completed cleanly for `workspaceId` and its worktree exists.
    @discardableResult
    func requireSynced(workspaceId: String) throws -> DroneSyncedWorkspaceRecord {
        try Self.validateWorkspaceIdentifier(workspaceId)
        guard let record = synced[workspaceId] else {
            throw DroneWorkspaceSyncError.syncRequired(workspaceId: workspaceId)
        }
        guard FileManager.default.fileExists(atPath: record.worktreeURL.appendingPathComponent(".git").path) else {
            synced.removeValue(forKey: workspaceId)
            throw DroneWorkspaceSyncError.syncRequired(workspaceId: workspaceId)
        }
        return record
    }

    @discardableResult
    func requireSynced(for create: DroneCreateBody) throws -> DroneSyncedWorkspaceRecord {
        try requireSynced(workspaceId: create.effectiveWorkspaceId)
    }

    func invalidateSync(workspaceId: String) { synced.removeValue(forKey: workspaceId) }

    nonisolated func workspaceDirectory(for workspaceId: String) throws -> URL {
        try Self.validateWorkspaceIdentifier(workspaceId)
        let candidate = workspacesRoot.appendingPathComponent(workspaceId, isDirectory: true).standardizedFileURL
        try DroneSyncFileSystem.assertContained(candidate: candidate, inside: workspacesRoot)
        return candidate
    }

    nonisolated func mirrorURL(for workspaceId: String) throws -> URL {
        try workspaceDirectory(for: workspaceId).appendingPathComponent(Self.mirrorDirectoryName, isDirectory: true)
    }

    nonisolated func worktreeURL(for workspaceId: String) throws -> URL {
        try workspaceDirectory(for: workspaceId).appendingPathComponent(Self.worktreeDirectoryName, isDirectory: true)
    }

    // MARK: - Single-Shot & Chunked Sync

    /// Applies a complete single-request `DroneToolSyncRequest` (up to `maxBundleBytes`).
    func sync(_ request: DroneToolSyncRequest) async throws -> DroneToolSyncResult {
        try validateSingleTransferRequest(request)
        return try await applyWithExclusiveLock(
            workspaceId: request.workspaceId,
            tip: request.tip,
            compression: request.compression,
            expectedSHA256: request.bundleSHA256,
            source: .inMemory(request.bundle)
        )
    }

    /// Handles wire-framed single-chunk and multi-chunk `DroneToolSyncRequest` envelopes
    /// (enforcing the per-chunk `DroneLimits.maxSyncChunkBytes` bound).
    func receiveChunk(_ request: DroneToolSyncRequest) async throws -> DroneWorkspaceSyncResponse {
        do {
            try DroneToolValidation.validate(sync: request)
        } catch {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Sync chunk failed protocol validation.")
        }
        guard request.bundle.count <= configuration.maxBundleBytes else {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Sync chunk exceeds configured limit.")
        }
        sweepExpiredTransfers()
        if !request.isChunked {
            if let declaredTotal = request.totalBytes, declaredTotal != request.bundle.count {
                throw DroneWorkspaceSyncError.invalidRequest(reason: "Declared total_bytes does not match payload.")
            }
            let result = try await applyWithExclusiveLock(
                workspaceId: request.workspaceId,
                tip: request.tip,
                compression: request.compression,
                expectedSHA256: request.bundleSHA256,
                source: .inMemory(request.bundle)
            )
            return .completed(result)
        }
        return try await handleMultiChunk(request)
    }

    func cancelPendingTransfer(_ transferId: UUID) {
        guard let removed = pendingTransfers.removeValue(forKey: transferId) else { return }
        try? FileManager.default.removeItem(at: removed.stagingDirectory)
    }

    func sweepExpiredTransfers() {
        let cutoff = now().addingTimeInterval(-configuration.pendingTransferTimeout)
        for id in pendingTransfers.compactMap({ $0.value.updatedAt < cutoff ? $0.key : nil }) {
            cancelPendingTransfer(id)
        }
    }

    // MARK: - Workspace-Locked Auto-Retry

    nonisolated func syncWithAutoRetry(
        _ request: DroneToolSyncRequest,
        policy: DroneWorkspaceLockRetryPolicy = .default,
        sleep: @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .milliseconds($0)) },
        onRetry: (@Sendable (_ attempt: Int, _ delayMs: Int) async -> Void)? = nil
    ) async throws -> DroneToolSyncResult {
        try await Self.withAutoRetry(policy: policy, sleep: sleep, onRetry: onRetry) {
            try await self.sync(request)
        }
    }

    static func withAutoRetry<T: Sendable>(
        policy: DroneWorkspaceLockRetryPolicy = .default,
        sleep: @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .milliseconds($0)) },
        onRetry: (@Sendable (_ attempt: Int, _ delayMs: Int) async -> Void)? = nil,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        for attempt in 0 ..< policy.maxAttempts {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch let error as DroneWorkspaceSyncError {
                guard case .workspaceLocked(_, let retryAfterMs, _) = error,
                      attempt + 1 < policy.maxAttempts
                else { throw error }
                let delayMs = policy.delayMilliseconds(forAttempt: attempt, serverRetryAfterMs: retryAfterMs)
                await onRetry?(attempt + 1, delayMs)
                try Task.checkCancellation()
                try await sleep(delayMs)
            }
        }
        throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Retry budget exhausted.")
    }

    // MARK: - Private Sync Execution

    private static func validateWorkspaceIdentifier(_ workspaceId: String) throws {
        do {
            try DroneToolValidation.validate(workspaceId: workspaceId)
        } catch {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Invalid workspace identifier.")
        }
    }

    private func validateSingleTransferRequest(_ request: DroneToolSyncRequest) throws {
        do {
            try DroneToolValidation.validate(syncTransfer: request)
        } catch {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Sync transfer failed protocol validation.")
        }
        guard request.chunkIndex == 0, request.totalChunks == 1 else {
            throw DroneWorkspaceSyncError.invalidRequest(
                reason: "Chunked sync requests must be delivered via receiveChunk(_:)."
            )
        }
        guard request.bundle.count <= configuration.maxBundleBytes else {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Bundle exceeds configured maximum size.")
        }
        if let declaredTotal = request.totalBytes, declaredTotal != request.bundle.count {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Declared total_bytes does not match payload.")
        }
    }

    private func applyWithExclusiveLock(
        workspaceId: String,
        tip: String,
        compression: DroneBundleCompression,
        expectedSHA256: String?,
        source: DroneWorkspaceSyncApplier.PayloadSource
    ) async throws -> DroneToolSyncResult {
        try await acquireExclusiveSyncLock(for: workspaceId)
        do {
            let outcome = try await runApplier(
                workspaceId: workspaceId, tip: tip, compression: compression,
                expectedSHA256: expectedSHA256, source: source
            )
            recordSyncSuccess(outcome)
            if let onBeforeLockRelease, let record = synced[workspaceId] {
                await onBeforeLockRelease(record)
            }
            await releaseExclusiveSyncLock(for: workspaceId)
            return outcome.result
        } catch {
            await releaseExclusiveSyncLock(for: workspaceId)
            throw error
        }
    }

    private func handleMultiChunk(_ request: DroneToolSyncRequest) async throws -> DroneWorkspaceSyncResponse {
        guard let transferId = request.transferId else {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Chunked transfer is missing transfer_id.")
        }
        if request.chunkIndex == 0 {
            try await probeLockBeforeStaging(workspaceId: request.workspaceId)
            try beginPendingTransfer(request, transferId: transferId)
        }
        guard var transfer = pendingTransfers[transferId] else {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Unknown chunked transfer_id.")
        }
        do {
            try appendChunk(request, to: &transfer)
        } catch {
            cancelPendingTransfer(transferId)
            throw error
        }
        if !request.isFinalChunk {
            pendingTransfers[transferId] = transfer
            return .chunkAck(DroneToolSyncChunkAck(
                transferId: transferId, chunkIndex: request.chunkIndex, receivedBytes: transfer.receivedBytes
            ))
        }
        pendingTransfers.removeValue(forKey: transferId)
        defer { try? FileManager.default.removeItem(at: transfer.stagingDirectory) }
        try validateFinalChunkIntegrity(transfer)
        let result = try await applyWithExclusiveLock(
            workspaceId: transfer.workspaceId, tip: transfer.tip, compression: transfer.compression,
            expectedSHA256: nil, source: .stagedFile(transfer.payloadFileURL, byteCount: transfer.receivedBytes)
        )
        return .completed(result)
    }

    private func probeLockBeforeStaging(workspaceId: String) async throws {
        try await acquireExclusiveSyncLock(for: workspaceId)
        await releaseExclusiveSyncLock(for: workspaceId)
    }

    private func beginPendingTransfer(_ request: DroneToolSyncRequest, transferId: UUID) throws {
        guard pendingTransfers[transferId] == nil else {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Duplicate transfer_id for chunk 0.")
        }
        guard pendingTransfers.count < configuration.maxPendingTransfers else {
            throw DroneWorkspaceSyncError.workspaceLocked(
                workspaceId: request.workspaceId, retryAfterMs: configuration.defaultRetryAfterMs
            )
        }
        if let declaredTotal = request.totalBytes, declaredTotal > configuration.maxBundleBytes {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Declared bundle exceeds size limit.")
        }
        let stagingRoot = workspacesRoot.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
        let transferDir: URL
        do {
            try DroneSyncFileSystem.ensurePrivateDirectory(stagingRoot)
            transferDir = try DroneSyncFileSystem.makeStagingDirectory(under: stagingRoot)
        } catch let error as DroneWorkspaceSyncError {
            throw error
        } catch {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not initialize transfer staging directory.")
        }
        let payloadFile = transferDir.appendingPathComponent("payload.part")
        do {
            try DroneSyncFileSystem.createEmptyPrivateFile(at: payloadFile)
        } catch {
            try? FileManager.default.removeItem(at: transferDir)
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not create staging file.")
        }
        pendingTransfers[transferId] = PendingTransfer(
            transferId: transferId, workspaceId: request.workspaceId, tip: request.tip.lowercased(),
            baseRef: request.baseRef, compression: request.compression, totalChunks: request.totalChunks,
            expectedTotalBytes: request.totalBytes, expectedSHA256: request.bundleSHA256?.lowercased(),
            stagingDirectory: transferDir, payloadFileURL: payloadFile, updatedAt: now()
        )
    }

    private func appendChunk(_ request: DroneToolSyncRequest, to transfer: inout PendingTransfer) throws {
        guard request.chunkIndex == transfer.nextChunkIndex,
              request.workspaceId == transfer.workspaceId,
              request.tip.lowercased() == transfer.tip,
              request.baseRef == transfer.baseRef,
              request.compression == transfer.compression,
              request.totalChunks == transfer.totalChunks,
              request.totalBytes == transfer.expectedTotalBytes,
              request.bundleSHA256?.lowercased() == transfer.expectedSHA256
        else {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Chunk metadata mismatch or out-of-order index.")
        }
        let (newTotal, overflow) = transfer.receivedBytes.addingReportingOverflow(request.bundle.count)
        guard !overflow, newTotal <= configuration.maxBundleBytes else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Reassembled bundle exceeds size limit.")
        }
        if let expectedTotal = transfer.expectedTotalBytes, newTotal > expectedTotal {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Reassembled bundle exceeds total_bytes.")
        }
        try DroneSyncFileSystem.appendPrivateFile(request.bundle, to: transfer.payloadFileURL)
        transfer.hasher.update(data: request.bundle)
        transfer.receivedBytes = newTotal
        transfer.nextChunkIndex += 1
        transfer.updatedAt = now()
    }

    private func validateFinalChunkIntegrity(_ transfer: PendingTransfer) throws {
        guard transfer.nextChunkIndex == transfer.totalChunks else {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Incomplete chunked transfer.")
        }
        if let expectedTotal = transfer.expectedTotalBytes, transfer.receivedBytes != expectedTotal {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Final byte count does not match total_bytes.")
        }
        if let expectedSHA256 = transfer.expectedSHA256,
           DroneSyncFileSystem.hexDigest(transfer.hasher.finalize()) != expectedSHA256 {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Bundle SHA-256 checksum mismatch.")
        }
    }

    private func acquireExclusiveSyncLock(for workspaceId: String) async throws {
        let key = UUID(uuidString: workspaceId)?.uuidString ?? workspaceId
        guard syncingWorkspaces.insert(key).inserted else {
            throw DroneWorkspaceSyncError.workspaceLocked(
                workspaceId: workspaceId, retryAfterMs: configuration.defaultRetryAfterMs
            )
        }
        // Reserve locally before suspending so concurrent tasks cannot race across `await`.
        switch await lockGate.acquireSyncLock(for: workspaceId) {
        case .acquired:
            return
        case .locked(let retryAfterMs, let activeJobId):
            syncingWorkspaces.remove(key)
            throw DroneWorkspaceSyncError.workspaceLocked(
                workspaceId: workspaceId, retryAfterMs: retryAfterMs, activeJobId: activeJobId
            )
        case .draining:
            syncingWorkspaces.remove(key)
            throw DroneWorkspaceSyncError.droneDraining
        }
    }

    private func releaseExclusiveSyncLock(for workspaceId: String) async {
        await lockGate.releaseSyncLock(for: workspaceId)
        syncingWorkspaces.remove(UUID(uuidString: workspaceId)?.uuidString ?? workspaceId)
    }

    private func runApplier(
        workspaceId: String,
        tip: String,
        compression: DroneBundleCompression,
        expectedSHA256: String?,
        source: DroneWorkspaceSyncApplier.PayloadSource
    ) async throws -> DroneWorkspaceSyncApplier.ApplyOutcome {
        let workspaceDir = try workspaceDirectory(for: workspaceId)
        let mirrorDir = workspaceDir.appendingPathComponent(Self.mirrorDirectoryName, isDirectory: true)
        let worktreeDir = workspaceDir.appendingPathComponent(Self.worktreeDirectoryName, isDirectory: true)
        let applier = DroneWorkspaceSyncApplier(
            workspacesRoot: workspacesRoot,
            stagingRoot: workspacesRoot.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true),
            configuration: configuration
        )
        let normalizedTip = tip.lowercased()
        let normalizedSHA = expectedSHA256?.lowercased()
        // Run blocking filesystem/git/zstd work off the actor executor.
        return try await Task {
            try await applier.apply(
                workspaceId: workspaceId, workspaceDir: workspaceDir, mirrorDir: mirrorDir,
                worktreeDir: worktreeDir, tip: normalizedTip, compression: compression,
                expectedSHA256: normalizedSHA, source: source
            )
        }.value
    }

    private func recordSyncSuccess(_ outcome: DroneWorkspaceSyncApplier.ApplyOutcome) {
        let nextGeneration = (synced[outcome.workspaceId]?.generation ?? 0) + 1
        synced[outcome.workspaceId] = DroneSyncedWorkspaceRecord(
            workspaceId: outcome.workspaceId, tip: outcome.result.tip, syncedAt: now(),
            generation: nextGeneration, worktreeURL: outcome.worktreeURL,
            mirrorURL: outcome.mirrorURL, objectCount: outcome.result.objectCount
        )
    }
}

// MARK: - Bundle Applier

private struct DroneWorkspaceSyncApplier: Sendable {
    enum PayloadSource: Sendable {
        case inMemory(Data)
        case stagedFile(URL, byteCount: Int)
    }

    struct ApplyOutcome: Sendable {
        let workspaceId: String
        let mirrorURL: URL
        let worktreeURL: URL
        let result: DroneToolSyncResult
    }

    private static let droneSyncHeadRef = "refs/drone-sync/head"
    private static let droneSyncRefPrefix = "refs/drone-sync/"
    private static let safeGitConfigArgs: [String] = [
        "-c", "core.hooksPath=/dev/null", "-c", "credential.helper=",
        "-c", "gc.auto=0", "-c", "submodule.recurse=false",
    ]
    private static let fsckGitConfigArgs: [String] = [
        "-c", "fetch.fsckObjects=true", "-c", "transfer.fsckObjects=true",
    ]

    private struct Context: Sendable {
        let stagingDir: URL
        let environment: [String: String]
    }

    let workspacesRoot: URL
    let stagingRoot: URL
    let configuration: DroneWorkspaceSyncConfiguration

    func apply(
        workspaceId: String, workspaceDir: URL, mirrorDir: URL, worktreeDir: URL,
        tip: String, compression: DroneBundleCompression, expectedSHA256: String?, source: PayloadSource
    ) async throws -> ApplyOutcome {
        try Task.checkCancellation()
        let stagingDir = try mapApply("Could not initialize private staging directory.") {
            try DroneSyncFileSystem.ensurePrivateDirectory(stagingRoot)
            return try DroneSyncFileSystem.makeStagingDirectory(under: stagingRoot)
        }
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let context = Context(stagingDir: stagingDir, environment: Self.sanitizedEnvironment(home: stagingDir))
        let bundleURL = try await materializeBundleFile(
            source: source, compression: compression, expectedSHA256: expectedSHA256, context: context
        )
        let header = try DroneWorkspaceBundleHeader.parse(fileURL: bundleURL)
        let heads = try await listAndVerifyTip(bundleURL: bundleURL, expectedTip: tip, context: context)
        let existingMirror = FileManager.default.fileExists(atPath: mirrorDir.appendingPathComponent("HEAD").path)
        try await verifyBundleIntegrity(
            bundleURL: bundleURL, header: header, existingMirror: existingMirror, mirrorDir: mirrorDir, context: context
        )
        try mapApply("Unsafe workspace directory.") {
            try DroneSyncFileSystem.assertContained(candidate: workspaceDir, inside: workspacesRoot)
            try DroneSyncFileSystem.ensurePrivateDirectory(workspaceDir)
        }
        if existingMirror {
            try await applyIncrementalFetch(
                bundleURL: bundleURL, mirrorDir: mirrorDir, heads: heads, expectedTip: tip, context: context
            )
        } else {
            try await applyInitialMirrorClone(
                bundleURL: bundleURL, mirrorDir: mirrorDir, expectedTip: tip, context: context
            )
        }
        try await checkoutAndCleanWorktree(mirrorDir: mirrorDir, worktreeDir: worktreeDir, tip: tip, context: context)
        return ApplyOutcome(
            workspaceId: workspaceId, mirrorURL: mirrorDir, worktreeURL: worktreeDir,
            result: DroneToolSyncResult(status: "ok", tip: tip, objectCount: header.packObjectCount)
        )
    }

    private func materializeBundleFile(
        source: PayloadSource, compression: DroneBundleCompression, expectedSHA256: String?, context: Context
    ) async throws -> URL {
        let rawPayloadURL: URL
        switch source {
        case .inMemory(let data):
            guard !data.isEmpty, data.count <= configuration.maxBundleBytes else {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Bundle payload size out of bounds.")
            }
            if let expectedSHA256, DroneSyncFileSystem.hexDigest(SHA256.hash(data: data)) != expectedSHA256 {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Bundle SHA-256 checksum mismatch.")
            }
            let url = context.stagingDir.appendingPathComponent(
                compression == .zstd ? "incoming.bundle.zst" : "incoming.bundle"
            )
            try mapApply("Failed writing bundle temp file.") { try DroneSyncFileSystem.writePrivateFile(data, to: url) }
            rawPayloadURL = url
        case .stagedFile(let url, let byteCount):
            guard byteCount > 0, byteCount <= configuration.maxBundleBytes else {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Staged bundle size out of bounds.")
            }
            rawPayloadURL = url
        }
        return switch compression {
        case .none: rawPayloadURL
        case .zstd: try await decompressZstd(compressedURL: rawPayloadURL, context: context)
        }
    }

    private func decompressZstd(compressedURL: URL, context: Context) async throws -> URL {
        guard let zstdPath = Self.resolveZstdExecutable(override: configuration.zstdExecutablePath) else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "zstd executable not found on drone.")
        }
        let outputURL = context.stagingDir.appendingPathComponent("decompressed.bundle")
        try mapApply("Could not create decompressed bundle file.") {
            try DroneSyncFileSystem.createEmptyPrivateFile(at: outputURL)
        }
        let outcome = try await DroneSyncSubprocess.streamToFile(
            executablePath: zstdPath, arguments: ["-d", "--quiet", "--stdout"],
            inputFileURL: compressedURL, outputFileURL: outputURL, maxOutputBytes: configuration.maxBundleBytes,
            environment: context.environment, timeout: configuration.subprocessTimeout
        )
        if outcome.cancelled { throw CancellationError() }
        guard !outcome.timedOut, !outcome.outputExceeded, outcome.exitCode == 0, outcome.bytesWritten > 0 else {
            try? FileManager.default.removeItem(at: outputURL)
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "zstd decompression failed.")
        }
        return outputURL
    }

    private func listAndVerifyTip(
        bundleURL: URL, expectedTip: String, context: Context
    ) async throws -> [DroneGitBundleHead] {
        let stdout = try await requireGit(
            ["bundle", "list-heads", bundleURL.path],
            environment: context.environment, failure: "git bundle list-heads failed."
        )
        let heads = try DroneGitBundleHead.parseListHeads(stdout)
        guard !heads.isEmpty else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Bundle advertises no refs.")
        }
        let bundleHeadSHA: String? = if let explicitHead = heads.first(where: { $0.refName == "HEAD" }) {
            explicitHead.sha
        } else if heads.count == 1 {
            heads[0].sha
        } else {
            nil
        }
        guard let bundleHeadSHA, bundleHeadSHA == expectedTip else {
            throw DroneWorkspaceSyncError.tipMismatch(expected: expectedTip, actual: bundleHeadSHA)
        }
        return heads
    }

    private func verifyBundleIntegrity(
        bundleURL: URL, header: DroneWorkspaceBundleHeader, existingMirror: Bool, mirrorDir: URL, context: Context
    ) async throws {
        if existingMirror {
            try DroneSyncFileSystem.assertPrivateDirectory(mirrorDir, inside: workspacesRoot)
            _ = try await requireGit(
                ["--git-dir", mirrorDir.path, "bundle", "verify", bundleURL.path],
                environment: context.environment, failure: "git bundle verify failed."
            )
            return
        }
        guard header.prerequisites.isEmpty else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(
                reason: "Delta bundle requires prerequisite commits not present on first sync."
            )
        }
        let verifyRepo = context.stagingDir.appendingPathComponent("verify.git", isDirectory: true)
        _ = try await requireGit(
            ["init", "--bare", "--quiet", verifyRepo.path],
            environment: context.environment, failure: "Could not initialize bundle verification repo."
        )
        _ = try await requireGit(
            ["--git-dir", verifyRepo.path, "bundle", "verify", bundleURL.path],
            environment: context.environment, failure: "git bundle verify failed on initial sync."
        )
    }

    private func applyInitialMirrorClone(
        bundleURL: URL, mirrorDir: URL, expectedTip: String, context: Context
    ) async throws {
        let stagingMirror = context.stagingDir.appendingPathComponent("mirror.git", isDirectory: true)
        _ = try await requireGit(
            Self.safeGitConfigArgs + Self.fsckGitConfigArgs
                + ["clone", "--mirror", "--quiet", "--", bundleURL.path, stagingMirror.path],
            environment: context.environment, failure: "git clone --mirror failed."
        )
        try await stripAllRemotes(gitDir: stagingMirror, environment: context.environment)
        try await requireCommitExists(gitDir: stagingMirror, sha: expectedTip, environment: context.environment)
        try mapApply("Failed installing mirrored repository.") {
            try DroneSyncFileSystem.setMode(0o700, for: stagingMirror)
            if FileManager.default.fileExists(atPath: mirrorDir.path) {
                try FileManager.default.removeItem(at: mirrorDir)
            }
            try FileManager.default.moveItem(at: stagingMirror, to: mirrorDir)
        }
    }

    private func applyIncrementalFetch(
        bundleURL: URL, mirrorDir: URL, heads: [DroneGitBundleHead], expectedTip: String, context: Context
    ) async throws {
        try await stripAllRemotes(gitDir: mirrorDir, environment: context.environment)
        var refspecs: [String] = []
        if heads.contains(where: { $0.refName == "HEAD" }) {
            refspecs.append("+HEAD:\(Self.droneSyncHeadRef)")
        }
        let nonHeadRefs = heads.filter { $0.refName != "HEAD" }
        if !nonHeadRefs.isEmpty {
            if nonHeadRefs.contains(where: { $0.refName.hasPrefix(Self.droneSyncRefPrefix) }) {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Bundle contains reserved drone ref.")
            }
            refspecs.append("+refs/*:refs/*")
        }
        guard !refspecs.isEmpty else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Bundle has no fetchable refs.")
        }
        _ = try await requireGit(
            ["--git-dir", mirrorDir.path] + Self.safeGitConfigArgs + Self.fsckGitConfigArgs
                + ["fetch", "--atomic", "--no-tags", "--quiet", "--", bundleURL.path] + refspecs,
            environment: context.environment, failure: "git fetch from bundle failed."
        )
        try await requireCommitExists(gitDir: mirrorDir, sha: expectedTip, environment: context.environment)
    }

    private func checkoutAndCleanWorktree(
        mirrorDir: URL, worktreeDir: URL, tip: String, context: Context
    ) async throws {
        try DroneSyncFileSystem.assertContained(candidate: worktreeDir, inside: workspacesRoot)
        if FileManager.default.fileExists(atPath: worktreeDir.appendingPathComponent(".git").path) {
            try DroneSyncFileSystem.assertPrivateDirectory(worktreeDir, inside: workspacesRoot)
            _ = try await requireGit(
                ["-C", worktreeDir.path] + Self.safeGitConfigArgs + ["checkout", "-f", "--detach", tip],
                environment: context.environment, failure: "git checkout -f failed."
            )
            _ = try await requireGit(
                ["-C", worktreeDir.path] + Self.safeGitConfigArgs + ["clean", "-ffdx"],
                environment: context.environment, failure: "git clean failed."
            )
        } else {
            if FileManager.default.fileExists(atPath: worktreeDir.path) {
                try mapApply("Could not clear stale worktree path.") {
                    try FileManager.default.removeItem(at: worktreeDir)
                }
            }
            _ = try? await runGit(["--git-dir", mirrorDir.path, "worktree", "prune"], environment: context.environment)
            _ = try await requireGit(
                ["--git-dir", mirrorDir.path] + Self.safeGitConfigArgs
                    + ["worktree", "add", "--force", "--detach", worktreeDir.path, tip],
                environment: context.environment, failure: "git worktree add failed."
            )
        }
        _ = try await requireGit(
            ["--git-dir", mirrorDir.path, "update-ref", "--no-deref", "HEAD", tip],
            environment: context.environment, failure: "Failed updating mirror HEAD."
        )
        let verifiedHead = try await requireGit(
            ["-C", worktreeDir.path, "rev-parse", "--verify", "HEAD^{commit}"],
            environment: context.environment, failure: "Worktree HEAD verification failed."
        )
        guard verifiedHead.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == tip else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Worktree HEAD verification failed.")
        }
        try mapApply("Failed enforcing workspace permissions.") {
            try DroneSyncFileSystem.setMode(0o700, for: mirrorDir)
            try DroneSyncFileSystem.setMode(0o700, for: worktreeDir)
        }
    }

    private func stripAllRemotes(gitDir: URL, environment: [String: String]) async throws {
        let stdout = try await requireGit(
            ["--git-dir", gitDir.path, "remote"], environment: environment, failure: "Failed inspecting git remotes."
        )
        let remotes = stdout
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for remote in remotes {
            _ = try await requireGit(
                ["--git-dir", gitDir.path, "remote", "remove", remote],
                environment: environment, failure: "Failed removing git remote."
            )
        }
    }

    private func requireCommitExists(gitDir: URL, sha: String, environment: [String: String]) async throws {
        let stdout = try await requireGit(
            ["--git-dir", gitDir.path, "rev-parse", "--verify", "\(sha)^{commit}"],
            environment: environment, failure: "Expected tip commit missing after fetch."
        )
        guard stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == sha else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Expected tip commit missing after fetch.")
        }
    }

    private func requireGit(
        _ arguments: [String],
        environment: [String: String],
        failure: String
    ) async throws -> String {
        let outcome = try await runGit(arguments, environment: environment)
        guard outcome.exitCode == 0 else { throw DroneWorkspaceSyncError.bundleApplyFailed(reason: failure) }
        return outcome.standardOutput
    }

    private func runGit(
        _ arguments: [String],
        environment: [String: String]
    ) async throws -> DroneSyncSubprocess.BufferedOutcome {
        let outcome = try await DroneSyncSubprocess.runBuffered(
            executablePath: configuration.gitExecutablePath,
            arguments: arguments,
            environment: environment,
            timeout: configuration.subprocessTimeout
        )
        if outcome.cancelled { throw CancellationError() }
        if outcome.timedOut { throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "git subprocess timed out.") }
        return outcome
    }

    private func mapApply<T>(_ reason: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as DroneWorkspaceSyncError {
            throw error
        } catch {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: reason)
        }
    }

    private static func sanitizedEnvironment(home: URL) -> [String: String] {
        [
            "HOME": home.path,
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "LC_ALL": "C",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ASKPASS": "/usr/bin/true",
            "SSH_ASKPASS": "/usr/bin/true",
        ]
    }

    private static func resolveZstdExecutable(override: String?) -> String? {
        if let override, !override.isEmpty {
            return FileManager.default.isExecutableFile(atPath: override) ? override : nil
        }
        if let fixed = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"].first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) { return fixed }
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for dir in path.split(separator: ":") {
                let candidate = "\(dir)/zstd"
                if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        return nil
    }
}

// MARK: - Bundle Header & Ref Parsing

private struct DroneGitBundleHead: Equatable, Sendable {
    let sha: String
    let refName: String

    static func parseListHeads(_ output: String) throws -> [DroneGitBundleHead] {
        var heads: [DroneGitBundleHead] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            guard let splitIndex = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Malformed list-heads line.")
            }
            let sha = String(line[..<splitIndex]).lowercased()
            let refName = String(line[splitIndex...]).trimmingCharacters(in: .whitespaces)
            do {
                try DroneToolValidation.validate(gitSHA: sha)
            } catch {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Invalid commit SHA in bundle.")
            }
            guard isValidRefName(refName) else {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Invalid ref name in bundle.")
            }
            heads.append(DroneGitBundleHead(sha: sha, refName: refName))
        }
        return heads
    }

    private static func isValidRefName(_ refName: String) -> Bool {
        if refName == "HEAD" { return true }
        return refName.hasPrefix("refs/") && refName.utf8.count <= 256 && !refName.utf8.contains(0)
            && !refName.contains("..") && !refName.contains("//") && !refName.contains("\\")
            && !refName.contains("@{") && !refName.hasSuffix("/") && !refName.hasSuffix(".")
            && !refName.hasSuffix(".lock") && refName.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7E }
    }
}

private struct DroneWorkspaceBundleHeader: Sendable {
    private static let maxHeaderBytes = 4 * 1_024 * 1_024
    let version: Int
    let prerequisites: [String]
    let packObjectCount: Int

    static func parse(fileURL: URL) throws -> DroneWorkspaceBundleHeader {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not open bundle file.")
        }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), (try? handle.seek(toOffset: 0)) != nil else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not inspect bundle file size.")
        }
        let probeCount = Int(min(fileSize, UInt64(maxHeaderBytes + 12)))
        guard probeCount >= 32, let prefix = try? handle.read(upToCount: probeCount),
              let (headerLines, packOffset) = splitHeaderLines(prefix), let banner = headerLines.first
        else { throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Malformed or truncated git bundle.") }
        let version: Int = switch banner {
        case "# v2 git bundle": 2
        case "# v3 git bundle": 3
        default: throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Unsupported git bundle version.")
        }

        var prerequisites: [String] = []
        for line in headerLines.dropFirst() where line.hasPrefix("-") {
            let sha = String(line.dropFirst().prefix { $0 != " " && $0 != "\t" }).lowercased()
            do {
                try DroneToolValidation.validate(gitSHA: sha)
            } catch {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Invalid prerequisite SHA in bundle.")
            }
            prerequisites.append(sha)
        }

        // Packfile header: "PACK" (4) + version (4) + objectCount (4), followed by >= 20-byte trailer hash.
        guard UInt64(packOffset) + 32 <= fileSize, prefix.count >= packOffset + 12 else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Bundle packfile header is truncated.")
        }
        let base = prefix.startIndex + packOffset
        guard prefix[base] == 0x50, prefix[base + 1] == 0x41,
              prefix[base + 2] == 0x43, prefix[base + 3] == 0x4B
        else { throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Bundle is missing PACK magic bytes.") }
        let packVersion = readBE32(prefix, at: base + 4)
        guard packVersion == 2 || packVersion == 3 else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Unsupported git packfile version.")
        }
        guard let objectCount = Int(exactly: readBE32(prefix, at: base + 8)) else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Packfile object count overflow.")
        }
        return DroneWorkspaceBundleHeader(version: version, prerequisites: prerequisites, packObjectCount: objectCount)
    }

    private static func splitHeaderLines(_ data: Data) -> ([String], Int)? {
        var lines: [String] = []
        var lineStart = data.startIndex
        var cursor = data.startIndex
        while cursor < data.endIndex {
            if data[cursor] == 0x0A {
                if cursor == lineStart { return (lines, (cursor - data.startIndex) + 1) }
                guard let line = String(data: data[lineStart ..< cursor], encoding: .utf8) else { return nil }
                lines.append(line)
                lineStart = cursor + 1
            }
            if cursor - data.startIndex > maxHeaderBytes { return nil }
            cursor += 1
        }
        return nil
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
    }
}

// MARK: - Private Filesystem Helpers

private enum DroneSyncFileSystem {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    static func hexDigest(_ digest: SHA256.Digest) -> String {
        var utf8 = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in digest {
            utf8[index] = hexDigits[Int(byte >> 4)]
            utf8[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: utf8, as: UTF8.self)
    }

    static func ensurePrivateDirectory(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
                throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Directory ownership or permissions unsafe.")
            }
            try setMode(0o700, for: url)
            return
        }
        guard errno == ENOENT else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not stat directory.")
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try setMode(0o700, for: url)
        try ensurePrivateDirectory(url)
    }

    static func assertPrivateDirectory(_ url: URL, inside root: URL) throws {
        try assertContained(candidate: url, inside: root)
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid() else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Target directory is not a safe local directory.")
        }
    }

    static func assertContained(candidate: URL, inside root: URL) throws {
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalCandidate = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let prefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard canonicalCandidate.path.hasPrefix(prefix) else {
            throw DroneWorkspaceSyncError.invalidRequest(reason: "Path escapes workspaces root.")
        }
    }

    static func makeStagingDirectory(under stagingRoot: URL) throws -> URL {
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try setMode(0o700, for: directory)
        return directory
    }

    static func createEmptyPrivateFile(at url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not create private temp file.")
        }
        Darwin.close(fd)
    }

    static func writePrivateFile(_ data: Data, to url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not create private temp file.")
        }
        defer { Darwin.close(fd) }
        try writeAll(data, to: fd)
    }

    static func appendPrivateFile(_ data: Data, to url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0
        else { throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Staged temp file permissions unsafe.") }
        let fd = Darwin.open(url.path, O_WRONLY | O_APPEND | O_NOFOLLOW)
        guard fd >= 0 else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not open staged temp file.")
        }
        defer { Darwin.close(fd) }
        try writeAll(data, to: fd)
    }

    static func setMode(_ mode: mode_t, for url: URL) throws {
        guard Darwin.chmod(url.path, mode) == 0 else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Failed updating file permissions.")
        }
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Write to temp file failed.")
                }
                offset += written
                remaining -= written
            }
        }
    }
}

// MARK: - Subprocess Runner

private enum DroneSyncSubprocess {
    private static let maxBufferedStdoutBytes = 1_024 * 1_024
    private static let maxBufferedStderrBytes = 64 * 1_024
    private static let streamReadChunkBytes = 64 * 1_024

    struct BufferedOutcome: Sendable {
        let exitCode: Int32
        let standardOutput: String
        let standardError: String
        let timedOut: Bool
        let cancelled: Bool
    }

    struct StreamedOutcome: Sendable {
        let exitCode: Int32
        let bytesWritten: Int
        let timedOut: Bool
        let cancelled: Bool
        let outputExceeded: Bool
    }

    private struct RawProcessOutcome: Sendable {
        let exitCode: Int32
        let standardError: Data
        let timedOut: Bool
        let cancelled: Bool
        let outputExceeded: Bool
    }

    private final class ExecutionState: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var exited = false
        private var timedOutFlag = false
        private var cancelledFlag = false
        private var outputExceededFlag = false

        var timedOut: Bool { lock.withLock { timedOutFlag } }
        var cancelled: Bool { lock.withLock { cancelledFlag } }
        var outputExceeded: Bool { lock.withLock { outputExceededFlag } }

        func attach(_ process: Process) -> Bool {
            lock.withLock {
                if cancelledFlag { return false }
                self.process = process
                return true
            }
        }

        func markExited() { lock.withLock { exited = true; process = nil } }
        func triggerTimeout() { Self.terminate(pid: stopTarget { timedOutFlag = true }, immediateKill: false) }
        func triggerCancel() { Self.terminate(pid: stopTarget { cancelledFlag = true }, immediateKill: false) }
        func triggerOutputExceeded() {
            Self.terminate(pid: stopTarget { outputExceededFlag = true }, immediateKill: true)
        }

        private func stopTarget(_ mutate: () -> Void) -> pid_t? {
            lock.withLock {
                mutate()
                return (!exited && process?.isRunning == true) ? process?.processIdentifier : nil
            }
        }

        private static func terminate(pid: pid_t?, immediateKill: Bool) {
            guard let pid, pid > 0 else { return }
            if immediateKill { _ = Darwin.kill(pid, SIGKILL); return }
            _ = Darwin.kill(pid, SIGTERM)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) { _ = Darwin.kill(pid, SIGKILL) }
        }
    }

    private final class LockedAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var integerValue = 0

        func append(_ chunk: Data, limit: Int) {
            lock.withLock {
                let remaining = limit - data.count
                if remaining > 0 { data.append(chunk.prefix(remaining)) }
            }
        }

        func snapshotData() -> Data { lock.withLock { data } }
        func setCount(_ count: Int) { lock.withLock { integerValue = count } }
        func snapshotCount() -> Int { lock.withLock { integerValue } }
    }

    static func runBuffered(
        executablePath: String, arguments: [String], environment: [String: String], timeout: TimeInterval
    ) async throws -> BufferedOutcome {
        let stdoutBuffer = LockedAccumulator()
        let raw = try await execute(
            executablePath: executablePath, arguments: arguments,
            standardInput: FileHandle.nullDevice, environment: environment, timeout: timeout
        ) { reader, _ in
            drainHandle(reader, into: stdoutBuffer, limit: maxBufferedStdoutBytes)
        }
        return BufferedOutcome(
            exitCode: raw.exitCode, standardOutput: String(decoding: stdoutBuffer.snapshotData(), as: UTF8.self),
            standardError: String(decoding: raw.standardError, as: UTF8.self),
            timedOut: raw.timedOut, cancelled: raw.cancelled
        )
    }

    static func streamToFile(
        executablePath: String, arguments: [String], inputFileURL: URL, outputFileURL: URL,
        maxOutputBytes: Int, environment: [String: String], timeout: TimeInterval
    ) async throws -> StreamedOutcome {
        guard let inputHandle = try? FileHandle(forReadingFrom: inputFileURL) else {
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not open compressed bundle file.")
        }
        let outputFD = Darwin.open(outputFileURL.path, O_WRONLY | O_TRUNC | O_NOFOLLOW)
        guard outputFD >= 0 else {
            try? inputHandle.close()
            throw DroneWorkspaceSyncError.bundleApplyFailed(reason: "Could not open decompressed output file.")
        }
        defer { try? inputHandle.close() }

        let writtenCounter = LockedAccumulator()
        let raw = try await execute(
            executablePath: executablePath, arguments: arguments, standardInput: inputHandle,
            environment: environment, timeout: timeout, onPreLaunchAbort: { Darwin.close(outputFD) }
        ) { reader, state in
            defer { Darwin.close(outputFD) }
            var total = 0
            while let chunk = try? reader.read(upToCount: streamReadChunkBytes), !chunk.isEmpty {
                let (nextTotal, overflow) = total.addingReportingOverflow(chunk.count)
                if overflow || nextTotal > maxOutputBytes { state.triggerOutputExceeded(); break }
                do {
                    try DroneSyncFileSystem.writeAll(chunk, to: outputFD)
                    total = nextTotal
                } catch {
                    state.triggerOutputExceeded()
                    break
                }
            }
            writtenCounter.setCount(total)
        }
        return StreamedOutcome(
            exitCode: raw.exitCode, bytesWritten: writtenCounter.snapshotCount(),
            timedOut: raw.timedOut, cancelled: raw.cancelled, outputExceeded: raw.outputExceeded
        )
    }

    private static func execute(
        executablePath: String, arguments: [String], standardInput: FileHandle,
        environment: [String: String], timeout: TimeInterval,
        onPreLaunchAbort: (@Sendable () -> Void)? = nil,
        readStdout: @escaping @Sendable (FileHandle, ExecutionState) -> Void
    ) async throws -> RawProcessOutcome {
        let state = ExecutionState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments
                process.environment = environment
                process.standardInput = standardInput
                let stdoutPipe = Pipe(), stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                guard state.attach(process) else {
                    onPreLaunchAbort?()
                    continuation.resume(returning: RawProcessOutcome(
                        exitCode: -1, standardError: Data(), timedOut: false, cancelled: true, outputExceeded: false
                    ))
                    return
                }
                let group = DispatchGroup()
                for _ in 0 ..< 3 { group.enter() }
                process.terminationHandler = { _ in state.markExited(); group.leave() }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    state.markExited()
                    onPreLaunchAbort?()
                    continuation.resume(throwing: DroneWorkspaceSyncError.bundleApplyFailed(
                        reason: "Failed launching subprocess."
                    ))
                    return
                }
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler { state.triggerTimeout() }
                timer.resume()
                let stderrBuffer = LockedAccumulator()
                DispatchQueue.global(qos: .utility).async {
                    defer { try? stdoutPipe.fileHandleForReading.close(); group.leave() }
                    readStdout(stdoutPipe.fileHandleForReading, state)
                }
                DispatchQueue.global(qos: .utility).async {
                    defer { try? stderrPipe.fileHandleForReading.close(); group.leave() }
                    drainHandle(stderrPipe.fileHandleForReading, into: stderrBuffer, limit: maxBufferedStderrBytes)
                }
                group.notify(queue: DispatchQueue.global(qos: .utility)) {
                    timer.cancel()
                    let exitCode: Int32 = process.terminationReason == .exit ? process.terminationStatus : -1
                    continuation.resume(returning: RawProcessOutcome(
                        exitCode: exitCode, standardError: stderrBuffer.snapshotData(),
                        timedOut: state.timedOut, cancelled: state.cancelled, outputExceeded: state.outputExceeded
                    ))
                }
            }
        } onCancel: {
            state.triggerCancel()
        }
    }

    private static func drainHandle(_ handle: FileHandle, into accumulator: LockedAccumulator, limit: Int) {
        while let chunk = try? handle.read(upToCount: streamReadChunkBytes), !chunk.isEmpty {
            accumulator.append(chunk, limit: limit)
        }
    }
}
