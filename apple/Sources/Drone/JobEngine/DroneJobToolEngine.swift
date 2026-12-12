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

    private let jobs: DroneJobEngine
    private let syncEngine: DroneWorkspaceSyncEngine?
    private let harvestManager: DroneHarvestManager?
    private let authorizeHarvestRead: HarvestReadAuthorizer?
    private struct EditEntry {
        let fingerprint: String
        let task: Task<DroneToolEditResult, Error>
    }

    private var edits: [String: EditEntry] = [:]
    private let maximumRetainedEntries: Int
    private let eventPageSize: Int
    private let now: @Sendable () -> TimeInterval
    private struct OperationEntry {
        let jobID: DroneJobID
        let controllerID: UUID
    }

    private var operations: [String: OperationEntry] = [:]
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

    func read(
        _ request: DroneToolReadRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolReadResult {
        try DroneToolValidation.validate(read: request)
        try validate(context)
        if DroneHarvestManager.isHarvestArchivePath(request.path) {
            return try await readHarvestArchive(request, context: context)
        }
        let snapshot = try await complete(
            operation: .readFile(DroneReadFileOperation(
                relativePath: request.path,
                maximumBytes: request.maxBytes + 1,
                offset: request.offset
            )),
            context: context
        )
        guard case .file(let data)? = snapshot.result else { throw DroneJobError.storeCorrupted }
        return DroneToolReadResult(
            data: data.prefix(request.maxBytes),
            truncated: data.count > request.maxBytes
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

    func edit(
        _ request: DroneToolEditRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolEditResult {
        try DroneToolValidation.validate(edit: request)
        let key = try correlationKey(context)
        let fingerprint = try Self.digest(fingerprintEncoder.encode(request))
        if let existing = edits[key] {
            guard existing.fingerprint == fingerprint else { throw DroneProtocolError.idempotencyConflict }
            return try await existing.task.value
        }
        guard edits.count < maximumRetainedEntries else { throw DroneProtocolError.resourceLimit }
        let task = Task { try await self.performEdit(request, context: context) }
        edits[key] = EditEntry(fingerprint: fingerprint, task: task)
        defer { edits.removeValue(forKey: key) }
        return try await task.value
    }

    private func performEdit(
        _ request: DroneToolEditRequest,
        context: DroneToolRequestContext
    ) async throws -> DroneToolEditResult {
        let snapshot = try await complete(
            operation: .conditionalEdit(DroneConditionalEditOperation(
                relativePath: request.path,
                expectedSHA256: request.expectedSHA256,
                oldData: request.oldData,
                newData: request.newData,
                maximumBytes: DroneLimits.maxToolReadBytes
            )),
            context: context
        )
        guard case .fileEdit(let result)? = snapshot.result else { throw DroneJobError.storeCorrupted }
        return DroneToolEditResult(bytesWritten: result.bytesWritten, sha256: result.sha256)
    }

    func run(
        _ request: DroneToolProcessRequest,
        context: DroneToolRequestContext
    ) async throws -> AsyncThrowingStream<DroneToolEvent, Error> {
        try DroneToolValidation.validate(process: request)
        let executable = try resolveExecutable(request.executable)
        let operation = DroneProcessOperation(
            executablePath: executable,
            arguments: request.arguments,
            relativeDirectory: request.workingDirectory ?? ".",
            timeoutMilliseconds: Int((request.timeout * 1_000).rounded(.up)),
            standardOutputLimit: request.outputLimit,
            standardErrorLimit: request.outputLimit
        )
        let snapshot = try createTracked(
            operation: .process(operation),
            context: context,
            environment: request.environment,
            environmentReferences: request.envReferences
        )
        return stream(snapshot.id, context: context, outputKind: .process, outputLimit: request.outputLimit)
    }

    func diff(
        _ request: DroneToolDiffRequest,
        context: DroneToolRequestContext
    ) async throws -> AsyncThrowingStream<DroneToolEvent, Error> {
        try DroneToolValidation.validate(diff: request)
        // The durable typed Git operation currently supports one path and the default context only.
        guard request.paths.count <= 1, request.contextLines == 3 else {
            throw DroneProtocolError.resourceLimit
        }
        let operation = DroneGitDiffOperation(
            relativePath: request.paths.first,
            outputLimit: request.maxBytes
        )
        let snapshot = try createTracked(operation: .gitDiff(operation), context: context)
        return stream(snapshot.id, context: context, outputKind: .diff, outputLimit: request.maxBytes)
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
                context: context,
                outputKind: outputKind,
                outputLimit: outputLimit,
                cursor: attach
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
        let key = operationKey(controllerID: lease.controllerID, requestID: requestID)
        let snapshot: DroneJobSnapshot
        do {
            snapshot = try jobs.snapshot(controllerID: lease.controllerID, idempotencyKey: key)
        } catch DroneJobError.jobNotFound {
            throw DroneProtocolError.invalidIdentifier
        }
        guard now() - snapshot.createdAt < DroneLimits.idempotencyLifetime else {
            throw DroneProtocolError.invalidIdentifier
        }
        guard snapshot.request.workspaceID == lease.workspaceID,
              snapshot.request.toolCorrelation?.requestID == requestID,
              snapshot.request.toolCorrelation?.droneID == lease.droneID
        else { throw DroneProtocolError.unauthorized }
        return snapshot
    }

    private func operationKey(controllerID: UUID, requestID: UUID) -> String {
        // Canonical JSON encoding of `[controllerID.uuidString, requestID.uuidString]`,
        // byte-for-byte identical to JSONEncoder([.sortedKeys]) without encoder overhead.
        Self.digest(Data("[\"\(controllerID.uuidString)\",\"\(requestID.uuidString)\"]".utf8))
    }

    private func correlationKey(_ context: DroneToolRequestContext) throws -> String {
        try validate(context)
        return operationKey(controllerID: context.lease.controllerID, requestID: context.requestID)
    }

    private func createTracked(
        operation: DroneJobOperation,
        context: DroneToolRequestContext,
        environment: [String: String] = [:],
        environmentReferences: [String: String]? = nil
    ) throws -> DroneJobSnapshot {
        let key = try correlationKey(context)
        // The in-memory table bounds local observers; durable correlation survives eviction and restart.
        for (key, entry) in operations {
            do {
                if try jobs.snapshot(id: entry.jobID, controllerID: entry.controllerID).state.isTerminal {
                    operations.removeValue(forKey: key)
                }
            } catch DroneJobError.jobNotFound {
                operations.removeValue(forKey: key)
            }
        }
        guard operations[key] != nil || operations.count < maximumRetainedEntries else {
            throw DroneProtocolError.resourceLimit
        }
        if let entry = operations[key] {
            let existing = try jobs.snapshot(id: entry.jobID, controllerID: context.lease.controllerID)
            guard existing.request == request(
                operation: operation,
                context: context,
                environment: environment,
                environmentReferences: environmentReferences
            ) else { throw DroneProtocolError.idempotencyConflict }
            return existing
        }
        let snapshot = try create(
            operation: operation,
            context: context,
            environment: environment,
            environmentReferences: environmentReferences
        )
        operations[key] = OperationEntry(jobID: snapshot.id, controllerID: context.lease.controllerID)
        return snapshot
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
                requestID: context.requestID,
                idempotencyKey: context.idempotencyKey,
                droneID: context.lease.droneID
            ),
            environmentReferences: environmentReferences
        )
    }

    private func create(
        operation: DroneJobOperation,
        context: DroneToolRequestContext,
        environment: [String: String] = [:],
        environmentReferences: [String: String]? = nil
    ) throws -> DroneJobSnapshot {
        do {
            return try jobs.createJob(DroneJobCreate(
                controllerID: context.lease.controllerID,
                idempotencyKey: try correlationKey(context),
                request: request(
                    operation: operation,
                    context: context,
                    environment: environment,
                    environmentReferences: environmentReferences
                )
            ))
        } catch DroneJobError.idempotencyConflict {
            throw DroneProtocolError.idempotencyConflict
        }
    }

    private func complete(
        operation: DroneJobOperation,
        context: DroneToolRequestContext
    ) async throws -> DroneJobSnapshot {
        let created = try create(operation: operation, context: context)
        let deadline = ContinuousClock.now + .seconds(60)
        var lastSequence: UInt64 = 0
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let snapshot = try jobs.snapshot(id: created.id, controllerID: context.lease.controllerID)
            if snapshot.state.isTerminal {
                guard snapshot.state == .completed else { throw DroneProtocolError.invalidState }
                return snapshot
            }
            lastSequence = snapshot.latestSequence
            await jobs.waitForChange(
                id: created.id,
                controllerID: context.lease.controllerID,
                afterSequence: lastSequence
            )
        }
        throw DroneProtocolError.invalidState
    }

    private func stream(
        _ id: DroneJobID,
        context: DroneToolRequestContext,
        outputKind: OutputKind,
        outputLimit: Int,
        cursor: DroneToolAttachBody? = nil
    ) -> AsyncThrowingStream<DroneToolEvent, Error> {
        let reader = OutputReader(
            jobs: jobs, id: id, controllerID: context.lease.controllerID,
            kind: outputKind, limit: outputLimit, pageSize: eventPageSize, cursor: cursor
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
        var cursorValidated: Bool
        var remaining: Int
        var latestSequence: UInt64 = 0
        var sequence: UInt64 = 0
        var offsets = DroneToolStreamOffsets()
        var queued: [DroneToolEvent] = []
        var queuedHead = 0
        var pending: [DroneToolStream: Data] = [:]
        var pendingOrder: [DroneToolStream] = []
        var truncated = false
        var finished = false

        init(jobs: DroneJobEngine, id: DroneJobID, controllerID: UUID,
             kind: OutputKind, limit: Int, pageSize: Int, cursor: DroneToolAttachBody?) {
            self.jobs = jobs
            self.id = id
            self.controllerID = controllerID
            self.kind = kind
            self.remaining = limit
            self.pageSize = pageSize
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
                        if take > 0 {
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
                    case .truncated: truncated = true
                    default: break
                    }
                }
                try validateCursor()
                let snapshot = try jobs.snapshot(id: id, controllerID: controllerID)
                // A terminal snapshot can be newer than this page. Drain through its terminal event.
                if snapshot.state.isTerminal && latestSequence >= snapshot.latestSequence {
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
                    queued.append(.completed(DroneToolCompletionBody(
                        status: status,
                        exitCode: exitCode,
                        finalSequence: sequence,
                        harvestArtifact: snapshot.harvestArtifact
                    )))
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
        let key = context.idempotencyKey
        guard (16...128).contains(key.utf8.count), key.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { throw DroneProtocolError.invalidIdentifier }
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
