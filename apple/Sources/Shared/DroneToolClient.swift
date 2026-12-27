import Foundation

protocol DroneToolTransport: Sendable {
    var authenticatedControllerID: UUID { get }
    var authenticatedDroneID: UUID { get }
    var capabilities: Set<String> { get }

    func perform(
        _ request: DroneEnvelope
    ) async throws -> AsyncThrowingStream<DroneEnvelope, Error>
}

enum DroneToolClientError: Error, Equatable, Sendable {
    case unexpectedResponse
    case responseMismatch
    case outputGap
    case outputLimit
    case remote(code: String, retryable: Bool, retryAfterMs: Int? = nil)
    case ambiguous(requestID: UUID, idempotencyKey: String)
}

struct DroneToolClient: Sendable {
    let transport: any DroneToolTransport
    let lease: DroneToolLease
    private let reconnect: (@Sendable (DroneEnvelope) async throws -> DroneToolClient)?
    private let maxReconnectAttempts: Int
    private let reconnectDelay: Duration

    init(
        transport: any DroneToolTransport,
        lease: DroneToolLease,
        now: TimeInterval = Date().timeIntervalSince1970,
        ttlSeconds: TimeInterval? = nil,
        maxReconnectAttempts: Int = 1,
        reconnectDelay: Duration = .milliseconds(200),
        reconnect: (@Sendable (DroneEnvelope) async throws -> DroneToolClient)? = nil
    ) throws {
        guard transport.capabilities.contains("tools.v1") else {
            throw DroneProtocolError.negotiationFailed
        }
        let effectiveNow: TimeInterval
        if let ttlSeconds {
            guard ttlSeconds.isFinite, ttlSeconds > 0, lease.expiresAt.isFinite else {
                throw DroneProtocolError.unauthorized
            }
            effectiveNow = lease.expiresAt - ttlSeconds
        } else {
            effectiveNow = now
        }
        try lease.validate(
            authenticatedControllerID: transport.authenticatedControllerID,
            authenticatedDroneID: transport.authenticatedDroneID,
            expectedJobID: lease.jobID,
            expectedWorkspaceID: lease.workspaceID,
            now: effectiveNow
        )
        self.transport = transport
        self.lease = lease
        self.maxReconnectAttempts = max(0, min(maxReconnectAttempts, DroneLimits.maxToolReconnectAttempts))
        self.reconnectDelay = max(.zero, reconnectDelay)
        self.reconnect = reconnect
    }

    func read(
        path: String,
        maxBytes: Int = DroneLimits.maxToolReadBytes,
        offset: UInt64? = nil,
        idempotencyKey: String = Self.makeIdempotencyKey()
    ) async throws -> DroneToolReadResult {
        let request = makeRequest(
            kind: .toolRead,
            idempotencyKey: idempotencyKey,
            body: .toolRead(DroneToolReadRequest(path: path, maxBytes: maxBytes, offset: offset))
        )
        let response = try await performUnary(request, expectedKind: .toolReadResult)
        guard case .toolReadResult(let result) = response.body else {
            throw DroneToolClientError.unexpectedResponse
        }
        guard result.data.count <= maxBytes else { throw DroneToolClientError.outputLimit }
        return result
    }

    func edit(
        _ edit: DroneToolEditRequest,
        idempotencyKey: String = Self.makeIdempotencyKey()
    ) async throws -> DroneToolEditResult {
        let request = makeRequest(
            kind: .toolEdit,
            idempotencyKey: idempotencyKey,
            body: .toolEdit(edit)
        )
        let response = try await performUnary(request, expectedKind: .toolEditResult)
        guard case .toolEditResult(let result) = response.body else {
            throw DroneToolClientError.unexpectedResponse
        }
        return result
    }

    var supportsToolsV2: Bool { transport.capabilities.contains(DroneProtocol.toolsV2Capability) }

    func run(
        _ process: DroneToolProcessRequest,
        operationID: UUID = UUID(),
        idempotencyKey: String = Self.makeIdempotencyKey(),
        onAttached: (@Sendable (DroneToolAttachedBody) async throws -> Void)? = nil,
        onEvent: @Sendable (DroneToolEvent) async throws -> Void = { _ in }
    ) async throws -> DroneToolCompletionBody {
        let request = makeRequest(
            kind: .toolRun,
            idempotencyKey: idempotencyKey,
            body: .toolRun(process), requestID: operationID
        )
        return try await performStreaming(
            request,
            outputLimit: process.outputLimit,
            onAttached: onAttached, onEvent: onEvent
        )
    }

