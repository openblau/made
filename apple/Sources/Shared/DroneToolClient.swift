import Foundation

protocol DroneToolTransport: Sendable {
    var authenticatedControllerID: UUID { get }
    var authenticatedDroneID: UUID { get }
    var capabilities: Set<String> { get }

    func perform(
        _ request: DroneEnvelope
    ) async throws -> AsyncThrowingStream<DroneEnvelope, Error>
}

/// Authenticated transport and lease pair resolved per attempt by a reconnectable
/// ``DroneToolClient`` (mirroring `DronePipe.Endpoint`).
struct DroneToolSession: Sendable {
    let transport: any DroneToolTransport
    let lease: DroneToolLease
    let ttlSeconds: TimeInterval?

    init(
        transport: any DroneToolTransport,
        lease: DroneToolLease,
        ttlSeconds: TimeInterval? = nil
    ) {
        self.transport = transport
        self.lease = lease
        self.ttlSeconds = ttlSeconds
    }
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
    typealias SessionProvider = @Sendable () async throws -> DroneToolSession

    struct RetryPolicy: Equatable, Sendable {
        let maxReconnectAttempts: Int
        let initialBackoff: Duration
        let maxBackoff: Duration

        static let `default` = RetryPolicy(
            maxReconnectAttempts: DroneLimits.maxToolReconnectAttempts,
            initialBackoff: .zero,
            maxBackoff: .seconds(5)
        )

        static let reconnectableDefault = RetryPolicy(
            maxReconnectAttempts: 3,
            initialBackoff: .milliseconds(100),
            maxBackoff: .seconds(5)
        )

        init(
            maxReconnectAttempts: Int = DroneLimits.maxToolReconnectAttempts,
            initialBackoff: Duration = .zero,
            maxBackoff: Duration = .seconds(5)
        ) {
            precondition(maxReconnectAttempts >= 0)
            precondition(initialBackoff >= .zero && maxBackoff >= initialBackoff)
            self.maxReconnectAttempts = maxReconnectAttempts
            self.initialBackoff = initialBackoff
            self.maxBackoff = maxBackoff
        }

        func delay(forRetry retryIndex: Int) -> Duration {
            guard initialBackoff > .zero else { return .zero }
            let clamped = min(max(retryIndex, 0), 16)
            let multiplier = Double(1 << clamped)
            return min(initialBackoff * multiplier, maxBackoff)
        }
    }

    private let sessionProvider: SessionProvider
    let retryPolicy: RetryPolicy
    private let nowProvider: @Sendable () -> TimeInterval
    private let sleep: @Sendable (Duration) async throws -> Void

    private let fixedTransportCapabilities: Set<String>?

    var supportsToolsV2: Bool {
        fixedTransportCapabilities?.contains(DroneProtocol.toolsV2Capability) ?? false
    }

    init(
        transport: any DroneToolTransport,
        lease: DroneToolLease,
        now: TimeInterval = Date().timeIntervalSince1970,
        ttlSeconds: TimeInterval? = nil,
        retryPolicy: RetryPolicy = .default,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) throws {
        let session = DroneToolSession(transport: transport, lease: lease, ttlSeconds: ttlSeconds)
        try Self.validateSession(session, now: now, anchorLease: nil)
        self.fixedTransportCapabilities = transport.capabilities
        self.sessionProvider = { session }
        self.retryPolicy = retryPolicy
        self.nowProvider = { now }
        self.sleep = sleep
    }

    /// Reconnectable initializer mirroring `DronePipe.Endpoint`: resolves a fresh
    /// transport and lease on every initial call and reconnect retry, supporting
    /// refreshed leases scoped to the same controller, drone, and workspace.
    init(
        retryPolicy: RetryPolicy = .reconnectableDefault,
        now: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sessionProvider: @escaping SessionProvider
    ) {
        self.fixedTransportCapabilities = nil
        self.sessionProvider = sessionProvider
        self.retryPolicy = retryPolicy
        self.nowProvider = now
        self.sleep = sleep
    }

    func read(
        path: String,
        maxBytes: Int = DroneLimits.maxToolReadBytes,
        offset: UInt64? = nil,
        idempotencyKey: String = Self.makeIdempotencyKey()
    ) async throws -> DroneToolReadResult {
        let requestID = UUID()
        let response = try await performUnary(
            kind: .toolRead,
            requestID: requestID,
            idempotencyKey: idempotencyKey,
            body: .toolRead(DroneToolReadRequest(path: path, maxBytes: maxBytes, offset: offset)),
            expectedKind: .toolReadResult
        )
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
        let requestID = UUID()
        let response = try await performUnary(
            kind: .toolEdit,
            requestID: requestID,
            idempotencyKey: idempotencyKey,
            body: .toolEdit(edit),
            expectedKind: .toolEditResult
        )
        guard case .toolEditResult(let result) = response.body else {
            throw DroneToolClientError.unexpectedResponse
        }
        return result
    }

