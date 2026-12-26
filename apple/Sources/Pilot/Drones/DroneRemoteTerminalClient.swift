import CryptoKit
import Foundation
import Synchronization

enum DroneRemoteTerminalError: Error, Equatable {
    case remote(code: String)
}

actor DroneRemoteTerminalClient: DroneTerminalClient, @preconcurrency DroneToolTransport {
    let droneID: UUID
    let authenticatedControllerID: UUID
    let authenticatedDroneID: UUID
    let capabilities: Set<String>
    private var isClosed = false
    private let programStatuses = Mutex<[UUID: (generation: UInt64, status: DroneProgramStatusSnapshot)]>([:])

    nonisolated func programStatus(for reference: DroneTerminalSessionReference) -> DroneProgramStatusSnapshot? {
        guard reference.droneID == droneID else { return nil }
        return programStatuses.withLock { values in
            guard let value = values[reference.sessionID], value.generation == reference.generation else { return nil }
            return value.status
        }
    }

    private func updateProgramStatus(_ response: DroneEnvelope, generation: UInt64) {
        guard capabilities.contains("status.v1"), let id = response.sessionID?.rawValue,
              case .programStatus(let status) = response.body else { return }
        programStatuses.withLock { values in
            if let old = values[id], old.generation > generation || (old.generation == generation && old.status.revision > status.revision) { return }
            if values.count >= 256, values[id] == nil, let victim = values.keys.first { values.removeValue(forKey: victim) }
            values[id] = (generation, status)
        }
    }

    private var eventFeed: (id: UUID, continuation: AsyncThrowingStream<DroneWireEvent, Error>.Continuation)?

    func events(topics: [String], target: String? = nil) async throws -> AsyncThrowingStream<DroneWireEvent, Error> {
        guard !isClosed, eventFeed == nil, capabilities.contains(DroneProtocol.eventsCapability) else {
            throw DroneProtocolError.negotiationFailed
        }
        let id = UUID()
        let (stream, continuation) = AsyncThrowingStream<DroneWireEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        eventFeed = (id, continuation)
        continuation.onTermination = { [weak self] _ in Task { await self?.endEvents(id) } }
        do {
            let filter = DroneEventSubscriptionBody(topics: topics, target: target, cancel: false)
            try await connection.send(DroneEnvelope(kind: .eventSubscribe, requestID: id, body: .eventSubscribe(filter)))
        } catch {
            eventFeed = nil
            continuation.finish(throwing: error)
            throw error
        }
        return stream
    }

    func observeMachineStatus(_ update: @escaping @MainActor @Sendable (DroneMachineStatus) -> Void) async {
        do {
            let stream = try await events(topics: ["machine.changed"])
            for try await event in stream {
                guard !Task.isCancelled else { return }
                guard event.topic == "machine.changed", let data = event.payload,
                      let message = try? JSONDecoder().decode([String: String].self, from: data),
                      let name = message["status"], let status = DroneMachineStatus(rawValue: name) else { continue }
                await update(status)
            }
        } catch { return }
    }

    private func endEvents(_ id: UUID) async {
        guard eventFeed?.id == id else { return }
        eventFeed = nil
        let cancel = DroneEventSubscriptionBody(topics: [], target: nil, cancel: true)
        try? await connection.send(DroneEnvelope(kind: .eventSubscribe, requestID: id, body: .eventSubscribe(cancel)))
    }

    private let connection: any DroneConnection
    private var requests: [UUID: CheckedContinuation<DroneEnvelope, any Error>] = [:]
    private struct ToolReply {
        let token = UUID()
        let requestID: UUID
        let operationID: UUID
        let continuation: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation
    }
    private var toolRequests: [UUID: ToolReply] = [:]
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
    private var subscriptions: [UUID: Subscription] = [:]
    private struct ResizeOperation {
        let id: UUID
        let task: Task<Void, any Error>
    }
    private var resizeOperations: [UUID: ResizeOperation] = [:]
    nonisolated let supportsHalfClose: Bool
    nonisolated let takesPipeInputAhead: Bool
    nonisolated let supportsWarmExec: Bool
    private struct WarmExecSubscription {
        let onOutput: @Sendable (DroneExecOutputBody) -> Void
        let onExit: @Sendable (DroneExecExitedBody) -> Void
        let onDisconnect: @Sendable () -> Void
    }
    private var pendingWarmExecStarts: [UUID: WarmExecSubscription] = [:]
    private var warmExecSubscriptions: [UUID: WarmExecSubscription] = [:]
    private var flow = DronePipeFlow()
    private var pipeAdmissions: Set<UUID> = []
    private var flowWaiters: [CheckedContinuation<Void, Never>] = []
    /// Where each pipe's unanswered pieces start.
    private var unanswered: [UUID: Set<UInt64>] = [:]

    init(droneID: UUID, controllerID: UUID, connection: any DroneConnection) {
        capabilities = Set(connection.peer.hello.capabilities)
        self.droneID = droneID
        supportsHalfClose = connection.peer.hello.capabilities.contains(DroneProtocol.pipeHalfCloseCapability)
        // A manual address gets a local record ID before the first handshake.
        // Leases use the worker identity from the pinned connection's hello.
        authenticatedDroneID = connection.peer.hello.workerProfile?.identityID ?? droneID
        takesPipeInputAhead = connection.peer.hello.capabilities.contains(DroneProtocol.pipeWindowCapability)
        supportsWarmExec = connection.peer.hello.capabilities.contains(DroneProtocol.execV1Capability)
        authenticatedControllerID = controllerID
        self.connection = connection
    }

    func fleetLease(permissions: [String]) async throws -> DroneToolLease {
        guard capabilities.contains(DroneProtocol.leasesCapability) else { throw DroneTransportError.remoteRejected }
        let workspace = DroneWorkspaceIDs.default
        let body = DroneToolLeaseRequestBody(workspaceID: workspace, permissions: permissions, lifetimeSeconds: 900)
        let response = try await request(kind: .requestToolLease, body: .requestToolLease(body))
        guard case .toolLeaseGranted(let grant) = response.body, grant.lease.controllerID == authenticatedControllerID,
              grant.lease.droneID == authenticatedDroneID, grant.lease.workspaceID == workspace, Set(permissions).isSubset(of: Set(grant.permissions)) else {
            throw DroneTransportError.remoteRejected
        }
        return grant.lease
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
        let response = try await request(
            kind: .attach,
            sessionID: DroneSessionID(rawValue: reference.sessionID),
            body: .attach(cursor.attachBody)
        )
        updateProgramStatus(response, generation: reference.generation)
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
        if capabilities.contains("status.v1") {
            switch programStatus(for: reference)?.aggregate {
            case .working, .blocked: return .running
            default: return .idle
            }
        }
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
        try validate(reference)
        let subscriptionToken = subscriptions[reference.sessionID]?.token
        subscriptions[reference.sessionID]?.ackFlushTask?.cancel()
        subscriptions[reference.sessionID]?.ackFlushTask = nil
        _ = try await request(
            kind: .close,
            sessionID: DroneSessionID(rawValue: reference.sessionID)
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
        guard !isClosed else { throw DroneProtocolError.disconnected }
        guard let requestID = request.requestID else { throw DroneProtocolError.malformedMessage }
        try Task.checkCancellation()
        let operationID: UUID
        if case .toolAttach(let attach) = request.body {
            operationID = attach.originalRequestID
        } else {
            operationID = requestID
        }
        guard toolRequests[requestID] == nil, toolRequests[operationID] == nil else {
            throw DroneProtocolError.invalidState
        }
        let (stream, continuation) = AsyncThrowingStream<DroneEnvelope, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(128)
        )
        let reply = ToolReply(requestID: requestID, operationID: operationID, continuation: continuation)
        toolRequests[requestID] = reply
        toolRequests[operationID] = reply
        continuation.onTermination = { [weak self, token = reply.token] _ in
            Task { await self?.removeToolReply(requestID, token: token) }
        }
        do {
            try await connection.send(request)
            try Task.checkCancellation()
            return stream
        } catch {
            removeToolReply(requestID, token: reply.token)
            continuation.finish(throwing: Self.toolError(error))
            throw Self.toolError(error)
        }
    }

    private static func toolError(_ error: any Error) -> any Error {
        if error as? DroneTransportError == .disconnected { return DroneProtocolError.disconnected }
        return error
    }

    private func removeToolReply(_ id: UUID, token: UUID) {
        guard let reply = toolRequests[id], reply.token == token else { return }
        toolRequests.removeValue(forKey: reply.requestID)
        toolRequests.removeValue(forKey: reply.operationID)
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
        if let feed = eventFeed, envelope.requestID == feed.id {
            switch envelope.body {
            case .event(let event):
                if case .dropped = feed.continuation.yield(event) { feed.continuation.finish(throwing: DroneProtocolError.disconnected) }
            case .error(let error): feed.continuation.finish(throwing: DroneRemoteTerminalError.remote(code: error.code))
            default: feed.continuation.finish(throwing: DroneProtocolError.malformedMessage)
            }
            return
        }
        if envelope.kind.isTool || envelope.kind == .error,
           let requestID = envelope.requestID, let reply = toolRequests[requestID] {
            if case .dropped = reply.continuation.yield(envelope) {
                removeToolReply(requestID, token: reply.token)
                reply.continuation.finish(throwing: DroneProtocolError.disconnected)
                return
            }
            switch envelope.kind {
            case .toolAccepted, .toolAttached, .toolOutput: break
            default:
                removeToolReply(requestID, token: reply.token)
                reply.continuation.finish()
            }
            return
        }
        if envelope.kind == .terminalStatus {
            if let id = envelope.sessionID?.rawValue, let generation = subscriptions[id]?.generation {
                updateProgramStatus(envelope, generation: generation)
            }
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
        if envelope.kind == .execOutput, case .exec(.output(let output)) = envelope.body {
            if let id = envelope.sessionID?.rawValue { warmExecSubscriptions[id]?.onOutput(output) }
            return
        }
        if envelope.kind == .execExited, case .exec(.exited(let exited)) = envelope.body {
            if let id = envelope.sessionID?.rawValue { warmExecSubscriptions.removeValue(forKey: id)?.onExit(exited) }
            return
        }
        if envelope.kind == .execStarted, let requestID = envelope.requestID, let sessionID = envelope.sessionID,
           let pending = pendingWarmExecStarts.removeValue(forKey: requestID) {
            warmExecSubscriptions[sessionID.rawValue] = pending
        }
        if envelope.kind == .error {
            if let requestID = envelope.requestID { pendingWarmExecStarts.removeValue(forKey: requestID) }
            guard let requestID = envelope.requestID,
                  let continuation = requests.removeValue(forKey: requestID)
            else { return }
            if case .error(let error) = envelope.body {
                continuation.resume(throwing: DroneRemoteTerminalError.remote(code: error.code))
            } else {
                continuation.resume(throwing: DroneTransportError.remoteRejected)
            }
            return
        }
        guard let requestID = envelope.requestID,
              let continuation = requests.removeValue(forKey: requestID)
        else { return }
        continuation.resume(returning: envelope)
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
        _ = try await request(kind: .attach, sessionID: DroneSessionID(rawValue: id), body: .attach(cursor.attachBody))
    }

    /// Returns once the program has taken `data`.
    func finishPipeInput(at offset: UInt64, to id: UUID) async throws {
        guard supportsHalfClose else { throw DroneProtocolError.negotiationFailed }
        let response = try await request(kind: .input, sessionID: DroneSessionID(rawValue: id),
                                         body: .input(DroneInputBody(data: Data(), offset: offset, isFinal: true)))
        guard response.kind == .ack else { throw DroneTransportError.remoteRejected }
    }

    func sendPipeInput(_ data: Data, at offset: UInt64, to id: UUID) async throws {
        unanswered[id, default: []].insert(offset)
        defer {
            unanswered[id]?.remove(offset)
            if unanswered[id]?.isEmpty == true { unanswered[id] = nil }
            wakeSenders()
        }
        // The Drone answers a pipe's pieces in order. Its first one always goes,
        // or later pieces could use up the limit while the Drone waits for it.
        while !flow.allows(data.count), unanswered[id]?.min() != offset, !isClosed { await withCheckedContinuation { flowWaiters.append($0) } }
        let sent = ProcessInfo.processInfo.systemUptime
        let networkAdmission = capabilities.contains("flow.v1")
        let admission = UUID()
        pipeAdmissions.insert(admission)
        flow.send(data.count, now: sent)
        defer {
            if pipeAdmissions.remove(admission) != nil { flow.lost(data.count) }
        }
        _ = try await request(
            kind: .input, sessionID: DroneSessionID(rawValue: id), body: .input(DroneInputBody(data: data, offset: offset)),
            submitted: { client in
                if networkAdmission, client.pipeAdmissions.remove(admission) != nil {
                    client.flow.lost(data.count)
                    client.wakeSenders()
                }
            }
        )
        if pipeAdmissions.remove(admission) != nil {
            flow.answered(data.count, sent: sent, now: ProcessInfo.processInfo.systemUptime)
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

    // MARK: Warm Exec (`exec.v1`)

    func probeWarmCopy(folder: String) async throws -> DroneExecProbeResultBody {
        guard supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        let response = try await request(kind: .execProbe, body: .exec(.probe(DroneExecProbeBody(folder: folder))))
        guard response.kind == .execProbeResult, case .exec(.probeResult(let result)) = response.body else {
            throw DroneTransportError.remoteRejected
        }
        return result
    }

    func startWarmExec(
        _ start: DroneExecStartBody,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void,
        onDisconnect: @escaping @Sendable () -> Void = {}
    ) async throws -> (sessionID: DroneSessionID, started: DroneExecStartedBody) {
        guard supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        let requestID = UUID()
        pendingWarmExecStarts[requestID] = WarmExecSubscription(onOutput: onOutput, onExit: onExit, onDisconnect: onDisconnect)
        do {
            let response = try await request(requestID: requestID, kind: .execStart, body: .exec(.start(start)))
            guard response.kind == .execStarted, let sessionID = response.sessionID,
                  case .exec(.started(let started)) = response.body else {
                pendingWarmExecStarts.removeValue(forKey: requestID)
                throw DroneTransportError.remoteRejected
            }
            return (sessionID, started)
        } catch {
            pendingWarmExecStarts.removeValue(forKey: requestID)
            throw error
        }
    }

    func attachWarmExec(
        _ sessionID: DroneSessionID,
        afterSequence: UInt64,
        inputOffset: UInt64?,
        onOutput: @escaping @Sendable (DroneExecOutputBody) -> Void,
        onExit: @escaping @Sendable (DroneExecExitedBody) -> Void,
        onDisconnect: @escaping @Sendable () -> Void = {}
    ) async throws {
        guard supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        warmExecSubscriptions[sessionID.rawValue] = WarmExecSubscription(onOutput: onOutput, onExit: onExit, onDisconnect: onDisconnect)
        do {
            let response = try await request(
                kind: .execAttach,
                sessionID: sessionID,
                body: .exec(.attach(DroneExecAttachBody(afterSequence: afterSequence, inputOffset: inputOffset)))
            )
            guard response.kind == .ack else {
                warmExecSubscriptions.removeValue(forKey: sessionID.rawValue)
                throw DroneTransportError.remoteRejected
            }
        } catch {
            warmExecSubscriptions.removeValue(forKey: sessionID.rawValue)
            throw error
        }
    }

    func sendWarmExecInput(_ data: Data, at offset: UInt64?, isFinal: Bool?, to sessionID: DroneSessionID) async throws {
        guard supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        let response = try await request(
            kind: .execInput,
            sessionID: sessionID,
            body: .exec(.input(DroneExecInputBody(data: data, offset: offset, isFinal: isFinal)))
        )
        guard response.kind == .ack else { throw DroneTransportError.remoteRejected }
    }

    func resizeWarmExec(_ size: DroneExecResizeBody, to sessionID: DroneSessionID) async throws {
        guard supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        let response = try await request(
            kind: .execResize,
            sessionID: sessionID,
            body: .exec(.resize(size))
        )
        guard response.kind == .ack else { throw DroneTransportError.remoteRejected }
    }

    func cancelWarmExec(_ sessionID: DroneSessionID) async throws {
        guard supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        let response = try await request(kind: .execCancel, sessionID: sessionID, body: .exec(.empty))
        guard response.kind == .ack else { throw DroneTransportError.remoteRejected }
    }

    func closeWarmExec(_ sessionID: DroneSessionID) async throws {
        guard supportsWarmExec else { throw DroneProtocolError.negotiationFailed }
        warmExecSubscriptions.removeValue(forKey: sessionID.rawValue)
        let response = try await request(kind: .execClose, sessionID: sessionID, body: .exec(.empty))
        guard response.kind == .ack else { throw DroneTransportError.remoteRejected }
    }

    func closeRequests() {
        isClosed = true
        programStatuses.withLock { $0.removeAll() }
        eventFeed?.continuation.finish(throwing: DroneProtocolError.disconnected)
        eventFeed = nil
        wakeSenders()
        for subscription in subscriptions.values {
            subscription.ackFlushTask?.cancel()
        }
        subscriptions.removeAll()
        let droppedPending = pendingWarmExecStarts.values
        pendingWarmExecStarts.removeAll()
        let droppedWarm = warmExecSubscriptions.values
        warmExecSubscriptions.removeAll()
        for subscription in droppedPending { subscription.onDisconnect() }
        for subscription in droppedWarm { subscription.onDisconnect() }
        let continuations = requests.values
        requests.removeAll()
        for continuation in continuations {
            continuation.resume(throwing: DroneTransportError.disconnected)
        }
        for (id, reply) in toolRequests where id == reply.requestID {
            reply.continuation.finish(throwing: DroneProtocolError.disconnected)
        }
        toolRequests.removeAll()
    }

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

    private func request(
        requestID: UUID = UUID(),
        kind: DroneMessageKind,
        sessionID: DroneSessionID? = nil,
        body: DroneEnvelope.Body = .empty,
        idempotencyKey: String? = nil,
        timeout: Duration = .seconds(DroneLimits.requestTimeout),
        submitted: (@Sendable (isolated DroneRemoteTerminalClient) -> Void)? = nil
    ) async throws -> DroneEnvelope {
        guard !isClosed else { throw DroneTransportError.disconnected }
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            failRequest(requestID, with: DroneTransportError.timedOut)
        }
        var sender: Task<Void, Never>?
        defer {
            deadline.cancel()
            sender?.cancel()
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                requests[requestID] = continuation
                sender = Task {
                    guard requests[requestID] != nil, !Task.isCancelled else { return }
                    do {
                        try await connection.send(DroneEnvelope(
                            kind: kind,
                            requestID: requestID,
                            sessionID: sessionID,
                            idempotencyKey: idempotencyKey,
                            body: body
                        ))
                        submitted?(self)
                    } catch {
                        failRequest(requestID, with: error)
                    }
                }
            }
        } onCancel: {
            Task { await self.failRequest(requestID, with: CancellationError()) }
        }
    }

    private func failRequest(_ id: UUID, with error: any Error) {
        requests.removeValue(forKey: id)?.resume(throwing: error)
    }
}

extension DroneRemoteTerminalClient {
    func upload(_ url: URL, to reference: DroneTerminalSessionReference,
                progress: @escaping @Sendable (Int, Int) -> Void) async throws -> String {
        try validate(reference)
        guard capabilities.contains(DroneProtocol.transferCapability), url.isFileURL else { throw DroneProtocolError.negotiationFailed }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw DroneProtocolError.unauthorized }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, (0...2 * 1024 * 1024 * 1024).contains(info.st_size) else {
            throw DroneProtocolError.resourceLimit
        }
        let session = DroneSessionID(rawValue: reference.sessionID)
        let opened = try await fileRequest(.transferOpen, .open(name: url.lastPathComponent, bytes: info.st_size), session: session)
        guard case .ack(let id, 0, nil) = opened else { throw DroneProtocolError.malformedMessage }
        do {
            var hash = SHA256()
            var offset: Int64 = 0
            while let data = try file.read(upToCount: 256 * 1024), !data.isEmpty {
                try Task.checkCancellation()
                guard offset + Int64(data.count) <= info.st_size else { throw DroneProtocolError.resourceLimit }
                let reply = try await fileRequest(.transferChunk, .chunk(id: id, offset: offset, data: data), session: session)
                offset += Int64(data.count)
                guard case .ack(id, offset, nil) = reply else { throw DroneProtocolError.malformedMessage }
                hash.update(data: data)
                progress(Int(offset), Int(info.st_size))
            }
            guard offset == info.st_size else { throw DroneProtocolError.malformedMessage }
            try Task.checkCancellation()
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            let reply = try await fileRequest(.transferFinish, .finish(id: id, sha256: digest), session: session)
            guard case .ack(id, _, let path?) = reply, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw DroneProtocolError.malformedMessage
            }
            return path
        } catch {
            let cancel = Task { try? await self.fileRequest(.transferCancel, .cancel(id: id), session: session) }
            _ = await cancel.value
            throw error
        }
    }

    private func fileRequest(_ kind: DroneMessageKind, _ message: DroneFileTransferMessage,
                             session: DroneSessionID) async throws -> DroneFileTransferMessage {
        let reply = try await request(kind: kind, sessionID: session, body: .transfer(message))
        guard reply.sessionID == session, reply.kind == .transferAck, case .transfer(let result) = reply.body else { throw DroneProtocolError.malformedMessage }
        try reply.validateFileTransfer()
        return result
    }
}
