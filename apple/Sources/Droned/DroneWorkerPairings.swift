import CryptoKit
import Darwin
import Foundation

/// In-memory state for the local approval UI. Both dictionaries use the
/// worker's connection UUID, so a retry cannot inherit an earlier grant.
struct DroneWorkerPairings {
    struct Approval {
        let controllerID: UUID
        let grants: DroneControllerPermissions?
        var progress: DronePairingProgress = .waitingForPilot
    }

    var pending: [UUID: DronePairingRequest] = [:]
    private(set) var approved: [UUID: Approval] = [:]

    var summaries: [DroneApprovalSummary] {
        pending.values.map {
            DroneApprovalSummary(requestID: $0.id, verificationCode: $0.verificationCode, isKeyChange: $0.isKeyChange)
        }.sorted { $0.requestID.uuidString < $1.requestID.uuidString }
    }

    mutating func resolve(id: UUID, accepting: Bool, grants: DroneControllerPermissions?) -> UUID? {
        guard let request = pending.removeValue(forKey: id) else { return nil }
        let controllerID = request.peerID.rawValue
        if accepting {
            approved[id] = Approval(controllerID: controllerID, grants: grants)
        }
        return controllerID
    }

    mutating func finish(id: UUID, progress: DronePairingProgress) {
        approved[id]?.progress = progress
    }

    mutating func remove(id: UUID) {
        pending.removeValue(forKey: id)
        approved.removeValue(forKey: id)
    }

    mutating func revoke(controllerID: UUID) {
        approved = approved.filter { $0.value.controllerID != controllerID }
    }
}

/// Durable, fail-closed storage for owner-approved per-controller grants.
/// A controller granted everything the Drone allowed keeps following the Drone's
/// settings when its owner changes them; a narrower grant stays as given.
/// Short-lived tool leases are intentionally never stored here.
struct DroneControllerGrantStore: Sendable {
    private static let schemaVersion = 1
    private static let maximumBytes = 64 * 1_024
    private static let fileName = "controller-grants.json"
    /// `followers` is absent in files written before 0.0.6.
    private struct Record: Codable {
        let schemaVersion: Int
        let grants: [String: [String]]
        let followers: [String]?
    }
    struct LoadResult: Sendable {
        let grants: [UUID: DroneControllerPermissions]
        var followers: Set<UUID> = []
        let quarantinedCount: Int
        let storageError: Bool

        init(grants: [UUID: DroneControllerPermissions], quarantinedCount: Int, storageError: Bool = false) {
            self.grants = grants
            self.quarantinedCount = quarantinedCount
            self.storageError = storageError
        }
    }

    private enum DecodeOutcome {
        case decoded([UUID: DroneControllerPermissions], followers: Set<UUID>)
        case corrupt
        case pairingStorageError
    }

    let directory: URL
    private var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    private var lockFileURL: URL { directory.appendingPathComponent(".\(Self.fileName).lock") }
    private var quarantineDirectory: URL { directory.appendingPathComponent("quarantine", isDirectory: true) }

    func load(pairingStore: DronePairingStore, ceiling: DroneControllerPermissions) -> LoadResult {
        let directoryPresent: Bool
        do {
            directoryPresent = try DroneFileSystem.verifyPrivateDirectoryIfPresent(directory)
        } catch {
            return LoadResult(grants: [:], quarantinedCount: 1)
        }
        guard directoryPresent else {
            return LoadResult(grants: [:], quarantinedCount: 0)
        }
        let quarantined = existingQuarantineCount()
        do {
            return try DroneFileSystem.withFileLock(at: lockFileURL, exclusive: false) {
                loadUnlocked(pairingStore: pairingStore, ceiling: ceiling, quarantined: quarantined)
            }
        } catch {
            return LoadResult(grants: [:], quarantinedCount: max(quarantined + 1, existingQuarantineCount()))
        }
    }

    private func loadUnlocked(
        pairingStore: DronePairingStore,
        ceiling: DroneControllerPermissions,
        quarantined: Int
    ) -> LoadResult {
        let data: Data
        do {
            guard let read = try DroneFileSystem.readPrivateRegularFile(
                at: fileURL,
                maxBytes: Self.maximumBytes
            ) else {
                return LoadResult(grants: [:], quarantinedCount: quarantined)
            }
            data = read
        } catch {
            quarantineFile()
            return LoadResult(grants: [:], quarantinedCount: max(quarantined + 1, existingQuarantineCount()))
        }
        guard let record = try? JSONDecoder().decode(Record.self, from: data),
              record.schemaVersion == Self.schemaVersion
        else {
            quarantineFile()
            return LoadResult(grants: [:], quarantinedCount: max(quarantined + 1, existingQuarantineCount()))
        }
        switch decodeGrants(record, pairingStore: pairingStore, ceiling: ceiling) {
        case .decoded(let decoded, let followers):
            var result = LoadResult(grants: decoded, quarantinedCount: quarantined)
            result.followers = followers
            return result
        case .corrupt:
            quarantineFile()
            return LoadResult(grants: [:], quarantinedCount: max(quarantined + 1, existingQuarantineCount()))
        case .pairingStorageError:
            // Preserve controller-grants.json intact when pairing storage is temporarily unreadable.
            return LoadResult(grants: [:], quarantinedCount: quarantined, storageError: true)
        }
    }

    func save(_ grants: [UUID: DroneControllerPermissions], followers: Set<UUID>) throws {
        try DroneFileSystem.ensurePrivateDirectory(directory)
        try DroneFileSystem.withFileLock(at: lockFileURL, exclusive: true) {
            var encodedGrants: [String: [String]] = [:]
            encodedGrants.reserveCapacity(grants.count)
            for (controllerID, permissions) in grants where !permissions.isEmpty {
                encodedGrants[controllerID.uuidString] = Self.permissionNames(for: permissions)
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(Record(
                schemaVersion: Self.schemaVersion, grants: encodedGrants, followers: followers.map(\.uuidString).sorted()
            ))
            guard data.count <= Self.maximumBytes else { throw DroneWorkerError.operationFailed }
            try DroneFileSystem.writeAtomically(data, to: fileURL, mode: 0o600)
        }
    }

    private func decodeGrants(
        _ record: Record, pairingStore: DronePairingStore, ceiling: DroneControllerPermissions
    ) -> DecodeOutcome {
        var result: [UUID: DroneControllerPermissions] = [:]
        var followers: Set<UUID> = []
        let followableCeiling = ceiling.subtracting(.agent)
        for (key, names) in record.grants {
            guard let controllerID = UUID(uuidString: key), !names.isEmpty,
                  names.count <= DronePermissionsPolicy.validNames.count, Set(names).count == names.count
            else { return .corrupt }
            var permissions: DroneControllerPermissions = []
            for name in names {
                switch name {
                case "terminal": permissions.insert(.terminal)
                case "jobs": permissions.insert(.jobs)
                case "files": permissions.insert(.files)
                case "git": permissions.insert(.git)
                case "agent": permissions.insert(.agent)
                default: return .corrupt
                }
            }
            let pinned: Bool
            do {
                pinned = try pairingStore.pinnedKey(for: DronePeerID(rawValue: controllerID)) != nil
            } catch {
                return .pairingStorageError
            }
            guard pinned else { continue }
            // `.agent` is strictly explicit opt-in and NEVER auto-escalates via ceilingFollowers.
            // Preserve `.agent` only if the owner already explicitly granted it in `record.grants`.
            if let saved = record.followers {
                if saved.contains(key) {
                    followers.insert(controllerID)
                    let retainedExplicitAgent: DroneControllerPermissions = permissions.contains(.agent) ? .agent : []
                    permissions = followableCeiling.union(retainedExplicitAgent)
                }
            } else if permissions == .jobs {
                permissions = followableCeiling
                if !followableCeiling.isEmpty { followers.insert(controllerID) }
            }
            let clamped = permissions.intersection(ceiling)
            if !clamped.isEmpty { result[controllerID] = clamped }
        }
        return .decoded(result, followers: followers)
    }

    private static func permissionNames(for permissions: DroneControllerPermissions) -> [String] {
        let pairs: [(DroneControllerPermissions, String)] = [
            (.agent, "agent"), (.files, "files"), (.git, "git"), (.jobs, "jobs"), (.terminal, "terminal"),
        ]
        return pairs.compactMap { permissions.contains($0.0) ? $0.1 : nil }
    }

    private func existingQuarantineCount() -> Int {
        ((try? FileManager.default.contentsOfDirectory(
            at: quarantineDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []).count
    }

    private func quarantineFile() {
        let slot = quarantineDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try DroneFileSystem.ensurePrivateDirectory(directory)
            try DroneFileSystem.ensurePrivateDirectory(quarantineDirectory)
            try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: false)
            try DroneFileSystem.setMode(0o700, for: slot)
            try FileManager.default.moveItem(at: fileURL, to: slot.appendingPathComponent(Self.fileName))
        } catch {}
    }
}

/// Actor-owned pump bookkeeping; a connection may attach several independent sessions.
struct DroneWorkerTerminalPumps {
    struct Key: Hashable { let connectionID: DroneConnectionID; let sessionID: DroneSessionID }
    private struct Entry { let generation: UUID; let task: Task<Void, Never> }
    private var entries: [Key: Entry] = [:]