    func diff(
        _ diff: DroneToolDiffRequest,
        idempotencyKey: String = Self.makeIdempotencyKey(),
        onAttached: (@Sendable (DroneToolAttachedBody) async throws -> Void)? = nil,
        onEvent: @Sendable (DroneToolEvent) async throws -> Void = { _ in }
    ) async throws -> DroneToolCompletionBody {
        let request = makeRequest(
            kind: .toolDiff,
            idempotencyKey: idempotencyKey,
            body: .toolDiff(diff)
        )
        return try await performStreaming(
            request,
            outputLimit: diff.maxBytes,
            onAttached: onAttached, onEvent: onEvent
        )
    }

    func attach(
        originalRequestID: UUID,
        idempotencyKey: String,
        nextSequence: UInt64,
        offsets: DroneToolStreamOffsets,
        outputLimit: Int = DroneLimits.maxToolOperationBytes,
        onAttached: (@Sendable (DroneToolAttachedBody) async throws -> Void)? = nil,
        onEvent: @Sendable (DroneToolEvent) async throws -> Void
    ) async throws -> DroneToolCompletionBody {
        let request = makeRequest(
            kind: .toolAttach,
            idempotencyKey: Self.makeIdempotencyKey(),
            body: .toolAttach(DroneToolAttachBody(originalRequestID: originalRequestID, nextSequence: nextSequence, offsets: offsets))
        )
        return try await performStreaming(
            request,
            outputLimit: outputLimit,
            originalKey: idempotencyKey,
            onAttached: onAttached, onEvent: onEvent
        )
    }

    func cancel(
        operationRequestID: UUID,
        idempotencyKey: String = Self.makeIdempotencyKey()
    ) async throws {
        let request = makeRequest(
            kind: .toolCancel,
            idempotencyKey: idempotencyKey,
            body: .toolCancel(DroneToolCancelBody(operationRequestID: operationRequestID))
        )
        _ = try await performUnary(request, expectedKind: .toolCancelled)
    }

