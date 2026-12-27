import Foundation

/// Thread-safe bridge forwarding synchronous terminal/job lifecycle callbacks into
/// `DroneWorkerService` without capturing `self` before `init` finishes.
final class DroneWorkerLifecycleEventBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var terminalHandler: (@Sendable (DroneTerminalLifecycleEvent) -> Void)?
    private var jobHandler: (@Sendable (DroneJobSnapshot) -> Void)?

    func bind(
        terminal: @escaping @Sendable (DroneTerminalLifecycleEvent) -> Void,
        job: @escaping @Sendable (DroneJobSnapshot) -> Void
    ) {
        lock.withLock {
            terminalHandler = terminal
            jobHandler = job
        }
    }

    func emitTerminal(event: DroneTerminalLifecycleEvent) {
        let fn = lock.withLock { terminalHandler }
        fn?(event)
    }

    func emitJob(snapshot: DroneJobSnapshot) {
        let fn = lock.withLock { jobHandler }
        fn?(snapshot)
    }
}

// MARK: - Event Bus Publication & Controller-Scoped Noise IK Wire Streaming (`events.v1`)

extension DroneWorkerService {
    func publishMachineStatusEvent(topic: String = "machine.status", mutatesState: Bool = true) {
        let snapshot = machineGate.snapshot()
        let listening = listenerReady && !stopping
        let port = listeningPort
        let controllers = connectedControllerIDs().map(\.uuidString)
        let pendingApprovals = approvals.summaries
        let bus = eventBus
        Task { [weak self] in
            let health = await self?.healthSnapshot(allowCachedProbe: true)
            let activity = await self?.activitySummary()
            var payload: [String: DroneControlJSON] = [
                "machine_status": .string(snapshot.status.rawValue),
                "drain_requested": .bool(snapshot.drainRequested),
                "listener_ready": .bool(health?.listenerReady ?? listening),
                "paired": .bool(health?.paired ?? false),
                "storage_healthy": .bool(health?.storageHealthy ?? true),
                "controllers": .array(controllers.map { .string($0) }),
                "controller_count": .int(Int64(controllers.count)),
                "approval_count": .int(Int64(pendingApprovals.count)),
            ]
            if let activeJobId = snapshot.activeJobId {
                payload["active_job_id"] = .string(activeJobId)
            }
            if let port, port > 0 {
                payload["listening_port"] = .int(Int64(port))
            }
            if let activity {
                payload["running_jobs"] = .int(Int64(activity.runningJobs))
                payload["live_terminals"] = .int(Int64(activity.liveTerminals))
                payload["attached_terminals"] = .int(Int64(activity.attachedTerminals))
                payload["recent_output"] = .bool(activity.recentOutput)
            }
            await bus.publish(
                topic: topic,
                targetID: nil,
                controllerID: nil,
                localOnly: false,
                mutatesState: mutatesState,
                payload: payload
            )
        }
    }

    func publishPairingEvent(
        topic: String,
        requestID: UUID,
        verificationCode: String? = nil,
        isKeyChange: Bool? = nil,
        progress: DronePairingProgress? = nil,
        controllerID: UUID? = nil
    ) {
        var payload: [String: DroneControlJSON] = [
            "request_id": .string(requestID.uuidString),
        ]
        if let verificationCode { payload["verification_code"] = .string(verificationCode) }
        if let isKeyChange { payload["is_key_change"] = .bool(isKeyChange) }
        if let progress { payload["progress"] = .string(progress.rawValue) }
        if let controllerID { payload["controller_id"] = .string(controllerID.uuidString) }
        let bus = eventBus
        Task {
            await bus.publish(
                topic: topic,
                targetID: nil,
                controllerID: controllerID,
                localOnly: true,
                mutatesState: true,
                payload: payload
            )
        }
    }

    func publishControllerEvent(
        topic: String,
        controllerID: UUID,
        localOnly: Bool = true,
        extra: [String: DroneControlJSON] = [:]
    ) {
        var payload = extra
        payload["controller_id"] = .string(controllerID.uuidString)
        let bus = eventBus
        Task {
            await bus.publish(
                topic: topic,
                targetID: nil,
                controllerID: controllerID,
                localOnly: localOnly,
                mutatesState: true,
                payload: payload
            )
        }
    }

