import CryptoKit
import Foundation

struct DroneToolReplay {
    let originalRequestID: UUID
    let idempotencyKey: String
    let permission: DroneControllerPermissions
    let storedControllerID: UUID
    let storedDroneID: UUID
    let storedWorkspaceID: UUID
    let attached: DroneToolAttachedBody?
    let events: AsyncThrowingStream<DroneToolEvent, Error>
}

actor DroneJobToolEngine: DroneToolEngine {
    typealias HarvestReadAuthorizer = @Sendable (String, String, DroneToolLease) async -> Bool

    private struct OperationKey: Hashable {
        let controllerID: UUID
        let idempotencyKey: String
    }

    private struct RequestIndexKey: Hashable {
        let controllerID: UUID
        let requestID: UUID
    }

    private struct EditEntry {
        let fingerprint: String
        let task: Task<DroneToolEditResult, Error>
    }

    private struct OperationEntry {
        let jobID: DroneJobID
        let controllerID: UUID
        var requestIDs: Set<UUID>
    }

    private struct EditFingerprintPayload: Encodable {
        let workspaceID: UUID
        let request: DroneToolEditRequest
    }

    private let syncCommits: DroneSyncCommitReceipts
    private let jobs: DroneJobEngine
    private let syncEngine: DroneWorkspaceSyncEngine?
    private let harvestManager: DroneHarvestManager?
    private let authorizeHarvestRead: HarvestReadAuthorizer?
    private var edits: [OperationKey: EditEntry] = [:]
    private let maximumRetainedEntries: Int
    private let eventPageSize: Int
    private let now: @Sendable () -> TimeInterval
    private var operations: [OperationKey: OperationEntry] = [:]
    private var requestIDIndex: [RequestIndexKey: DroneJobID] = [:]
    private var resolvedExecutables: [String: String] = [:]
    private let fingerprintEncoder: JSONEncoder

    init(
        jobs: DroneJobEngine,
        maximumRetainedEntries: Int = DroneLimits.maxIdempotencyEntries,
        eventPageSize: Int = 256,
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
        syncEngine: DroneWorkspaceSyncEngine? = nil,
        harvestManager: DroneHarvestManager? = nil,
        authorizeHarvestRead: HarvestReadAuthorizer? = nil
    ) {
        self.syncCommits = DroneSyncCommitReceipts(capacity: maximumRetainedEntries)
        self.jobs = jobs
        self.syncEngine = syncEngine
        self.harvestManager = harvestManager
        self.authorizeHarvestRead = authorizeHarvestRead
        self.maximumRetainedEntries = max(1, maximumRetainedEntries)
        self.now = now
        self.eventPageSize = min(256, max(1, eventPageSize))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.fingerprintEncoder = encoder
    }

    /// Stateless unary read fast path: bypasses `DroneJobStore` completely
    /// (zero canonical JSON writes, zero `.events.bin` opens/unlinks, zero job
    /// retention) while enforcing lease validation, workspace containment,
    /// `offset`/`maxBytes` bounds, and `O_NOFOLLOW` symlink safety.
    func read(
        _ request: DroneToolReadRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolReadResult {
        try DroneToolValidation.validate(read: request)
        try validate(context)
        if DroneHarvestManager.isHarvestArchivePath(request.path) {
            return try await readHarvestArchive(request, context: context)
        }
        let workspaces = jobs.workspaces
        let workspaceID = context.lease.workspaceID
        let operation = DroneReadFileOperation(
            relativePath: request.path,
            maximumBytes: request.maxBytes + 1,
            offset: request.offset ?? 0
        )
        let data: Data
        do {
            data = try await DroneProcessWorkerPool.io.runAsync {
                try DroneWorkspaceOperations.readFile(
                    workspace: workspaces,
                    workspaceID: workspaceID,
                    operation: operation
                )
            }
        } catch let error as DroneJobError {
            throw Self.mapWorkspaceError(error)
        }
        return DroneToolReadResult(
            data: data.prefix(request.maxBytes),
            truncated: data.count > request.maxBytes
        )
    }

    /// Stateless paginated directory listing bypassing `DroneJobStore`.
    func listDirectory(
        _ request: DroneToolListDirectoryRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolListDirectoryResult {
        try validate(context)
        guard request.offset >= 0,
              (1 ... 1_024).contains(request.limit)
        else { throw DroneProtocolError.resourceLimit }
        if request.path != "." {
            try DroneToolValidation.validate(path: request.path)
        }
        let workspaces = jobs.workspaces
        let workspaceID = context.lease.workspaceID
        let operation = DroneListDirectoryOperation(relativePath: request.path, maximumEntries: 1_024)
        let entries: [DroneDirectoryEntry]
        do {
            entries = try await DroneProcessWorkerPool.io.runAsync {
                try DroneWorkspaceOperations.listDirectory(
                    workspace: workspaces,
                    workspaceID: workspaceID,
                    operation: operation
                )
            }
        } catch let error as DroneJobError {
            throw Self.mapWorkspaceError(error)
        }
        guard request.offset < entries.count else {
            return DroneToolListDirectoryResult(entries: [], truncated: false, nextOffset: nil)
        }
        let end = min(entries.count, request.offset + request.limit)
        let truncated = end < entries.count
        return DroneToolListDirectoryResult(
            entries: Array(entries[request.offset ..< end]),
            truncated: truncated,
            nextOffset: truncated ? end : nil
        )
    }

    func sync(
        _ request: DroneToolSyncRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolSyncResult {
        try validate(context)
        guard let syncEngine else { throw DroneProtocolError.invalidState }
        let result = try await syncEngine.sync(request)
        await finishSyncPostProcessing(workspaceId: request.workspaceId, lease: context.lease)
        return result
    }

    func syncChunk(
        _ request: DroneToolSyncRequest,
        context: DroneToolRequestContext, windowed: Bool = false
    ) async throws -> DroneWorkspaceSyncResponse {
        try validate(context)
        guard let syncEngine else { throw DroneProtocolError.invalidState }
        let apply: @Sendable () async throws -> DroneWorkspaceSyncResponse = {
            let response = try await syncEngine.receiveChunk(request, owner: context.lease.controllerID,
                leaseWorkspace: context.lease.workspaceID, key: windowed ? context.idempotencyKey : nil)
            if case .completed = response {
                await self.finishSyncPostProcessing(workspaceId: request.workspaceId, lease: context.lease)
            }
            return response
        }
        if windowed, request.isChunked, request.isFinalChunk {
            return try await syncCommits.commit(request, context: context, perform: apply)
        }
        return try await apply()
    }

    private func finishSyncPostProcessing(workspaceId: String, lease: DroneToolLease) async {
        if let syncEngine, let record = await syncEngine.syncedRecord(for: workspaceId) {
            try? jobs.workspaces.registerSyncedWorktree(
                record.worktreeURL,
                forWorkspaceId: workspaceId,
                mappedWorkspaceID: lease.workspaceID
            )
        }
        if let harvestManager {
            _ = try? await harvestManager.discardUnharvested(workspaceId: workspaceId)
        }
    }

    private func readHarvestArchive(
        _ request: DroneToolReadRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolReadResult {
        guard let harvestManager else { throw DroneProtocolError.invalidState }
        let components = request.path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 4,
              components[0] == DroneHarvestManager.harvestReadPathPrefix,
              DroneHarvestManager.isValidArchiveFilename(String(components[3]))
        else { throw DroneHarvestError.invalidArchivePath }
        let workspaceId = String(components[1])
        let jobId = String(components[2])
        try DroneHarvestManager.validateWorkspaceId(workspaceId)
        try DroneHarvestManager.validateJobId(jobId)
        let allowed: Bool
        if let authorizeHarvestRead {
            allowed = await authorizeHarvestRead(workspaceId, jobId, context.lease)
        } else {
            allowed = jobs.workspaces.allowsHarvestAccess(
                workspaceKey: workspaceId,
                leaseWorkspaceID: context.lease.workspaceID
            )
        }
        guard allowed else { throw DroneProtocolError.unauthorized }
        return try await harvestManager.readArchive(request)
    }

    /// Deduplicates by `(controllerID, context.idempotencyKey)` and persists
    /// only a compact metadata-only receipt (SHA-256 + bytesWritten +
    /// fingerprint) with zero Base64 body retention and zero `.events.bin`.
    func edit(
        _ request: DroneToolEditRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolEditResult {
        try DroneToolValidation.validate(edit: request)
        let key = try operationKey(context)
        let fingerprint = try Self.digest(fingerprintEncoder.encode(EditFingerprintPayload(
            workspaceID: context.lease.workspaceID,
            request: request
        )))
        if let existing = edits[key] {
            guard existing.fingerprint == fingerprint else { throw DroneProtocolError.idempotencyConflict }
            return try await existing.task.value
        }
        if let receipt = jobs.editReceipt(
            controllerID: key.controllerID,
            idempotencyKey: key.idempotencyKey,
            now: now()
        ) {
            guard receipt.workspaceID == context.lease.workspaceID,
                  receipt.requestFingerprint == fingerprint
            else { throw DroneProtocolError.idempotencyConflict }
            return DroneToolEditResult(bytesWritten: receipt.bytesWritten, sha256: receipt.sha256)
        }
        guard edits.count < maximumRetainedEntries else { throw DroneProtocolError.resourceLimit }
        let task = Task {
            try await self.performCompactEdit(request, context: context, fingerprint: fingerprint)
        }
        edits[key] = EditEntry(fingerprint: fingerprint, task: task)
        defer { edits.removeValue(forKey: key) }
        return try await task.value
    }

    private func performCompactEdit(
        _ request: DroneToolEditRequest,
        context: DroneToolRequestContext,
        fingerprint: String
    ) async throws -> DroneToolEditResult {
        let workspaces = jobs.workspaces
        let workspaceID = context.lease.workspaceID
        let operation = DroneConditionalEditOperation(
            relativePath: request.path,
            expectedSHA256: request.expectedSHA256,
            oldData: request.oldData,
            newData: request.newData,
            maximumBytes: DroneLimits.maxToolReadBytes
        )
        let editResult: DroneFileEditResult
        do {
            editResult = try await DroneProcessWorkerPool.io.runAsync {
                try DroneWorkspaceOperations.conditionalEdit(
                    workspace: workspaces,
                    workspaceID: workspaceID,
                    operation: operation
                )
            }
        } catch let error as DroneJobError {
            throw Self.mapWorkspaceError(error)
        }
        let receipt = DroneEditReceipt(
            controllerID: context.lease.controllerID,
            workspaceID: workspaceID,
            idempotencyKey: context.idempotencyKey,
            requestFingerprint: fingerprint,
            bytesWritten: editResult.bytesWritten,
            sha256: editResult.sha256,
            createdAt: now()
        )
        let jobsEngine = jobs
        try await DroneProcessWorkerPool.io.runAsync {
            try jobsEngine.storeEditReceipt(receipt)
        }
        return DroneToolEditResult(bytesWritten: editResult.bytesWritten, sha256: editResult.sha256)
    }

    func run(
        _ request: DroneToolProcessRequest,
        context: DroneToolRequestContext
    ) async throws -> AsyncThrowingStream<DroneToolEvent, Error> {
        try await run(request, context: context, protocolVersion: .v1)
    }

    func run(
        _ request: DroneToolProcessRequest,
        context: DroneToolRequestContext,
        protocolVersion: DroneToolProtocolVersion
    ) async throws -> AsyncThrowingStream<DroneToolEvent, Error> {
        try DroneToolValidation.validate(process: request)
        if let key = request.workspaceKey, !jobs.workspaces.allowsHarvestAccess(workspaceKey: key, leaseWorkspaceID: context.lease.workspaceID) {
            throw DroneProtocolError.unauthorized
        }
        if request.harvest != nil && harvestManager == nil { throw DroneProtocolError.invalidState }
        if request.harvest?.compression == .zstd, protocolVersion != .v2 {
            throw DroneProtocolError.negotiationFailed
        }
        let executable = try resolveExecutable(request.executable)
        let operation = DroneProcessOperation(
            executablePath: executable,
            arguments: request.arguments,
            relativeDirectory: request.workingDirectory ?? ".",
            timeoutMilliseconds: Int((request.timeout * 1_000).rounded(.up)),
            standardOutputLimit: request.outputLimit,
            standardErrorLimit: request.outputLimit
        )
        let key = try operationKey(context)
        let snapshot = try createTracked(
            operation: .process(operation),
            key: key,
            context: context,
            environment: request.environment,
            environmentReferences: request.envReferences,
            workspaceKey: request.workspaceKey,
            harvest: request.harvest
        )
        return stream(
            snapshot.id, key: key, context: context,
            outputKind: .process, outputLimit: request.outputLimit,
            protocolVersion: protocolVersion
        )
    }

    func diff(
        _ request: DroneToolDiffRequest,
        context: DroneToolRequestContext
    ) async throws -> AsyncThrowingStream<DroneToolEvent, Error> {
        try await diff(request, context: context, protocolVersion: .v1)
    }

    func diff(
        _ request: DroneToolDiffRequest,
        context: DroneToolRequestContext,
        protocolVersion: DroneToolProtocolVersion
    ) async throws -> AsyncThrowingStream<DroneToolEvent, Error> {
        try DroneToolValidation.validate(diff: request)
        let operation = DroneGitDiffOperation(
            relativePath: request.paths.count == 1 ? request.paths.first : nil,
            relativePaths: request.paths,
            contextLines: request.contextLines,
            outputLimit: request.maxBytes
        )
        let key = try operationKey(context)
        let snapshot = try createTracked(operation: .gitDiff(operation), key: key, context: context)
        return stream(
            snapshot.id, key: key, context: context,
            outputKind: .diff, outputLimit: request.maxBytes,
            protocolVersion: protocolVersion
        )
    }

    func attach(
        _ attach: DroneToolAttachBody,
        context: DroneToolRequestContext,
        protocolVersion: DroneToolProtocolVersion = .v1
    ) async throws -> DroneToolReplay {
        try validate(context)
        let snapshot = try durableOperation(lease: context.lease, requestID: attach.originalRequestID)
        guard let correlation = snapshot.request.toolCorrelation else {
            throw DroneProtocolError.invalidIdentifier
        }
        let storedScopeLease = DroneToolLease(
            id: context.lease.id,
            controllerID: snapshot.controllerID,
            droneID: correlation.droneID,
            jobID: context.lease.jobID,
            workspaceID: snapshot.request.workspaceID,
            expiresAt: context.lease.expiresAt
        )
        try DroneToolWorkerAuthorization.authorizeReplay(
            storedLease: storedScopeLease,
            requestingLease: context.lease
        )
        let outputKind: OutputKind
        let outputLimit: Int
        let permission: DroneControllerPermissions
        switch snapshot.request.operation {
        case .process(let operation):
            outputKind = .process
            outputLimit = operation.standardOutputLimit
            permission = snapshot.request.environmentReferences?.isEmpty == false ? [.jobs, .agent] : .jobs
        case .gitDiff(let operation):
            outputKind = .diff
            outputLimit = operation.outputLimit
            permission = .git
        default:
            throw DroneProtocolError.invalidIdentifier
        }

        let seekResult: DroneJobCursorSeekResult?
        let attachedBody: DroneToolAttachedBody?
        if protocolVersion == .v2 {
            let seek = try jobs.seekOutputCursor(
                id: snapshot.id,
                controllerID: context.lease.controllerID,
                outputSequence: attach.nextSequence,
                offsets: attach.offsets,
                outputLimit: outputLimit,
                isDiff: outputKind == .diff,
                allowTailResync: true
            )
            seekResult = seek
            attachedBody = DroneToolAttachedBody(
                resynced: seek.resynced,
                nextSequence: seek.nextSequence,
                offsets: seek.offsets,
                droppedBytes: seek.droppedBytes,
                droppedEvents: seek.droppedEvents
            )
        } else {
            if attach.nextSequence == 0, attach.offsets == DroneToolStreamOffsets() {
                seekResult = try jobs.seekOutputCursor(
                    id: snapshot.id,
                    controllerID: context.lease.controllerID,
                    outputSequence: 0,
                    offsets: DroneToolStreamOffsets(),
                    outputLimit: outputLimit,
                    isDiff: outputKind == .diff,
                    allowTailResync: false
                )
            } else {
                seekResult = nil
            }
            attachedBody = nil
        }

        return DroneToolReplay(
            originalRequestID: correlation.requestID,
            idempotencyKey: correlation.idempotencyKey,
            permission: permission,
            storedControllerID: snapshot.controllerID,
            storedDroneID: correlation.droneID,
            storedWorkspaceID: snapshot.request.workspaceID,
            attached: attachedBody,
            events: stream(
                snapshot.id,
                key: nil,
                context: context,
                outputKind: outputKind,
                outputLimit: outputLimit,
                protocolVersion: protocolVersion,
                cursor: attach,
                seek: seekResult
            )
        )
    }

    func operationPermission(
        context: DroneToolRequestContext,
        operationRequestID: UUID
    ) throws -> DroneControllerPermissions {
        try validate(context)
        let snapshot = try durableOperation(lease: context.lease, requestID: operationRequestID)
        switch snapshot.request.operation {
        case .process:
            return snapshot.request.environmentReferences?.isEmpty == false ? [.jobs, .agent] : .jobs
        case .gitDiff: return .git
        default: throw DroneProtocolError.invalidIdentifier
        }
    }

    func cancel(context: DroneToolRequestContext, operationRequestID: UUID) async throws {
        try validate(context)
        let snapshot = try durableOperation(lease: context.lease, requestID: operationRequestID)
        _ = try jobs.cancelJob(id: snapshot.id, controllerID: context.lease.controllerID)
    }

    /// Trusted worker-owner cancellation. Unlike remote tool calls, local
    /// revocation remains authoritative after a granted lease expires.
    func cancelOwnedOperation(lease: DroneToolLease, operationRequestID: UUID) throws {
        let snapshot = try durableOperation(lease: lease, requestID: operationRequestID)
        _ = try jobs.cancelJob(id: snapshot.id, controllerID: lease.controllerID)
    }

    private func durableOperation(lease: DroneToolLease, requestID: UUID) throws -> DroneJobSnapshot {
        let snapshot: DroneJobSnapshot
        var matchedViaAlias = false
        do {
            snapshot = try jobs.snapshot(controllerID: lease.controllerID, toolRequestID: requestID)
        } catch DroneJobError.jobNotFound {
            let aliasKey = RequestIndexKey(controllerID: lease.controllerID, requestID: requestID)
            guard let aliasedJobID = requestIDIndex[aliasKey] else {
                throw DroneProtocolError.invalidIdentifier
            }
            do {
                snapshot = try jobs.snapshot(id: aliasedJobID, controllerID: lease.controllerID)
                matchedViaAlias = true
            } catch DroneJobError.jobNotFound {
                requestIDIndex.removeValue(forKey: aliasKey)
                throw DroneProtocolError.invalidIdentifier
            }
        }
        guard now() - snapshot.createdAt < DroneLimits.idempotencyLifetime else {
            throw DroneProtocolError.invalidIdentifier
        }
        guard snapshot.request.workspaceID == lease.workspaceID,
              snapshot.request.toolCorrelation?.droneID == lease.droneID,
              matchedViaAlias || snapshot.request.toolCorrelation?.requestID == requestID
        else { throw DroneProtocolError.unauthorized }
        return snapshot
    }

    private func operationKey(_ context: DroneToolRequestContext) throws -> OperationKey {
        try validate(context)
        return OperationKey(
            controllerID: context.lease.controllerID,
            idempotencyKey: context.idempotencyKey
        )
    }

    private func createTracked(
        operation: DroneJobOperation,
        key: OperationKey,
        context: DroneToolRequestContext,
        environment: [String: String] = [:],
        environmentReferences: [String: String]? = nil,
        workspaceKey: String? = nil,
        harvest: DroneHarvestSpec? = nil
    ) throws -> DroneJobSnapshot {
        let candidateRequest = request(
            operation: operation,
            context: context,
            environment: environment,
            environmentReferences: environmentReferences,
            workspaceKey: workspaceKey,
            harvest: harvest
        )
        if var entry = operations[key] {
            if let existing = try? jobs.snapshot(id: entry.jobID, controllerID: context.lease.controllerID) {
                guard existing.request.isIdempotentlyEquivalent(to: candidateRequest) else {
                    throw DroneProtocolError.idempotencyConflict
                }
                registerRequestAlias(context.requestID, for: key, entry: &entry)
                if existing.state.isTerminal {
                    pruneOperation(key: key)
                }
                return existing
            }
            pruneOperation(key: key)
        }

        // Durable idempotent retry may still resolve after in-memory pruning or restart.
        if let durable = try? jobs.snapshot(
            controllerID: context.lease.controllerID,
            idempotencyKey: context.idempotencyKey
        ), now() - durable.createdAt < DroneLimits.idempotencyLifetime {
            guard durable.request.isIdempotentlyEquivalent(to: candidateRequest) else {
                throw DroneProtocolError.idempotencyConflict
            }
            if !durable.state.isTerminal {
                let aliasKey = RequestIndexKey(controllerID: context.lease.controllerID, requestID: context.requestID)
                requestIDIndex[aliasKey] = durable.id
            }
            return durable
        }

        if operations.count >= maximumRetainedEntries {
            pruneTerminalOperations()
        }
        guard operations.count < maximumRetainedEntries else {
            throw DroneProtocolError.resourceLimit
        }
        let snapshot = try create(request: candidateRequest, context: context)
        let entry = OperationEntry(
            jobID: snapshot.id,
            controllerID: context.lease.controllerID,
            requestIDs: [context.requestID]
        )
        operations[key] = entry
        requestIDIndex[RequestIndexKey(controllerID: context.lease.controllerID, requestID: context.requestID)] = snapshot.id
        return snapshot
    }

    private func registerRequestAlias(_ requestID: UUID, for key: OperationKey, entry: inout OperationEntry) {
        if entry.requestIDs.count < 16 {
            entry.requestIDs.insert(requestID)
            operations[key] = entry
            requestIDIndex[RequestIndexKey(controllerID: entry.controllerID, requestID: requestID)] = entry.jobID
        }
    }

    private func pruneOperation(key: OperationKey) {
        guard let removed = operations.removeValue(forKey: key) else { return }
        for requestID in removed.requestIDs {
            let aliasKey = RequestIndexKey(controllerID: removed.controllerID, requestID: requestID)
            if requestIDIndex[aliasKey] == removed.jobID {
                requestIDIndex.removeValue(forKey: aliasKey)
            }
        }
    }

    private func pruneTerminalOperations() {
        for (key, entry) in operations {
            do {
                if try jobs.snapshot(id: entry.jobID, controllerID: entry.controllerID).state.isTerminal {
                    pruneOperation(key: key)
                }
            } catch DroneJobError.jobNotFound {
                pruneOperation(key: key)
            } catch {}
        }
    }

    private enum OutputKind {
        case process
        case diff
    }

    private func request(
        operation: DroneJobOperation,
        context: DroneToolRequestContext,
        environment: [String: String],
        environmentReferences: [String: String]? = nil,
        workspaceKey: String? = nil,
        harvest: DroneHarvestSpec? = nil
    ) -> DroneJobRequest {
        DroneJobRequest(
            workspaceID: context.lease.workspaceID,
            operation: operation,
            environment: environment,
            toolCorrelation: DroneJobToolCorrelation(
                requestID: context.requestID,
                idempotencyKey: context.idempotencyKey,
                droneID: context.lease.droneID, leaseJobID: context.lease.jobID
            ),
            workspaceKey: workspaceKey,
            environmentReferences: environmentReferences,
            harvest: harvest
        )
    }

    private func create(
        request jobRequest: DroneJobRequest,
        context: DroneToolRequestContext
    ) throws -> DroneJobSnapshot {
        do {
            return try jobs.createJob(DroneJobCreate(
                controllerID: context.lease.controllerID,
                idempotencyKey: context.idempotencyKey,
                request: jobRequest
            ))
        } catch DroneJobError.idempotencyConflict {
            throw DroneProtocolError.idempotencyConflict
        }
    }

    private func stream(
        _ id: DroneJobID,
        key: OperationKey?,
        context: DroneToolRequestContext,
        outputKind: OutputKind,
        outputLimit: Int,
        protocolVersion: DroneToolProtocolVersion,
        cursor: DroneToolAttachBody? = nil,
        seek: DroneJobCursorSeekResult? = nil
    ) -> AsyncThrowingStream<DroneToolEvent, Error> {
        let onTerminal: (@Sendable () async -> Void)? = if let opKey = key {
            { [weak self] in await self?.pruneOperation(key: opKey) }
        } else {
            nil
        }
        let reader = OutputReader(
            jobs: jobs, id: id, controllerID: context.lease.controllerID,
            kind: outputKind, limit: outputLimit, pageSize: eventPageSize,
            protocolVersion: protocolVersion, cursor: cursor, seek: seek,
            onTerminal: onTerminal
        )
        // Pull-based delivery retains at most one bounded event page, not a producer task's queue.
        return AsyncThrowingStream(unfolding: { try await reader.next() })
    }

    private actor OutputReader {
        let jobs: DroneJobEngine
        let id: DroneJobID
        let controllerID: UUID
        let kind: OutputKind
        let pageSize: Int
        let protocolVersion: DroneToolProtocolVersion
        let replaySequence: UInt64
        let expectedOffsets: DroneToolStreamOffsets
        let onTerminal: (@Sendable () async -> Void)?
        var cursorValidated: Bool
        var remaining: Int
        var latestSequence: UInt64
        var sequence: UInt64
        var offsets: DroneToolStreamOffsets
        var droppedBytes: DroneToolStreamOffsets?
        var queued: [DroneToolEvent] = []
        var queuedHead = 0
        var pending: [DroneToolStream: Data] = [:]
        var pendingOrder: [DroneToolStream] = []
        var truncated = false
        var stdoutTruncated = false
        var stderrTruncated = false
        var diffTruncated = false
        var finished = false

        init(
            jobs: DroneJobEngine,
            id: DroneJobID,
            controllerID: UUID,
            kind: OutputKind,
            limit: Int,
            pageSize: Int,
            protocolVersion: DroneToolProtocolVersion,
            cursor: DroneToolAttachBody?,
            seek: DroneJobCursorSeekResult?,
            onTerminal: (@Sendable () async -> Void)?
        ) {
            self.jobs = jobs
            self.id = id
            self.controllerID = controllerID
            self.kind = kind
            self.pageSize = pageSize
            self.protocolVersion = protocolVersion
            self.onTerminal = onTerminal
            if let seek {
                latestSequence = seek.afterJobSequence
                sequence = seek.nextSequence
                offsets = seek.offsets
                replaySequence = seek.nextSequence
                expectedOffsets = seek.offsets
                cursorValidated = true
                let consumed = seek.offsets.standardOutput + seek.offsets.standardError + seek.offsets.diff
                remaining = max(0, limit - Int(clamping: consumed))
                truncated = seek.alreadyTruncatedByLimit
                if seek.alreadyTruncatedByLimit {
                    if kind == .diff { diffTruncated = true } else {
                        stdoutTruncated = true
                        stderrTruncated = true
                    }
                }
                droppedBytes = seek.resynced ? seek.droppedBytes : nil
            } else {
                latestSequence = 0
                sequence = 0
                offsets = DroneToolStreamOffsets()
                remaining = limit
                replaySequence = cursor?.nextSequence ?? 0
                expectedOffsets = cursor?.offsets ?? DroneToolStreamOffsets()
                cursorValidated = cursor == nil
                droppedBytes = nil
            }
        }

        func next() async throws -> DroneToolEvent? {
            try Task.checkCancellation()
            try validateCursor()
            while queuedHead >= queued.count && !finished {
                if queuedHead > 0 {
                    queued.removeAll(keepingCapacity: true)
                    queuedHead = 0
                }
                try Task.checkCancellation()
                let page = try jobs.events(
                    id: id, controllerID: controllerID, afterSequence: latestSequence,
                    maximumEvents: pageSize
                )
                for event in page.events {
                    latestSequence = event.sequence
                    switch event.payload {
                    case .output(let output):
                        handleOutput(output)
                    case .truncated(let jobStream):
                        truncated = true
                        markStreamTruncated(jobStream)
                    default: break
                    }
                }
                try validateCursor()
                let snapshot = try jobs.snapshot(id: id, controllerID: controllerID)
                // A terminal snapshot can be newer than this page. Drain through its terminal event.
                if snapshot.state.isTerminal && latestSequence >= snapshot.latestSequence {
                    await onTerminal?()
                    if protocolVersion == .v1 {
                        for stream in pendingOrder {
                            if let data = pending[stream] { emit(data, stream: stream, truncated: truncated) }
                        }
                        pending.removeAll()
                        pendingOrder.removeAll()
                    }
                    guard sequence >= replaySequence else { throw DroneProtocolError.invalidState }
                    try validateCursor()
                    if snapshot.state == .failed, snapshot.failure?.code == .secretResolutionFailed {
                        finished = true
                        throw DroneJobError.secretResolutionFailed
                    }
                    queued.append(.completed(makeCompletionBody(from: snapshot)))
                    finished = true
                } else if queuedHead >= queued.count, latestSequence >= page.latestSequence {
                    await jobs.waitForChange(
                        id: id,
                        controllerID: controllerID,
                        afterSequence: latestSequence
                    )
                }
            }
            try validateCursor()
            guard queuedHead < queued.count else { return nil }
            let nextEvent = queued[queuedHead]
            queuedHead += 1
            if queuedHead == queued.count {
                queued.removeAll(keepingCapacity: true)
                queuedHead = 0
            }
            return nextEvent
        }

        private func handleOutput(_ output: DroneJobOutput) {
            let stream: DroneToolStream = switch kind {
            case .process:
                output.stream == .standardOutput ? .standardOutput : .standardError
            case .diff: .diff
            }
            let take = min(remaining, output.data.count)
            remaining -= take
            let clipped = take < output.data.count
            if clipped {
                truncated = true
                markToolStreamTruncated(stream)
            }
            guard take > 0 else { return }

            if protocolVersion == .v2 {
                // Zero 1-byte holdback and zero per-chunk Data merge copies under `tools.v2`.
                let payload = take == output.data.count ? output.data : Data(output.data.prefix(take))
                emit(payload, stream: stream, truncated: clipped)
                return
            }

            let start = output.data.startIndex
            let end = start + take
            let lastIndex = end - 1
            // Legacy `tools.v1`: keep 1 byte buffered per stream so late truncation has a valid marker.
            if let previous = pending[stream] {
                var combined = Data(capacity: take)
                combined.append(previous)
                if take > 1 {
                    combined.append(output.data[start ..< lastIndex])
                }
                emit(combined, stream: stream, truncated: false)
            } else if take > 1 {
                emit(Data(output.data[start ..< lastIndex]), stream: stream, truncated: false)
            }
            pending[stream] = Data(output.data[lastIndex ..< end])
            if pendingOrder.last != stream {
                pendingOrder.removeAll { $0 == stream }
                pendingOrder.append(stream)
            }
        }

        private func markStreamTruncated(_ jobStream: DroneJobStream) {
            switch kind {
            case .process:
                if jobStream == .standardOutput { stdoutTruncated = true } else { stderrTruncated = true }
            case .diff:
                diffTruncated = true
            }
        }

        private func markToolStreamTruncated(_ stream: DroneToolStream) {
            switch stream {
            case .standardOutput: stdoutTruncated = true
            case .standardError: stderrTruncated = true
            case .diff: diffTruncated = true
            }
        }

        private func makeCompletionBody(from snapshot: DroneJobSnapshot) -> DroneToolCompletionBody {
            let status: DroneToolCompletionStatus = switch snapshot.state {
            case .completed: .succeeded
            case .cancelled: .cancelled
            default: .failed
            }
            var processResult: DroneProcessResult?
            if case .process(let result)? = snapshot.result {
                processResult = result
            }
            let exitCode: Int32? = status != .cancelled ? processResult?.exitCode : nil
            guard protocolVersion == .v2 else {
                return DroneToolCompletionBody(
                    status: status,
                    exitCode: exitCode,
                    finalSequence: sequence,
                    harvestArtifact: snapshot.harvestArtifact, resumeHint: snapshot.resumeHint
                )
            }
            let outTrunc: Bool? = kind == .process
                ? (stdoutTruncated || (processResult?.standardOutputTruncated ?? false))
                : nil
            let errTrunc: Bool? = kind == .process
                ? (stderrTruncated || (processResult?.standardErrorTruncated ?? false))
                : nil
            let diffTrunc: Bool? = kind == .diff
                ? (diffTruncated || (processResult?.standardOutputTruncated ?? false)
                    || (processResult?.standardErrorTruncated ?? false))
                : nil
            let reason = snapshot.failure.map {
                DroneJobFailureSanitizer.clampAndScrub($0.message, scrubber: nil)
            }
            return DroneToolCompletionBody(
                status: status,
                exitCode: exitCode,
                finalSequence: sequence,
                harvestArtifact: snapshot.harvestArtifact,
                signal: processResult?.signal,
                standardOutputTruncated: outTrunc,
                standardErrorTruncated: errTrunc,
                diffTruncated: diffTrunc,
                failureCode: snapshot.failure?.code.rawValue,
                failureReason: reason,
                rusage: processResult?.resourceUsage,
                droppedBytes: droppedBytes, resumeHint: snapshot.resumeHint
            )
        }

        private func validateCursor() throws {
            guard !cursorValidated, sequence == replaySequence else { return }
            guard offsets == expectedOffsets else { throw DroneProtocolError.invalidState }
            cursorValidated = true
        }

        private func emit(_ data: Data, stream: DroneToolStream, truncated: Bool) {
            let body = DroneToolOutputBody(
                sequence: sequence, offset: offsets[stream], stream: stream,
                data: data, truncated: truncated
            )
            if sequence >= replaySequence { queued.append(.output(body)) }
            sequence += 1
            offsets[stream] += UInt64(data.count)
        }
    }

    private func resolveExecutable(_ name: String) throws -> String {
        if let cached = resolvedExecutables[name],
           FileManager.default.isExecutableFile(atPath: cached) {
            return cached
        }
        for directory in ["/usr/bin", "/bin", "/opt/homebrew/bin", "/usr/local/bin"] {
            let path = "\(directory)/\(name)"
            if FileManager.default.isExecutableFile(atPath: path) {
                if resolvedExecutables.count >= 64 { resolvedExecutables.removeAll(keepingCapacity: true) }
                resolvedExecutables[name] = path
                return path
            }
        }
        resolvedExecutables.removeValue(forKey: name)
        throw DroneProtocolError.unauthorized
    }

    private func validate(_ context: DroneToolRequestContext) throws {
        guard context.lease.expiresAt.isFinite, context.lease.expiresAt > now() else {
            throw DroneProtocolError.unauthorized
        }
        guard DroneEnvelope.isValidIdempotencyKey(context.idempotencyKey) else {
            throw DroneProtocolError.invalidIdentifier
        }
    }

    private static func mapWorkspaceError(_ error: DroneJobError) -> Error {
        switch error {
        case .unauthorized: DroneProtocolError.unauthorized
        case .resourceLimit: DroneProtocolError.resourceLimit
        case .invalidRequest: DroneProtocolError.invalidState
        default: error
        }
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func digest(_ data: Data) -> String {
        let hash = SHA256.hash(data: data)
        var utf8 = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in hash {
            utf8[index] = hexDigits[Int(byte >> 4)]
            utf8[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: utf8, as: UTF8.self)
    }
}
