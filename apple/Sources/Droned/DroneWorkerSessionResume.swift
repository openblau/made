import Foundation

// MARK: - Worker-Side 60-Second Post-Noise Stateful Session Resumption (`sessionResume.v1`)

extension DroneWorkerService {
    func sessionResumeState(
        for controllerID: UUID,
        now: ContinuousClock.Instant = .now
    ) -> DroneSessionResumeState {
        sessionResumeAuthority.state(for: controllerID, now: now)
    }

    func applySessionResumeOnConnect(
        connectionID: DroneConnectionID,
        pairingID: UUID
    ) async {
        lostGraceTimers.removeValue(forKey: pairingID)?.cancel()
        gracefulCloseConnections.remove(connectionID)
        guard let outcome = sessionResumeAuthority.consumeHandshakeOutcome(for: connectionID.rawValue) else {
            return
        }

        // If a fast wake/roam reconnect superseded an old half-open socket for the
        // same controller before TCP timed it out, retire the stale socket cleanly
        // without triggering a `.lost` transition against the new generation.
        if let supersededUUID = outcome.supersededConnectionID {
            let supersededID = DroneConnectionID(rawValue: supersededUUID)
            if supersededID != connectionID {
                gracefulCloseConnections.remove(supersededID)
                pairings.removeValue(forKey: supersededID)
                negotiatedCapabilities.removeValue(forKey: supersededID)
                closeFlowControl(for: supersededID)
                outputPumps.cancel(connectionID: supersededID)
                detachAgentSessions(for: supersededID)
                transport.disconnect(supersededID)
            }
        }

        guard outcome.resumed, !outcome.rebindAttachments.isEmpty else { return }
        onAudit?("sessionResume.resumed")

        for attachment in outcome.rebindAttachments {
            guard !stopping,
                  !revokedControllers.contains(pairingID),
                  pairings[connectionID] == pairingID
            else { return }
            await rebindResumedAttachment(
                attachment,
                connectionID: connectionID,
                pairingID: pairingID
            )
        }
    }

    private func rebindResumedAttachment(
        _ attachment: DroneSessionResumeAttachment,
        connectionID: DroneConnectionID,
        pairingID: UUID
    ) async {
        switch attachment.kind {
        case .terminal:
            guard controllerGrants[pairingID]?.contains(.terminal) == true else {
                sessionResumeAuthority.unregisterAttachment(sessionID: attachment.sessionID, controllerID: pairingID)
                return
            }
            outputPumps.cancel(connectionID: connectionID, sessionID: attachment.sessionID)
            do {
                _ = try await terminals.rebindAttachment(
                    attachment.sessionID,
                    pairingID: pairingID,
                    to: connectionID.rawValue
                )
                guard !stopping,
                      !revokedControllers.contains(pairingID),
                      pairings[connectionID] == pairingID
                else { return }
                startOutputPump(
                    connectionID: connectionID,
                    sessionID: attachment.sessionID,
                    pairingID: pairingID
                )
            } catch {
                // Terminal exited, closed, or scrolled past acknowledged cursor:
                // drop stale attachment cleanly so client falls back without deadlock.
                sessionResumeAuthority.unregisterAttachment(sessionID: attachment.sessionID, controllerID: pairingID)
            }

        case .pipe:
            guard controllerGrants[pairingID]?.contains(.terminal) == true else {
                sessionResumeAuthority.unregisterAttachment(sessionID: attachment.sessionID, controllerID: pairingID)
                return
            }
            do {
                try await pipes.rebindAttachment(
                    attachment.sessionID,
                    controllerID: pairingID,
                    connectionID: connectionID.rawValue
                ) { [weak self] envelope in
                    try await self?.sendPipeEnvelope(envelope, on: connectionID)
                }
            } catch {
                sessionResumeAuthority.unregisterAttachment(sessionID: attachment.sessionID, controllerID: pairingID)
            }

        case .agent:
            guard controllerGrants[pairingID]?.contains(.agent) == true,
                  let session = agentSessions[attachment.sessionID],
                  session.controllerID == pairingID
            else {
                sessionResumeAuthority.unregisterAttachment(sessionID: attachment.sessionID, controllerID: pairingID)
                return
            }
            outputPumps.cancel(connectionID: connectionID, sessionID: attachment.sessionID)
            agentSessions[attachment.sessionID]?.attachedConnectionID = connectionID
            startAgentOutputPump(
                connectionID: connectionID,
                sessionID: attachment.sessionID,
                pairingID: pairingID,
                startSequence: attachment.sequence,
                startByteOffset: attachment.byteOffset
            )
        }
    }