    func contains(_ key: Key) -> Bool { entries[key] != nil }
    mutating func insert(_ task: Task<Void, Never>, key: Key, generation: UUID) {
        entries.removeValue(forKey: key)?.task.cancel(); entries[key] = Entry(generation: generation, task: task)
    }
    mutating func finish(_ key: Key, generation: UUID) {
        guard entries[key]?.generation == generation else { return }; entries.removeValue(forKey: key)
    }
    mutating func cancel(connectionID: DroneConnectionID, sessionID: DroneSessionID) {
        entries.removeValue(forKey: Key(connectionID: connectionID, sessionID: sessionID))?.task.cancel()
    }
    mutating func cancel(connectionID: DroneConnectionID) {
        for key in entries.keys.filter({ $0.connectionID == connectionID }) { entries.removeValue(forKey: key)?.task.cancel() }
    }
    mutating func cancelAll() { for entry in entries.values { entry.task.cancel() }; entries.removeAll() }
}

extension DroneWorkerService {
    static func permissions(from names: [String]) -> DroneControllerPermissions {
        var permissions: DroneControllerPermissions = []
        if names.contains("terminal") { permissions.insert(.terminal) }
        if names.contains("jobs") { permissions.insert(.jobs) }
        if names.contains("files") { permissions.insert(.files) }
        if names.contains("git") { permissions.insert(.git) }
        if names.contains("agent") { permissions.insert(.agent) }
        return permissions
    }

    static func trustedPeerPolicies(
        from records: [DroneTrustedControllerRecord],
        excluding revoked: Set<UUID>
    ) -> [DroneTrustedPeerPolicy] {
        records.compactMap { record in
            guard !revoked.contains(record.controllerID),
                  let keyData = record.publicKeyData,
                  let publicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData)
            else { return nil }
            return DroneTrustedPeerPolicy(
                controllerID: DronePeerID(rawValue: record.controllerID),
                publicKey: publicKey,
                enrollmentKey: record.enrollmentKeyData,
                enrollmentTokenID: record.enrollmentTokenID,
                enrollmentExpiresAt: record.enrollmentExpiresAt.map { Date(timeIntervalSince1970: $0) },
                hostBindingHash: record.hostBindingHashData
            )
        }
    }

    static func applyTrustedControllers(
        _ records: [DroneTrustedControllerRecord],
        revoked: Set<UUID>,
        pairingStore: DronePairingStore,
        ceiling: DroneControllerPermissions,
        controllerGrants: inout [UUID: DroneControllerPermissions],
        followers: inout Set<UUID>,
        grantStore: DroneControllerGrantStore,
        transport: DroneLANTransport
    ) -> (trustedGrants: [UUID: DroneControllerPermissions], storageFailed: Bool) {
        let policies = trustedPeerPolicies(from: records, excluding: revoked)
        transport.updateTrustedControllers(policies)
        var trustedGrants: [UUID: DroneControllerPermissions] = [:]
        var grantsModified = false
        var storageFailed = false
        for record in records where !revoked.contains(record.controllerID) {
            guard let keyData = record.publicKeyData,
                  let publicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: keyData)
            else { continue }
            let peerID = DronePeerID(rawValue: record.controllerID)
            do {
                if let existingPin = try pairingStore.pinnedKey(for: peerID) {
                    guard existingPin.rawRepresentation == keyData else {
                        storageFailed = true
                        continue
                    }
                } else {
                    try pairingStore.approve(publicKey, for: peerID, replacing: nil)
                }
            } catch {
                storageFailed = true
                continue
            }
            let followableCeiling = ceiling.subtracting(.agent)
            let clamped = trustedPermissionSet(from: record.permissions).intersection(ceiling)
            trustedGrants[record.controllerID] = clamped
            if !followableCeiling.isEmpty, clamped.subtracting(.agent) == followableCeiling,
               followers.insert(record.controllerID).inserted {
                grantsModified = true
            }
            if !clamped.isEmpty {
                let merged = (controllerGrants[record.controllerID] ?? []).union(clamped).intersection(ceiling)
                if controllerGrants[record.controllerID] != merged {
                    controllerGrants[record.controllerID] = merged
                    grantsModified = true
                }
            }
        }
        if grantsModified {
            do {
                try grantStore.save(controllerGrants, followers: followers)
            } catch {
                storageFailed = true
            }
        }
        return (trustedGrants, storageFailed)
    }

    private static func trustedPermissionSet(from names: [String]) -> DroneControllerPermissions {
        var result: DroneControllerPermissions = []
        for name in names {
            switch name {
            case "terminal": result.insert(.terminal)
            case "jobs": result.insert(.jobs)
            case "files": result.insert(.files)
            case "git": result.insert(.git)
            case "agent": result.insert(.agent)
            default: break
            }
        }
        return result
    }
}

// MARK: - Lease Broker (`leases.v1`), Offline Pinning & Synchronous Revocation

extension DroneWorkerService {
    func broadcastMachineHeartbeat() {
        guard !stopping else { return }
        Task { await eventBus.publish("machine.changed", payload: .object([:])) }
        guard !pairings.isEmpty else { return }
        let snapshot = machineGate.heartbeatSnapshot()
        let owners = Set(pairings.values)
        let status = snapshot.status.rawValue
        Task { [eventBus] in
            for owner in owners {
                await eventBus.publish("machine.changed", owner: owner, payload: .object(["status": .string(status)]))
            }
        }
        let envelope = currentMachineHeartbeatEnvelope()
        for (connectionID, controllerID) in pairings where !revokedControllers.contains(controllerID) {
            transport.send(envelope, on: connectionID)
        }
    }

    func cancelRevokedOperations(_ operations: [DroneEnvelope]) async {
        for operation in operations {
            guard let lease = operation.lease, let id = operation.requestID else { continue }
            do { try await tools.cancelOwnedOperation(lease: lease, operationRequestID: id) } catch {
                onAudit?("revocation.cancelIncomplete")
            }
            releaseMachineJobGate(jobId: id.uuidString)
        }
    }

    func acquireMachineJobGate(jobId: String, workspaceId: String) throws {
        switch machineGate.tryBeginJob(jobId: jobId, workspaceId: workspaceId) {
        case .success: broadcastMachineHeartbeat()
        case .failure(let error): throw error
        }
    }

    func beginWorkspaceAccess(_ id: UUID, _ workspace: String) throws {
        _ = try machineGate.tryBeginWorkspaceAccess(id: id, workspaceId: workspace).get()
        broadcastMachineHeartbeat()
    }

    func releaseMachineJobGate(jobId: String) {
        if machineGate.finishJob(jobId: jobId) { broadcastMachineHeartbeat() }
    }

    func activitySummary() async -> DroneActivitySummary {
        let counts = await terminals.activityCounts()
        let activeAgents = agentSessions.values.count { !$0.finalized }
        return DroneActivitySummary(
            runningJobs: jobs.runningJobCount + activeAgents, liveTerminals: counts.live,
            attachedTerminals: counts.attached, recentOutput: counts.recentOutput
        )
    }

    func reapParkedTerminals(_ controller: UUID) async {
        do { try await terminals.reapParkedSessions(pairing: controller) } catch {
            storageHealthy = false
            onAudit?("terminal.close.persistence_failed")
        }
    }

    func closeOrRestoreTerminal(_ envelope: DroneEnvelope, pairing: UUID, connection: DroneConnectionID) async throws {
        guard let id = envelope.sessionID else { throw DroneProtocolError.malformedMessage }
        let negotiated = negotiatedCapabilities[connection]?.contains("softClose.v1") == true
        if envelope.kind == .undoClose {
            guard negotiated else { throw DroneProtocolError.negotiationFailed }
            try await terminals.undoClose(id, pairing: pairing)
            try await send(DroneEnvelope(kind: .undoClosed, requestID: envelope.requestID, sessionID: id), on: connection)
            return
        }
        if case .close(let body) = envelope.body, body.grace > 0 {
            guard negotiated else { throw DroneProtocolError.negotiationFailed }
            try await terminals.park(id, pairing: pairing, connection: connection.rawValue, seconds: body.grace)
        } else {
            try await terminals.close(id, pairingID: pairing, connectionID: connection.rawValue)
        }
        outputPumps.cancel(connectionID: connection, sessionID: id)
        try await send(DroneEnvelope(kind: .closed, requestID: envelope.requestID, sessionID: id), on: connection)
    }

    func sendResumeRecords(_ envelope: DroneEnvelope, pairing: UUID, connection: DroneConnectionID) async throws {
        guard negotiatedCapabilities[connection]?.contains("programResume.v1") == true, let resumeStore,
              case .resumeRecords(let offset) = envelope.body else { throw DroneProtocolError.negotiationFailed }
        try require(.terminal, controllerID: pairing)
        let page = await resumeStore.page(pairing: pairing, offset: offset)
        try await send(DroneEnvelope(kind: .resumeRecordsResult, requestID: envelope.requestID, body: .resumeRecordsResult(page)), on: connection)
    }

