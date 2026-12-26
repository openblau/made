import Foundation

/// Routes `DroneLANTransport.onEvent` into bounded per-connection FIFO
/// `AsyncStream` lanes (and a bounded lifecycle lane) instead of spawning an
/// unstructured `Task` per inbound envelope.
///
/// Guarantees strict TCP wire ordering for `.connected` followed by adjacent
/// `.input`, `.attach`+`.input`, `.resize`, `.cancel`, and `.disconnected`
/// events on each connection while supporting synchronous lane termination
/// before the first `await` during controller revocation.
final class DroneWorkerInboundDispatcher: @unchecked Sendable {
    static let defaultMaxQueuedEventsPerConnection = 4_096
    static let defaultMaxQueuedLifecycleEvents = 512

    private struct ConnectionLane {
        let continuation: AsyncStream<DroneTransportEvent>.Continuation
        let task: Task<Void, Never>
    }

    private let maxQueuedEventsPerConnection: Int
    private let handler: @Sendable (DroneTransportEvent) async -> Void
    private let onOverflow: @Sendable (DroneConnectionID) -> Void

    private let lock = NSLock()
    private var closed = false
    private var lanes: [DroneConnectionID: ConnectionLane] = [:]
    private var lifecycleContinuation: AsyncStream<DroneTransportEvent>.Continuation?
    private var lifecycleTask: Task<Void, Never>?

    init(
        maxQueuedEventsPerConnection: Int = DroneWorkerInboundDispatcher.defaultMaxQueuedEventsPerConnection,
        maxQueuedLifecycleEvents: Int = DroneWorkerInboundDispatcher.defaultMaxQueuedLifecycleEvents,
        onOverflow: @escaping @Sendable (DroneConnectionID) -> Void,
        handler: @escaping @Sendable (DroneTransportEvent) async -> Void
    ) {
        self.maxQueuedEventsPerConnection = max(1, maxQueuedEventsPerConnection)
        self.onOverflow = onOverflow
        self.handler = handler
        let (stream, continuation) = AsyncStream<DroneTransportEvent>.makeStream(
            bufferingPolicy: .bufferingOldest(max(1, maxQueuedLifecycleEvents))
        )
        self.lifecycleContinuation = continuation
        self.lifecycleTask = Task {
            for await event in stream {
                guard !Task.isCancelled else { break }
                await handler(event)
            }
        }
    }

    deinit {
        closeAll()
    }

    func enqueue(_ event: DroneTransportEvent) {
        switch event {
        case .connected(let id, _, _):
            let previousLane: ConnectionLane? = lock.withLock {
                guard !closed else { return nil }
                let replaced = lanes.removeValue(forKey: id)
                let (stream, continuation) = AsyncStream<DroneTransportEvent>.makeStream(
                    bufferingPolicy: .bufferingOldest(maxQueuedEventsPerConnection)
                )
                let handler = self.handler
                let task = Task {
                    for await item in stream {
                        guard !Task.isCancelled else { break }
                        await handler(item)
                    }
                }
                lanes[id] = ConnectionLane(continuation: continuation, task: task)
                _ = continuation.yield(event)
                return replaced
            }
            previousLane?.continuation.finish()
            previousLane?.task.cancel()

        case .envelope(let id, _, _):
            enum YieldOutcome {
                case delivered
                case overflow
                case missing
            }
            let outcome: YieldOutcome = lock.withLock {
                guard !closed, let lane = lanes[id] else { return .missing }
                switch lane.continuation.yield(event) {
                case .enqueued:
                    return .delivered
                case .dropped:
                    return .overflow
                case .terminated:
                    return .missing
                @unknown default:
                    return .overflow
                }
            }
            if outcome == .overflow {
                close(connectionIDs: [id])
                onOverflow(id)
            }

        case .disconnected(let id, _):
            finishLaneOrLifecycle(id: id, event: event)

        case .failed(let id, _):
            if let id {
                finishLaneOrLifecycle(id: id, event: event)
            } else {
                enqueueLifecycle(event)
            }

        case .listening, .connecting, .pairingRequired:
            enqueueLifecycle(event)

        case .viabilityChanged, .betterPathAvailable:
            break
        }
    }

