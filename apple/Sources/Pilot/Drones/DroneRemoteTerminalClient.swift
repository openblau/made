import Foundation

enum DroneRemoteTerminalError: Error, Equatable {
    case remote(code: String)
}

actor DroneRemoteTerminalClient: DroneTerminalClient, @preconcurrency DroneToolTransport {
    let droneID: UUID
    let authenticatedControllerID: UUID
    nonisolated var authenticatedDroneID: UUID { droneID }
    /// Dynamically populated from the authenticated peer's negotiated `DroneHello.capabilities`.
    nonisolated let capabilities: Set<String>
    nonisolated let takesPipeInputAhead: Bool
    nonisolated var supportsTerminalV2: Bool { capabilities.contains(DroneProtocol.terminalV2Capability) }

    private var isClosed = false
    private let connection: any DroneConnection
    private let defaultRequestTimeout: Duration
    private let pendingRequests = PendingTerminalRequestTable()
    private let toolRequests = ToolRequestRegistry()
    private let inboundMailbox: DroneEnvelopeMailbox

    private struct Subscription {
        let token = UUID()
        let generation: UInt64
        let handler: @Sendable (DroneOutputBody) -> Bool
        let onAttached: (@Sendable (DroneAttachedBody) -> Void)?
        var pendingAckCursor: DroneTerminalCursor?
        var unackedChunks = 0
        var unackedBytes = 0
        var ackFlushTask: Task<Void, Never>?
    }
    private static let ackChunkBatchSize = 8
    private static let ackByteBatchSize = 32 * 1_024
    private static let ackFlushDelay: Duration = .milliseconds(30)
    private static let defaultMailboxCapacity = 1_024
    private var subscriptions: [UUID: Subscription] = [:]
    private struct ResizeOperation {
        let id: UUID
        let task: Task<Void, any Error>
    }
    private var resizeOperations: [UUID: ResizeOperation] = [:]
    private var flow = DronePipeFlow()
    private var flowWaiters: [CheckedContinuation<Void, Never>] = []
    /// Where each pipe's unanswered pieces start.
    private var unanswered: [UUID: Set<UInt64>] = [:]

    init(
        droneID: UUID,
        controllerID: UUID,
        connection: any DroneConnection,
        requestTimeout: Duration = .seconds(DroneLimits.requestTimeout),
        mailboxCapacity: Int = DroneRemoteTerminalClient.defaultMailboxCapacity
    ) {
        self.droneID = droneID
        self.authenticatedControllerID = controllerID
        let peerCapabilities = Set(connection.peer.hello.capabilities)
        self.capabilities = peerCapabilities
        self.takesPipeInputAhead = peerCapabilities.contains(DroneProtocol.pipeWindowCapability)
        self.connection = connection
        self.defaultRequestTimeout = requestTimeout
        self.inboundMailbox = DroneEnvelopeMailbox(capacity: mailboxCapacity)
        self.inboundMailbox.start { [weak self] envelope in
            await self?.handle(envelope)
        }
    }

    deinit {
        inboundMailbox.close()
        pendingRequests.failAll(error: DroneTransportError.disconnected)
        toolRequests.failAll(error: DroneTransportError.disconnected)
    }

    /// Off-`@MainActor` bounded FIFO ingress used directly by `DroneWorkerSupervisor.supervise`.
    /// Preserves strict TCP wire ordering for `.output`, `.toolOutput`, `.ack`,
    /// `.toolSyncChunkAck`, and control replies without bouncing through `@MainActor`.
    nonisolated func enqueue(_ envelope: DroneEnvelope) async {
        await inboundMailbox.enqueue(envelope)
    }

    func createTerminal(
        workingDirectory: String?,
        generation: UInt64,
        requestID: UUID
    ) async throws -> UUID {
        try await createTerminal(
            workingDirectory: workingDirectory,
            generation: generation,
            requestID: requestID,
            initialSize: nil
        )
    }

    func createTerminal(
        workingDirectory: String?,
        generation: UInt64,
        requestID: UUID,
        initialSize: DroneResizeBody?
    ) async throws -> UUID {
        let columns = initialSize.map { min(max(1, $0.columns), DroneLimits.maxTerminalColumns) } ?? 80
        let rows = initialSize.map { min(max(1, $0.rows), DroneLimits.maxTerminalRows) } ?? 24
        let response = try await request(
            kind: .create,
            body: .create(DroneCreateBody(
                workspaceID: DroneWorkspaceIDs.default,
                environment: [:],
                columns: columns,
                rows: rows,
                xpixel: initialSize?.xpixel,
                ypixel: initialSize?.ypixel
            )),
            idempotencyKey: "terminal-\(requestID.uuidString)"
        )
        guard response.kind == .created, let sessionID = response.sessionID else {
            throw TerminalSessionFailure.remoteSessionMissing
        }
        return sessionID.rawValue
    }

    func attachTerminal(_ reference: DroneTerminalSessionReference) async throws {
        try await attachTerminal(reference, after: .zero)
    }

    func attachTerminal(_ reference: DroneTerminalSessionReference, after cursor: DroneTerminalCursor) async throws {
        _ = try await attachTerminal(reference, after: cursor, initialSize: nil, resyncIfGapped: false)
    }

    func attachTerminal(
        _ reference: DroneTerminalSessionReference,
        after cursor: DroneTerminalCursor,
        initialSize: DroneResizeBody?,
        resyncIfGapped: Bool
    ) async throws -> DroneAttachedBody? {
        try validate(reference)
        let response = try await request(
            kind: .attach,
            sessionID: DroneSessionID(rawValue: reference.sessionID),
            body: .attach(cursor.attachBody(
                dimensions: initialSize,
                resyncIfGapped: resyncIfGapped && supportsTerminalV2 ? true : nil
            ))
        )
        if case .attached(let attached) = response.body {
            return attached
        }
        return nil
    }

    func sendInput(_ data: Data, to reference: DroneTerminalSessionReference) async throws {
        try validate(reference)
        try await connection.send(DroneEnvelope(
            kind: .input,
            requestID: UUID(),
            sessionID: DroneSessionID(rawValue: reference.sessionID),
            body: .input(DroneInputBody(data: data))
        ))
    }

    func foregroundActivity(for reference: DroneTerminalSessionReference) async throws -> TerminalProcessActivity {
        try validate(reference)
        let response = try await request(
            kind: .activity,
            sessionID: DroneSessionID(rawValue: reference.sessionID)
        )
        guard case .activityReport(let activity) = response.body else {
            throw TerminalSessionFailure.remoteSessionMissing
        }
        return activity.isIdle ? .idle : .running
    }

    func currentDirectory(for reference: DroneTerminalSessionReference) async throws -> String? {
        try validate(reference)
        let response = try await request(
            kind: .workingDirectory,
            sessionID: DroneSessionID(rawValue: reference.sessionID)
        )
        guard case .workingDirectoryReport(let directory) = response.body else {
            throw TerminalSessionFailure.remoteSessionMissing
        }
        return directory.path
    }

    // The worker waits for the foreground job to exit before submitting the
    // command. Separate cancel and input messages can race that transition.
    func runFastCommand(_ command: String, for reference: DroneTerminalSessionReference) async throws {
        try validate(reference)
        let response = try await request(
            kind: .fastCommand,
            sessionID: DroneSessionID(rawValue: reference.sessionID),
            body: .fastCommand(DroneFastCommandBody(command: command))
        )
        guard response.kind == .ack, response.sessionID?.rawValue == reference.sessionID else {
            throw DroneRemoteTerminalError.remote(code: "remoteRejected")
        }
    }

    func interrupt(_ reference: DroneTerminalSessionReference) async throws {
        try validate(reference)
        _ = try await request(
            kind: .cancel,
            sessionID: DroneSessionID(rawValue: reference.sessionID)
        )
    }

    func detach(_ reference: DroneTerminalSessionReference) async throws {
        try validate(reference)
        let subscriptionToken = subscriptions[reference.sessionID]?.token
        await flushPendingAck(for: reference.sessionID)
        _ = try await request(
            kind: .detach,
            sessionID: DroneSessionID(rawValue: reference.sessionID)
        )
        if subscriptions[reference.sessionID]?.token == subscriptionToken {
            subscriptions.removeValue(forKey: reference.sessionID)?.ackFlushTask?.cancel()
        }
    }

    func close(_ reference: DroneTerminalSessionReference) async throws {
        try await close(reference, timeout: nil)
    }

    func close(_ reference: DroneTerminalSessionReference, timeout: Duration?) async throws {
        try validate(reference)
        let subscriptionToken = subscriptions[reference.sessionID]?.token
        subscriptions[reference.sessionID]?.ackFlushTask?.cancel()
        subscriptions[reference.sessionID]?.ackFlushTask = nil
        _ = try await request(
            kind: .close,
            sessionID: DroneSessionID(rawValue: reference.sessionID),
            timeout: timeout
        )
        if subscriptions[reference.sessionID]?.token == subscriptionToken {
            subscriptions.removeValue(forKey: reference.sessionID)?.ackFlushTask?.cancel()
        }
    }

    func resynchronize(_ reference: DroneTerminalSessionReference) async throws {
        try validate(reference)
        let response = try await request(
            kind: .resync,
            sessionID: DroneSessionID(rawValue: reference.sessionID)
        )
        guard response.kind == .ack else { throw DroneTransportError.remoteRejected }
    }

    func resize(columns: UInt16, rows: UInt16, for reference: DroneTerminalSessionReference) async throws {
        try await resize(columns: columns, rows: rows, xpixel: nil, ypixel: nil, for: reference)
    }

    func resize(
        columns: UInt16,
        rows: UInt16,
        xpixel: UInt16?,
        ypixel: UInt16?,
        for reference: DroneTerminalSessionReference
    ) async throws {
        try validate(reference)
        let id = UUID()
        let previous = resizeOperations[reference.sessionID]?.task
        let task = Task { [self] in
            try? await previous?.value
            try validate(reference)
            let response = try await request(
                kind: .resize,
                sessionID: DroneSessionID(rawValue: reference.sessionID),
                body: .resize(DroneResizeBody(columns: columns, rows: rows, xpixel: xpixel, ypixel: ypixel))
            )
            guard response.kind == .ack else { throw DroneTransportError.remoteRejected }
        }
        resizeOperations[reference.sessionID] = ResizeOperation(id: id, task: task)
        defer {
            if resizeOperations[reference.sessionID]?.id == id {
                resizeOperations.removeValue(forKey: reference.sessionID)
            }
        }
        try await task.value
    }

    /// Batches drain-coupled `.acknowledge` credits released by `DroneSurfaceTransport`
    /// only after bytes have drained into the local Ghostty helper socket.
    func acknowledgeTerminal(
        _ cursor: DroneTerminalCursor,
        for reference: DroneTerminalSessionReference
    ) async {
        guard !isClosed,
              reference.droneID == droneID,
              var subscription = subscriptions[reference.sessionID],
              subscription.generation == reference.generation else { return }
        let deltaBytes: Int
        if let existing = subscription.pendingAckCursor {
            guard cursor.sequence >= existing.sequence else { return }
            deltaBytes = cursor.offset >= existing.offset ? Int(min(UInt64(Int.max), cursor.offset - existing.offset)) : 0
            subscription.pendingAckCursor = cursor
        } else {
            deltaBytes = Self.ackByteBatchSize
            subscription.pendingAckCursor = cursor
        }
        subscription.unackedChunks += 1
        subscription.unackedBytes += deltaBytes
        let shouldFlushNow = subscription.unackedChunks >= Self.ackChunkBatchSize
            || subscription.unackedBytes >= Self.ackByteBatchSize
        if shouldFlushNow {
            subscription.ackFlushTask?.cancel()
            subscription.ackFlushTask = nil
            let token = subscription.token
            let cursorToSend = subscription.pendingAckCursor
            subscription.pendingAckCursor = nil
            subscription.unackedChunks = 0
            subscription.unackedBytes = 0
            subscriptions[reference.sessionID] = subscription
            if let cursorToSend {
                await sendAcknowledge(
                    cursorToSend,
                    sessionID: DroneSessionID(rawValue: reference.sessionID),
                    token: token
                )
            }
        } else {
            if subscription.ackFlushTask == nil {
                let rawID = reference.sessionID
                let token = subscription.token
                subscription.ackFlushTask = Task { [weak self] in
                    try? await Task.sleep(for: Self.ackFlushDelay)
                    guard !Task.isCancelled else { return }
                    await self?.flushPendingAck(for: rawID, expectedToken: token)
                }
            }
            subscriptions[reference.sessionID] = subscription
        }
    }

    func perform(
        _ request: DroneEnvelope
    ) async throws -> AsyncThrowingStream<DroneEnvelope, any Error> {
        guard !isClosed else { throw DroneTransportError.disconnected }
        guard let requestID = request.requestID else { throw DroneProtocolError.malformedMessage }
        let correlatedOriginalID: UUID? = if request.kind == .toolAttach,
                                             case .toolAttach(let attach) = request.body {
            attach.originalRequestID
        } else {
            nil
        }
        let registry = toolRequests
        let entryID = UUID()
        let (stream, continuation) = AsyncThrowingStream<DroneEnvelope, any Error>.makeStream()
        guard registry.register(
            entryID: entryID,
            requestID: requestID,
            secondaryRequestID: correlatedOriginalID,
            continuation: continuation
        ) else {
            continuation.finish(throwing: DroneTransportError.disconnected)
            throw DroneTransportError.disconnected
        }
        continuation.onTermination = { _ in
            registry.unregister(
                entryID: entryID,
                requestID: requestID,
                secondaryRequestID: correlatedOriginalID
            )
        }
        do {
            try await connection.send(request)
        } catch {
            registry.unregister(
                entryID: entryID,
                requestID: requestID,
                secondaryRequestID: correlatedOriginalID
            )
            continuation.finish(throwing: error)
            throw error
        }
        return stream
    }

    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        for reference: DroneTerminalSessionReference
    ) async {
        await setOutputHandler(handler, onAttached: nil, for: reference)
    }

    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        onAttached: (@Sendable (DroneAttachedBody) -> Void)?,
        for reference: DroneTerminalSessionReference
    ) async {
        guard !isClosed, reference.droneID == droneID,
              subscriptions[reference.sessionID] != nil || subscriptions.count < DroneLimits.maxLiveSessions,
              (subscriptions[reference.sessionID]?.generation ?? 0) <= reference.generation
        else { return }
        subscriptions[reference.sessionID]?.ackFlushTask?.cancel()
        subscriptions[reference.sessionID] = Subscription(
            generation: reference.generation,
            handler: handler,
            onAttached: onAttached
        )
    }

    private func validate(_ reference: DroneTerminalSessionReference) throws {
        guard !isClosed else { throw DroneTransportError.disconnected }
        guard reference.droneID == droneID else { throw TerminalSessionFailure.destinationChanged }
        guard subscriptions[reference.sessionID]?.generation == reference.generation else {
            throw TerminalSessionFailure.staleGeneration
        }
    }

    func handle(_ envelope: DroneEnvelope) {
        guard !isClosed else { return }
        if envelope.kind.isTool, let requestID = envelope.requestID {
            let terminal: Bool = switch envelope.kind {
            case .toolAccepted, .toolAttached, .toolOutput:
                false
            default:
                true
            }
            if toolRequests.deliver(envelope, for: requestID, finishAfterDelivery: terminal) {
                return
            }
        }
        if envelope.kind == .error, let requestID = envelope.requestID,
           toolRequests.deliver(envelope, for: requestID, finishAfterDelivery: true) {
            return
        }
        if envelope.kind == .output, case .output(let output) = envelope.body {
            if let sessionID = envelope.sessionID,
               var subscription = subscriptions[sessionID.rawValue], subscription.handler(output) {
                let cursor = DroneTerminalCursor(output: output)
                if let existing = subscription.pendingAckCursor {
                    if cursor.sequence >= existing.sequence {
                        subscription.pendingAckCursor = cursor
                    }
                } else {
                    subscription.pendingAckCursor = cursor
                }
                subscription.unackedChunks += 1
                subscription.unackedBytes += output.data.count
                let shouldFlushNow = output.isFinal
                    || subscription.unackedChunks >= Self.ackChunkBatchSize
                    || subscription.unackedBytes >= Self.ackByteBatchSize
                if shouldFlushNow {
                    subscription.ackFlushTask?.cancel()
                    subscription.ackFlushTask = nil
                    let token = subscription.token
                    let cursorToSend = subscription.pendingAckCursor
                    subscription.pendingAckCursor = nil
                    subscription.unackedChunks = 0
                    subscription.unackedBytes = 0
                    subscriptions[sessionID.rawValue] = subscription
                    if let cursorToSend {
                        Task { await self.sendAcknowledge(cursorToSend, sessionID: sessionID, token: token) }
                    }
                } else {
                    if subscription.ackFlushTask == nil {
                        let rawID = sessionID.rawValue
                        let token = subscription.token
                        subscription.ackFlushTask = Task { [weak self] in
                            try? await Task.sleep(for: Self.ackFlushDelay)
                            guard !Task.isCancelled else { return }
                            await self?.flushPendingAck(for: rawID, expectedToken: token)
                        }
                    }
                    subscriptions[sessionID.rawValue] = subscription
                }
            }
            return
        }
        if envelope.kind == .error {
            guard let requestID = envelope.requestID else { return }
            let error: any Error = if case .error(let body) = envelope.body {
                DroneRemoteTerminalError.remote(code: body.code)
            } else {
                DroneTransportError.remoteRejected
            }
            pendingRequests.fail(requestID: requestID, error: error)
            return
        }
        if envelope.kind == .attached || envelope.kind == .reconnected,
           case .attached(let attachedBody) = envelope.body,
           let sessionID = envelope.sessionID?.rawValue,
           let onAttached = subscriptions[sessionID]?.onAttached {
            // Deliver 1-RTT resync metadata synchronously inside the FIFO mailbox
            // strictly before the first following `.output` frame is dequeued.
            onAttached(attachedBody)
        }
        guard let requestID = envelope.requestID else { return }
        pendingRequests.resolve(requestID: requestID, envelope: envelope)
    }

    // MARK: Pipes

    func createPipe(_ command: String, key: String) async throws -> UUID {
        let response = try await request(
            kind: .create,
            body: .create(DroneCreateBody(
                workspaceID: DroneWorkspaceIDs.default, environment: [:], columns: 80, rows: 24, pipe: command
            )),
            idempotencyKey: key
        )
        guard response.kind == .created, let id = response.sessionID else { throw DroneTransportError.remoteRejected }
        return id.rawValue
    }

    /// The pipe acknowledges output itself, once it has been used.
    func attachPipe(
        _ id: UUID, after cursor: DroneTerminalCursor, handler: @escaping @Sendable (DroneOutputBody) -> Void
    ) async throws {
        guard !isClosed else { throw DroneTransportError.disconnected }
        subscriptions[id] = Subscription(generation: 0, handler: { handler($0); return false }, onAttached: nil)
        _ = try await request(kind: .attach, sessionID: DroneSessionID(rawValue: id), body: .attach(cursor.attachBody))
    }

    /// Returns once the program has taken `data`.
    func sendPipeInput(_ data: Data, at offset: UInt64, to id: UUID) async throws {
        unanswered[id, default: []].insert(offset)
        defer {
            unanswered[id]?.remove(offset)
            if unanswered[id]?.isEmpty == true { unanswered[id] = nil }
            wakeSenders()
        }
        // The Drone answers a pipe's pieces in order. Its first one always goes,
        // or later pieces could use up the limit while the Drone waits for it.
        while !flow.allows(data.count), unanswered[id]?.min() != offset, !isClosed {
            await withCheckedContinuation { flowWaiters.append($0) }
        }
        let sent = ProcessInfo.processInfo.systemUptime
        flow.send(data.count, now: sent)
        do {
            _ = try await request(
                kind: .input, sessionID: DroneSessionID(rawValue: id), body: .input(DroneInputBody(data: data, offset: offset))
            )
            flow.answered(data.count, sent: sent, now: ProcessInfo.processInfo.systemUptime)
        } catch {
            flow.lost(data.count)
            throw error
        }
    }

    private func wakeSenders() {
        let waiting = flowWaiters
        flowWaiters.removeAll()
        waiting.forEach { $0.resume() }
    }

    func acknowledgePipe(_ id: UUID, through cursor: DroneTerminalCursor) async {
        guard let token = subscriptions[id]?.token else { return }
        await sendAcknowledge(cursor, sessionID: DroneSessionID(rawValue: id), token: token)
    }

    func closePipe(_ id: UUID) async throws {
        subscriptions.removeValue(forKey: id)
        _ = try await request(kind: .close, sessionID: DroneSessionID(rawValue: id))
    }

    func closeRequests() {
        isClosed = true
        inboundMailbox.close()
        wakeSenders()
        for subscription in subscriptions.values {
            subscription.ackFlushTask?.cancel()
        }
        subscriptions.removeAll()
        pendingRequests.failAll(error: DroneTransportError.disconnected)
        toolRequests.failAll(error: DroneTransportError.disconnected)
    }

    /// Exposed for unit/proof tests to verify zero leaked continuations or tool streams.
    nonisolated var pendingRequestCount: Int { pendingRequests.count }
    nonisolated var activeToolRequestCount: Int { toolRequests.count }

    private func flushPendingAck(for sessionID: UUID, expectedToken: UUID? = nil) async {
        guard !isClosed, var subscription = subscriptions[sessionID] else { return }
        if let expectedToken, subscription.token != expectedToken { return }
        subscription.ackFlushTask?.cancel()
        subscription.ackFlushTask = nil
        guard let cursor = subscription.pendingAckCursor else {
            subscriptions[sessionID] = subscription
            return
        }
        let token = subscription.token
        subscription.pendingAckCursor = nil
        subscription.unackedChunks = 0
        subscription.unackedBytes = 0
        subscriptions[sessionID] = subscription
        await sendAcknowledge(cursor, sessionID: DroneSessionID(rawValue: sessionID), token: token)
    }

    private func sendAcknowledge(
        _ cursor: DroneTerminalCursor,
        sessionID: DroneSessionID,
        token: UUID
    ) async {
        guard !isClosed, subscriptions[sessionID.rawValue]?.token == token else { return }
        try? await connection.send(DroneEnvelope(
            kind: .acknowledge,
            requestID: UUID(),
            sessionID: sessionID,
            body: .attach(DroneAttachBody(
                afterSequence: cursor.sequence,
                afterOffset: cursor.offset
            ))
        ))
    }

    func request(
        kind: DroneMessageKind,
        sessionID: DroneSessionID? = nil,
        body: DroneEnvelope.Body = .empty,
        idempotencyKey: String? = nil,
        timeout: Duration? = nil
    ) async throws -> DroneEnvelope {
        guard !isClosed else { throw DroneTransportError.disconnected }
        try Task.checkCancellation()
        let requestID = UUID()
        let effectiveTimeout = timeout ?? defaultRequestTimeout
        let pending = pendingRequests
        let conn = connection
        let envelope = DroneEnvelope(
            kind: kind,
            requestID: requestID,
            sessionID: sessionID,
            idempotencyKey: idempotencyKey,
            body: body
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                switch pending.register(requestID: requestID, continuation: continuation) {
                case .registered:
                    break
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                    return
                case .disconnected:
                    continuation.resume(throwing: DroneTransportError.disconnected)
                    return
                }
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(for: effectiveTimeout)
                        pending.fail(requestID: requestID, error: DroneTransportError.timedOut)
                    } catch {
                        // Cancelled when the response resolves or caller cancels first.
                    }
                }
                pending.attachTimeout(timeoutTask, for: requestID)
                Task {
                    do {
                        try await conn.send(envelope)
                    } catch {
                        pending.fail(requestID: requestID, error: error)
                    }
                }
            }
        } onCancel: {
            pending.fail(requestID: requestID, error: CancellationError())
        }
    }
}