    func send(_ envelope: DroneEnvelope, on connectionID: DroneConnectionID) async throws {
        guard !stopping, let controller = pairings[connectionID], !revokedControllers.contains(controller) else {
            throw DroneProtocolError.disconnected
        }
        if !envelope.kind.isTool && !envelope.kind.isLeaseBroker
            && envelope.kind != .event && envelope.kind != .error && envelope.kind != .heartbeat && envelope.kind != .benchmarkAck {
            let isAgent = envelope.sessionID.map { agentSessions[$0] != nil } ?? false
            let required: DroneControllerPermissions = (isAgent || envelope.kind == .harvestReady) ? .agent : .terminal
            guard controllerGrants[controller]?.contains(required) == true else { throw DroneProtocolError.disconnected }
        }
        var outgoing = envelope
        if case .toolCompletion(var completion) = envelope.body, let hint = completion.resumeHint,
           negotiatedCapabilities[connectionID]?.contains("programResume.v1") != true ||
           controllerGrants[controller]?.contains(.agent) != true || hint.session != envelope.lease?.jobID.rawValue {
            completion.resumeHint = nil
            outgoing = DroneEnvelope(version: envelope.version, kind: envelope.kind, requestID: envelope.requestID,
                sessionID: envelope.sessionID, lease: envelope.lease, idempotencyKey: envelope.idempotencyKey, body: .toolCompletion(completion))
        }
        try outgoing.validate()
        try await transport.sendWhenWritable(outgoing, on: connectionID)
        let topic: String
        switch envelope.kind {
        case .created, .attached, .detached, .closed, .reconnected: topic = "session.changed"
        case .toolAccepted, .toolCompletion, .toolCancelled: topic = "job.changed"
        case .toolLeaseGranted: topic = "tool_lease.issued"
        case .harvestReady: topic = "harvest.ready"
        default: return
        }
        let target = envelope.sessionID?.rawValue.uuidString ?? envelope.requestID?.uuidString
        await eventBus.publish(topic, target: target, owner: controller, payload: .object(["kind": .string(envelope.kind.rawValue)]))

    }

    static func toolPermission(for envelope: DroneEnvelope) -> DroneControllerPermissions? {
        switch envelope.kind {
        case .toolRun:
            if case .toolRun(let request) = envelope.body, request.envReferences?.isEmpty == false { return [.jobs, .agent] }
            return .jobs
        case .toolDiff, .toolSync: return .git
        case .toolRead, .toolEdit: return .files
        default: return nil
        }
    }

    func isPinnedController(_ controllerID: UUID) -> Bool {
        if pairings.values.contains(controllerID) { return true }
        do {
            return try pairingStore.pinnedKey(for: DronePeerID(rawValue: controllerID)) != nil
        } catch {
            storageHealthy = false
            onAudit?("grants.pairingStorageUnavailable")
            return false
        }
    }

    func revokeLocalPermissionsSynchronously(
        controllerID: UUID,
        removed: DroneControllerPermissions
    ) -> [DroneEnvelope] {
        guard !removed.isEmpty else { return [] }
        let now = Date().timeIntervalSince1970
        _ = toolLeases.stripPermissions(removed, for: controllerID, now: now)
        let affected = toolOperations.values.filter { envelope in
            guard envelope.lease?.controllerID == controllerID,
                  let required = Self.toolPermission(for: envelope)
            else { return false }
            return !required.isDisjoint(with: removed)
        }
        purgeToolOperationState(affected)
        if removed.contains(.terminal) {
            for connection in pairings.filter({ $0.value == controllerID }).map(\.key) {
                outputPumps.cancel(connectionID: connection)
            }
        }
        if removed.contains(.agent) {
            clearLocalAgentSessionsSynchronously(for: controllerID)
        }
        return affected
    }

    func clearLocalAgentSessionsSynchronously(for controllerID: UUID) {
        for session in agentSessions.values.filter({ $0.controllerID == controllerID }) {
            if let attached = session.attachedConnectionID {
                outputPumps.cancel(connectionID: attached, sessionID: session.sessionID)
            }
            agentSessions[session.sessionID]?.monitorTask?.cancel()
            agentSessions[session.sessionID]?.monitorTask = nil
            agentSessions[session.sessionID]?.finalizationTask?.cancel()
            agentSessions[session.sessionID]?.finalizationTask = nil
            agentSessions[session.sessionID]?.attachedConnectionID = nil
            releaseMachineJobGate(jobId: session.jobId)
            activeScrubbers.remove(for: session.jobId)
            agentJobOwners.remove(jobId: session.jobId)
            agentSessions.removeValue(forKey: session.sessionID)
        }
        agentCreates = agentCreates.filter { $0.key.controllerID != controllerID }
    }

    func purgeToolOperationState(_ operations: [DroneEnvelope]) {
        for operation in operations {
            guard let id = operation.requestID else { continue }
            toolOperations.removeValue(forKey: id)
        }
        toolHistoryOrder.removeAll { toolOperations[$0] == nil }
    }

    func connectedControllerIDs() -> [UUID] { Array(Set(pairings.values)).sorted { $0.uuidString < $1.uuidString } }
    func pairingProgress() -> [UUID: DronePairingProgress] { approvals.approved.mapValues(\.progress) }
    func machineStateSnapshot() -> DroneMachineStateSnapshot { machineGate.snapshot() }

    func applyDevicePolicy(port: UInt16, instance: String, metadata: DroneBonjourMetadata) {
        let policy = DevicePolicy.load(.drone)
        if lastPolicyDigest != policy.digest {
            let previous = effectiveDevicePolicy
            effectiveDevicePolicy = policy
            let removed = Self.managedPermissions(previous).subtracting(Self.managedPermissions(policy))
            for controller in controllerGrants.keys {
                let affected = revokeLocalPermissionsSynchronously(controllerID: controller, removed: removed)
                if !removed.isEmpty || previous.allows("allow_pipes") && !policy.allows("allow_pipes") {
                    Task {
                        await applyManagedRevocation(controller: controller, removed: removed, operations: affected, closePipes: !policy.allows("allow_pipes"))
                    }
                }
            }
            lastPolicyDigest = policy.digest
            transport.updatePolicyMetadata(managedBy: policy.managedBy, digest: policy.digest)
            onAudit?("policy." + policy.digest)
        }
        let listen = policy.allows("allow_remote_access") && policy.allows("allow_lan_listener")
            && !policy.requirements.contains("require_post_quantum")
        let advertise = policy.allows("allow_bonjour")
        if appliedListenerPolicy != [listen, advertise] {
            appliedListenerPolicy = [listen, advertise]
            if listen {
                transport.startListening(port: port, bonjourInstanceID: advertise ? instance : nil, bonjourMetadata: metadata)
            } else {
                transport.stop()
                listenerReady = false
                listeningPort = nil
            }
        }
        for (id, controller) in pairings {
            if !permittedController(controller, policy: policy) || !permittedPath(id, policy: policy) { transport.disconnect(id) }
        }
    }

    func permittedController(_ id: UUID, policy: DevicePolicy) -> Bool {
        guard policy.allows("allow_remote_access"), !policy.requirements.contains("require_post_quantum") else { return false }
        guard policy.allowlists["allowed_controller_keys"] != nil else { return true }
        guard let key = try? pairingStore.pinnedKey(for: DronePeerID(rawValue: id)) else { return false }
        return policy.allows(key.rawRepresentation.base64EncodedString(), in: "allowed_controller_keys")
    }

    private func permittedPath(_ connection: DroneConnectionID, policy: DevicePolicy) -> Bool {
        !policy.requirements.contains("require_tailnet_only") || transport.routeSnapshot(for: connection)?.tailscalePathHint?.matchedPeerIP == true
    }

    func enforceControlPolicy(_ envelope: DroneEnvelope, controller: UUID, connection: DroneConnectionID) throws {
        switch envelope.kind {
        case .input, .output, .acknowledge, .ack, .resize, .benchmarkProbe: return
        default: break
        }
        let policy = DevicePolicy.load(.drone)
        guard permittedController(controller, policy: policy), permittedPath(connection, policy: policy) else { throw DroneProtocolError.unauthorized }
        let permissions = Self.managedPermissions(policy)
        if let required = Self.toolPermission(for: envelope), !required.isSubset(of: permissions) { throw DroneProtocolError.unauthorized }
        if let workspace = envelope.lease?.workspaceID, policy.allowlists["allowed_workspace_roots"] != nil {
            let root = try workspaces.root(for: workspace)
            guard policy.allows(root.resolvingSymlinksInPath().path, in: "allowed_workspace_roots") else { throw DroneProtocolError.unauthorized }
        }
        switch envelope.body {
        case .create(let create):
            guard policy.allows("allow_remote_access"), create.pipe == nil || policy.allows("allow_pipes"),
                  create.envReferences?.isEmpty != false || policy.allows("allow_secrets_injection"),
                  create.harness.map({ policy.allows("allow_agent_capability") && policy.allows($0, in: "allowed_harnesses") }) ?? true else {
                throw DroneProtocolError.unauthorized
            }
            if policy.allowlists["allowed_workspace_roots"] != nil {
                let root = try workspaces.root(for: create.workspaceID, workspaceKey: create.workspaceKey)
                guard policy.allows(root.resolvingSymlinksInPath().path, in: "allowed_workspace_roots") else { throw DroneProtocolError.unauthorized }
            }
        case .toolRun(let run) where run.envReferences?.isEmpty == false:
            guard policy.allows("allow_secrets_injection") else { throw DroneProtocolError.unauthorized }
        default: break
        }
    }