    func toolSync(
        _ sync: DroneToolSyncRequest,
        maxChunkBytes: Int = DroneLimits.maxSyncChunkBytes,
        idempotencyKey: String = Self.makeIdempotencyKey(),
        onProgress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> DroneToolSyncResult {
        guard DroneEnvelope.isValidIdempotencyKey(idempotencyKey) else {
            throw DroneProtocolError.invalidIdentifier
        }
        guard sync.cleanPolicy != .cleanAll || transport.capabilities.contains(DroneProtocol.syncCleanCapability) else {
            throw DroneProtocolError.negotiationFailed
        }
        let chunks = try DroneToolSyncChunks(sync, chunkBytes: maxChunkBytes)
        let windowed = chunks.count > 1 && transport.capabilities.contains(DroneProtocol.syncWindowCapability)
        do {
            return try await upload(chunks, totalBytes: sync.bundle.count, windowed: windowed,
                                    idempotencyKey: idempotencyKey, onProgress: onProgress)
        } catch {
            if windowed, let transferID = chunks[0].transferId {
                // The sending task may already be cancelled. Give the peer a fresh request to
                // release its staging file and workspace lock. Disconnected peers also expire them.
                let cancel = makeRequest(kind: .toolCancel, idempotencyKey: idempotencyKey,
                    body: .toolCancel(DroneToolCancelBody(operationRequestID: transferID, syncTransfer: true)))
                _ = await Task { try await performUnary(cancel, expectedKind: .toolCancelled) }.result
            }
            throw error
        }
    }

    private func upload(_ chunks: DroneToolSyncChunks, totalBytes: Int, windowed: Bool,
                        idempotencyKey: String, onProgress: @Sendable (Int, Int) -> Void) async throws -> DroneToolSyncResult {
        let last = chunks.count - 1
        var accepted = 0
        // Open and reserve the transfer before launching any later writes.
        if last > 0 {
            _ = try await sendSyncChunk(chunks[0], key: idempotencyKey, windowed: windowed)
            accepted = chunks[0].bundle.count
            onProgress(accepted, totalBytes)
        }
        try await withThrowingTaskGroup(of: (Int, Int).self) { group in
            var next = 1
            var firstUnconfirmed = 1
            var confirmed: Set<Int> = []
            let window = windowed ? 4 : 1
            while firstUnconfirmed < last {
                while next < last, next < firstUnconfirmed + window {
                    let index = next
                    next += 1
                    group.addTask {
                        let chunk = chunks[index]
                        _ = try await sendSyncChunk(chunk, key: idempotencyKey, windowed: windowed)
                        return (index, chunk.bundle.count)
                    }
                }
                guard let (index, bytes) = try await group.next() else { throw DroneToolClientError.unexpectedResponse }
                confirmed.insert(index)
                while confirmed.remove(firstUnconfirmed) != nil { firstUnconfirmed += 1 }
                accepted += bytes
                onProgress(accepted, totalBytes)
            }
        }
        guard let result = try await sendSyncChunk(chunks[last], key: idempotencyKey, windowed: windowed) else {
            throw DroneToolClientError.unexpectedResponse
        }
        onProgress(totalBytes, totalBytes)
        return result
    }

    private func sendSyncChunk(_ chunk: DroneToolSyncRequest, key: String, windowed: Bool) async throws -> DroneToolSyncResult? {
        try Task.checkCancellation()
        var body = chunk
        body.windowed = windowed ? true : nil
        let key = windowed ? key : Self.chunkIdempotencyKey(base: key, chunkIndex: chunk.chunkIndex, totalChunks: chunk.totalChunks)
        let request = makeRequest(kind: .toolSync, idempotencyKey: key, body: .toolSync(body))
        if chunk.isFinalChunk {
            let response = try await performUnary(request, expectedKind: .toolSyncResult)
            guard case .toolSyncResult(let result) = response.body else { throw DroneToolClientError.unexpectedResponse }
            return result
        }
        let response = try await performUnary(request, expectedKind: .toolSyncChunkAck)
        guard case .toolSyncChunkAck(let ack) = response.body, ack.transferId == chunk.transferId, ack.chunkIndex == chunk.chunkIndex else {
            throw DroneToolClientError.responseMismatch
        }
        return nil
    }

    static func makeIdempotencyKey() -> String {
        (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
    }

    private static func chunkIdempotencyKey(
        base: String,
        chunkIndex: Int,
        totalChunks: Int
    ) -> String {
        guard totalChunks > 1 else { return base }
        let suffix = "-c\(chunkIndex)"
        let maxPrefix = 128 - suffix.utf8.count
        return String(base.prefix(maxPrefix)) + suffix
    }

    private func makeRequest(
        kind: DroneMessageKind,
        idempotencyKey: String,
        body: DroneEnvelope.Body,
        requestID: UUID = UUID()
    ) -> DroneEnvelope {
        DroneEnvelope(
            kind: kind,
            requestID: requestID,
            lease: lease,
            idempotencyKey: idempotencyKey,
            body: body
        )
    }

    private func reconnected(for request: DroneEnvelope) async throws -> DroneToolClient {
        try Task.checkCancellation()
        guard let reconnect else { return self }
        try await Task.sleep(for: reconnectDelay)
        let replacement = try await reconnect(request)
        try DroneToolWorkerAuthorization.authorizeReplay(storedLease: lease, requestingLease: replacement.lease)
        return replacement
    }

    private func performUnary(
        _ request: DroneEnvelope,
        expectedKind: DroneMessageKind
    ) async throws -> DroneEnvelope {
        try request.validate()
        for attempt in 0 ... maxReconnectAttempts {
            do {
                let client = attempt == 0 ? self : try await reconnected(for: request)
                let request = client.makeRequest(
                    kind: request.kind,
                    idempotencyKey: request.idempotencyKey ?? "",
                    body: request.body,
                    requestID: try requireRequestID(request)
                )
                let stream = try await client.transport.perform(request)
                var iterator = stream.makeAsyncIterator()
                guard let response = try await iterator.next() else {
                    try Task.checkCancellation()
                    throw DroneProtocolError.disconnected
                }
                try client.validate(response, matches: request)
                guard response.kind == expectedKind,
                      try await iterator.next() == nil
                else { throw DroneToolClientError.unexpectedResponse }
                return response
            } catch let error as DroneProtocolError where error == .disconnected {
                if attempt == maxReconnectAttempts {
                    throw DroneToolClientError.ambiguous(
                        requestID: try requireRequestID(request),
                        idempotencyKey: request.idempotencyKey ?? ""
                    )
                }
            }
        }
        throw DroneToolClientError.unexpectedResponse
    }

    private func performStreaming(
        _ request: DroneEnvelope,
        outputLimit: Int,
        originalKey: String? = nil,
        onAttached: (@Sendable (DroneToolAttachedBody) async throws -> Void)? = nil,
        onEvent: @Sendable (DroneToolEvent) async throws -> Void
    ) async throws -> DroneToolCompletionBody {
        try request.validate()
        let initialState: DroneToolStreamState
        let operationRequestID: UUID
        if case .toolAttach(let attach) = request.body {
            operationRequestID = attach.originalRequestID
            initialState = DroneToolStreamState(outputLimit: outputLimit, nextSequence: attach.nextSequence, offsets: attach.offsets)
        } else {
            operationRequestID = try requireRequestID(request)
            initialState = DroneToolStreamState(outputLimit: outputLimit)
        }
        let operationKey = originalKey ?? request.idempotencyKey ?? ""
        let cancellationKey = Self.makeIdempotencyKey()
        return try await withTaskCancellationHandler {
            var state = initialState
            var currentRequest = request
            var reconnectAttempts = 0
            while true {
                do {
                    try Task.checkCancellation()
                    let client = reconnectAttempts == 0 ? self : try await reconnected(for: request)
                    if reconnectAttempts > 0 {
                        currentRequest = client.makeRequest(
                            kind: .toolAttach,
                            idempotencyKey: Self.makeIdempotencyKey(),
                            body: .toolAttach(DroneToolAttachBody(
                                originalRequestID: operationRequestID,
                                nextSequence: state.nextSequence,
                                offsets: state.offsets
                            ))
                        )
                    }
                    let stream = try await client.transport.perform(currentRequest)
                    var iterator = stream.makeAsyncIterator()
                    guard let accepted = try await iterator.next() else {
                        try Task.checkCancellation()
                        throw DroneProtocolError.disconnected
                    }
                    try client.validate(accepted, matches: currentRequest)
                    let expectedHeader: DroneMessageKind = currentRequest.kind == .toolAttach
                        ? .toolAttached
                        : .toolAccepted
                    guard accepted.kind == expectedHeader else {
                        throw DroneToolClientError.unexpectedResponse
                    }

                    if case .toolAttached(let attached) = accepted.body {
                        guard client.supportsToolsV2 else { throw DroneToolClientError.unexpectedResponse }
                        try state.applyAttached(attached)
                        try await onAttached?(attached)
                    }
                    while let envelope = try await iterator.next() {
                        try client.validate(
                            envelope,
                            requestID: operationRequestID,
                            idempotencyKey: operationKey
                        )
                        switch envelope.body {
                        case .toolOutput(let output):
                            try state.append(output)
                            try await onEvent(.output(output))
                        case .toolCompletion(let completion):
                            guard completion.finalSequence == state.nextSequence else {
                                throw DroneToolClientError.outputGap
                            }
                            guard try await iterator.next() == nil else {
                                throw DroneToolClientError.unexpectedResponse
                            }
                            try await onEvent(.completed(completion))
                            if Task.isCancelled { throw CancellationError() }
                            return completion
                        default:
                            throw DroneToolClientError.unexpectedResponse
                        }
                    }
                    throw DroneProtocolError.disconnected
                } catch let error as DroneProtocolError where error == .disconnected {
                    try Task.checkCancellation()
                    guard reconnectAttempts < maxReconnectAttempts else {
                        throw DroneToolClientError.ambiguous(
                            requestID: operationRequestID,
                            idempotencyKey: operationKey
                        )
                    }
                    reconnectAttempts += 1

                }
            }
        } onCancel: {
            Task {
                try? await cancel(
                    operationRequestID: operationRequestID,
                    idempotencyKey: cancellationKey
                )
            }
        }
    }

    private func validate(_ response: DroneEnvelope, matches request: DroneEnvelope) throws {
        if response.kind == .error {
            try throwRemoteError(response, requestID: request.requestID)
        }
        try validate(
            response,
            requestID: request.requestID,
            idempotencyKey: request.idempotencyKey
        )
    }

    private func validate(
        _ response: DroneEnvelope,
        requestID: UUID?,
        idempotencyKey: String?
    ) throws {
        if response.kind == .error {
            try throwRemoteError(response, requestID: requestID)
        }
        try response.validate()
        guard response.requestID == requestID,
              response.idempotencyKey == idempotencyKey,
              response.lease == lease,
              response.sessionID == nil
        else { throw DroneToolClientError.responseMismatch }
    }

    private func throwRemoteError(_ response: DroneEnvelope, requestID: UUID?) throws {
        try response.validate()
        guard response.requestID == requestID, case .error(let error) = response.body else {
            throw DroneToolClientError.responseMismatch
        }
        throw DroneToolClientError.remote(
            code: error.code,
            retryable: error.retryable,
            retryAfterMs: error.retryAfterMs
        )
    }

    private func requireRequestID(_ request: DroneEnvelope) throws -> UUID {
        guard let requestID = request.requestID else {
            throw DroneToolClientError.responseMismatch
        }
        return requestID
    }
}

private struct DroneToolStreamState {
    private(set) var nextSequence: UInt64 = 0
    private(set) var offsets = DroneToolStreamOffsets()
    private var receivedBytes = 0
    let outputLimit: Int

    init(outputLimit: Int, nextSequence: UInt64 = 0, offsets: DroneToolStreamOffsets = DroneToolStreamOffsets()) {
        self.outputLimit = outputLimit
        self.nextSequence = nextSequence
        self.offsets = offsets
    }

    mutating func applyAttached(_ attached: DroneToolAttachedBody) throws {
        if !attached.resynced {
            guard attached.nextSequence == nextSequence,
                  attached.offsets == offsets,
                  attached.droppedEvents == 0,
                  attached.droppedBytes == DroneToolStreamOffsets()
            else { throw DroneToolClientError.outputGap }
            return
        }
        guard attached.nextSequence >= nextSequence,
              attached.offsets.standardOutput >= offsets.standardOutput,
              attached.offsets.standardError >= offsets.standardError,
              attached.offsets.diff >= offsets.diff
        else { throw DroneToolClientError.outputGap }
        let expectedDroppedEvents = attached.nextSequence - nextSequence
        let expectedDropped = DroneToolStreamOffsets(
            standardOutput: attached.offsets.standardOutput - offsets.standardOutput,
            standardError: attached.offsets.standardError - offsets.standardError,
            diff: attached.offsets.diff - offsets.diff
        )
        guard attached.droppedEvents == expectedDroppedEvents,
              attached.droppedBytes == expectedDropped
        else { throw DroneToolClientError.outputGap }
        let droppedTotal = attached.totalDroppedBytes
        guard let droppedInt = Int(exactly: droppedTotal) else {
            throw DroneToolClientError.outputLimit
        }
        let (newTotalBytes, overflow) = receivedBytes.addingReportingOverflow(droppedInt)
        guard !overflow, newTotalBytes <= outputLimit else {
            throw DroneToolClientError.outputLimit
        }
        receivedBytes = newTotalBytes
        nextSequence = attached.nextSequence
        offsets = attached.offsets
    }

    mutating func append(_ output: DroneToolOutputBody) throws {
        guard output.sequence == nextSequence,
              output.offset == offsets[output.stream]
        else { throw DroneToolClientError.outputGap }
        let (newReceivedBytes, overflow) = receivedBytes.addingReportingOverflow(output.data.count)
        guard !overflow, newReceivedBytes <= outputLimit else {
            throw DroneToolClientError.outputLimit
        }
        let (newSequence, sequenceOverflow) = nextSequence.addingReportingOverflow(1)
        let (newOffset, offsetOverflow) = output.offset.addingReportingOverflow(
            UInt64(output.data.count)
        )
        guard !sequenceOverflow, !offsetOverflow else { throw DroneToolClientError.outputGap }
        receivedBytes = newReceivedBytes
        nextSequence = newSequence
        offsets[output.stream] = newOffset
    }
}
