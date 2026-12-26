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
        guard !stopping, !pairings.isEmpty else { return }
        let snapshot = machineGate.heartbeatSnapshot()
        let wireStatus: DroneMachineStatus = switch snapshot.status {
        case .idle: .idle; case .busy: .busy; case .syncing: .syncing; case .draining: .draining
        }
        let envelope = DroneEnvelope(
            kind: .heartbeat,
            body: .heartbeat(DroneHeartbeatBody(status: wireStatus, activeJobId: snapshot.activeJobId))
        )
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

    func releaseMachineJobGate(jobId: String) {
        if machineGate.finishJob(jobId: jobId) { broadcastMachineHeartbeat() }
    }

    func send(_ envelope: DroneEnvelope, on connectionID: DroneConnectionID) async throws {
        guard !stopping, let controller = pairings[connectionID], !revokedControllers.contains(controller) else {
            throw DroneProtocolError.disconnected
        }
        if !envelope.kind.isTool && !envelope.kind.isLeaseBroker
            && envelope.kind != .error && envelope.kind != .heartbeat && envelope.kind != .benchmarkAck {
            let isAgent = envelope.sessionID.map { agentSessions[$0] != nil } ?? false
            let required: DroneControllerPermissions = (isAgent || envelope.kind == .harvestReady) ? .agent : .terminal
            guard controllerGrants[controller]?.contains(required) == true else { throw DroneProtocolError.disconnected }
        }
        try envelope.validate()
        try await transport.sendWhenWritable(envelope, on: connectionID)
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