    static func managedPermissions(_ policy: DevicePolicy) -> DroneControllerPermissions {
        let permissions: [(String, DroneControllerPermissions)] = [("terminal", .terminal), ("jobs", .jobs), ("git", .git), ("files", .files), ("agent", .agent)]
        return permissions.reduce(into: []) { result, item in
            if policy.allows(item.0, in: "allowed_permissions") && (item.1 != .agent || policy.allows("allow_agent_capability")) { result.insert(item.1) }
        }
    }

    func handleRequestToolLease(
        _ envelope: DroneEnvelope,
        connectionID: DroneConnectionID,
        pairingID: UUID
    ) async throws {
        guard negotiatedCapabilities[connectionID]?.contains(DroneProtocol.leasesCapability) == true else {
            throw DroneProtocolError.negotiationFailed
        }
        guard let requestID = envelope.requestID,
              envelope.lease == nil,
              case .requestToolLease(let request) = envelope.body
        else { throw DroneProtocolError.malformedMessage }
        guard !stopping,
              !revokedControllers.contains(pairingID),
              isPinnedController(pairingID),
              workspaces.contains(workspaceID: request.workspaceID)
        else {
            onAudit?("toolLease.broker.denied")
            throw DroneProtocolError.unauthorized
        }
        let policy = DevicePolicy.load(.drone)
        guard policy.allows("allow_remote_access") else { throw DroneProtocolError.unauthorized }
        let effectiveToolGrants = (controllerGrants[pairingID] ?? [])
            .intersection(permissionCeiling)
            .intersection(DroneControllerPermissions.toolPermissions).intersection(Self.managedPermissions(policy))
        let granted: DroneControllerPermissions
        if request.permissions == ["all"] {
            // `.all` strictly excludes `.agent`; owner opt-in is required explicitly.
            granted = effectiveToolGrants.subtracting(.agent)
        } else {
            guard let requested = DroneControllerPermissions.toolPermissions(from: request.permissions),
                  !requested.isEmpty,
                  requested.isSubset(of: effectiveToolGrants)
            else {
                onAudit?("toolLease.broker.denied")
                throw DroneProtocolError.unauthorized
            }
            granted = requested
        }
        guard !granted.isEmpty else {
            onAudit?("toolLease.broker.denied")
            throw DroneProtocolError.unauthorized
        }
        let requestedLifetime = request.lifetimeSeconds ?? 300
        let lifetime = min(requestedLifetime, policy.maxToolLeaseSeconds.map(Double.init) ?? requestedLifetime)
        let maxLifetime = granted.contains(.agent)
            ? DroneToolLeaseRegistry.maximumAgentLifetime
            : DroneToolLeaseRegistry.maximumLifetime
        guard lifetime.isFinite, lifetime > 0, lifetime <= maxLifetime else {
            onAudit?("toolLease.broker.denied")
            throw DroneProtocolError.unauthorized
        }
        let now = Date().timeIntervalSince1970
        let lease: DroneToolLease
        do {
            lease = try toolLeases.issue(
                controllerID: pairingID,
                workspaceID: request.workspaceID,
                permissions: granted,
                lifetime: lifetime,
                now: now,
                replacing: request.replaceLeaseID
            )
        } catch DroneProtocolError.unauthorized {
            onAudit?("toolLease.broker.denied")
            throw DroneProtocolError.unauthorized
        }
        let grantedNames = granted.canonicalToolNames
        let auditSlug = grantedNames.joined(separator: "_")
        onAudit?("toolLease.broker.issued.ttl_\(Int(lifetime)).perms_\(auditSlug)")
        let responseBody = DroneToolLeaseGrantedBody(
            lease: lease,
            permissions: grantedNames,
            ttlSeconds: lifetime
        )
        try await send(
            DroneEnvelope(
                kind: .toolLeaseGranted,
                requestID: requestID,
                body: .toolLeaseGranted(responseBody)
            ),
            on: connectionID
        )
    }

    func handleRevokeLease(
        _ envelope: DroneEnvelope,
        connectionID: DroneConnectionID,
        pairingID: UUID
    ) async throws {
        guard negotiatedCapabilities[connectionID]?.contains(DroneProtocol.leasesCapability) == true else {
            throw DroneProtocolError.negotiationFailed
        }
        guard let requestID = envelope.requestID,
              envelope.lease == nil,
              case .revokeLease(let request) = envelope.body
        else { throw DroneProtocolError.malformedMessage }
        let revokedLeaseIDs: Set<UUID>
        if let leaseID = request.leaseID {
            if let owner = toolLeases.owner(of: leaseID), owner != pairingID {
                onAudit?("toolLease.broker.denied")
                throw DroneProtocolError.unauthorized
            }
            revokedLeaseIDs = toolLeases.revoke(leaseID: leaseID, controllerID: pairingID) ? [leaseID] : []
        } else if let workspaceID = request.workspaceID {
            revokedLeaseIDs = toolLeases.revoke(controllerID: pairingID, workspaceID: workspaceID)
        } else {
            revokedLeaseIDs = Set(toolLeases.grants.values.compactMap {
                $0.lease.controllerID == pairingID ? $0.lease.id : nil
            })
            toolLeases.revoke(controllerID: pairingID)
        }
        let affected = toolOperations.values.filter { op in
            guard let lease = op.lease, lease.controllerID == pairingID else { return false }
            return revokedLeaseIDs.contains(lease.id)
        }
        purgeToolOperationState(affected)
        onAudit?("toolLease.broker.revoked")
        if !affected.isEmpty {
            await cancelRevokedOperations(affected)
        }
        try await send(DroneEnvelope(kind: .leaseRevoked, requestID: requestID), on: connectionID)
    }
}

// MARK: - Saved benchmark

extension DroneWorkerService {
    static func loadBenchmarkSummary(from url: URL) -> DroneControlBenchmarkSummary? {
        guard let data = try? DroneFileSystem.readPrivateRegularFile(at: url, maxBytes: 16 * 1_024),
              !data.isEmpty,
              let summary = try? JSONDecoder().decode(DroneControlBenchmarkSummary.self, from: data)
        else { return nil }
        return summary
    }

    static func saveBenchmarkSummary(_ summary: DroneControlBenchmarkSummary, to url: URL) {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(summary), data.count <= 16 * 1_024 else { return }
        try? DroneFileSystem.ensurePrivateDirectory(url.deletingLastPathComponent())
        try? DroneFileSystem.writeAtomically(data, to: url, mode: 0o600)
    }
}

extension DroneWorkerService {
    static func makeErrorBody(_ error: any Error) -> DroneErrorBody {
        if let syncError = error as? DroneWorkspaceSyncError { return syncError.errorBody }
        if let gateError = error as? DroneMachineGateError {
            return DroneErrorBody(code: gateError.wireErrorCode, retryable: gateError.isRetryable, retryAfterMs: gateError.retryAfterMs)
        }
        if let agentError = error as? DroneAgentHarnessError {
            return DroneErrorBody(code: agentError.wireErrorCode, retryable: agentError.isRetryable)
        }
        if error is DroneSpawnEnvironmentError || error is DroneKeychainSecretError {
            return DroneErrorBody(code: DroneWireErrorCode.secretResolutionFailed, retryable: false)
        }
        if let jobError = error as? DroneJobError { return jobError.wireErrorBody }
        if let harvestError = error as? DroneHarvestError { return harvestErrorBody(harvestError) }
        if let benchError = error as? DroneThroughputBenchmarkError {
            return DroneErrorBody(code: benchError == .tooManyActiveProbes ? DroneWireErrorCode.resourceLimit : "malformedMessage", retryable: false)
        }
        if let code = error as? DroneProtocolError { return DroneErrorBody(code: String(describing: code), retryable: false) }
        if let code = error as? DroneTerminalError { return DroneErrorBody(code: String(describing: code), retryable: false) }
        return DroneErrorBody(code: "remoteRejected", retryable: false)
    }