    /// Synchronously closes and cancels the FIFO lanes for `connectionIDs` so
    /// no already-queued envelopes from a revoked controller can execute.
    func close(connectionIDs: [DroneConnectionID]) {
        guard !connectionIDs.isEmpty else { return }
        let removed: [ConnectionLane] = lock.withLock {
            connectionIDs.compactMap { lanes.removeValue(forKey: $0) }
        }
        for lane in removed {
            lane.continuation.finish()
            lane.task.cancel()
        }
    }

    func closeAll() {
        let (allLanes, lifecycleCont, lifecycleTask): (
            [ConnectionLane],
            AsyncStream<DroneTransportEvent>.Continuation?,
            Task<Void, Never>?
        ) = lock.withLock {
            guard !closed else { return ([], nil, nil) }
            closed = true
            let currentLanes = Array(lanes.values)
            lanes.removeAll()
            let cont = lifecycleContinuation
            lifecycleContinuation = nil
            let task = self.lifecycleTask
            self.lifecycleTask = nil
            return (currentLanes, cont, task)
        }
        for lane in allLanes {
            lane.continuation.finish()
            lane.task.cancel()
        }
        lifecycleCont?.finish()
        lifecycleTask?.cancel()
    }

    private func finishLaneOrLifecycle(id: DroneConnectionID, event: DroneTransportEvent) {
        let (lane, fellBackToLifecycle): (ConnectionLane?, Bool) = lock.withLock {
            guard !closed else { return (nil, false) }
            guard let lane = lanes.removeValue(forKey: id) else {
                _ = lifecycleContinuation?.yield(event)
                return (nil, true)
            }
            switch lane.continuation.yield(event) {
            case .enqueued:
                return (lane, false)
            case .dropped, .terminated:
                _ = lifecycleContinuation?.yield(event)
                return (lane, true)
            @unknown default:
                _ = lifecycleContinuation?.yield(event)
                return (lane, true)
            }
        }
        lane?.continuation.finish()
        if fellBackToLifecycle {
            lane?.task.cancel()
        }
    }

    private func enqueueLifecycle(_ event: DroneTransportEvent) {
        lock.withLock {
            guard !closed else { return }
            _ = lifecycleContinuation?.yield(event)
        }
    }
}