    func publishTerminalLifecycleEvent(_ event: DroneTerminalLifecycleEvent) {
        let targetID = DroneTargetID(kind: .term, uuid: event.sessionID.rawValue).canonical
        var payload: [String: DroneControlJSON] = [
            "kind": .string("term"),
            "state": .string(event.state.rawValue),
            "workspace": .string(event.workspace),
        ]
        if let label = event.label { payload["label"] = .string(label) }
        if let exitCode = event.exitCode { payload["exit_code"] = .int(Int64(exitCode)) }
        let bus = eventBus
        Task {
            await bus.publish(
                topic: "session.\(event.kind.rawValue)",
                targetID: targetID,
                controllerID: event.pairingID,
                localOnly: false,
                mutatesState: true,
                payload: payload
            )
        }
    }

    func publishJobLifecycleEvent(_ snapshot: DroneJobSnapshot) {
        let targetID = DroneTargetID(kind: .job, uuid: snapshot.id.rawValue).canonical
        let topic: String = switch snapshot.state {
        case .accepted: "job.created"
        case .running: "job.started"
        case .completed: "job.completed"
        case .failed: "job.failed"
        case .cancelled: "job.cancelled"
        }
        var payload: [String: DroneControlJSON] = [
            "kind": .string("job"),
            "state": .string(snapshot.state.rawValue),
            "workspace": .string(snapshot.request.effectiveWorkspaceId),
        ]
        if case .process(let proc) = snapshot.result {
            if let exitCode = proc.exitCode { payload["exit_code"] = .int(Int64(exitCode)) }
            if let signal = proc.signal { payload["signal"] = .int(Int64(signal)) }
        }
        if let failure = snapshot.failure {
            payload["failure_code"] = .string(failure.code.rawValue)
        }
        let bus = eventBus
        Task {
            await bus.publish(
                topic: topic,
                targetID: targetID,
                controllerID: snapshot.controllerID,
                localOnly: false,
                mutatesState: true,
                payload: payload
            )
        }
    }

    func publishHarvestReadyEvent(_ artifact: DroneHarvestArtifact, controllerID: UUID) {
        let payload: [String: DroneControlJSON] = [
            "job_id": .string(artifact.jobId),
            "workspace_id": .string(artifact.workspaceId),
            "byte_count": .int(Int64(clamping: artifact.byteCount)),
            "sha256": .string(artifact.sha256),
            "file_count": .int(Int64(artifact.includedPaths.count)),
        ]
        let bus = eventBus
        Task {
            await bus.publish(
                topic: "harvest.ready",
                targetID: "agent:\(artifact.jobId.lowercased())",
                controllerID: controllerID,
                localOnly: false,
                mutatesState: true,
                payload: payload
            )
        }
    }

    func publishToolLeaseIssuedEvent(_ lease: DroneToolLease) {
        let payload: [String: DroneControlJSON] = [
            "lease_id": .string(lease.id.uuidString),
            "workspace_id": .string(lease.workspaceID.uuidString),
            "expires_at": .double(lease.expiresAt),
        ]
        let bus = eventBus
        Task {
            await bus.publish(
                topic: "tool_lease.issued",
                targetID: nil,
                controllerID: lease.controllerID,
                localOnly: false,
                mutatesState: true,
                payload: payload
            )
        }
    }

    func publishConfigReloadedEvent(trustedCount: Int) {
        let bus = eventBus
        Task {
            await bus.publish(
                topic: "config.reloaded",
                targetID: nil,
                controllerID: nil,
                localOnly: true,
                mutatesState: true,
                payload: ["trusted_controllers": .int(Int64(trustedCount))]
            )
        }
    }

    // MARK: - Noise IK `events.v1` Subscription Handler