    static func harvestErrorBody(_ error: DroneHarvestError) -> DroneErrorBody {
        switch error {
        case .symlinkEscape: DroneErrorBody(code: "unauthorized", retryable: false)
        case .tooManyPatterns, .tooManyMatchedFiles, .archiveTooLarge, .scanLimitExceeded:
            DroneErrorBody(code: DroneWireErrorCode.resourceLimit, retryable: false)
        case .invalidWorkspaceId, .invalidJobId, .invalidArchivePath, .archiveNotFound:
            DroneErrorBody(code: "invalidIdentifier", retryable: false)
        default: DroneErrorBody(code: "invalidState", retryable: false)
        }
    }

    func toolProtocolVersion(for id: DroneConnectionID) -> DroneToolProtocolVersion {
        negotiatedCapabilities[id]?.contains(DroneProtocol.toolsV2Capability) == true ? .v2 : .v1
    }

    func handleToolAttach(_ attach: DroneToolAttachBody, context: DroneToolRequestContext, connectionID: DroneConnectionID) async throws {
        let lease = context.lease
        guard (replayTasks[connectionID]?.count ?? 0) < DroneLimits.maxConcurrentJobs else {
            throw DroneProtocolError.resourceLimit
        }
        guard replayTasks[connectionID]?[context.requestID] == nil else { throw DroneProtocolError.invalidIdentifier }
        let protoVersion = toolProtocolVersion(for: connectionID)
        let replay = try await tools.attach(attach, context: context, protocolVersion: protoVersion)
        let storedScopeLease = DroneToolLease(
            id: lease.id, controllerID: replay.storedControllerID, droneID: replay.storedDroneID,
            jobID: lease.jobID, workspaceID: replay.storedWorkspaceID, expiresAt: lease.expiresAt
        )
        try DroneToolWorkerAuthorization.authorizeReplay(storedLease: storedScopeLease, requestingLease: lease)
        try toolLeases.authorizeReplay(permission: replay.permission, lease: lease, now: Date().timeIntervalSince1970)
        let attachedBody: DroneEnvelope.Body = if protoVersion == .v2, let attached = replay.attached {
            .toolAttached(attached)
        } else {
            .empty
        }
        try await send(DroneEnvelope(
            kind: .toolAttached, requestID: context.requestID, lease: lease,
            idempotencyKey: context.idempotencyKey, body: attachedBody
        ), on: connectionID)
        trackReplay(context, operationID: attach.originalRequestID, on: connectionID) { worker in
            for try await event in replay.events {
                try Task.checkCancellation()
                try worker.toolLeases.authorizeReplay(permission: replay.permission, lease: lease, now: Date().timeIntervalSince1970)
                let response: DroneEnvelope = switch event {
                case .output(let output):
                    DroneEnvelope(kind: .toolOutput, requestID: replay.originalRequestID, lease: lease, idempotencyKey: replay.idempotencyKey, body: .toolOutput(output))
                case .completed(let completion):
                    DroneEnvelope(kind: .toolCompletion, requestID: replay.originalRequestID, lease: lease, idempotencyKey: replay.idempotencyKey, body: .toolCompletion(completion))
                }
                try await worker.send(response, on: connectionID)
            }
        }
    }

    func cancelReplayTasks(on connection: DroneConnectionID) {
        guard let subscribers = replayTasks.removeValue(forKey: connection) else { return }
        for task in subscribers.values { task.cancel() }
    }

    func trackReplay(
        _ context: DroneToolRequestContext, operationID: UUID, on connection: DroneConnectionID,
        deliver: @escaping @Sendable (isolated DroneWorkerService) async throws -> Void
    ) {
        replayTasks[connection, default: [:]][context.requestID] = Task {
            defer {
                replayTasks[connection]?.removeValue(forKey: context.requestID)
                if replayTasks[connection]?.isEmpty == true { replayTasks.removeValue(forKey: connection) }
            }
            do {
                try await deliver(self)
            } catch {
                guard !Task.isCancelled else { return }
                try? await send(DroneEnvelope(
                    kind: .error, requestID: operationID, body: .error(Self.makeErrorBody(error))
                ), on: connection)
            }
        }
    }
}

extension DroneWorkerService {
    func configureStatusSinks(_ terminals: DroneTerminalEngine, _ agentSessionManager: DroneAgentSessionManager?) {
        Task { [terminals, agentSessionManager, weak self] in
            await agentSessionManager?.setStatusSink { [weak self] job, pairing, snapshot in
                await self?.sendAgentStatus(job, pairing: pairing, snapshot: snapshot)
            }
            await terminals.setStatusSink { [weak self] session, pairing, rawConnection, snapshot in
                await self?.sendStatus(session, pairing: pairing, connection: DroneConnectionID(rawValue: rawConnection), snapshot: snapshot)
            }
        }
    }

    func sendAgentStatus(_ job: String, pairing: UUID, snapshot: DroneProgramStatusSnapshot) async {
        guard let session = agentSessions.values.first(where: { $0.jobId == job && $0.controllerID == pairing }),
              let connection = session.attachedConnectionID else { return }
        await sendStatus(session.sessionID, pairing: pairing, connection: connection, snapshot: snapshot)
    }

    func sendStatus(_ id: DroneSessionID, pairing: UUID, connection: DroneConnectionID, snapshot: DroneProgramStatusSnapshot) async {
        guard pairings[connection] == pairing, !revokedControllers.contains(pairing) else { return }
        let permission: DroneControllerPermissions = agentSessions[id] == nil ? .terminal : .agent
        guard controllerGrants[pairing]?.contains(permission) == true else { return }
        await eventBus.publish("session.status", target: id.rawValue.uuidString, owner: pairing,
                               payload: .object(["revision": .integer(Int64(clamping: snapshot.revision)),
                                                 "state": snapshot.aggregate.map { .string($0.rawValue) } ?? .null,
                                                 "count": .integer(Int64(snapshot.records.count))]))
        guard negotiatedCapabilities[connection]?.contains("status.v1") == true else { return }
        try? await send(DroneEnvelope(kind: .terminalStatus, sessionID: id, body: .programStatus(snapshot)), on: connection)
    }
}

extension DroneWorkerService {
    // Reserved for same-UID Unix socket operations. The network admission path
    // rejects this ID, keeping local job handles separate from controller jobs.
    static let localJobOwner = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    func runLocalJob(params: [String: DroneJSON], operationID: String) async throws -> DroneJSON {
        let bus = eventBus
        guard case .array(let args) = params["argv"], !args.isEmpty, args.count <= 256,
              args.allSatisfy({ $0.text != nil }), let program = args.first?.text, !program.isEmpty,
              params["label"] == nil || (params["label"]?.text.map { !$0.isEmpty && $0.utf8.count <= 128 } ?? false)
        else { throw DroneControlErrorEnvelope(code: "invalid_params", message: "argv must contain a program and string arguments") }
        if machineGate.isDrainRequested { throw DroneControlErrorEnvelope(code: "draining", message: "Worker is draining", retryable: true) }
        let executable: String
        if program.hasPrefix("/") { executable = program } else {
            let path = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"].map { $0 + "/" + program }
            guard !program.contains("/"), let found = path.first(where: FileManager.default.isExecutableFile(atPath:)) else {
                throw DroneControlErrorEnvelope(code: "executable_not_found", message: "The requested executable is unavailable")
            }
            executable = found
        }
        func strings(_ key: String) throws -> [String: String] {
            guard case .object(let values) = params[key] ?? .object([:]), values.allSatisfy({ $0.value.text != nil }) else {
                throw DroneControlErrorEnvelope(code: "invalid_params", message: key + " requires an object of strings")
            }
            return values.compactMapValues(\.text)
        }
        let refs = try strings("env_ref"), env = try strings("env")
        guard Set(env.keys).isDisjoint(with: refs.keys), !env.values.contains(where: { $0.hasPrefix("secret:") }) else {
            throw DroneControlErrorEnvelope(code: "invalid_params", message: "Use env_ref for secret references")
        }
        guard case .integer(let timeout) = params["timeout_ms"] ?? .integer(30_000), (1...3_600_000).contains(timeout),
              case .string(let cwd) = params["cwd"] ?? .string(".") else { throw DroneWorkerError.invalidArguments }
        let workspace: UUID
        if let selector = params["workspace"] {
            guard let text = selector.text, let id = UUID(uuidString: text.hasPrefix("ws:") ? String(text.dropFirst(3)) : text) else { throw DroneWorkerError.invalidArguments }
            workspace = id
        } else { workspace = DroneWorkspaceIDs.default }
        try registerTarget(DroneTarget.workspace(workspace.uuidString))
        let operation = DroneProcessOperation(executablePath: executable, arguments: args.dropFirst().compactMap(\.text),
                                              relativeDirectory: cwd, timeoutMilliseconds: Int(timeout))
        let request = DroneJobRequest(workspaceID: workspace, operation: .process(operation), environment: env,
                                      environmentReferences: refs.isEmpty ? nil : refs)
        let create = DroneJobCreate(controllerID: Self.localJobOwner, idempotencyKey: operationID, request: request)
        guard case .bool(let pty) = params["pty"] ?? .bool(false),
              case .bool(let keepOpen) = params["keep_open"] ?? .bool(false) else { throw DroneWorkerError.invalidArguments }
        if pty || keepOpen {
            try DroneJobRequestValidator.validate(create, limits: DroneJobEngineLimits())
            return try await runLocalPTY(create: create, operation: operation, params: params, keepOpen: keepOpen, bus: bus)
        }
        let snapshot = try jobs.createJob(create)
        let target = DroneTarget(kind: .job, uuid: snapshot.id.rawValue, label: params["label"]?.text)
        try registerTarget(target)
        Task { [jobs] in
            var current = snapshot
            while true {
                await bus.publish("job.changed", target: target.id, payload: Self.localJobResult(current, target: target))
                if current.state.isTerminal { return }
                await jobs.waitForChange(id: current.id, controllerID: Self.localJobOwner, afterSequence: current.latestSequence)
                guard let next = try? jobs.snapshot(id: current.id, controllerID: Self.localJobOwner) else { return }
                current = next
            }
        }
        return Self.localJobResult(snapshot, target: target)
    }

