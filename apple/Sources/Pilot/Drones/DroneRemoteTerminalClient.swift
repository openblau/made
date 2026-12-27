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
    nonisolated let usesFlowControl: Bool
    nonisolated var recommendedBulkChunkBytes: Int { connection.recommendedBulkChunkBytes }

    private var isClosed = false
    private let connection: any DroneConnection
    private let defaultRequestTimeout: Duration
    private let pendingRequests = PendingTerminalRequestTable()
    private let toolRequests = ToolRequestRegistry()
    private let inboundMailbox: DroneEnvelopeMailbox
    private let creditReplenisher: FlowCreditReplenisher
    let eventHub = DroneClientEventHub()
    private var onPassiveObservation: (@Sendable (Double?, Double?) -> Void)?

    private struct Subscription {
        let token = UUID()
        let generation: UInt64
        let handler: @Sendable (DroneOutputBody) -> Bool
        var pendingAckCursor: DroneTerminalCursor?
        var unackedChunks = 0
        var unackedBytes = 0
        var ackFlushTask: Task<Void, Never>?
    }
    private static let ackChunkBatchSize = 8
    private static let ackByteBatchSize = 32 * 1_024
    private static let ackFlushDelay: Duration = .milliseconds(30)
    private static let defaultMailboxCapacity = 1_024
    private static let maxPendingResumedChunks = 256
    private static let maxPendingResumedBytes = 1_048_576
    private let tracksResumedEarlyOutput: Bool
    private var subscriptions: [UUID: Subscription] = [:]
    private var pendingResumedOutputs: [UUID: [DroneOutputBody]] = [:]
    private var pendingResumedOutputBytes = 0
    private struct ResizeOperation {
        let id: UUID
        let task: Task<Void, any Error>
    }
    private var resizeOperations: [UUID: ResizeOperation] = [:]
    private var flow = DronePipeFlow()
    private var flowWaiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    /// Where each pipe's unanswered pieces start.
    private var unanswered: [UUID: Set<UInt64>] = [:]
    /// Per-pipe stdin consumption state decoupled from network `flow` under `flow.v1`.
    private struct PipeStdinState {
        var availableCredits = DroneLimits.maxPipeWindowBytes
        var consumedOffset: UInt64 = 0
        var lastAckedOutputOffset: UInt64 = 0
        var closedError: (any Error)?
        var creditWaiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
        var consumeWaiters: [(id: UUID, targetOffset: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
    }
    private var pipeStdinStates: [UUID: PipeStdinState] = [:]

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
        self.tracksResumedEarlyOutput = connection.peer.hello.sessionResumed == true
        let flowEnabled = peerCapabilities.contains(DroneProtocol.flowCapability)
        self.usesFlowControl = flowEnabled
        self.connection = connection
        self.defaultRequestTimeout = requestTimeout
        self.creditReplenisher = FlowCreditReplenisher(enabled: flowEnabled, connection: connection)
        self.inboundMailbox = DroneEnvelopeMailbox(capacity: mailboxCapacity)
        self.inboundMailbox.start { [weak self] envelope in
            await self?.handle(envelope)
        }
    }

    func setOnPassiveObservation(_ handler: (@Sendable (Double?, Double?) -> Void)?) {
        onPassiveObservation = handler
    }

    /// Exposed for unit/proof tests to observe decoupled network `DronePipeFlow` metrics.
    func pipeFlowSnapshot() -> (limit: Int, inFlight: Int, ewmaRTTSeconds: Double?) {
        (flow.limit, flow.inFlight, flow.ewmaRTTSeconds)
    }

    deinit {
        inboundMailbox.close()
        eventHub.close()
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
        let response = try await request(
            kind: .create,
            body: .create(DroneCreateBody(
                workspaceID: DroneWorkspaceIDs.default,
                environment: [:],
                columns: 80,
                rows: 24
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
        try validate(reference)
        _ = try await request(
            kind: .attach,
            sessionID: DroneSessionID(rawValue: reference.sessionID),
            body: .attach(cursor.attachBody)
        )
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
        try validate(reference)
        let id = UUID()
        let previous = resizeOperations[reference.sessionID]?.task
        let task = Task { [self] in
            try? await previous?.value
            try validate(reference)
            let response = try await request(
                kind: .resize,
                sessionID: DroneSessionID(rawValue: reference.sessionID),
                body: .resize(DroneResizeBody(columns: columns, rows: rows))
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
        let (rawStream, continuation) = AsyncThrowingStream<DroneEnvelope, any Error>.makeStream()
        guard registry.register(
            entryID: entryID,
            requestID: requestID,
            secondaryRequestID: correlatedOriginalID,
            continuation: continuation
        ) else {
            continuation.finish(throwing: DroneTransportError.disconnected)
            throw DroneTransportError.disconnected
        }
        let replenisher = creditReplenisher
        let trackedToolID = correlatedOriginalID ?? requestID
        continuation.onTermination = { _ in
            registry.unregister(
                entryID: entryID,
                requestID: requestID,
                secondaryRequestID: correlatedOriginalID
            )
            replenisher.clearTool(trackedToolID)
        }
        do {
            try await connection.send(request)
        } catch {
            registry.unregister(
                entryID: entryID,
                requestID: requestID,
                secondaryRequestID: correlatedOriginalID
            )
            replenisher.clearTool(trackedToolID)
            continuation.finish(throwing: error)
            throw error
        }
        guard usesFlowControl else { return rawStream }
        // Pull-driven credit replenishment: `.windowUpdate(scope: .toolOutput)` is
        // sent only as the consumer actively iterates chunks, providing strict
        // slow-reader isolation so a stalled tool reader cannot starve siblings.
        let pullIterator = ToolOutputPullIterator(
            stream: rawStream,
            primaryRequestID: requestID,
            secondaryRequestID: correlatedOriginalID,
            replenisher: replenisher,
            onCancel: {
                registry.unregister(
                    entryID: entryID,
                    requestID: requestID,
                    secondaryRequestID: correlatedOriginalID
                )
                replenisher.clearTool(requestID)
                if let correlatedOriginalID { replenisher.clearTool(correlatedOriginalID) }
                continuation.finish()
            }
        )
        return AsyncThrowingStream<DroneEnvelope, any Error>(unfolding: {
            try await pullIterator.next()
        })
    }

    func setOutputHandler(
        _ handler: @escaping @Sendable (DroneOutputBody) -> Bool,
        for reference: DroneTerminalSessionReference
    ) async {
        guard !isClosed, reference.droneID == droneID,
              subscriptions[reference.sessionID] != nil || subscriptions.count < DroneLimits.maxLiveSessions,
              (subscriptions[reference.sessionID]?.generation ?? 0) <= reference.generation
        else { return }
        subscriptions[reference.sessionID]?.ackFlushTask?.cancel()
        subscriptions[reference.sessionID] = Subscription(generation: reference.generation, handler: handler)
        drainPendingResumedOutputs(for: DroneSessionID(rawValue: reference.sessionID))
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
        if envelope.kind == .windowUpdate, case .windowUpdate(let update) = envelope.body {
            handleWindowUpdate(update, sessionID: envelope.sessionID)
            return
        }
        if envelope.kind == .event, case .event(let wireEvent) = envelope.body {
            eventHub.publish(wireEvent)
            return
        }
        if envelope.kind.isTool, let requestID = envelope.requestID {
            let terminal: Bool = switch envelope.kind {
            case .toolAccepted, .toolAttached, .toolOutput:
                false
            default:
                true
            }
            if toolRequests.deliver(envelope, for: requestID, finishAfterDelivery: terminal) {
                if envelope.kind == .toolOutput, case .toolOutput(let output) = envelope.body {
                    creditReplenisher.recordToolReceived(requestID: requestID, bytes: output.data.count)
                }
                return
            }
            if envelope.kind == .toolOutput, case .toolOutput(let output) = envelope.body {
                creditReplenisher.recordDroppedConnectionBytes(output.data.count)
            }
        }
        if envelope.kind == .error, let requestID = envelope.requestID,
           toolRequests.deliver(envelope, for: requestID, finishAfterDelivery: true) {
            return
        }
        if envelope.kind == .output, case .output(let output) = envelope.body {
            if let sessionID = envelope.sessionID {
                if subscriptions[sessionID.rawValue] != nil {
                    deliverSubscribedOutput(output, sessionID: sessionID)
                } else if tracksResumedEarlyOutput {
                    bufferResumedOutput(output, sessionID: sessionID.rawValue)
                } else {
                    creditReplenisher.recordDroppedConnectionBytes(output.data.count)
                }
            } else {
                creditReplenisher.recordDroppedConnectionBytes(output.data.count)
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
        subscriptions[id] = Subscription(generation: 0) { handler($0); return false }
        var state = pipeStdinStates[id] ?? PipeStdinState()
        state.lastAckedOutputOffset = cursor.offset
        state.closedError = nil
        pipeStdinStates[id] = state
        drainPendingResumedOutputs(for: DroneSessionID(rawValue: id))
        _ = try await request(kind: .attach, sessionID: DroneSessionID(rawValue: id), body: .attach(cursor.attachBody))
    }

    /// Returns once the program has taken `data`.
    /// Under `flow.v1`, network delivery `.ack` immediately feeds `DronePipeFlow`
    /// RTT/BDP tracking and releases connection-wide pipeline slots, while child
    /// stdin drain is tracked independently via per-pipe `.windowUpdate(.pipeInput)`.
    func sendPipeInput(_ data: Data, at offset: UInt64, to id: UUID) async throws {
        guard !isClosed else { throw DroneTransportError.disconnected }
        try Task.checkCancellation()
        unanswered[id, default: []].insert(offset)
        defer {
            unanswered[id]?.remove(offset)
            if unanswered[id]?.isEmpty == true { unanswered[id] = nil }
            wakeSenders()
        }

        if usesFlowControl {
            try await waitForPipeStdinCredit(data.count, offset: offset, pipeID: id)
        }

        // The Drone answers a pipe's pieces in order. Its first one always goes,
        // or later pieces could use up the limit while the Drone waits for it.
        while !flow.allows(data.count), unanswered[id]?.min() != offset, !isClosed {
            try await waitForFlowSlot()
        }
        guard !isClosed else { throw DroneTransportError.disconnected }

        let sent = ProcessInfo.processInfo.systemUptime
        flow.send(data.count, now: sent)
        do {
            _ = try await request(
                kind: .input,
                sessionID: DroneSessionID(rawValue: id),
                body: .input(DroneInputBody(data: data, offset: offset))
            )
            let now = ProcessInfo.processInfo.systemUptime
            let measuredSpeed = flow.answered(data.count, sent: sent, now: now)
            wakeSenders()
            if data.count > DronePipeFlow.alwaysAllowed {
                let rttSeconds = max(now - sent, 0.000_1)
                connection.recordPassiveRTT(rttSeconds, throughputBytesPerSec: measuredSpeed)
                let throughputMbps = measuredSpeed.map { ($0 * 8.0) / 1_000_000.0 }
                onPassiveObservation?(rttSeconds * 1_000.0, throughputMbps)
            }
        } catch {
            flow.lost(data.count)
            if usesFlowControl {
                restorePipeStdinCredit(data.count, pipeID: id)
            }
            wakeSenders()
            throw error
        }

        if usesFlowControl {
            let endOffset = offset &+ UInt64(data.count)
            try await waitForPipeStdinConsumed(through: endOffset, pipeID: id)
        }
    }

    private func waitForFlowSlot() async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if isClosed {
                    continuation.resume(throwing: DroneTransportError.disconnected)
                    return
                }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                flowWaiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelFlowWaiter(waiterID) }
        }
    }

    private func cancelFlowWaiter(_ waiterID: UUID) {
        guard let index = flowWaiters.firstIndex(where: { $0.id == waiterID }) else { return }
        flowWaiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func waitForPipeStdinCredit(_ bytes: Int, offset: UInt64, pipeID: UUID) async throws {
        while !isClosed {
            try Task.checkCancellation()
            var state = pipeStdinStates[pipeID] ?? PipeStdinState()
            if let error = state.closedError { throw error }
            if state.availableCredits >= bytes || unanswered[pipeID]?.min() == offset {
                state.availableCredits = max(0, state.availableCredits - bytes)
                pipeStdinStates[pipeID] = state
                return
            }
            pipeStdinStates[pipeID] = state
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if isClosed {
                        continuation.resume(throwing: DroneTransportError.disconnected)
                        return
                    }
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    var current = pipeStdinStates[pipeID] ?? PipeStdinState()
                    if let error = current.closedError {
                        continuation.resume(throwing: error)
                        return
                    }
                    if current.availableCredits >= bytes || unanswered[pipeID]?.min() == offset {
                        continuation.resume()
                        return
                    }
                    current.creditWaiters.append((waiterID, continuation))
                    pipeStdinStates[pipeID] = current
                }
            } onCancel: {
                Task { await self.cancelPipeCreditWaiter(waiterID, pipeID: pipeID) }
            }
        }
        throw DroneTransportError.disconnected
    }

    private func restorePipeStdinCredit(_ bytes: Int, pipeID: UUID) {
        guard var state = pipeStdinStates[pipeID] else { return }
        state.availableCredits = min(DroneLimits.maxPipeWindowBytes * 2, state.availableCredits + bytes)
        let toWake = state.creditWaiters
        state.creditWaiters.removeAll()
        pipeStdinStates[pipeID] = state
        for waiter in toWake { waiter.continuation.resume() }
    }

    private func cancelPipeCreditWaiter(_ waiterID: UUID, pipeID: UUID) {
        guard var state = pipeStdinStates[pipeID],
              let index = state.creditWaiters.firstIndex(where: { $0.id == waiterID })
        else { return }
        let waiter = state.creditWaiters.remove(at: index)
        pipeStdinStates[pipeID] = state
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func waitForPipeStdinConsumed(through targetOffset: UInt64, pipeID: UUID) async throws {
        while !isClosed {
            try Task.checkCancellation()
            let state = pipeStdinStates[pipeID] ?? PipeStdinState()
            if state.consumedOffset >= targetOffset { return }
            if let error = state.closedError { throw error }
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if isClosed {
                        continuation.resume(throwing: DroneTransportError.disconnected)
                        return
                    }
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    var current = pipeStdinStates[pipeID] ?? PipeStdinState()
                    if current.consumedOffset >= targetOffset {
                        continuation.resume()
                        return
                    }
                    if let error = current.closedError {
                        continuation.resume(throwing: error)
                        return
                    }
                    current.consumeWaiters.append((waiterID, targetOffset, continuation))
                    pipeStdinStates[pipeID] = current
                }
            } onCancel: {
                Task { await self.cancelPipeConsumeWaiter(waiterID, pipeID: pipeID) }
            }
        }
        throw DroneTransportError.disconnected
    }

    private func cancelPipeConsumeWaiter(_ waiterID: UUID, pipeID: UUID) {
        guard var state = pipeStdinStates[pipeID],
              let index = state.consumeWaiters.firstIndex(where: { $0.id == waiterID })
        else { return }
        let waiter = state.consumeWaiters.remove(at: index)
        pipeStdinStates[pipeID] = state
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func handleWindowUpdate(_ update: DroneWindowUpdateBody, sessionID: DroneSessionID?) {
        guard update.scope == .pipeInput, let rawID = sessionID?.rawValue else { return }
        var state = pipeStdinStates[rawID] ?? PipeStdinState()
        state.availableCredits = min(
            DroneLimits.maxPipeWindowBytes * 2,
            state.availableCredits + Int(update.creditBytes)
        )
        if let consumed = update.consumedOffset {
            state.consumedOffset = max(state.consumedOffset, consumed)
        }
        let creditWaiters = state.creditWaiters
        state.creditWaiters.removeAll()
        var wokenConsumers: [CheckedContinuation<Void, any Error>] = []
        state.consumeWaiters.removeAll { waiter in
            if state.consumedOffset >= waiter.targetOffset {
                wokenConsumers.append(waiter.continuation)
                return true
            }
            return false
        }
        pipeStdinStates[rawID] = state
        for waiter in creditWaiters { waiter.continuation.resume() }
        for continuation in wokenConsumers { continuation.resume() }
    }

    private func failPipeStdinWaiters(for pipeID: UUID, error: any Error) {
        guard var state = pipeStdinStates[pipeID] else { return }
        if state.closedError == nil { state.closedError = error }
        let creditWaiters = state.creditWaiters
        let consumeWaiters = state.consumeWaiters
        state.creditWaiters.removeAll()
        state.consumeWaiters.removeAll()
        pipeStdinStates[pipeID] = state
        for waiter in creditWaiters { waiter.continuation.resume(throwing: error) }
        for waiter in consumeWaiters { waiter.continuation.resume(throwing: error) }
    }

    private func wakeSenders() {
        let waiting = flowWaiters
        flowWaiters.removeAll()
        if isClosed {
            waiting.forEach { $0.continuation.resume(throwing: DroneTransportError.disconnected) }
        } else {
            waiting.forEach { $0.continuation.resume() }
        }
    }

    func acknowledgePipe(_ id: UUID, through cursor: DroneTerminalCursor) async {
        guard let token = subscriptions[id]?.token else { return }
        if usesFlowControl {
            var state = pipeStdinStates[id] ?? PipeStdinState()
            if cursor.offset > state.lastAckedOutputOffset {
                let delta = Int(min(cursor.offset - state.lastAckedOutputOffset, UInt64(Int.max)))
                state.lastAckedOutputOffset = cursor.offset
                pipeStdinStates[id] = state
                creditReplenisher.recordSessionConsumed(sessionID: id, bytes: delta, flush: true)
            }
        }
        await sendAcknowledge(cursor, sessionID: DroneSessionID(rawValue: id), token: token)
    }

    func closePipe(_ id: UUID) async throws {
        subscriptions.removeValue(forKey: id)
        creditReplenisher.clearSession(id)
        failPipeStdinWaiters(for: id, error: DroneTransportError.disconnected)
        pipeStdinStates.removeValue(forKey: id)
        _ = try await request(kind: .close, sessionID: DroneSessionID(rawValue: id))
    }

    func closeRequests() {
        isClosed = true
        inboundMailbox.close()
        eventHub.close()
        creditReplenisher.close()
        wakeSenders()
        for pipeID in Array(pipeStdinStates.keys) {
            failPipeStdinWaiters(for: pipeID, error: DroneTransportError.disconnected)
        }
        pipeStdinStates.removeAll()
        for subscription in subscriptions.values {
            subscription.ackFlushTask?.cancel()
        }
        subscriptions.removeAll()
        pendingResumedOutputs.removeAll()
        pendingResumedOutputBytes = 0
        pendingRequests.failAll(error: DroneTransportError.disconnected)
        toolRequests.failAll(error: DroneTransportError.disconnected)
    }

    private func bufferResumedOutput(_ output: DroneOutputBody, sessionID: UUID) {
        let totalChunks = pendingResumedOutputs.values.reduce(0) { $0 + $1.count }
        guard totalChunks < Self.maxPendingResumedChunks,
              pendingResumedOutputBytes + output.data.count <= Self.maxPendingResumedBytes
        else { return }
        pendingResumedOutputs[sessionID, default: []].append(output)
        pendingResumedOutputBytes += output.data.count
    }

    private func drainPendingResumedOutputs(for sessionID: DroneSessionID) {
        guard let buffered = pendingResumedOutputs.removeValue(forKey: sessionID.rawValue) else { return }
        let removedBytes = buffered.reduce(0) { $0 + $1.data.count }
        pendingResumedOutputBytes = max(0, pendingResumedOutputBytes - removedBytes)
        for output in buffered {
            deliverSubscribedOutput(output, sessionID: sessionID)
        }
    }

    private func deliverSubscribedOutput(_ output: DroneOutputBody, sessionID: DroneSessionID) {
        guard var subscription = subscriptions[sessionID.rawValue] else { return }
        let consumedByTerminal = subscription.handler(output)
        if consumedByTerminal {
            creditReplenisher.recordSessionConsumed(
                sessionID: sessionID.rawValue,
                bytes: output.data.count,
                flush: output.isFinal
            )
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
        } else {
            creditReplenisher.recordSessionReceived(sessionID: sessionID.rawValue, bytes: output.data.count)
            if output.isFinal {
                // Pipe stdout reached EOF: fail any stdin consumption waiters whose
                // child exited without draining remaining buffered stdin.
                failPipeStdinWaiters(
                    for: sessionID.rawValue,
                    error: DroneRemoteTerminalError.remote(code: "invalidState")
                )
            }
        }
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

/// Lock-protected receiver-side `flow.v1` credit replenisher batching `.windowUpdate`
/// frames across PTY, pipe, and pull-driven `toolOutput` streams without actor hops.
private final class FlowCreditReplenisher: @unchecked Sendable {
    private static let streamThresholdBytes = 256 * 1_024
    private static let connectionThresholdBytes = 1 * 1_048_576

    private let enabled: Bool
    private let connection: any DroneConnection
    private let lock = NSLock()
    private var closed = false
    private var connectionPendingBytes = 0
    private var sessionPendingBytes: [UUID: Int] = [:]
    private var unreadSessionBytes: [UUID: Int] = [:]
    private var toolPendingBytes: [UUID: Int] = [:]
    private var unreadToolBytes: [UUID: Int] = [:]

    init(enabled: Bool, connection: any DroneConnection) {
        self.enabled = enabled
        self.connection = connection
    }

    func recordSessionReceived(sessionID: UUID, bytes: Int) {
        guard enabled, bytes > 0 else { return }
        lock.withLock {
            guard !closed else { return }
            unreadSessionBytes[sessionID, default: 0] += bytes
        }
    }

    func recordToolReceived(requestID: UUID, bytes: Int) {
        guard enabled, bytes > 0 else { return }
        lock.withLock {
            guard !closed else { return }
            unreadToolBytes[requestID, default: 0] += bytes
        }
    }

    func recordDroppedConnectionBytes(_ bytes: Int) {
        guard enabled, bytes > 0 else { return }
        let updates: [DroneEnvelope] = lock.withLock {
            guard !closed else { return [] }
            connectionPendingBytes += bytes
            guard connectionPendingBytes >= Self.streamThresholdBytes else { return [] }
            let connBytes = connectionPendingBytes
            connectionPendingBytes = 0
            return [Self.makeUpdate(scope: .connection, bytes: connBytes)]
        }
        emit(updates)
    }

    func recordSessionConsumed(sessionID: UUID, bytes: Int, flush: Bool = false) {
        guard enabled, bytes > 0 else { return }
        let updates: [DroneEnvelope] = lock.withLock {
            guard !closed else { return [] }
            if let unread = unreadSessionBytes[sessionID] {
                unreadSessionBytes[sessionID] = max(0, unread - bytes)
            }
            sessionPendingBytes[sessionID, default: 0] += bytes
            connectionPendingBytes += bytes
            var out: [DroneEnvelope] = []
            let streamBytes = sessionPendingBytes[sessionID] ?? 0
            if streamBytes >= Self.streamThresholdBytes || (flush && streamBytes > 0) {
                sessionPendingBytes[sessionID] = 0
                out.append(Self.makeUpdate(scope: .sessionOutput, bytes: streamBytes, sessionID: sessionID))
            }
            if connectionPendingBytes >= Self.connectionThresholdBytes
                || (flush && connectionPendingBytes >= Self.streamThresholdBytes) {
                let connBytes = connectionPendingBytes
                connectionPendingBytes = 0
                out.append(Self.makeUpdate(scope: .connection, bytes: connBytes))
            }
            return out
        }
        emit(updates)
    }

    func recordToolConsumed(requestID: UUID, bytes: Int, flush: Bool = false) {
        guard enabled, bytes > 0 else { return }
        let updates: [DroneEnvelope] = lock.withLock {
            guard !closed else { return [] }
            if let unread = unreadToolBytes[requestID] {
                unreadToolBytes[requestID] = max(0, unread - bytes)
            }
            toolPendingBytes[requestID, default: 0] += bytes
            connectionPendingBytes += bytes
            var out: [DroneEnvelope] = []
            let streamBytes = toolPendingBytes[requestID] ?? 0
            if streamBytes >= Self.streamThresholdBytes || (flush && streamBytes > 0) {
                toolPendingBytes[requestID] = 0
                out.append(Self.makeUpdate(scope: .toolOutput, bytes: streamBytes, requestID: requestID))
            }
            if connectionPendingBytes >= Self.connectionThresholdBytes
                || (flush && connectionPendingBytes >= Self.streamThresholdBytes) {
                let connBytes = connectionPendingBytes
                connectionPendingBytes = 0
                out.append(Self.makeUpdate(scope: .connection, bytes: connBytes))
            }
            return out
        }
        emit(updates)
    }

    func clearSession(_ sessionID: UUID) {
        let updates: [DroneEnvelope] = lock.withLock {
            _ = sessionPendingBytes.removeValue(forKey: sessionID)
            let unread = unreadSessionBytes.removeValue(forKey: sessionID) ?? 0
            connectionPendingBytes += unread
            guard !closed, connectionPendingBytes >= Self.streamThresholdBytes else { return [] }
            let connBytes = connectionPendingBytes
            connectionPendingBytes = 0
            return [Self.makeUpdate(scope: .connection, bytes: connBytes)]
        }
        emit(updates)
    }

    func clearTool(_ requestID: UUID) {
        let updates: [DroneEnvelope] = lock.withLock {
            _ = toolPendingBytes.removeValue(forKey: requestID)
            let unread = unreadToolBytes.removeValue(forKey: requestID) ?? 0
            connectionPendingBytes += unread
            guard !closed, connectionPendingBytes >= Self.streamThresholdBytes else { return [] }
            let connBytes = connectionPendingBytes
            connectionPendingBytes = 0
            return [Self.makeUpdate(scope: .connection, bytes: connBytes)]
        }
        emit(updates)
    }

    func close() {
        lock.withLock {
            closed = true
            connectionPendingBytes = 0
            sessionPendingBytes.removeAll()
            unreadSessionBytes.removeAll()
            toolPendingBytes.removeAll()
            unreadToolBytes.removeAll()
        }
    }

    private func emit(_ updates: [DroneEnvelope]) {
        guard !updates.isEmpty else { return }
        let conn = connection
        Task {
            for envelope in updates {
                try? await conn.send(envelope)
            }
        }
    }

    private static func makeUpdate(
        scope: DroneFlowStreamScope,
        bytes: Int,
        sessionID: UUID? = nil,
        requestID: UUID? = nil
    ) -> DroneEnvelope {
        let credit = UInt32(min(max(1, bytes), Int(DroneWindowUpdateBody.maxCreditIncrement)))
        return DroneEnvelope(
            kind: .windowUpdate,
            requestID: requestID,
            sessionID: sessionID.map(DroneSessionID.init(rawValue:)),
            body: .windowUpdate(DroneWindowUpdateBody(scope: scope, creditBytes: credit))
        )
    }
}

/// Pull-driven consumer wrapper for `.toolOutput` streams under `flow.v1`.
/// Replenishes stream and connection credits only when the caller pulls the
/// next envelope, guaranteeing strict slow-reader isolation and synchronous
/// cleanup on cancellation or stream deallocation.
private final class ToolOutputPullIterator: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<DroneEnvelope, any Error>.AsyncIterator
    private let primaryRequestID: UUID
    private let secondaryRequestID: UUID?
    private let replenisher: FlowCreditReplenisher
    private let cancelLock = NSLock()
    private var cancelled = false
    private let onCancel: @Sendable () -> Void

    init(
        stream: AsyncThrowingStream<DroneEnvelope, any Error>,
        primaryRequestID: UUID,
        secondaryRequestID: UUID?,
        replenisher: FlowCreditReplenisher,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.iterator = stream.makeAsyncIterator()
        self.primaryRequestID = primaryRequestID
        self.secondaryRequestID = secondaryRequestID
        self.replenisher = replenisher
        self.onCancel = onCancel
    }

    deinit {
        cancelOnce()
    }

    func next() async throws -> DroneEnvelope? {
        try await withTaskCancellationHandler {
            do {
                guard let envelope = try await iterator.next() else {
                    clearAll()
                    return nil
                }
                if envelope.kind == .toolOutput, case .toolOutput(let output) = envelope.body {
                    replenisher.recordToolConsumed(
                        requestID: envelope.requestID ?? primaryRequestID,
                        bytes: output.data.count
                    )
                }
                return envelope
            } catch {
                clearAll()
                throw error
            }
        } onCancel: {
            self.cancelOnce()
        }
    }

    private func cancelOnce() {
        let shouldRun = cancelLock.withLock { () -> Bool in
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        if shouldRun {
            onCancel()
        }
    }

    private func clearAll() {
        replenisher.clearTool(primaryRequestID)
        if let secondaryRequestID { replenisher.clearTool(secondaryRequestID) }
    }
}