    func handleEventSubscribe(
        _ envelope: DroneEnvelope,
        connectionID: DroneConnectionID,
        pairingID: UUID
    ) async throws {
        guard negotiatedCapabilities[connectionID]?.contains(DroneProtocol.eventsV1Capability) == true else {
            throw DroneProtocolError.negotiationFailed
        }
        guard let requestID = envelope.requestID,
              case .eventSubscribe(let request) = envelope.body
        else {
            throw DroneProtocolError.malformedMessage
        }
        // Fail closed on any attempt to invoke local-only admin methods or local-only topics over TCP.
        if request.adminMethod != nil {
            onAudit?("events.wire.localOnlyRejected")
            throw DroneProtocolError.unauthorized
        }
        let topics = request.topics.isEmpty
            ? ["machine.*", "session.*", "job.*", "harvest.ready"]
            : request.topics
        for topic in topics {
            if DroneEventProtocolLimits.isLocalOnlyTopic(topic) || !DroneEventProtocolLimits.allowedWireTopics.contains(topic) {
                onAudit?("events.wire.localOnlyRejected")
                throw DroneProtocolError.unauthorized
            }
        }

        wireEventTasks.removeValue(forKey: connectionID)?.cancel()

        let subscription = try await eventBus.subscribe(
            topics: topics,
            targetID: nil,
            scope: .controller(pairingID),
            includeSnapshot: request.includeSnapshot,
            sinceSeq: request.sinceSeq,
            snapshotBuilder: { [weak self] in
                await self?.wireEventSnapshotJSON(for: pairingID) ?? .object([:])
            }
        )

        try await send(
            DroneEnvelope(kind: .ack, requestID: requestID),
            on: connectionID
        )

        let task = Task { [weak self] in
            for await item in subscription.stream {
                guard !Task.isCancelled, let self else { break }
                switch item {
                case .snapshot(let snapshotSeq, let revision, _):
                    let snap = await self.machineStateSnapshot()
                    let wireStatus = Self.wireMachineStatus(snap.status)
                    let body = DroneWireEventBody(
                        seq: snapshotSeq,
                        revision: revision,
                        snapshotSeq: snapshotSeq,
                        isSnapshot: true,
                        topic: "machine.status",
                        timestamp: Date().timeIntervalSince1970,
                        machineStatus: wireStatus,
                        activeJobId: snap.activeJobId,
                        drainRequested: snap.drainRequested
                    )
                    do {
                        try await self.sendWireEvent(body, on: connectionID)
                    } catch {
                        return
                    }

                case .event(let event, _):
                    guard let wireBody = Self.makeRedactedWireEvent(event, for: pairingID) else {
                        continue
                    }
                    do {
                        try await self.sendWireEvent(wireBody, on: connectionID)
                    } catch {
                        return
                    }

                case .backpressureDisconnect:
                    try? await self.send(
                        DroneEnvelope(
                            kind: .error,
                            body: .error(DroneErrorBody(
                                code: DroneControlErrorCode.backpressureDisconnect,
                                retryable: true
                            ))
                        ),
                        on: connectionID
                    )
                    return
                }
            }
        }
        wireEventTasks[connectionID] = task
    }

    func cancelWireEventStream(for connectionID: DroneConnectionID) {
        wireEventTasks.removeValue(forKey: connectionID)?.cancel()
    }

    private func sendWireEvent(_ body: DroneWireEventBody, on connectionID: DroneConnectionID) async throws {
        guard !stopping, let controller = pairings[connectionID], !revokedControllers.contains(controller) else {
            throw DroneProtocolError.disconnected
        }
        let envelope = DroneEnvelope(kind: .event, body: .event(body))
        try envelope.validate()
        try await transport.sendAsync(envelope, on: connectionID, priority: .rpcEvents)
    }

    private func wireEventSnapshotJSON(for controllerID: UUID) async -> DroneControlJSON {
        let machine = machineGate.snapshot()
        return .object([
            "machine_status": .string(machine.status.rawValue),
            "drain_requested": .bool(machine.drainRequested),
            "controller_id": .string(controllerID.uuidString),
        ])
    }

    static func wireMachineStatus(_ status: DroneControlMachineStatus) -> DroneMachineStatus {
        switch status {
        case .idle: .idle
        case .busy: .busy
        case .syncing: .syncing
        case .draining: .draining
        }
    }

    /// Converts an internal `DroneEvent` into a strictly redacted, controller-scoped
    /// `DroneWireEventBody` — never emitting local-only topics, sibling controllers'
    /// targets, secret names, or daemon internal paths.
    static func makeRedactedWireEvent(_ event: DroneEvent, for controllerID: UUID) -> DroneWireEventBody? {
        guard !event.localOnly, !DroneEventProtocolLimits.isLocalOnlyTopic(event.topic) else {
            return nil
        }
        if let owner = event.controllerID, owner != controllerID {
            return nil
        }
        let machineStatus = event.payload["machine_status"]?.stringValue.flatMap(DroneMachineStatus.init(rawValue:))
        let activeJobId = event.payload["active_job_id"]?.stringValue
        let drainRequested = event.payload["drain_requested"]?.boolValue
        let state = event.payload["state"]?.stringValue
        let exitCode = event.payload["exit_code"]?.intValue.map { Int32(clamping: $0) }
        let signal = event.payload["signal"]?.intValue.map { Int32(clamping: $0) }
        let workspaceID = event.payload["workspace"]?.stringValue ?? event.payload["workspace_id"]?.stringValue
        return DroneWireEventBody(
            seq: event.seq,
            revision: event.revision,
            snapshotSeq: nil,
            isSnapshot: false,
            topic: event.topic,
            timestamp: event.timestamp.timeIntervalSince1970,
            targetID: event.targetID,
            machineStatus: machineStatus,
            activeJobId: activeJobId,
            drainRequested: drainRequested,
            state: state,
            exitCode: exitCode,
            signal: signal,
            workspaceID: workspaceID
        )
    }
}