    private func runLocalPTY(create: DroneJobCreate, operation: DroneProcessOperation, params: [String: DroneJSON], keepOpen: Bool, bus: DroneEventBus) async throws -> DroneJSON {
        let request = create.request
        let directory = try workspaces.resolve(operation.relativeDirectory, workspaceID: request.workspaceID)
        var environment = try DroneJobEnvironment.make(requested: request.environment)
        environment["TERM"] = environment["TERM"] ?? "xterm-256color"
        let spawn: DroneSpawnEnvironment
        if let refs = request.environmentReferences, !refs.isEmpty {
            let store = secretStore
            spawn = try await DroneSpawnEnvironmentBuilder().build(baseEnvironment: environment, environmentReferences: refs,
                                                                   secretLookup: { try await store.readSecretAsync(name: $0) })
        } else { spawn = DroneSpawnEnvironment(environment: environment, scrubber: .empty, injectedVariableNames: []) }
        guard !machineGate.isDrainRequested, !stopping else { throw DroneControlErrorEnvelope(code: "draining", message: "Worker is draining", retryable: true) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fingerprint = Data(SHA256.hash(data: try encoder.encode(params))).base64EncodedString()
        let scrubKey = UUID().uuidString
        activeScrubbers.register(spawn.scrubber, for: scrubKey)
        let launch = DroneLocalPTYLaunch(executable: operation.executablePath, arguments: operation.arguments, directory: directory,
                                         environment: spawn.environment, fingerprint: fingerprint, timeout: .milliseconds(operation.timeoutMilliseconds), keepOpen: keepOpen)
        do {
            let body = DroneCreateBody(workspaceID: request.workspaceID, environment: [:], columns: 80, rows: 24)
            let session = try await terminals.create(body, pairingID: Self.localJobOwner, idempotencyKey: create.idempotencyKey, localLaunch: launch)
            let target = DroneTarget(kind: .term, uuid: session.sessionID.rawValue, label: params["label"]?.text)
            do { try registerTarget(target) } catch {
                try? await terminals.close(session.sessionID, pairingID: Self.localJobOwner)
                throw error
            }
            let result: DroneJSON = .object(["id": .string(target.id), "state": .string("running")])
            await bus.publish("job.changed", target: target.id, payload: result)
            Task { [activeScrubbers, terminals] in
                defer { activeScrubbers.remove(for: scrubKey) }
                if let code = try? await terminals.waitLocalProcess(session.sessionID, owner: Self.localJobOwner) {
                    await bus.publish("job.changed", target: target.id, payload: Self.localPTYResult(target, code: code))
                }
            }
            return result
        } catch { activeScrubbers.remove(for: scrubKey); throw error }
    }

    private static func localPTYResult(_ target: DroneTarget, code: Int32) -> DroneJSON {
        .object(["id": .string(target.id), "state": .string(code == 0 ? "succeeded" : "failed"), "exit_code": .integer(Int64(code))])
    }

    func registerTarget(_ target: DroneTarget) throws {
        guard !localTargets.contains(where: { $0.id == target.id }) else { return }
        var updated = localTargets
        updated.append(target)
        if updated.count > 1_024 { updated.removeFirst() }
        try saveTargets(updated)
    }

    func labelTarget(_ selector: String, label: String) throws -> DroneTarget {
        guard label.utf8.count <= 128, !label.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw DroneControlErrorEnvelope(code: "invalid_params", message: "Label must be at most 128 bytes and contain no control characters")
        }
        var target = try localTarget(selector)
        target.label = label.isEmpty ? nil : label
        var updated = localTargets
        if let index = updated.firstIndex(where: { $0.id == target.id }) { updated[index] = target } else { updated.append(target) }
        try saveTargets(Array(updated.suffix(1024)))
        return target
    }

    private func saveTargets(_ updated: [DroneTarget]) throws {
        try DroneFileSystem.writeAtomically(JSONEncoder().encode(updated), to: localTargetsURL, mode: 0o600)
        localTargets = updated
    }

    func localTarget(_ selector: String) throws -> DroneTarget {
        if selector.lowercased().hasPrefix("job:"), let uuid = UUID(uuidString: String(selector.dropFirst(4))),
           let snapshot = try? jobs.snapshot(id: DroneJobID(rawValue: uuid), controllerID: Self.localJobOwner) {
            return localTargets.first(where: { $0.uuid == uuid }) ?? DroneTarget(kind: .job, uuid: snapshot.id.rawValue)
        }
        guard let found = try DroneTargetResolution.resolve([selector], among: localTargets).first else { throw DroneWorkerError.invalidArguments }
        return found
    }

    func waitLocalJob(selector: String) async throws -> DroneJSON {
        let target = try localTarget(selector)
        guard target.kind == .term || target.kind == .job else { throw DroneWorkerError.invalidArguments }
        let subscription = try await eventBus.subscribe(topics: ["job.changed"], target: target.id)
        do {
            let result: DroneJSON
            if target.kind == .term, let code = try await terminals.localProcessExit(DroneSessionID(rawValue: target.uuid), owner: Self.localJobOwner) {
                result = Self.localPTYResult(target, code: code)
            } else if target.kind == .job, let known = try localCompletedJob(target) {
                result = known
            } else {
                while true {
                    let event = try await eventBus.next(subscription.id)
                    if event.payload.fields?["exit_code"] != nil { result = event.payload; break }
                }
            }
            await eventBus.unsubscribe(subscription.id)
            return result
        } catch {
            await eventBus.unsubscribe(subscription.id)
            throw error
        }
    }

    private func localCompletedJob(_ target: DroneTarget) throws -> DroneJSON? {
        let snapshot = try jobs.snapshot(id: DroneJobID(rawValue: target.uuid), controllerID: Self.localJobOwner)
        return snapshot.state.isTerminal ? Self.localJobResult(snapshot, target: target) : nil
    }

    private static func localJobResult(_ snapshot: DroneJobSnapshot, target: DroneTarget) -> DroneJSON {
        var result: [String: DroneJSON] = ["id": .string(target.id), "state": .string(snapshot.state.rawValue)]
        if let label = target.label { result["label"] = .string(label) }
        if case .process(let process) = snapshot.result {
            result["exit_code"] = .integer(Int64(process.exitCode ?? process.signal.map { 128 + $0 } ?? 1))
        } else if snapshot.state.isTerminal { result["exit_code"] = .integer(1) }
        return .object(result)
    }
}

extension DroneWorkerService {
    func subscribeToEvents(_ envelope: DroneEnvelope, on connection: DroneConnectionID, owner: UUID) async throws {
        guard negotiatedCapabilities[connection]?.contains(DroneProtocol.eventsCapability) == true, let request = envelope.requestID,
              case .eventSubscribe(let filter) = envelope.body else { throw DroneProtocolError.unauthorized }
        if filter.cancel {
            if eventStreams[connection]?.id == request { eventStreams.removeValue(forKey: connection)?.task.cancel() }
            return
        }
        guard eventStreams[connection] == nil else { throw DroneProtocolError.malformedMessage }
        let sub = try await eventBus.subscribe(topics: filter.topics, target: filter.target, controller: owner)
        guard pairings[connection] == owner, !revokedControllers.contains(owner), eventStreams[connection] == nil else {
            await eventBus.unsubscribe(sub.id)
            throw DroneProtocolError.disconnected
        }
        let task = Task {
            do {
                for event in sub.snapshot {
                    try await sendEvent(event, phase: .snapshot, request: request, connection: connection, owner: owner)
                }
                let ready = DroneWireEvent(phase: .ready, seq: sub.snapshotSeq, revision: sub.revision, topic: nil, target: nil, payload: nil)
                try await send(DroneEnvelope(kind: .event, requestID: request, body: .event(ready)), on: connection)
                while !Task.isCancelled {
                    let event = try await eventBus.next(sub.id)
                    try await sendEvent(event, phase: .change, request: request, connection: connection, owner: owner)
                }
            } catch {
                if !Task.isCancelled, let reason = error as? DroneControlErrorEnvelope {
                    try? await send(DroneEnvelope(kind: .error, requestID: request, body: .error(DroneErrorBody(code: reason.code, retryable: reason.retryable))), on: connection)
                }
            }
            await eventBus.unsubscribe(sub.id)
            if eventStreams[connection]?.id == request { eventStreams.removeValue(forKey: connection) }
        }
        eventStreams[connection] = (request, task)
    }