    func handleConnectionTeardown(
        connectionID: DroneConnectionID,
        pairingID: UUID,
        hadSessionResumeCapability: Bool
    ) {
        outputPumps.cancel(connectionID: connectionID)
        detachAgentSessions(for: connectionID)

        let wasGraceful = gracefulCloseConnections.remove(connectionID) != nil
        let shouldPurgeImmediately = wasGraceful
            || stopping
            || revokedControllers.contains(pairingID)
            || !hadSessionResumeCapability

        if shouldPurgeImmediately {
            lostGraceTimers.removeValue(forKey: pairingID)?.cancel()
            _ = sessionResumeAuthority.markGracefullyDisconnected(
                connectionID: connectionID.rawValue,
                controllerID: pairingID
            )
            if wasGraceful {
                onAudit?("sessionResume.disconnected")
            }
        } else if let lost = sessionResumeAuthority.markLost(
            connectionID: connectionID.rawValue,
            controllerID: pairingID
        ) {
            onAudit?("sessionResume.lost")
            scheduleLostSessionExpiry(
                controllerID: pairingID,
                generation: lost.generation
            )
        }

        Task {
            await pipes.disconnect(connectionID.rawValue)
            await terminals.disconnect(pairingID: pairingID, connectionID: connectionID.rawValue)
        }
    }