    func run(
        _ process: DroneToolProcessRequest,
        idempotencyKey: String = Self.makeIdempotencyKey(),
        onAttached: (@Sendable (DroneToolAttachedBody) async throws -> Void)? = nil,
        onEvent: @Sendable (DroneToolEvent) async throws -> Void = { _ in }
    ) async throws -> DroneToolCompletionBody {
        try await performStreaming(
            initialKind: .toolRun,
            operationRequestID: UUID(),
            operationKey: idempotencyKey,
            initialBody: .toolRun(process),
            initialNextSequence: 0,
            initialOffsets: DroneToolStreamOffsets(),
            outputLimit: process.outputLimit,
            startWithAttach: false,
            onAttached: onAttached,
            onEvent: onEvent
        )
    }

    func diff(
        _ diff: DroneToolDiffRequest,
        idempotencyKey: String = Self.makeIdempotencyKey(),
        onAttached: (@Sendable (DroneToolAttachedBody) async throws -> Void)? = nil,
        onEvent: @Sendable (DroneToolEvent) async throws -> Void = { _ in }
    ) async throws -> DroneToolCompletionBody {
        try await performStreaming(
            initialKind: .toolDiff,
            operationRequestID: UUID(),
            operationKey: idempotencyKey,
            initialBody: .toolDiff(diff),
            initialNextSequence: 0,
            initialOffsets: DroneToolStreamOffsets(),
            outputLimit: diff.maxBytes,
            startWithAttach: false,
            onAttached: onAttached,
            onEvent: onEvent
        )
    }

    /// Re-attaches to a running or retained streaming tool job (`toolRun`/`toolDiff`)
    /// from `(nextSequence, offsets)`, supporting refreshed leases for the same
    /// authenticated controller, drone, and workspace while enforcing worker-side
    /// `DroneToolWorkerAuthorization.authorizeReplay` and `DroneToolLeaseRegistry.authorizeReplay`.
    func attach(
        originalRequestID: UUID,
        nextSequence: UInt64 = 0,
        offsets: DroneToolStreamOffsets = DroneToolStreamOffsets(),
        outputLimit: Int = DroneLimits.maxToolOperationBytes,
        idempotencyKey: String = Self.makeIdempotencyKey(),
        originalIdempotencyKey: String? = nil,
        onAttached: (@Sendable (DroneToolAttachedBody) async throws -> Void)? = nil,
        onEvent: @Sendable (DroneToolEvent) async throws -> Void = { _ in }
    ) async throws -> DroneToolCompletionBody {
        guard DroneEnvelope.isValidIdempotencyKey(idempotencyKey) else {
            throw DroneProtocolError.invalidIdentifier
        }
        return try await performStreaming(
            initialKind: .toolAttach,
            operationRequestID: originalRequestID,
            operationKey: originalIdempotencyKey,
            initialBody: .toolAttach(DroneToolAttachBody(
                originalRequestID: originalRequestID,
                nextSequence: nextSequence,
                offsets: offsets
            )),
            initialAttachKey: idempotencyKey,
            initialNextSequence: nextSequence,
            initialOffsets: offsets,
            outputLimit: outputLimit,
            startWithAttach: true,
            onAttached: onAttached,
            onEvent: onEvent
        )
    }

    func cancel(
        operationRequestID: UUID,
        idempotencyKey: String = Self.makeIdempotencyKey()
    ) async throws {
        _ = try await performUnary(
            kind: .toolCancel,
            requestID: UUID(),
            idempotencyKey: idempotencyKey,
            body: .toolCancel(DroneToolCancelBody(operationRequestID: operationRequestID)),
            expectedKind: .toolCancelled
        )
    }