    private func sendEvent(_ event: DroneEventBus.Event, phase: DroneWireEvent.Phase, request: UUID, connection: DroneConnectionID, owner: UUID) async throws {
        try Task.checkCancellation()
        guard pairings[connection] == owner, !revokedControllers.contains(owner) else { throw DroneProtocolError.disconnected }
        let grants = controllerGrants[owner] ?? []
        if event.topic == "ports_changed",
           !grants.contains(.terminal) || (event.target?.hasPrefix("job:") == true && !grants.contains(.jobs)) { return }
        if event.topic.hasPrefix("session."), grants.intersection([.terminal, .agent]).isEmpty { return }
        if event.topic.hasPrefix("job."), !grants.contains(.jobs) { return }
        if event.topic == "harvest.ready", !grants.contains(.agent) { return }
        let body = DroneWireEvent(phase: phase, seq: event.seq, revision: event.revision, topic: event.topic, target: event.target,
                                  payload: try JSONEncoder().encode(event.payload))
        try await send(DroneEnvelope(kind: .event, requestID: request, body: .event(body)), on: connection)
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

extension DroneWorkerService {
    func localTerminalID(_ params: [String: DroneJSON]) throws -> DroneSessionID {
        guard let selector = params["target"]?.text else { throw DroneWorkerError.invalidArguments }
        let target = try localTarget(selector)
        guard target.kind == .term else { throw DroneControlErrorEnvelope(code: "invalid_target_kind", message: "Expected a terminal target") }
        return DroneSessionID(rawValue: target.uuid)
    }

    func openControllerURL(_ text: String, target: String, caller: DronePortDiscovery.ProcessIdentity) async throws {
        let parts = target.split(separator: ":")
        guard DroneBrowserURL.web(text) != nil, parts.count == 2, ["term", "pipe"].contains(parts[0]),
              let uuid = UUID(uuidString: String(parts[1])) else { throw DroneWorkerError.invalidArguments }
        let id = DroneSessionID(rawValue: uuid)
        let owner = parts[0] == "term" ? await terminals.portOwner(id) : await pipes.portOwner(id)
        guard let owner, let root = try await ownedPortRoot(id, controller: owner),
              DronePortDiscovery.contains(caller, beneath: root.identity), !revokedControllers.contains(owner),
              let recipient = pairings.first(where: { $0.value == owner && negotiatedCapabilities[$0.key]?.contains("portForward.v1") == true })?.key
        else { throw DroneProtocolError.unauthorized }
        try require(.terminal, controllerID: owner)
        try await send(.init(kind: .clientUrlOpen, sessionID: id, body: .clientURL(text)), on: recipient)
    }

    func openSessionForward(_ request: DroneEnvelope, connection: DroneConnectionID, owner: UUID) async throws {
        guard negotiatedCapabilities[connection]?.contains("portForward.v1") == true, let id = request.sessionID,
              case .forwardPort(let listener) = request.body else { throw DroneProtocolError.negotiationFailed }
        try require(.terminal, controllerID: owner)
        let active = await pipes.forwardCount(owner: owner)
        guard connectingForwards[owner, default: 0] < 64 - active else { throw DroneTerminalError.resourceLimit }
        connectingForwards[owner, default: 0] += 1
        defer {
            connectingForwards[owner, default: 1] -= 1
            if connectingForwards[owner] == 0 { connectingForwards[owner] = nil }
        }
        guard let birth = DronePortDiscovery.identify(listener.pid),
              portList(try await discoveredPorts(session: id, owner: owner)).listeners.contains(listener) else { throw DroneProtocolError.unauthorized }
        let socket = try DroneForwardSocket(port: listener.port, ipv6: listener.bindFamily == "ipv6")
        do {
            try await socket.connect()
            guard DronePortDiscovery.identify(listener.pid) == birth,
                  portList(try await discoveredPorts(session: id, owner: owner)).listeners.contains(listener),
                  pairings[connection] == owner, !revokedControllers.contains(owner) else { throw DroneProtocolError.unauthorized }
            try require(.terminal, controllerID: owner)
            let stream = try await pipes.openForward(socket, listener: listener, owner: owner, generation: connection.rawValue)
            do {
                guard pairings[connection] == owner, !revokedControllers.contains(owner) else { throw DroneProtocolError.unauthorized }
                try await send(.init(kind: .portForwardReady, requestID: request.requestID, sessionID: stream), on: connection)
            } catch {
                await pipes.discardForward(stream, owner: owner, generation: connection.rawValue)
                throw error
            }
        } catch { socket.close(); throw error }
    }

    func sendSessionPorts(_ request: DroneEnvelope, connection: DroneConnectionID, owner: UUID) async throws {
        guard negotiatedCapabilities[connection]?.contains("ports.v1") == true, let id = request.sessionID else { throw DroneProtocolError.negotiationFailed }
        try require(.terminal, controllerID: owner)
        let matches = try await discoveredPorts(session: id, owner: owner)
        guard pairings[connection] == owner, !revokedControllers.contains(owner) else { throw DroneProtocolError.unauthorized }
        try require(.terminal, controllerID: owner)
        let list = portList(matches)
        if negotiatedCapabilities[connection]?.contains(DroneProtocol.eventsCapability) == true {
            watchPorts(session: id, connection: connection, owner: owner, initial: list)
        }
        try await send(.init(kind: .portsResult, requestID: request.requestID, sessionID: id, body: .ports(list)), on: connection)
    }

    struct PortWatch: Hashable {
        let session: DroneSessionID
        let connection: DroneConnectionID
    }

    func stopWatchingPorts(connection: DroneConnectionID? = nil) {
        for key in Array(portWatches.keys) where connection == nil || key.connection == connection {
            portWatches.removeValue(forKey: key)?.cancel()
        }
    }

    private func watchPorts(session: DroneSessionID, connection: DroneConnectionID, owner: UUID, initial: DronePortList) {
        let key = PortWatch(session: session, connection: connection)
        guard portWatches[key] == nil, portWatches.count < 64,
              portWatches.keys.count(where: { pairings[$0.connection] == owner }) < 16 else { return }
        portWatches[key] = Task { [weak self] in
            var last = initial
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    guard let self, let next = try await self.samplePorts(key, owner: owner, previous: last) else { break }
                    last = next
                } catch { break }
            }
            if !Task.isCancelled { await self?.finishWatchingPorts(key) }
        }
    }

    private func finishWatchingPorts(_ key: PortWatch) { portWatches.removeValue(forKey: key) }

    private func samplePorts(_ key: PortWatch, owner: UUID, previous: DronePortList) async throws -> DronePortList? {
        guard pairings[key.connection] == owner, !revokedControllers.contains(owner), !stopping else { return nil }
        try require(.terminal, controllerID: owner)
        let rows = try await discoveredPorts(session: key.session, owner: owner)
        try Task.checkCancellation()
        guard pairings[key.connection] == owner, !revokedControllers.contains(owner), !stopping else { return nil }
        try require(.terminal, controllerID: owner)
        let list = portList(rows)
        guard let root = try await ownedPortRoot(key.session, controller: owner) else { return nil }
        if list != previous {
            await eventBus.publish("ports_changed", target: root.target,
                                   owner: owner, payload: try .from(list))
        }
        return list
    }

    private func portList(_ listeners: [DronePortDiscovery.Listener]) -> DronePortList {
        DronePortList(listeners.map { DroneSessionPort(sessionID: $0.sessionID, port: $0.port, bindFamily: $0.bindFamily,
                                                       pid: $0.pid, processName: $0.processName) })
    }

    struct PortRoot: Equatable {
        let identity: DronePortDiscovery.ProcessIdentity
        let target: String
    }

    func ownedPortRoot(_ session: DroneSessionID, controller: UUID) async throws -> PortRoot? {
        let uuid = session.rawValue.uuidString.lowercased()
        do {
            return try await terminals.portDiscoveryRoot(session, owner: controller).map { PortRoot(identity: $0, target: "term:" + uuid) }
        } catch DroneTerminalError.invalidSession { }
        let group: DroneProcessGroupRecord?, target: String
        do {
            group = try await pipes.liveProcessGroup(id: session, controllerID: controller)
            target = "term:" + uuid
        } catch DroneTerminalError.invalidSession {
            if controller != Self.localJobOwner { try require(.jobs, controllerID: controller) }
            group = try jobs.liveProcessGroup(id: DroneJobID(rawValue: session.rawValue), controllerID: controller)
            target = "job:" + uuid
        }
        guard let group, let identity = DronePortDiscovery.identify(group.groupID), identity.seconds == group.leaderStartSeconds,
              identity.microseconds == group.leaderStartMicroseconds else { return nil }
        return PortRoot(identity: identity, target: target)
    }