/// Bounded off-`@MainActor` FIFO envelope mailbox with lossless backpressure
/// and cancellation-safe producer suspension.
private final class DroneEnvelopeMailbox: @unchecked Sendable {
    private let capacity: Int
    private let lock = NSLock()
    private var ring: [DroneEnvelope?]
    private var head = 0
    private var bufferedCount = 0
    private var closed = false
    private var consumerWaiter: CheckedContinuation<DroneEnvelope?, Never>?
    private var producerWaiters: [(id: UUID, envelope: DroneEnvelope, continuation: CheckedContinuation<Void, Never>)] = []
    private var consumerTask: Task<Void, Never>?

    init(capacity: Int) {
        let bounded = max(1, capacity)
        self.capacity = bounded
        self.ring = [DroneEnvelope?](repeating: nil, count: bounded)
    }

    func start(consumer: @escaping @Sendable (DroneEnvelope) async -> Void) {
        let task = Task { [weak self] in
            while let self, let envelope = await self.dequeue() {
                await consumer(envelope)
            }
        }
        let shouldCancel: Bool = lock.withLock {
            guard !closed else { return true }
            consumerTask = task
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func enqueue(_ envelope: DroneEnvelope) async {
        enum FastPath {
            case delivered(CheckedContinuation<DroneEnvelope?, Never>?)
            case needWait
        }
        let fast: FastPath = lock.withLock {
            guard !closed else { return .delivered(nil) }
            if let waiter = consumerWaiter {
                consumerWaiter = nil
                return .delivered(waiter)
            }
            if bufferedCount < capacity {
                pushLocked(envelope)
                return .delivered(nil)
            }
            return .needWait
        }
        if case .delivered(let waiter) = fast {
            waiter?.resume(returning: envelope)
            return
        }

        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                enum SlowPath {
                    case resumeNow(CheckedContinuation<DroneEnvelope?, Never>?)
                    case suspended
                }
                let result: SlowPath = lock.withLock {
                    if closed || Task.isCancelled {
                        return .resumeNow(nil)
                    }
                    if let waiter = consumerWaiter {
                        consumerWaiter = nil
                        return .resumeNow(waiter)
                    }
                    if bufferedCount < capacity {
                        pushLocked(envelope)
                        return .resumeNow(nil)
                    }
                    producerWaiters.append((waiterID, envelope, continuation))
                    return .suspended
                }
                if case .resumeNow(let consumerWaiter) = result {
                    consumerWaiter?.resume(returning: envelope)
                    continuation.resume()
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, Never>? = lock.withLock {
                guard let index = producerWaiters.firstIndex(where: { $0.id == waiterID }) else {
                    return nil
                }
                return producerWaiters.remove(at: index).continuation
            }
            cancelled?.resume()
        }
    }

    func close() {
        let (task, consumer, producers): (
            Task<Void, Never>?,
            CheckedContinuation<DroneEnvelope?, Never>?,
            [CheckedContinuation<Void, Never>]
        ) = lock.withLock {
            guard !closed else { return (nil, nil, []) }
            closed = true
            let task = consumerTask
            consumerTask = nil
            let consumer = consumerWaiter
            consumerWaiter = nil
            let producers = producerWaiters.map(\.continuation)
            producerWaiters.removeAll()
            ring = [DroneEnvelope?](repeating: nil, count: capacity)
            head = 0
            bufferedCount = 0
            return (task, consumer, producers)
        }
        task?.cancel()
        consumer?.resume(returning: nil)
        for producer in producers {
            producer.resume()
        }
    }

    private func dequeue() async -> DroneEnvelope? {
        let immediate: (envelope: DroneEnvelope?, wokenProducer: CheckedContinuation<Void, Never>?, isClosed: Bool) =
            lock.withLock {
                if bufferedCount > 0 {
                    let item = popLocked()
                    var woken: CheckedContinuation<Void, Never>?
                    if !producerWaiters.isEmpty {
                        let next = producerWaiters.removeFirst()
                        pushLocked(next.envelope)
                        woken = next.continuation
                    }
                    return (item, woken, false)
                }
                return (nil, nil, closed)
            }
        immediate.wokenProducer?.resume()
        if let envelope = immediate.envelope {
            return envelope
        }
        if immediate.isClosed {
            return nil
        }
        return await withCheckedContinuation { continuation in
            let fallback: (result: DroneEnvelope??, wokenProducer: CheckedContinuation<Void, Never>?) =
                lock.withLock {
                    if bufferedCount > 0 {
                        let item = popLocked()
                        var woken: CheckedContinuation<Void, Never>?
                        if !producerWaiters.isEmpty {
                            let next = producerWaiters.removeFirst()
                            pushLocked(next.envelope)
                            woken = next.continuation
                        }
                        return (.some(item), woken)
                    }
                    if closed {
                        return (.some(nil), nil)
                    }
                    consumerWaiter = continuation
                    return (.none, nil)
                }
            fallback.wokenProducer?.resume()
            if case .some(let value) = fallback.result {
                continuation.resume(returning: value)
            }
        }
    }

    private func pushLocked(_ envelope: DroneEnvelope) {
        let index = (head + bufferedCount) % capacity
        ring[index] = envelope
        bufferedCount += 1
    }

    private func popLocked() -> DroneEnvelope {
        let item = ring[head]!
        ring[head] = nil
        head = (head + 1) % capacity
        bufferedCount -= 1
        return item
    }
}

/// Lock-protected pending RPC table guaranteeing exactly-once continuation
/// resumption, bounded timeouts, and synchronous cancellation cleanup with
/// zero locks held across `await` or `resume`.
private final class PendingTerminalRequestTable: @unchecked Sendable {
    enum RegistrationResult {
        case registered
        case cancelled
        case disconnected
    }

    private struct Entry {
        let continuation: CheckedContinuation<DroneEnvelope, any Error>
        var timeoutTask: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var closed = false
    private var entries: [UUID: Entry] = [:]

    var count: Int { lock.withLock { entries.count } }

    func register(
        requestID: UUID,
        continuation: CheckedContinuation<DroneEnvelope, any Error>
    ) -> RegistrationResult {
        lock.withLock {
            if closed { return .disconnected }
            if Task.isCancelled { return .cancelled }
            entries[requestID] = Entry(continuation: continuation)
            return .registered
        }
    }

    func attachTimeout(_ task: Task<Void, Never>, for requestID: UUID) {
        let shouldCancel: Bool = lock.withLock {
            guard var entry = entries[requestID] else { return true }
            entry.timeoutTask = task
            entries[requestID] = entry
            return false
        }
        if shouldCancel {
            task.cancel()
        }
    }

    func resolve(requestID: UUID, envelope: DroneEnvelope) {
        let entry: Entry? = lock.withLock { entries.removeValue(forKey: requestID) }
        guard let entry else { return }
        entry.timeoutTask?.cancel()
        entry.continuation.resume(returning: envelope)
    }

    func fail(requestID: UUID, error: any Error) {
        let entry: Entry? = lock.withLock { entries.removeValue(forKey: requestID) }
        guard let entry else { return }
        entry.timeoutTask?.cancel()
        entry.continuation.resume(throwing: error)
    }

    func failAll(error: any Error) {
        let dropped: [Entry] = lock.withLock {
            closed = true
            let all = Array(entries.values)
            entries.removeAll()
            return all
        }
        for entry in dropped {
            entry.timeoutTask?.cancel()
            entry.continuation.resume(throwing: error)
        }
    }
}

/// Lock-protected registry of active `DroneToolTransport` streams, supporting
/// synchronous `onTermination` cancellation cleanup and dual-key routing for
/// `.toolAttach` (`attachRequestID` for `.toolAttached` and `originalRequestID`
/// for replayed `.toolOutput` / `.toolCompletion`).
private final class ToolRequestRegistry: @unchecked Sendable {
    private struct Entry {
        let id: UUID
        let primaryKey: UUID
        let secondaryKey: UUID?
        let continuation: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation
    }

    private let lock = NSLock()
    private var closed = false
    private var entriesByKey: [UUID: Entry] = [:]

    var count: Int {
        lock.withLock { Set(entriesByKey.values.map(\.id)).count }
    }

    func register(
        entryID: UUID,
        requestID: UUID,
        secondaryRequestID: UUID?,
        continuation: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation
    ) -> Bool {
        lock.withLock {
            guard !closed else { return false }
            let entry = Entry(
                id: entryID,
                primaryKey: requestID,
                secondaryKey: secondaryRequestID,
                continuation: continuation
            )
            entriesByKey[requestID] = entry
            if let secondaryRequestID {
                entriesByKey[secondaryRequestID] = entry
            }
            return true
        }
    }

    func unregister(entryID: UUID, requestID: UUID, secondaryRequestID: UUID?) {
        lock.withLock {
            if entriesByKey[requestID]?.id == entryID {
                entriesByKey.removeValue(forKey: requestID)
            }
            if let secondaryRequestID, entriesByKey[secondaryRequestID]?.id == entryID {
                entriesByKey.removeValue(forKey: secondaryRequestID)
            }
        }
    }

    func deliver(
        _ envelope: DroneEnvelope,
        for requestID: UUID,
        finishAfterDelivery: Bool
    ) -> Bool {
        let matched: Entry? = lock.withLock {
            guard let entry = entriesByKey[requestID] else { return nil }
            if finishAfterDelivery {
                if entriesByKey[entry.primaryKey]?.id == entry.id {
                    entriesByKey.removeValue(forKey: entry.primaryKey)
                }
                if let secondary = entry.secondaryKey, entriesByKey[secondary]?.id == entry.id {
                    entriesByKey.removeValue(forKey: secondary)
                }
            }
            return entry
        }
        guard let matched else { return false }
        matched.continuation.yield(envelope)
        if finishAfterDelivery {
            matched.continuation.finish()
        }
        return true
    }

    func failAll(error: any Error) {
        let uniqueEntries: [Entry] = lock.withLock {
            closed = true
            var seen = Set<UUID>()
            var result: [Entry] = []
            for entry in entriesByKey.values where seen.insert(entry.id).inserted {
                result.append(entry)
            }
            entriesByKey.removeAll()
            return result
        }
        for entry in uniqueEntries {
            entry.continuation.finish(throwing: error)
        }
    }
}