extension DroneWorkerService {
    func detachPipeInput(
        _ envelope: DroneEnvelope,
        connectionID: DroneConnectionID,
        pairingID: UUID
    ) {
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runDetachedPipeInput(
                envelope,
                connectionID: connectionID,
                pairingID: pairingID,
                taskID: taskID
            )
        }
        detachedToolStreamTasks[taskID] = task
    }

    func runDetachedPipeInput(
        _ envelope: DroneEnvelope,
        connectionID: DroneConnectionID,
        pairingID: UUID,
        taskID: UUID
    ) async {
        defer { detachedToolStreamTasks.removeValue(forKey: taskID) }
        do {
            let decouple = hasFlowControl(on: connectionID)
            try await pipes.handle(
                envelope,
                controllerID: pairingID,
                connectionID: connectionID.rawValue,
                decoupleStdinCredits: decouple
            ) { [weak self] in
                try await self?.sendPipeEnvelope($0, on: connectionID)
            }
        } catch {
            if (error as? DroneProtocolError) == .unauthorized || (error as? DroneJobError) == .unauthorized {
                onAudit?("authorization.failed")
            }
            try? await send(DroneEnvelope(
                kind: .error,
                requestID: envelope.requestID,
                sessionID: envelope.sessionID,
                idempotencyKey: envelope.idempotencyKey,
                body: .error(Self.makeErrorBody(error))
            ), on: connectionID)
        }
    }

    func detachAttachedToolReplay(
        _ replay: DroneToolReplay,
        lease: DroneToolLease,
        connectionID: DroneConnectionID
    ) {
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.drainAttachedToolReplay(replay, lease: lease, connectionID: connectionID, taskID: taskID)
        }
        detachedToolStreamTasks[taskID] = task
    }

    func drainAttachedToolReplay(
        _ replay: DroneToolReplay,
        lease: DroneToolLease,
        connectionID: DroneConnectionID,
        taskID: UUID
    ) async {
        defer {
            detachedToolStreamTasks.removeValue(forKey: taskID)
            releaseFlowStream(on: connectionID, target: .toolOutput(replay.originalRequestID))
        }
        do {
            for try await event in replay.events {
                let response: DroneEnvelope
                switch event {
                case .output(let output):
                    if !output.data.isEmpty {
                        try await acquireFlowCredit(
                            on: connectionID,
                            target: .toolOutput(replay.originalRequestID),
                            bytes: output.data.count
                        )
                    }
                    response = DroneEnvelope(
                        kind: .toolOutput,
                        requestID: replay.originalRequestID,
                        lease: lease,
                        idempotencyKey: replay.idempotencyKey,
                        body: .toolOutput(output)
                    )
                case .completed(let completion):
                    response = DroneEnvelope(
                        kind: .toolCompletion,
                        requestID: replay.originalRequestID,
                        lease: lease,
                        idempotencyKey: replay.idempotencyKey,
                        body: .toolCompletion(completion)
                    )
                }
                try await deliverTool(response, on: connectionID)
            }
        } catch {}
    }

    func detachToolStream(
        _ stream: AsyncThrowingStream<DroneToolEvent, Error>,
        envelope: DroneEnvelope,
        connectionID: DroneConnectionID,
        releaseJobGateID: String?
    ) {
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runDetachedToolStream(
                stream,
                envelope: envelope,
                connectionID: connectionID,
                releaseJobGateID: releaseJobGateID,
                taskID: taskID
            )
        }
        detachedToolStreamTasks[taskID] = task
    }

    func runDetachedToolStream(
        _ stream: AsyncThrowingStream<DroneToolEvent, Error>,
        envelope: DroneEnvelope,
        connectionID: DroneConnectionID,
        releaseJobGateID: String?,
        taskID: UUID
    ) async {
        defer {
            if let releaseJobGateID { releaseMachineJobGate(jobId: releaseJobGateID) }
            detachedToolStreamTasks.removeValue(forKey: taskID)
        }
        do {
            try await streamTool(stream, envelope: envelope, connectionID: connectionID)
        } catch {
            try? await send(DroneEnvelope(
                kind: .error, requestID: envelope.requestID, sessionID: envelope.sessionID,
                idempotencyKey: envelope.idempotencyKey, body: .error(Self.makeErrorBody(error))
            ), on: connectionID)
        }
    }

    func streamTool(
        _ stream: AsyncThrowingStream<DroneToolEvent, Error>,
        envelope: DroneEnvelope,
        connectionID: DroneConnectionID
    ) async throws {
        guard let requestID = envelope.requestID, let lease = envelope.lease, let key = envelope.idempotencyKey
        else { throw DroneProtocolError.malformedMessage }
        defer {
            toolOperations.removeValue(forKey: requestID)
            releaseFlowStream(on: connectionID, target: .toolOutput(requestID))
        }
        let requiredPermission = Self.toolPermission(for: envelope) ?? []
        for try await event in stream {
            let stillAuthorized = !revokedControllers.contains(lease.controllerID) && (
                requiredPermission.isEmpty
                    || toolLeases.hasPermissions(
                        requiredPermission,
                        leaseID: lease.id,
                        controllerID: lease.controllerID,
                        now: Date().timeIntervalSince1970
                    )
            )
            guard stillAuthorized else { continue }
            let response: DroneEnvelope
            switch event {
            case .output(let output):
                if !output.data.isEmpty {
                    do {
                        try await acquireFlowCredit(
                            on: connectionID,
                            target: .toolOutput(requestID),
                            bytes: output.data.count
                        )
                    } catch DroneProtocolError.disconnected {
                        // Keep draining the bounded observer to terminal state if subscriber disconnected.
                        continue
                    }
                }
                response = DroneEnvelope(
                    kind: .toolOutput,
                    requestID: requestID,
                    lease: lease,
                    idempotencyKey: key,
                    body: .toolOutput(output)
                )
            case .completed(let completion):
                response = DroneEnvelope(
                    kind: .toolCompletion,
                    requestID: requestID,
                    lease: lease,
                    idempotencyKey: key,
                    body: .toolCompletion(completion)
                )
            }
            try await deliverTool(response, on: connectionID)
        }
    }

    func deliverTool(_ envelope: DroneEnvelope, on connectionID: DroneConnectionID) async throws {
        do { try await send(envelope, on: connectionID) } catch DroneProtocolError.disconnected {
            // Keep draining the bounded observer to terminal state even if the subscriber disconnects.
        }
    }
}