    func discoveredPorts(session: DroneSessionID, owner: UUID) async throws -> [DronePortDiscovery.Listener] {
        guard !machineGate.isDrainRequested, machineGate.status != .draining else { throw DroneMachineGateError.draining }
        guard let root = try await ownedPortRoot(session, controller: owner) else { return [] }
        let found = try await DroneProcessWorkerPool.io.runAsync { DronePortDiscovery.listeners(root: root.identity, session: session.rawValue) }
        guard !machineGate.isDrainRequested, machineGate.status != .draining,
              try await ownedPortRoot(session, controller: owner) == root else { return [] }
        return found
    }

    func sendLocalTerminal(params: [String: DroneJSON]) async throws -> DroneJSON {
        let id = try localTerminalID(params)
        guard case .array(let parts) = params["parts"], (1...64).contains(parts.count) else { throw DroneWorkerError.invalidArguments }
        let input = try parts.map { part -> (paste: String?, key: String?) in
            guard let fields = part.fields, fields.count == 1,
                  (fields["paste"]?.text ?? fields["key"]?.text) != nil else { throw DroneWorkerError.invalidArguments }
            return (fields["paste"]?.text, fields["key"]?.text)
        }
        try await terminals.sendLocal(id, parts: input)
        return .object(["id": .string("term:" + id.rawValue.uuidString.lowercased()), "sent": .bool(true)])
    }
}

final class DroneAgentJobOwnerRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var owners: [String: UUID] = [:]
    private var finalized: [String] = []
    private static let maxEntries = 256

    func register(jobId: String, controllerID: UUID) {
        lock.withLock {
            finalized.removeAll { $0 == jobId }
            owners[jobId] = controllerID
            evictFinished()
        }
    }

    func finalize(jobId: String) {
        lock.withLock {
            guard owners[jobId] != nil else { return }
            finalized.removeAll { $0 == jobId }
            finalized.append(jobId)
            evictFinished()
        }
    }

    func remove(jobId: String) {
        lock.withLock { owners[jobId] = nil; finalized.removeAll { $0 == jobId } }
    }

    func removeAll() { lock.withLock { owners.removeAll(); finalized.removeAll() } }

    func allows(jobId: String, controllerID: UUID) -> Bool {
        lock.withLock {
            guard owners[jobId] == controllerID else { return false }
            if let index = finalized.firstIndex(of: jobId) { finalized.append(finalized.remove(at: index)) }
            return true
        }
    }

    private func evictFinished() {
        while owners.count > Self.maxEntries, !finalized.isEmpty { owners[finalized.removeFirst()] = nil }
    }
}

struct DroneTerminalSecretScrubberTransform: DroneTerminalOutputTransforming {
    private let streaming: DroneActiveStreamingScrubber
    init(registry: DroneActiveSecretScrubberRegistry) { streaming = registry.makeStreamingSession() }
    func transform(_ data: Data) -> Data { streaming.scrub(data) }
    func refreshPolicy() -> Data { streaming.refreshPolicy() }
    func transformResyncSnapshot(_ data: Data) -> Data { streaming.scrubResyncSnapshot(data) }
    func finish() -> Data { streaming.finish() }
}

extension DroneWorkerService {
    func startMachineHeartbeatLoop() {
        machineHeartbeatTask?.cancel()
        let interval = machineGate.heartbeatIntervalSeconds
        machineHeartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled else { return }
                await self.refreshTelemetry()
                await self.broadcastMachineHeartbeat()
            }
        }
    }

    func sendMachineHeartbeat(on connectionID: DroneConnectionID) {
        guard !stopping, let controllerID = pairings[connectionID], !revokedControllers.contains(controllerID) else { return }
        transport.send(currentMachineHeartbeatEnvelope(), on: connectionID)
    }

    func currentMachineHeartbeatEnvelope(restarting: Bool? = nil) -> DroneEnvelope {
        let snapshot = machineGate.heartbeatSnapshot()
        let wireStatus: DroneMachineStatus = switch snapshot.status {
        case .idle: .idle; case .busy: .busy; case .syncing: .syncing; case .draining: .draining
        }
        return DroneEnvelope(kind: .heartbeat, body: .heartbeat(DroneHeartbeatBody(status: wireStatus, activeJobId: snapshot.activeJobId, telemetry: telemetry, restarting: restarting)))
    }
}

extension DroneWorkerService {
    func attachTerminal(_ envelope: DroneEnvelope, connectionID: DroneConnectionID, pairingID: UUID) async throws {
        guard let sessionID = envelope.sessionID, case .attach(let body) = envelope.body else { throw DroneProtocolError.malformedMessage }
        outputPumps.cancel(connectionID: connectionID, sessionID: sessionID)
        var response: DroneEnvelope.Body = .empty
        do {
            _ = try await terminals.attach(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue,
                                           after: DroneTerminalCursor(sequence: body.afterSequence, offset: body.afterOffset))
        } catch DroneTerminalError.outputGap {
            guard body.resyncIfGapped == true,
                  negotiatedCapabilities[connectionID]?.contains(DroneProtocol.terminalAttachSnapshotCapability) == true
            else { throw DroneTerminalError.outputGap }
            _ = try await terminals.resynchronize(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
            let page = try await terminals.readOutput(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue, maximumChunks: 1)
            let first = page.chunks.first
            let base = first.map { DroneTerminalCursor(sequence: $0.sequence, offset: $0.offset) } ?? page.cursor
            response = .attached(DroneAttachedBody(snapshotCursor: base, screen: first))
        }
        var separateStatus: DroneProgramStatusSnapshot?
        if negotiatedCapabilities[connectionID]?.contains("status.v1") == true {
            let status = try await terminals.statusSnapshot(sessionID, pairingID: pairingID)
            if case .empty = response { response = .programStatus(status) } else { separateStatus = status }
        }
        try await send(DroneEnvelope(kind: envelope.kind == .attach ? .attached : .reconnected,
                                     requestID: envelope.requestID, sessionID: sessionID, body: response), on: connectionID)
        if let separateStatus {
            try await send(DroneEnvelope(kind: .terminalStatus, sessionID: sessionID, body: .programStatus(separateStatus)), on: connectionID)
        }
        startOutputPump(connectionID: connectionID, sessionID: sessionID, pairingID: pairingID)
    }
}

extension DroneWorkerService {
    func startOutputPump(connectionID: DroneConnectionID, sessionID: DroneSessionID, pairingID: UUID) {
        let key = DroneWorkerTerminalPumps.Key(connectionID: connectionID, sessionID: sessionID)
        guard !outputPumps.contains(key) else { return }
        let generation = UUID()
        let task = Task {
            defer { outputPumps.finish(key, generation: generation) }
            while !Task.isCancelled {
                do {
                    let page = try await terminals.readOutput(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue, maximumChunks: 32)
                    guard !Task.isCancelled else { return }
                    // Secret scrubbing executes pre-buffer in DroneTerminalEngine before (sequence, offset) assignment.
                    for output in page.chunks {
                        guard !Task.isCancelled else { return }
                        try await send(DroneEnvelope(kind: .output, sessionID: sessionID, body: .output(output)), on: connectionID)
                    }
                    if page.isFinal { return }
                    if !page.chunks.isEmpty { continue }
                    try await terminals.waitForOutput(sessionID, pairingID: pairingID, connectionID: connectionID.rawValue)
                } catch { return }
            }
        }
        outputPumps.insert(task, key: key, generation: generation)
    }

    func require(_ permission: DroneControllerPermissions, controllerID: UUID) throws {
        guard controllerGrants[controllerID]?.contains(permission) == true, Self.managedPermissions(effectiveDevicePolicy).contains(permission) else {
            onAudit?("authorization.failed"); throw DroneProtocolError.unauthorized
        }
    }

    func runLocalBenchmark(bytes: Int? = nil) async throws -> DroneControlBenchmarkSummary {
        let probeBytes = bytes ?? (4 * 1_024 * 1_024)
        let responder = benchmarkResponder
        let result = try await DroneThroughputBenchmarker(probeByteCount: probeBytes).run(probeBytes: probeBytes) {
            try await responder.handle($0)
        }
        let summary = DroneControlBenchmarkSummary(
            latencyMs: result.latencyMs, throughputMbps: result.throughputMbps,
            linkClass: result.linkClass.rawValue, measuredAt: result.measuredAt,
            expiresAt: result.expiresAt, probeBytes: probeBytes
        )
        latestBenchmarkSummary = summary
        if let cacheURL = benchmarkCacheURL { Self.saveBenchmarkSummary(summary, to: cacheURL) }
        return summary
    }

    func syncedWorkspaceSummaries() async -> [DroneControlSyncedWorkspace] {
        await syncEngine.syncedWorkspaces.values.sorted { $0.workspaceId < $1.workspaceId }.prefix(64)
            .map { DroneControlSyncedWorkspace(workspaceId: $0.workspaceId, tip: $0.tip, syncedAt: $0.syncedAt) }
    }

}