    func scheduleLostSessionExpiry(controllerID: UUID, generation: UInt64) {
        lostGraceTimers.removeValue(forKey: controllerID)?.cancel()
        let graceWindow = sessionResumeAuthority.graceWindow
        lostGraceTimers[controllerID] = Task { [weak self] in
            do {
                try await Task.sleep(for: graceWindow)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.expireLostSession(controllerID: controllerID, expectedGeneration: generation)
        }
    }

    func expireLostSession(controllerID: UUID, expectedGeneration: UInt64) {
        lostGraceTimers.removeValue(forKey: controllerID)
        guard sessionResumeAuthority.expireIfStillLost(
            controllerID: controllerID,
            expectedGeneration: expectedGeneration
        ) != nil else { return }
        onAudit?("sessionResume.expired")
    }

    func purgeResumedAttachments(
        for controllerID: UUID,
        removing removed: DroneControllerPermissions
    ) {
        guard !removed.isEmpty else { return }
        for attachment in sessionResumeAuthority.retainedAttachments(for: controllerID) {
            switch attachment.kind {
            case .terminal, .pipe:
                if removed.contains(.terminal) {
                    sessionResumeAuthority.unregisterAttachment(
                        sessionID: attachment.sessionID,
                        controllerID: controllerID
                    )
                }
            case .agent:
                if removed.contains(.agent) {
                    sessionResumeAuthority.unregisterAttachment(
                        sessionID: attachment.sessionID,
                        controllerID: controllerID
                    )
                }
            }
        }
    }

    func startAgentOutputPump(
        connectionID: DroneConnectionID, sessionID: DroneSessionID, pairingID: UUID,
        startSequence: UInt64, startByteOffset: UInt64
    ) {
        let key = DroneWorkerTerminalPumps.Key(connectionID: connectionID, sessionID: sessionID)
        guard !outputPumps.contains(key) else { return }
        let generation = UUID()
        let task = Task {
            defer {
                outputPumps.finish(key, generation: generation)
                releaseFlowStream(on: connectionID, target: .sessionOutput(sessionID, isPipe: false))
            }
            var sequence = startSequence
            var byteOffset = startByteOffset
            while !Task.isCancelled {
                guard let agentManager = agentSessionManager, let session = agentSessions[sessionID],
                      session.controllerID == pairingID, session.attachedConnectionID == connectionID else { return }
                let grant = DroneAgentGrantContext(controllerID: pairingID, grantedPermissions: controllerGrants[pairingID] ?? [], expiresAt: nil)
                do {
                    let readResult = try await agentManager.refreshAndReadScrollback(
                        jobId: session.jobId, controllerID: pairingID, grant: grant,
                        afterByteOffset: byteOffset, maxBytes: DroneLimits.maxOutputChunkBytes
                    )
                    guard !Task.isCancelled else { return }
                    let chunk = readResult.chunk
                    byteOffset = chunk.nextByteOffset
                    // Deltas are scrubbed once at ingestion inside DroneAgentSessionManager.captureIntoRecord.
                    if !chunk.data.isEmpty || chunk.isFinal {
                        if !chunk.data.isEmpty {
                            try await acquireFlowCredit(
                                on: connectionID,
                                target: .sessionOutput(sessionID, isPipe: false),
                                bytes: chunk.data.count
                            )
                        }
                        try await send(DroneEnvelope(
                            kind: .output, sessionID: sessionID,
                            body: .output(DroneOutputBody(sequence: sequence, offset: chunk.startByteOffset, data: chunk.data, isFinal: chunk.isFinal))
                        ), on: connectionID)
                        sequence += 1
                        sessionResumeAuthority.updateAttachmentCursor(
                            sessionID: sessionID,
                            sequence: sequence,
                            byteOffset: byteOffset,
                            controllerID: pairingID,
                            connectionID: connectionID.rawValue
                        )
                    }
                    if chunk.isFinal {
                        if let artifact = await finalizeAgentSessionIfNeeded(sessionID: sessionID, terminalState: readResult.snapshot.state),
                           agentSessions[sessionID]?.harvestNotified != true {
                            agentSessions[sessionID]?.harvestNotified = true
                            try? await send(DroneEnvelope(kind: .harvestReady, sessionID: sessionID, body: .harvestReady(artifact)), on: connectionID)
                        }
                        if let jobId = agentSessions[sessionID]?.jobId {
                            activeScrubbers.remove(for: jobId)
                            await terminals.refreshOutputTransforms()
                        }
                        return
                    }
                    if chunk.hasMore { continue }
                    try await agentManager.waitForOutput(jobId: session.jobId, controllerID: pairingID, afterByteOffset: byteOffset)
                } catch { return }
            }
        }
        outputPumps.insert(task, key: key, generation: generation)
    }

    @discardableResult
    func finalizeAgentSessionIfNeeded(
        sessionID: DroneSessionID, terminalState: DroneAgentSessionState
    ) async -> DroneHarvestArtifact? {
        guard var session = agentSessions[sessionID] else { return nil }
        if let existingTask = session.finalizationTask { return await existingTask.value }
        if session.finalized { return session.harvestArtifact }
        session.finalized = true
        session.monitorTask?.cancel(); session.monitorTask = nil
        let (harvestMgr, harvestSpec, workingDir, wsId, jobId, controllerID, audit) = (
            harvestManager, session.harvestSpec, session.workingDirectory, session.workspaceId, session.jobId, session.controllerID, onAudit
        )
        let task = Task<DroneHarvestArtifact?, Never> {
            guard let harvestSpec, terminalState == .exited else { return nil }
            do {
                return try await harvestMgr.harvest(
                    workspaceRoot: workingDir, workspaceId: wsId, jobId: jobId,
                    spec: harvestSpec, ownerControllerId: controllerID
                )
            } catch {
                audit?("harvest.failed")
                return nil
            }
        }
        session.finalizationTask = task
        agentSessions[sessionID] = session
        let artifact = await task.value
        agentSessions[sessionID]?.harvestArtifact = artifact
        releaseMachineJobGate(jobId: jobId)
        if agentSessions[sessionID]?.attachedConnectionID == nil {
            activeScrubbers.remove(for: jobId)
            await terminals.refreshOutputTransforms()
        }
        if let artifact, agentSessions[sessionID]?.harvestNotified != true {
            publishHarvestReadyEvent(artifact, controllerID: controllerID)
            let targetConn = agentSessions[sessionID]?.attachedConnectionID
                ?? pairings.first(where: { $0.value == controllerID && !revokedControllers.contains($0.value) })?.key
            if let targetConn {
                agentSessions[sessionID]?.harvestNotified = true
                try? await send(DroneEnvelope(kind: .harvestReady, sessionID: sessionID, body: .harvestReady(artifact)), on: targetConn)
            }
        }
        onAudit?("agent.\(terminalState.rawValue)")
        return artifact
    }

    func detachAgentSessions(for connectionID: DroneConnectionID) {
        for sessionID in Array(agentSessions.keys) where agentSessions[sessionID]?.attachedConnectionID == connectionID {
            agentSessions[sessionID]?.attachedConnectionID = nil
        }
    }
}

final class DroneSyncHeartbeatBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    func bind(_ handler: @escaping @Sendable () -> Void) { lock.withLock { self.handler = handler } }
    func notify() { let fn = lock.withLock { handler }; fn?() }
}

