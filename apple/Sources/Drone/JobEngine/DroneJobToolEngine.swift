import CryptoKit
import Foundation

struct DroneToolReplay {
    let originalRequestID: UUID
    let idempotencyKey: String
    let permission: DroneControllerPermissions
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
        context: DroneToolRequestContext
    ) async throws -> DroneWorkspaceSyncResponse {
        try validate(context)
        guard let syncEngine else { throw DroneProtocolError.invalidState }
        let response = try await syncEngine.receiveChunk(request)
        if case .completed = response {
            await finishSyncPostProcessing(workspaceId: request.workspaceId, lease: context.lease)
        }
        return response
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
              components[3] == DroneHarvestManager.archiveFilename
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
        try DroneToolValidation.validate(process: request)
        if let key = request.workspaceKey, !jobs.workspaces.allowsHarvestAccess(workspaceKey: key, leaseWorkspaceID: context.lease.workspaceID) {
            throw DroneProtocolError.unauthorized
        }
        if request.harvest != nil && harvestManager == nil { throw DroneProtocolError.invalidState }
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
            environmentReferences: request.envReferences, workspaceKey: request.workspaceKey, harvest: request.harvest
        )
        return stream(
            snapshot.id, key: key, context: context,
            outputKind: .process, outputLimit: request.outputLimit, immediateOutput: snapshot.request.toolCorrelation?.immediateOutput == true
        )
    }

    func diff(
        _ request: DroneToolDiffRequest,
        context: DroneToolRequestContext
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
            outputKind: .diff, outputLimit: request.maxBytes, immediateOutput: snapshot.request.toolCorrelation?.immediateOutput == true
        )
    }

    func attach(
        _ attach: DroneToolAttachBody,
        context: DroneToolRequestContext
    ) async throws -> DroneToolReplay {
        try validate(context)
        let snapshot = try durableOperation(lease: context.lease, requestID: attach.originalRequestID)
        guard let correlation = snapshot.request.toolCorrelation else {
            throw DroneProtocolError.invalidIdentifier
        }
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
        return DroneToolReplay(
            originalRequestID: correlation.requestID,
            idempotencyKey: correlation.idempotencyKey,
            permission: permission,
            events: stream(
                snapshot.id,
                key: nil,
                context: context,
                outputKind: outputKind,
                outputLimit: outputLimit,
                immediateOutput: correlation.immediateOutput == true, cursor: attach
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
        environmentReferences: [String: String]? = nil, workspaceKey: String? = nil, harvest: DroneHarvestSpec? = nil
    ) throws -> DroneJobSnapshot {
        var candidateRequest = request(
            operation: operation,
            context: context,
            environment: environment,
            environmentReferences: environmentReferences
        )
        candidateRequest.workspaceKey = workspaceKey
        candidateRequest.harvest = harvest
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
        environmentReferences: [String: String]? = nil
    ) -> DroneJobRequest {
        DroneJobRequest(
            workspaceID: context.lease.workspaceID,
            operation: operation,
            environment: environment,
            toolCorrelation: DroneJobToolCorrelation(
                immediateOutput: context.immediateOutput ? true : nil,
                requestID: context.requestID,
                idempotencyKey: context.idempotencyKey,
                droneID: context.lease.droneID
            ),
            environmentReferences: environmentReferences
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
        immediateOutput: Bool, cursor: DroneToolAttachBody? = nil
    ) -> AsyncThrowingStream<DroneToolEvent, Error> {
        let onTerminal: (@Sendable () async -> Void)? = if let opKey = key {
            { [weak self] in await self?.pruneOperation(key: opKey) }
        } else {
            nil
        }
        let reader = OutputReader(
            jobs: jobs, id: id, controllerID: context.lease.controllerID,
            kind: outputKind, limit: outputLimit, pageSize: eventPageSize,
            cursor: cursor, immediateOutput: immediateOutput, onTerminal: onTerminal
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
        let replaySequence: UInt64
        let expectedOffsets: DroneToolStreamOffsets
        let onTerminal: (@Sendable () async -> Void)?
        var cursorValidated: Bool
        var remaining: Int
        var latestSequence: UInt64 = 0
        var sequence: UInt64 = 0
        var offsets = DroneToolStreamOffsets()
        var queued: [DroneToolEvent] = []
        var queuedHead = 0
        var pending: [DroneToolStream: Data] = [:]
        var pendingOrder: [DroneToolStream] = []
        let immediateOutput: Bool
        var truncatedStreams: Set<DroneToolStream> = []
        var truncated = false
        var finished = false

        init(jobs: DroneJobEngine, id: DroneJobID, controllerID: UUID,
             kind: OutputKind, limit: Int, pageSize: Int, cursor: DroneToolAttachBody?, immediateOutput: Bool,
             onTerminal: (@Sendable () async -> Void)?) {
            self.immediateOutput = immediateOutput
            self.jobs = jobs
            self.id = id
            self.controllerID = controllerID
            self.kind = kind
            self.remaining = limit
            self.pageSize = pageSize
            self.onTerminal = onTerminal
            replaySequence = cursor?.nextSequence ?? 0
            expectedOffsets = cursor?.offsets ?? DroneToolStreamOffsets()
            cursorValidated = cursor == nil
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
                        let stream: DroneToolStream = switch kind {
                        case .process:
                            output.stream == .standardOutput ? .standardOutput : .standardError
                        case .diff: .diff
                        }
                        let take = min(remaining, output.data.count)
                        remaining -= take
                        truncated = truncated || take < output.data.count
                        if take < output.data.count { truncatedStreams.insert(stream) }
                        if immediateOutput {
                            if take > 0 {
                                let bytes = take == output.data.count ? output.data : output.data.prefix(take)
                                emit(bytes, stream: stream, truncated: false)
                            }
                        } else if take > 0 {
                            let start = output.data.startIndex
                            let end = start + take
                            let lastIndex = end - 1
                            // Combine previous 1-byte trailer with current chunk prefix so we emit
                            // ONE frame per chunk instead of doubling frame count with 1-byte trailers.
                            // Keep 1 byte buffered per stream so late truncation has a valid marker.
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
                    case .truncated(let source):
                        truncated = true
                        truncatedStreams.insert(kind == .diff ? .diff : (source == .standardOutput ? .standardOutput : .standardError))
                    default: break
                    }
                }
                try validateCursor()
                let snapshot = try jobs.snapshot(id: id, controllerID: controllerID)
                // A terminal snapshot can be newer than this page. Drain through its terminal event.
                if snapshot.state.isTerminal && latestSequence >= snapshot.latestSequence {
                    await onTerminal?()
                    for stream in pendingOrder {
                        if let data = pending[stream] { emit(data, stream: stream, truncated: truncated) }
                    }
                    pending.removeAll()
                    pendingOrder.removeAll()
                    guard sequence >= replaySequence else { throw DroneProtocolError.invalidState }
                    try validateCursor()
                    if snapshot.state == .failed, snapshot.failure?.code == .secretResolutionFailed {
                        finished = true
                        throw DroneJobError.secretResolutionFailed
                    }
                    let status: DroneToolCompletionStatus = switch snapshot.state {
                    case .completed: .succeeded
                    case .cancelled: .cancelled
                    default: .failed
                    }
                    var exitCode: Int32?
                    if status != .cancelled, case .process(let result)? = snapshot.result {
                        exitCode = result.exitCode
                    }
                    var completion = DroneToolCompletionBody(
                        status: status,
                        exitCode: exitCode,
                        finalSequence: sequence,
                        harvestArtifact: snapshot.harvestArtifact
                    )
                    if immediateOutput {
                        completion.truncatedStreams = truncatedStreams
                        completion.failureCode = snapshot.failure?.code.rawValue
                        completion.failureReason = snapshot.failure?.message
                        if case .process(let result)? = snapshot.result {
                            completion.signal = result.signal
                            completion.rusage = result.rusage
                        }
                    }
                    queued.append(.completed(completion))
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
