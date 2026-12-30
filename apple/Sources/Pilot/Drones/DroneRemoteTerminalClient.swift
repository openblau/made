import CryptoKit
import Foundation
import Synchronization

enum DroneRemoteTerminalError: Error, Equatable {
    case remote(code: String)
}

actor DroneRemoteTerminalClient: DroneParkedTerminalClient, @preconcurrency DroneToolTransport {
    let droneID: UUID
    let authenticatedControllerID: UUID
    let authenticatedDroneID: UUID
    let capabilities: Set<String>
    nonisolated let directoryCache = TerminalRuntimeCache<String>()
    private var isClosed = false
    private let programStatuses = Mutex<[UUID: (generation: UInt64, status: DroneProgramStatusSnapshot, changed: ContinuousClock.Instant)]>([:])

    nonisolated func statusChangedAt(for reference: DroneTerminalSessionReference) -> ContinuousClock.Instant? {
        guard reference.droneID == droneID else { return nil }
        return programStatuses.withLock { values in
            guard let value = values[reference.sessionID], value.generation == reference.generation else { return nil }
            return value.changed
        }
    }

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
            let old = values[id]
            let changed = old?.generation == generation && old?.status.records == status.records ? old?.changed ?? .now : .now
            values[id] = (generation, status, changed)
        }
    }

    private var eventFeed: (
        id: UUID,
        transportGeneration: UInt64,
        continuation: AsyncThrowingStream<DroneWireEvent, Error>.Continuation
    )?

    func events(topics: [String], target: String? = nil) async throws -> AsyncThrowingStream<DroneWireEvent, Error> {
        guard !isClosed, eventFeed == nil, capabilities.contains(DroneProtocol.eventsCapability) else {
            throw DroneProtocolError.negotiationFailed
        }
        let (activeConnection, generation) = try activeTransport()
        let id = UUID()
        let (stream, continuation) = AsyncThrowingStream<DroneWireEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        eventFeed = (id, generation, continuation)
        continuation.onTermination = { [weak self] _ in Task { await self?.endEvents(id) } }
        do {
            let filter = DroneEventSubscriptionBody(topics: topics, target: target, cancel: false)
            try await activeConnection.send(DroneEnvelope(kind: .eventSubscribe, requestID: id, body: .eventSubscribe(filter)))
        } catch {
            eventFeed = nil
            continuation.finish(throwing: error)
            throw error
        }
        return stream
    }

    func observeMachineStatus(ports: @escaping @MainActor @Sendable (UUID, [DroneSessionPort]) -> Void = { _, _ in },
                              _ update: @escaping @MainActor @Sendable (DroneMachineStatus) -> Void) async {
        do {
            let topics = capabilities.contains("ports.v1") ? ["machine.changed", "ports_changed"] : ["machine.changed"]
            let stream = try await events(topics: topics)
            for try await event in stream {
                guard !Task.isCancelled else { return }
                if event.topic == "ports_changed", let target = event.target, let suffix = target.split(separator: ":").last,
                   let session = UUID(uuidString: String(suffix)), let data = event.payload,
                   let list = try? JSONDecoder().decode(DronePortList.self, from: data), (try? list.validate(session: session)) != nil {
                    await ports(session, list.listeners)
                    continue
                }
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
        guard let activeConnection = try? activeTransport().connection else { return }
        let cancel = DroneEventSubscriptionBody(topics: [], target: nil, cancel: true)
        try? await activeConnection.send(DroneEnvelope(kind: .eventSubscribe, requestID: id, body: .eventSubscribe(cancel)))
    }

    private struct TransportSlot: Sendable {
        var connection: any DroneConnection
        var onClientURL: @MainActor @Sendable (UUID, URL) async -> Void
        var generation: UInt64
        var isSuspended: Bool
    }

    private let transportSlot: Mutex<TransportSlot>

    private func activeTransport() throws -> (connection: any DroneConnection, generation: UInt64) {
        try transportSlot.withLock { slot in
            guard !slot.isSuspended else { throw DroneTransportError.disconnected }
            return (slot.connection, slot.generation)
        }
    }

    private final class RequestWaiter {
        let transportGeneration: UInt64
        private var result: Result<DroneEnvelope, any Error>?
        private var continuation: CheckedContinuation<DroneEnvelope, any Error>?

        init(transportGeneration: UInt64) {
            self.transportGeneration = transportGeneration
        }

        var isResolved: Bool { result != nil }
        var hasFailed: Bool {
            if case .failure = result { return true }
            return false
        }

        func resolve(_ value: Result<DroneEnvelope, any Error>) {
            guard result == nil else { return }
            result = value
            if let continuation {
                self.continuation = nil
                continuation.resume(with: value)
            }
        }

        func attach(_ continuation: CheckedContinuation<DroneEnvelope, any Error>) {
            if let result {
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
            }
        }
    }
    private struct PipelinedRequest {
        let requestID: UUID
        let waiter: RequestWaiter
        let deadline: Task<Void, Never>
    }
    private var requests: [UUID: RequestWaiter] = [:]
    private struct ToolReply {
        let token = UUID()
        let requestID: UUID
        let operationID: UUID
        let transportGeneration: UInt64
        let continuation: AsyncThrowingStream<DroneEnvelope, any Error>.Continuation
    }
    private var toolRequests: [UUID: ToolReply] = [:]
    private var snapshotRequests: [UUID: (session: UUID, token: UUID)] = [:]
    private struct Subscription {
        let token = UUID()
        let generation: UInt64
        let handler: @Sendable (DroneOutputBody) -> Bool
        var drainingHandler: (@Sendable (DroneOutputBody, @escaping @Sendable (Bool) -> Void) -> Void)?
        var onResync: (@Sendable (DroneTerminalCursor) -> Void)?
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
    nonisolated let pipeInputWindowBytes: Int
    nonisolated let supportsWarmExec: Bool
    private struct WarmExecSubscription {
        let onOutput: @Sendable (DroneExecOutputBody) -> Void
        let onExit: @Sendable (DroneExecExitedBody) -> Void
        let onDisconnect: @Sendable () -> Void
    }
    private struct PendingWarmExecStart {
        let transportGeneration: UInt64
        let subscription: WarmExecSubscription
    }
    private var pendingWarmExecStarts: [UUID: PendingWarmExecStart] = [:]
    private var warmExecSubscriptions: [UUID: WarmExecSubscription] = [:]
    private var flow = DronePipeFlow()
    private var pipeAdmissions: Set<UUID> = []
    private var flowWaiters: [CheckedContinuation<Void, Never>] = []
    /// Where each pipe's unanswered pieces start.
    private var unanswered: [UUID: Set<UInt64>] = [:]

    init(droneID: UUID, controllerID: UUID, connection: any DroneConnection,
         onClientURL: @escaping @MainActor @Sendable (UUID, URL) async -> Void = { _, _ in }) {
        capabilities = Set(connection.peer.hello.capabilities)
        self.droneID = droneID
        supportsHalfClose = connection.peer.hello.capabilities.contains(DroneProtocol.pipeHalfCloseCapability)
        // A manual address gets a local record ID before the first handshake.
        // Leases use the worker identity from the pinned connection's hello.
        authenticatedDroneID = connection.peer.hello.workerProfile?.identityID ?? droneID
        takesPipeInputAhead = connection.peer.hello.capabilities.contains(DroneProtocol.pipeWindowCapability)
        if takesPipeInputAhead {
            pipeInputWindowBytes = connection.peer.hello.capabilities.contains("flow.v1")
                ? min(DroneLimits.maxPipeWindowBytes, DroneStreamCreditWindow.streamLimit)
                : DroneLimits.maxPipeWindowBytes
        } else {
            pipeInputWindowBytes = 0
        }
        supportsWarmExec = connection.peer.hello.capabilities.contains(DroneProtocol.execV1Capability)
        authenticatedControllerID = controllerID
        transportSlot = Mutex(TransportSlot(
            connection: connection,
            onClientURL: onClientURL,
            generation: 1,
            isSuspended: false
        ))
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
        try await createTerminal(requestID: requestID, grid: DroneResizeBody(columns: 80, rows: 24))
    }

    func createTerminal(requestID: UUID, grid: DroneResizeBody) async throws -> UUID {
        let response = try await request(
            kind: .create,
            body: .create(DroneCreateBody(
                workspaceID: DroneWorkspaceIDs.default,
                environment: [:],
                columns: grid.columns, rows: grid.rows, pixelWidth: grid.pixelWidth, pixelHeight: grid.pixelHeight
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
        var attach = cursor.attachBody
        let requestID = UUID()
        if capabilities.contains(DroneProtocol.terminalAttachSnapshotCapability),
           let subscription = subscriptions[reference.sessionID], subscription.onResync != nil {
            attach.resyncIfGapped = true
            snapshotRequests[requestID] = (reference.sessionID, subscription.token)
        }
        defer { snapshotRequests.removeValue(forKey: requestID) }
        let reply = try await request(kind: .attach, sessionID: DroneSessionID(rawValue: reference.sessionID),
                                      body: .attach(attach), requestID: requestID)
        guard reply.kind == .attached else { throw DroneTransportError.remoteRejected }
        updateProgramStatus(reply, generation: reference.generation)
    }

    func sendInput(_ data: Data, to reference: DroneTerminalSessionReference) async throws {
        try validate(reference)
        let activeConnection = try activeTransport().connection
        try await activeConnection.send(DroneEnvelope(
            kind: .input,
            requestID: UUID(),
            sessionID: DroneSessionID(rawValue: reference.sessionID),
            body: .input(DroneInputBody(data: data))
        ))
    }

    func foregroundActivity(for reference: DroneTerminalSessionReference) async throws -> TerminalProcessActivity {
        try validate(reference)
        if capabilities.contains("status.v1"), let state = programStatus(for: reference)?.aggregate {
            switch state {
            case .working, .blocked: return .running
            default: return .idle
            }
        }
        let response = try await request(
            kind: .activity,
            sessionID: DroneSessionID(rawValue: reference.sessionID), timeout: .seconds(2)
        )
        guard case .activityReport(let activity) = response.body else {
            throw TerminalSessionFailure.remoteSessionMissing
        }
        return activity.isIdle ? .idle : .running
    }

    func openForward(to listener: DroneSessionPort) async throws -> UUID {
        guard capabilities.contains("portForward.v1") else { throw DroneProtocolError.negotiationFailed }
        let reply = try await request(kind: .portForwardOpen, sessionID: .init(rawValue: listener.sessionID), body: .forwardPort(listener))
        guard reply.kind == .portForwardReady, let id = reply.sessionID else { throw DroneProtocolError.malformedMessage }
        return id.rawValue
    }

    func listeningPorts(for reference: DroneTerminalSessionReference) async throws -> [DroneSessionPort] {
        try validate(reference)
        return try await listeningPorts(session: reference.sessionID)
    }

    func listeningPorts(session: UUID) async throws -> [DroneSessionPort] {
        guard capabilities.contains("ports.v1") else { return [] }
        let response = try await request(kind: .ports, sessionID: DroneSessionID(rawValue: session))
        guard response.sessionID?.rawValue == session, case .ports(let list) = response.body else { throw DroneProtocolError.malformedMessage }
        return list.listeners
    }

    var supportsDisplayResize: Bool { capabilities.contains(DroneProtocol.displayV1Capability) }

    func resizeDisplay(_ resizeRequest: DroneDisplayResizeRequest) async throws -> DroneDisplayResizeResult {
        guard supportsDisplayResize else { throw DroneProtocolError.negotiationFailed }
        try resizeRequest.validate()
        let response = try await request(kind: .displayResize, body: .displayResize(resizeRequest))
        guard response.kind == .displayResizeResult, case .displayResizeResult(let result) = response.body else {
            throw DroneProtocolError.malformedMessage
        }
        return result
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

    nonisolated var supportsSoftClose: Bool { capabilities.contains("softClose.v1") }

    func park(_ reference: DroneTerminalSessionReference, seconds: UInt16) async throws {
        guard supportsSoftClose else { throw DroneTransportError.remoteRejected }
        try await finish(reference, body: .close(DroneCloseBody(undoableForSeconds: seconds)))
    }

    func reparkAfterFailedRestore(sessionID: UUID, seconds: UInt16) async throws {
        guard supportsSoftClose, subscriptions[sessionID] == nil else { throw DroneTransportError.remoteRejected }
        let result = try await request(kind: .close, sessionID: DroneSessionID(rawValue: sessionID),
            body: .close(DroneCloseBody(undoableForSeconds: seconds)), timeout: .seconds(2))
        guard result.kind == .closed else { throw DroneTransportError.remoteRejected }
    }

    func undoClose(sessionID: UUID) async throws {
        guard supportsSoftClose else { throw DroneTransportError.remoteRejected }
        let response = try await request(kind: .undoClose, sessionID: DroneSessionID(rawValue: sessionID), timeout: .seconds(2))
        guard response.kind == .undoClosed, response.sessionID?.rawValue == sessionID else { throw DroneTransportError.remoteRejected }
    }

    func close(_ reference: DroneTerminalSessionReference) async throws { try await finish(reference, body: .empty) }

    private func finish(_ reference: DroneTerminalSessionReference, body: DroneEnvelope.Body) async throws {
        try validate(reference)
        let subscriptionToken = subscriptions[reference.sessionID]?.token
        subscriptions[reference.sessionID]?.ackFlushTask?.cancel()
        subscriptions[reference.sessionID]?.ackFlushTask = nil
        let response = try await request(kind: .close, sessionID: DroneSessionID(rawValue: reference.sessionID),
                                         body: body, timeout: .seconds(2))
        guard response.kind == .closed, response.sessionID?.rawValue == reference.sessionID else { throw DroneTransportError.remoteRejected }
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
        try await resize(DroneResizeBody(columns: columns, rows: rows), for: reference)
    }

    func resize(_ grid: DroneResizeBody, for reference: DroneTerminalSessionReference) async throws {
        try validate(reference)
        let id = UUID()
        let previous = resizeOperations[reference.sessionID]?.task
        let task = Task { [self] in
            try? await previous?.value
            try validate(reference)
            let response = try await request(
                kind: .resize,
                sessionID: DroneSessionID(rawValue: reference.sessionID),
                body: .resize(grid)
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
        let activeConnection: any DroneConnection
        let generation: UInt64
        do {
            (activeConnection, generation) = try activeTransport()
        } catch {
            throw Self.toolError(error)
        }
        let (stream, continuation) = AsyncThrowingStream<DroneEnvelope, any Error>.makeStream(
            bufferingPolicy: .bufferingOldest(128)
        )
        let reply = ToolReply(
            requestID: requestID,
            operationID: operationID,
            transportGeneration: generation,
            continuation: continuation
        )
        toolRequests[requestID] = reply
        toolRequests[operationID] = reply
        continuation.onTermination = { [weak self, token = reply.token] _ in
            Task { await self?.removeToolReply(requestID, token: token) }
        }
        do {
            try await activeConnection.send(request)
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

    func setDrainingOutputHandler(_ handler: @escaping @Sendable (DroneOutputBody, @escaping @Sendable (Bool) -> Void) -> Void, onResync: (@Sendable (DroneTerminalCursor) -> Void)? = nil, for reference: DroneTerminalSessionReference) async {
        await setOutputHandler({ _ in false }, for: reference)
        guard subscriptions[reference.sessionID]?.generation == reference.generation else { return }
        subscriptions[reference.sessionID]?.drainingHandler = handler
        subscriptions[reference.sessionID]?.onResync = onResync
    }

    private func recordDelivery(_ cursor: DroneTerminalCursor, bytes: Int, final: Bool, sessionID: DroneSessionID, token: UUID) {
        guard var subscription = subscriptions[sessionID.rawValue], subscription.token == token else { return }
        if let existing = subscription.pendingAckCursor {
            if cursor.sequence >= existing.sequence {
                subscription.pendingAckCursor = cursor
            }
        } else {
            subscription.pendingAckCursor = cursor
        }
        subscription.unackedChunks += 1
        subscription.unackedBytes += bytes
        let shouldFlushNow = final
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

    private func validate(_ reference: DroneTerminalSessionReference) throws {
        guard !isClosed else { throw DroneTransportError.disconnected }
        guard reference.droneID == droneID else { throw TerminalSessionFailure.destinationChanged }
        guard subscriptions[reference.sessionID]?.generation == reference.generation else {
            throw TerminalSessionFailure.staleGeneration
        }
    }

    func handle(_ envelope: DroneEnvelope) {
        if envelope.kind == .clientUrlOpen {
            guard !isClosed, capabilities.contains("portForward.v1"), let session = envelope.sessionID,
                  case .clientURL(let text) = envelope.body, let url = DroneBrowserURL.web(text) else { return }
            let handler = transportSlot.withLock { $0.onClientURL }
            Task { await handler(session.rawValue, url) }
            return
        }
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
        if case .attached(let attached) = envelope.body, let cursor = attached.snapshotCursor {
            guard let id = envelope.requestID, requests[id] != nil, let expected = snapshotRequests[id],
                  let sessionID = envelope.sessionID, expected.session == sessionID.rawValue,
                  let subscription = subscriptions[expected.session], subscription.token == expected.token,
                  let reset = subscription.onResync else {
                if let id = envelope.requestID { failRequest(id, with: TerminalSessionFailure.staleGeneration) }
                return
            }
            reset(cursor)
            if let screen = attached.screen { handle(DroneEnvelope(kind: .output, sessionID: sessionID, body: .output(screen))) }
        }
        if envelope.kind == .terminalStatus {
            if let id = envelope.sessionID?.rawValue, let generation = subscriptions[id]?.generation {
                updateProgramStatus(envelope, generation: generation)
            }
            return
        }
        if envelope.kind == .output, case .output(let output) = envelope.body {
            guard let sessionID = envelope.sessionID, let subscription = subscriptions[sessionID.rawValue] else { return }
            if let drainingHandler = subscription.drainingHandler {
                let token = subscription.token
                let cursor = DroneTerminalCursor(output: output)
                let bytes = output.data.count
                let final = output.isFinal
                drainingHandler(output) { [weak self] accepted in
                    if accepted { Task { await self?.recordDelivery(cursor, bytes: bytes, final: final, sessionID: sessionID, token: token) } }
                }
            } else if subscription.handler(output) {
                recordDelivery(DroneTerminalCursor(output: output), bytes: output.data.count, final: output.isFinal, sessionID: sessionID, token: subscription.token)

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
            warmExecSubscriptions[sessionID.rawValue] = pending.subscription
        }
        if envelope.kind == .error {
            if let requestID = envelope.requestID { pendingWarmExecStarts.removeValue(forKey: requestID) }
            guard let requestID = envelope.requestID,
                  let waiter = requests.removeValue(forKey: requestID)
            else { return }
            if case .error(let error) = envelope.body {
                waiter.resolve(.failure(DroneRemoteTerminalError.remote(code: error.code)))
            } else {
                waiter.resolve(.failure(DroneTransportError.remoteRejected))
            }
            return
        }
        guard let requestID = envelope.requestID,
              let waiter = requests.removeValue(forKey: requestID)
        else { return }
        waiter.resolve(.success(envelope))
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
        let generation = try activeTransport().generation
        pendingWarmExecStarts[requestID] = PendingWarmExecStart(
            transportGeneration: generation,
            subscription: WarmExecSubscription(onOutput: onOutput, onExit: onExit, onDisconnect: onDisconnect)
        )
        do {
            let response = try await request(kind: .execStart, body: .exec(.start(start)), requestID: requestID)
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
        transportSlot.withLock { $0.isSuspended = true }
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
        for entry in droppedPending { entry.subscription.onDisconnect() }
        for subscription in droppedWarm { subscription.onDisconnect() }
        let waiters = requests.values
        requests.removeAll()
        for waiter in waiters {
            waiter.resolve(.failure(DroneTransportError.disconnected))
        }
        for (id, reply) in toolRequests where id == reply.requestID {
            reply.continuation.finish(throwing: DroneProtocolError.disconnected)
        }
        toolRequests.removeAll()
    }

    private func flushPendingAck(for sessionID: UUID, expectedToken: UUID? = nil) async {
        guard !isClosed, !isTransportSuspended, var subscription = subscriptions[sessionID] else { return }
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
        guard !isClosed, subscriptions[sessionID.rawValue]?.token == token,
              let activeConnection = try? activeTransport().connection
        else { return }
        try? await activeConnection.send(DroneEnvelope(
            kind: .acknowledge,
            requestID: UUID(),
            sessionID: sessionID,
            body: .attach(DroneAttachBody(
                afterSequence: cursor.sequence,
                afterOffset: cursor.offset
            ))
        ))
    }

    func resumeRecords(offset: Int) async throws -> DroneResumeRecordsPage {
        guard capabilities.contains("programResume.v1") else { throw DroneProtocolError.negotiationFailed }
        let reply = try await request(kind: .resumeRecords, body: .resumeRecords(offset: offset), timeout: .seconds(2))
        try reply.validateResumeQuery()
        guard case .resumeRecordsResult(let page) = reply.body,
              page.nextOffset.map({ !page.records.isEmpty && $0 == offset + page.records.count }) ?? true else {
            throw DroneProtocolError.malformedMessage
        }
        return page
    }

    private func request(
        kind: DroneMessageKind,
        sessionID: DroneSessionID? = nil,
        body: DroneEnvelope.Body = .empty,
        idempotencyKey: String? = nil,
        timeout: Duration = .seconds(DroneLimits.requestTimeout),
        requestID: UUID = UUID(),
        submitted: (@Sendable (isolated DroneRemoteTerminalClient) -> Void)? = nil
    ) async throws -> DroneEnvelope {
        guard !isClosed else { throw DroneTransportError.disconnected }
        let (activeConnection, generation) = try activeTransport()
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
                let waiter = RequestWaiter(transportGeneration: generation)
                waiter.attach(continuation)
                requests[requestID] = waiter
                sender = Task {
                    guard requests[requestID] != nil, !Task.isCancelled else { return }
                    do {
                        try await activeConnection.send(DroneEnvelope(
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
        requests.removeValue(forKey: id)?.resolve(.failure(error))
    }

    private func submitPipelinedFileRequest(
        _ kind: DroneMessageKind,
        _ message: DroneFileTransferMessage,
        session: DroneSessionID?,
        timeout: Duration = .seconds(DroneLimits.requestTimeout)
    ) async throws -> PipelinedRequest {
        guard !isClosed else { throw DroneTransportError.disconnected }
        try Task.checkCancellation()
        let (activeConnection, generation) = try activeTransport()
        let requestID = UUID()
        let waiter = RequestWaiter(transportGeneration: generation)
        requests[requestID] = waiter
        do {
            try await activeConnection.send(DroneEnvelope(
                kind: kind,
                requestID: requestID,
                sessionID: session,
                body: .transfer(message)
            ))
        } catch {
            requests.removeValue(forKey: requestID)
            waiter.resolve(.failure(error))
            throw error
        }
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            failRequest(requestID, with: DroneTransportError.timedOut)
        }
        return PipelinedRequest(requestID: requestID, waiter: waiter, deadline: deadline)
    }

    private func awaitPipelinedFileRequest(
        _ pending: PipelinedRequest,
        session: DroneSessionID?
    ) async throws -> DroneFileTransferMessage {
        defer { pending.deadline.cancel() }
        let requestID = pending.requestID
        let reply: DroneEnvelope = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending.waiter.attach(continuation)
            }
        } onCancel: {
            Task { await self.failRequest(requestID, with: CancellationError()) }
        }
        guard reply.sessionID == session, reply.kind == .transferAck, case .transfer(let result) = reply.body else {
            throw DroneProtocolError.malformedMessage
        }
        try reply.validateFileTransfer()
        return result
    }

    private func cancelPipelinedRequest(_ pending: PipelinedRequest) {
        pending.deadline.cancel()
        failRequest(pending.requestID, with: CancellationError())
    }
}

extension DroneRemoteTerminalClient {
    nonisolated var transportGeneration: UInt64 {
        transportSlot.withLock { $0.generation }
    }

    nonisolated var isTransportSuspended: Bool {
        transportSlot.withLock { $0.isSuspended }
    }

    /// Atomically swaps the underlying transport connection in place for a `sessionResume.v1`
    /// reconnect while preserving this client instance and all registered terminal, pipe,
    /// warm-exec, and program-status subscriptions so zero early resumed `.output` bytes are dropped.
    @discardableResult
    nonisolated func swapConnection(
        _ newConnection: any DroneConnection,
        onClientURL: (@MainActor @Sendable (UUID, URL) async -> Void)? = nil
    ) -> UInt64 {
        transportSlot.withLock { slot in
            slot.connection = newConnection
            if let onClientURL { slot.onClientURL = onClientURL }
            slot.generation &+= 1
            slot.isSuspended = false
            return slot.generation
        }
    }

    /// Marks the active transport temporarily suspended during a brief `sessionResume.v1`
    /// reconnect without closing the client or tearing down registered output subscriptions.
    @discardableResult
    nonisolated func suspendTransport() -> UInt64 {
        transportSlot.withLock { slot in
            slot.generation &+= 1
            slot.isSuspended = true
            return slot.generation
        }
    }

    /// Fails only stale in-flight request waiters, tool streams, pending warm-exec starts,
    /// and event feeds tied to transport generations older than `generation`, while keeping
    /// all live terminal, pipe, warm-exec, and program-status subscriptions intact.
    func reconcileTransportSwap(generation: UInt64) async {
        guard !isClosed else { return }
        if let feed = eventFeed, feed.transportGeneration < generation {
            eventFeed = nil
            feed.continuation.finish(throwing: DroneProtocolError.disconnected)
        }
        wakeSenders()
        for id in requests.compactMap({ $0.value.transportGeneration < generation ? $0.key : nil }) {
            requests.removeValue(forKey: id)?.resolve(.failure(DroneTransportError.disconnected))
            snapshotRequests.removeValue(forKey: id)
        }
        for id in pendingWarmExecStarts.compactMap({ $0.value.transportGeneration < generation ? $0.key : nil }) {
            pendingWarmExecStarts.removeValue(forKey: id)?.subscription.onDisconnect()
        }
        let staleToolReplies = toolRequests.compactMap { id, reply in
            (id == reply.requestID && reply.transportGeneration < generation) ? reply : nil
        }
        for reply in staleToolReplies {
            removeToolReply(reply.requestID, token: reply.token)
            reply.continuation.finish(throwing: DroneProtocolError.disconnected)
        }
        if !isTransportSuspended {
            for sessionID in subscriptions.compactMap({ $0.value.pendingAckCursor != nil ? $0.key : nil }) {
                await flushPendingAck(for: sessionID)
            }
        }
    }
}

struct DroneRemoteWorkspaceInspection: Equatable, Sendable {
    let exists: Bool
    let isDirectory: Bool
    let bytes: Int64
    let entries: [String]?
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
        progress(0, Int(info.st_size))
        return try await streamUpload(file: file, size: info.st_size, id: id, session: session, progress: progress)
    }

    func inspectWorkspacePath(_ relativePath: String, workspace: String? = nil) async throws -> DroneRemoteWorkspaceInspection {
        guard !isClosed else { throw DroneTransportError.disconnected }
        guard capabilities.contains(DroneProtocol.transferCapability) else { throw DroneProtocolError.negotiationFailed }
        let reply = try await fileRequest(.transferOpen, .inspect(workspace: workspace, relativePath: relativePath), session: nil)
        guard case .inspected(let exists, let isDirectory, let bytes, let entries) = reply else {
            throw DroneProtocolError.malformedMessage
        }
        return DroneRemoteWorkspaceInspection(exists: exists, isDirectory: isDirectory, bytes: bytes, entries: entries)
    }

    func createWorkspaceDirectory(_ relativePath: String, workspace: String? = nil) async throws -> String {
        guard !isClosed else { throw DroneTransportError.disconnected }
        guard capabilities.contains(DroneProtocol.transferCapability) else { throw DroneProtocolError.negotiationFailed }
        let reply = try await fileRequest(
            .transferOpen,
            .openPath(workspace: workspace, relativePath: relativePath, bytes: 0, makeDirectory: true),
            session: nil
        )
        guard case .ack(_, 0, let path?) = reply else { throw DroneProtocolError.malformedMessage }
        return path
    }

    func uploadWorkspaceFile(
        _ url: URL, to relativePath: String, workspace: String? = nil,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> String {
        guard !isClosed else { throw DroneTransportError.disconnected }
        guard capabilities.contains(DroneProtocol.transferCapability), url.isFileURL else { throw DroneProtocolError.negotiationFailed }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw DroneProtocolError.unauthorized }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, (0...2 * 1024 * 1024 * 1024).contains(info.st_size) else {
            throw DroneProtocolError.resourceLimit
        }
        let opened = try await fileRequest(
            .transferOpen,
            .openPath(workspace: workspace, relativePath: relativePath, bytes: info.st_size, makeDirectory: false),
            session: nil
        )
        guard case .ack(let id, 0, nil) = opened else { throw DroneProtocolError.malformedMessage }
        progress(0, Int(info.st_size))
        return try await streamUpload(file: file, size: info.st_size, id: id, session: nil, progress: progress)
    }

    private static let transferPipelineWindow = 8
    private static let transferChunkBytes = 256 * 1024
    private static let maxTransferBytes: Int64 = 2 * 1024 * 1024 * 1024

    func downloadWorkspaceFile(
        _ relativePath: String, to destination: URL, workspace: String? = nil, expectedBytes: Int64,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> (bytes: Int64, sha256: String) {
        guard !isClosed else { throw DroneTransportError.disconnected }
        guard capabilities.contains(DroneProtocol.transferCapability), destination.isFileURL else {
            throw DroneProtocolError.negotiationFailed
        }
        let target = destination.standardizedFileURL
        let folder = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let temporary = folder.appendingPathComponent(".drone-copy-" + UUID().uuidString.lowercased())
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var published = false
        var inFlight: [(offset: Int64, pending: PipelinedRequest)] = []
        inFlight.reserveCapacity(Self.transferPipelineWindow)
        defer {
            for item in inFlight { cancelPipelinedRequest(item.pending) }
            inFlight.removeAll()
            try? handle.close()
            if !published { try? FileManager.default.removeItem(at: temporary) }
        }
        var writtenOffset: Int64 = 0
        var nextRequestOffset: Int64 = 0
        var hash = SHA256()
        let chunkLimit = Self.transferChunkBytes
        let chunkLimit64 = Int64(chunkLimit)
        var windowLimit = Self.transferPipelineWindow
        let clampedExpected = max(0, min(expectedBytes, Self.maxTransferBytes))
        progress(0, Int(min(Int64(Int.max), clampedExpected)))

        func shouldIssueNextRead() -> Bool {
            guard inFlight.count < windowLimit, inFlight.first?.pending.waiter.hasFailed != true else { return false }
            if nextRequestOffset == 0 { return true }
            if clampedExpected > 0 && nextRequestOffset < clampedExpected { return true }
            return inFlight.isEmpty
        }

        while true {
            while shouldIssueNextRead() {
                try Task.checkCancellation()
                guard nextRequestOffset <= Self.maxTransferBytes else { throw DroneProtocolError.resourceLimit }
                let requestOffset = nextRequestOffset
                let pending = try await submitPipelinedFileRequest(
                    .transferOpen,
                    .read(workspace: workspace, relativePath: relativePath, offset: requestOffset, maxBytes: chunkLimit),
                    session: nil
                )
                inFlight.append((offset: requestOffset, pending: pending))
                nextRequestOffset += chunkLimit64
            }
            guard !inFlight.isEmpty else { break }
            let oldest = inFlight.removeFirst()
            let reply = try await awaitPipelinedFileRequest(oldest.pending, session: nil)
            guard case .readData(let repliedOffset, let data, let eof) = reply,
                  repliedOffset == oldest.offset, repliedOffset == writtenOffset else {
                throw DroneProtocolError.malformedMessage
            }
            if !data.isEmpty {
                guard writtenOffset <= Self.maxTransferBytes - Int64(data.count) else {
                    throw DroneProtocolError.resourceLimit
                }
                try handle.write(contentsOf: data)
                hash.update(data: data)
                writtenOffset += Int64(data.count)
                progress(Int(min(Int64(Int.max), writtenOffset)), Int(min(Int64(Int.max), max(expectedBytes, writtenOffset))))
            }
            if eof { break }
            guard !data.isEmpty else { throw DroneProtocolError.malformedMessage }
            if data.count < chunkLimit {
                // Short non-EOF read: discard speculative requests past the actual read boundary
                // and continue sequentially from the exact written offset.
                for item in inFlight { cancelPipelinedRequest(item.pending) }
                inFlight.removeAll()
                nextRequestOffset = writtenOffset
                windowLimit = 1
            } else if inFlight.isEmpty && nextRequestOffset != writtenOffset {
                nextRequestOffset = writtenOffset
            }
        }
        for item in inFlight { cancelPipelinedRequest(item.pending) }
        inFlight.removeAll()
        try handle.synchronize()
        try handle.close()
        try Task.checkCancellation()
        var existing = stat()
        if lstat(target.path, &existing) == 0, (existing.st_mode & S_IFMT) != S_IFREG {
            throw DroneProtocolError.invalidState
        }
        guard Darwin.rename(temporary.path, target.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        published = true
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return (writtenOffset, digest)
    }

    private func streamUpload(
        file: FileHandle, size: Int64, id: UUID, session: DroneSessionID?,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> String {
        var inFlight: [(pending: PipelinedRequest, expectedEnd: Int64)] = []
        inFlight.reserveCapacity(Self.transferPipelineWindow)
        do {
            var hash = SHA256()
            var offset: Int64 = 0
            var eofReached = false
            while !eofReached || !inFlight.isEmpty {
                while !eofReached && inFlight.count < Self.transferPipelineWindow
                        && inFlight.first?.pending.waiter.hasFailed != true {
                    try Task.checkCancellation()
                    guard let data = try file.read(upToCount: Self.transferChunkBytes), !data.isEmpty else {
                        eofReached = true
                        break
                    }
                    guard offset + Int64(data.count) <= size else { throw DroneProtocolError.resourceLimit }
                    let chunkOffset = offset
                    let nextOffset = offset + Int64(data.count)
                    hash.update(data: data)
                    let pending = try await submitPipelinedFileRequest(
                        .transferChunk,
                        .chunk(id: id, offset: chunkOffset, data: data),
                        session: session
                    )
                    offset = nextOffset
                    inFlight.append((pending: pending, expectedEnd: nextOffset))
                }
                guard !inFlight.isEmpty else { break }
                let oldest = inFlight.removeFirst()
                let reply = try await awaitPipelinedFileRequest(oldest.pending, session: session)
                guard case .ack(id, oldest.expectedEnd, nil) = reply else {
                    throw DroneProtocolError.malformedMessage
                }
                progress(Int(oldest.expectedEnd), Int(size))
                while let next = inFlight.first, next.pending.waiter.isResolved {
                    let ready = inFlight.removeFirst()
                    let readyReply = try await awaitPipelinedFileRequest(ready.pending, session: session)
                    guard case .ack(id, ready.expectedEnd, nil) = readyReply else {
                        throw DroneProtocolError.malformedMessage
                    }
                    progress(Int(ready.expectedEnd), Int(size))
                }
            }
            guard offset == size else { throw DroneProtocolError.malformedMessage }
            try Task.checkCancellation()
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            let reply = try await fileRequest(.transferFinish, .finish(id: id, sha256: digest), session: session)
            guard case .ack(id, _, let path?) = reply, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw DroneProtocolError.malformedMessage
            }
            return path
        } catch {
            for item in inFlight { cancelPipelinedRequest(item.pending) }
            inFlight.removeAll()
            let cancel = Task { try? await self.fileRequest(.transferCancel, .cancel(id: id), session: session) }
            _ = await cancel.value
            throw error
        }
    }

    private func fileRequest(_ kind: DroneMessageKind, _ message: DroneFileTransferMessage,
                             session: DroneSessionID?) async throws -> DroneFileTransferMessage {
        let reply = try await request(kind: kind, sessionID: session, body: .transfer(message))
        guard reply.sessionID == session, reply.kind == .transferAck, case .transfer(let result) = reply.body else { throw DroneProtocolError.malformedMessage }
        try reply.validateFileTransfer()
        return result
    }
}