struct DroneMachineStateSyncLockAdapter: DroneWorkspaceLockGate {
    let gate: DroneMachineStateGate
    let onSyncStarted: @Sendable () -> Void
    func acquireSyncLock(for workspaceId: String) async -> DroneWorkspaceLockDecision {
        switch gate.tryBeginSync(workspaceId: workspaceId) {
        case .success: onSyncStarted(); return .acquired
        case .failure(.draining): return .draining
        case .failure(.workspaceLocked(let activeJobId, let retryAfterMs)):
            return .locked(retryAfterMs: retryAfterMs, activeJobId: activeJobId)
        case .failure(.invalidIdentifier):
            return .locked(retryAfterMs: DroneWorkspaceLockRetryPolicy.defaultRetryAfterMs, activeJobId: gate.activeJobId)
        }
    }
    func releaseSyncLock(for workspaceId: String) async { _ = gate.finishSync(workspaceId: workspaceId) }
}

struct DroneTerminalSecretScrubberTransform: DroneTerminalOutputTransforming {
    private let streaming: DroneActiveStreamingScrubber
    init(registry: DroneActiveSecretScrubberRegistry) { streaming = registry.makeStreamingSession() }
    func transform(_ data: Data) -> Data { streaming.scrub(data) }
    func refreshPolicy() -> Data { streaming.refreshPolicy() }
    func transformResyncSnapshot(_ data: Data) -> Data { streaming.scrubResyncSnapshot(data) }
    func finish() -> Data { streaming.finish() }
}

final class DroneAgentJobOwnerRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var owners: [String: UUID] = [:]
    private static let maxEntries = 256

    func register(jobId: String, controllerID: UUID) {
        lock.withLock {
            if owners.count >= Self.maxEntries, owners[jobId] == nil, let first = owners.keys.first { owners.removeValue(forKey: first) }
            owners[jobId] = controllerID
        }
    }
    func remove(jobId: String) { lock.withLock { _ = owners.removeValue(forKey: jobId) } }
    func removeAll() { lock.withLock { owners.removeAll() } }
    func allows(jobId: String, controllerID: UUID) -> Bool { lock.withLock { owners[jobId] == controllerID } }
}