    func toolSync(
        _ sync: DroneToolSyncRequest,
        maxChunkBytes: Int = DroneLimits.maxSyncChunkBytes,
        idempotencyKey: String = Self.makeIdempotencyKey()
    ) async throws -> DroneToolSyncResult {
        guard DroneEnvelope.isValidIdempotencyKey(idempotencyKey) else {
            throw DroneProtocolError.invalidIdentifier
        }
        let chunks = try sync.chunked(maxChunkBytes: maxChunkBytes)
        for chunk in chunks {
            let chunkKey = Self.chunkIdempotencyKey(
                base: idempotencyKey,
                chunkIndex: chunk.chunkIndex,
                totalChunks: chunk.totalChunks
            )
            let requestID = UUID()
            if chunk.isFinalChunk {
                let response = try await performUnary(
                    kind: .toolSync,
                    requestID: requestID,
                    idempotencyKey: chunkKey,
                    body: .toolSync(chunk),
                    expectedKind: .toolSyncResult
                )
                guard case .toolSyncResult(let result) = response.body else {
                    throw DroneToolClientError.unexpectedResponse
                }
                return result
            }
            let response = try await performUnary(
                kind: .toolSync,
                requestID: requestID,
                idempotencyKey: chunkKey,
                body: .toolSync(chunk),
                expectedKind: .toolSyncChunkAck
            )
            guard case .toolSyncChunkAck(let ack) = response.body,
                  ack.transferId == chunk.transferId,
                  ack.chunkIndex == chunk.chunkIndex
            else { throw DroneToolClientError.responseMismatch }
        }
        throw DroneToolClientError.unexpectedResponse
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

    private static func isDisconnectError(_ error: any Error) -> Bool {
        if let disconnect = error as? any DroneDisconnectRepresentableError {
            return disconnect.isDroneDisconnectError
        }
        return false
    }

    private static func validateSession(
        _ session: DroneToolSession,
        now: TimeInterval,
        anchorLease: DroneToolLease?
    ) throws {
        guard session.transport.capabilities.contains(DroneProtocol.toolsV1Capability)
            || session.transport.capabilities.contains(DroneProtocol.toolsV2Capability)
        else {
            throw DroneProtocolError.negotiationFailed
        }
        let effectiveNow: TimeInterval
        if let ttlSeconds = session.ttlSeconds {
            guard ttlSeconds.isFinite, ttlSeconds > 0, session.lease.expiresAt.isFinite else {
                throw DroneProtocolError.unauthorized
            }
            effectiveNow = session.lease.expiresAt - ttlSeconds
        } else {
            effectiveNow = now
        }
        try session.lease.validate(
            authenticatedControllerID: session.transport.authenticatedControllerID,
            authenticatedDroneID: session.transport.authenticatedDroneID,
            expectedJobID: session.lease.jobID,
            expectedWorkspaceID: session.lease.workspaceID,
            now: effectiveNow
        )
        if let anchorLease {
            // Refreshed leases may carry new IDs/expiries but must stay scoped to
            // the same controller, drone, and workspace.
            try DroneToolWorkerAuthorization.authorizeReplay(
                storedLease: anchorLease,
                requestingLease: session.lease
            )
        }
    }

    private func resolveSession(anchorLease: DroneToolLease?) async throws -> DroneToolSession {
        let session = try await sessionProvider()
        try Self.validateSession(session, now: nowProvider(), anchorLease: anchorLease)
        return session
    }

    private func makeRequest(
        kind: DroneMessageKind,
        idempotencyKey: String,
        body: DroneEnvelope.Body,
        lease: DroneToolLease,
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

    private func performUnary(
        kind: DroneMessageKind,
        requestID: UUID,
        idempotencyKey: String,
        body: DroneEnvelope.Body,
        expectedKind: DroneMessageKind
    ) async throws -> DroneEnvelope {
        var anchorLease: DroneToolLease?
        for attempt in 0 ... retryPolicy.maxReconnectAttempts {
            try Task.checkCancellation()
            do {
                let session = try await resolveSession(anchorLease: anchorLease)
                if anchorLease == nil { anchorLease = session.lease }
                let request = makeRequest(
                    kind: kind,
                    idempotencyKey: idempotencyKey,
                    body: body,
                    lease: session.lease,
                    requestID: requestID
                )
                try request.validate()
                let stream = try await session.transport.perform(request)
                var iterator = stream.makeAsyncIterator()
                guard let response = try await iterator.next() else {
                    // Abrupt stream EOF before unary response: treat as disconnect.
                    throw DroneProtocolError.disconnected
                }
                try validate(response, matches: request, lease: session.lease)
                guard response.kind == expectedKind,
                      try await iterator.next() == nil
                else { throw DroneToolClientError.unexpectedResponse }
                return response
            } catch {
                guard Self.isDisconnectError(error) else { throw error }
                if attempt == retryPolicy.maxReconnectAttempts {
                    throw DroneToolClientError.ambiguous(
                        requestID: requestID,
                        idempotencyKey: idempotencyKey
                    )
                }
                let backoff = retryPolicy.delay(forRetry: attempt)
                if backoff > .zero {
                    try await sleep(backoff)
                }
            }
        }
        throw DroneToolClientError.unexpectedResponse
    }

    private func performStreaming(
        initialKind: DroneMessageKind,
        operationRequestID: UUID,
        operationKey: String?,
        initialBody: DroneEnvelope.Body,
        initialAttachKey: String? = nil,
        initialNextSequence: UInt64,
        initialOffsets: DroneToolStreamOffsets,
        outputLimit: Int,
        startWithAttach: Bool,
        onAttached: (@Sendable (DroneToolAttachedBody) async throws -> Void)? = nil,
        onEvent: @Sendable (DroneToolEvent) async throws -> Void
    ) async throws -> DroneToolCompletionBody {
        let cancellationKey = Self.makeIdempotencyKey()
        return try await withTaskCancellationHandler {
            var state = DroneToolStreamState(
                nextSequence: initialNextSequence,
                offsets: initialOffsets,
                outputLimit: outputLimit
            )
            var useAttach = startWithAttach
            var acceptedOperation = startWithAttach
            var resolvedOperationKey = operationKey
            var pendingAttachKey = initialAttachKey
            var anchorLease: DroneToolLease?
            var reconnectAttempts = 0

            while true {
                try Task.checkCancellation()
                do {
                    let session = try await resolveSession(anchorLease: anchorLease)
                    if anchorLease == nil { anchorLease = session.lease }

                    let currentRequest: DroneEnvelope
                    if useAttach {
                        let attachKey = pendingAttachKey ?? Self.makeIdempotencyKey()
                        pendingAttachKey = nil
                        currentRequest = makeRequest(
                            kind: .toolAttach,
                            idempotencyKey: attachKey,
                            body: .toolAttach(DroneToolAttachBody(
                                originalRequestID: operationRequestID,
                                nextSequence: state.nextSequence,
                                offsets: state.offsets
                            )),
                            lease: session.lease
                        )
                    } else {
                        guard let key = resolvedOperationKey else {
                            throw DroneProtocolError.malformedMessage
                        }
                        currentRequest = makeRequest(
                            kind: initialKind,
                            idempotencyKey: key,
                            body: initialBody,
                            lease: session.lease,
                            requestID: operationRequestID
                        )
                    }
                    try currentRequest.validate()

                    let stream = try await session.transport.perform(currentRequest)
                    var iterator = stream.makeAsyncIterator()
                    guard let header = try await iterator.next() else {
                        // Abrupt stream EOF before accepted/attached header.
                        throw DroneProtocolError.disconnected
                    }
                    try validate(header, matches: currentRequest, lease: session.lease)
                    let expectedHeader: DroneMessageKind = useAttach ? .toolAttached : .toolAccepted
                    guard header.kind == expectedHeader else {
                        throw DroneToolClientError.unexpectedResponse
                    }
                    acceptedOperation = true
                    if header.kind == .toolAttached, case .toolAttached(let attached) = header.body {
                        guard session.transport.capabilities.contains(DroneProtocol.toolsV2Capability) else {
                            throw DroneToolClientError.unexpectedResponse
                        }
                        try state.applyAttached(attached)
                        try await onAttached?(attached)
                    }

                    while let envelope = try await iterator.next() {
                        if envelope.kind == .error {
                            try throwRemoteError(envelope, requestID: operationRequestID)
                        }
                        try envelope.validate()
                        if resolvedOperationKey == nil {
                            resolvedOperationKey = envelope.idempotencyKey
                        }
                        try validate(
                            envelope,
                            requestID: operationRequestID,
                            idempotencyKey: resolvedOperationKey,
                            lease: session.lease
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
                    if Task.isCancelled { throw CancellationError() }
                    throw DroneProtocolError.disconnected
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        throw CancellationError()
                    }
                    guard Self.isDisconnectError(error) else { throw error }
                    guard reconnectAttempts < retryPolicy.maxReconnectAttempts else {
                        throw DroneToolClientError.ambiguous(
                            requestID: operationRequestID,
                            idempotencyKey: resolvedOperationKey ?? ""
                        )
                    }
                    let backoff = retryPolicy.delay(forRetry: reconnectAttempts)
                    reconnectAttempts += 1
                    if acceptedOperation {
                        useAttach = true
                    }
                    if backoff > .zero {
                        try await sleep(backoff)
                    }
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

    private func validate(
        _ response: DroneEnvelope,
        matches request: DroneEnvelope,
        lease: DroneToolLease
    ) throws {
        if response.kind == .error {
            try throwRemoteError(response, requestID: request.requestID)
        }
        try validate(
            response,
            requestID: request.requestID,
            idempotencyKey: request.idempotencyKey,
            lease: lease
        )
    }

    private func validate(
        _ response: DroneEnvelope,
        requestID: UUID?,
        idempotencyKey: String?,
        lease: DroneToolLease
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
}

private struct DroneToolStreamState {
    private(set) var nextSequence: UInt64
    private(set) var offsets: DroneToolStreamOffsets
    private var receivedBytes = 0
    let outputLimit: Int

    init(
        nextSequence: UInt64 = 0,
        offsets: DroneToolStreamOffsets = DroneToolStreamOffsets(),
        outputLimit: Int
    ) {
        self.nextSequence = nextSequence
        self.offsets = offsets
        self.outputLimit = outputLimit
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
}
