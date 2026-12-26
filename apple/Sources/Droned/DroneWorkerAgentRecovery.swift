import CryptoKit
import Darwin
import Foundation

struct DroneAgentServerIdentity: Codable, Equatable, Sendable {
    let pid: Int32
    let seconds: UInt64
    let microseconds: UInt64

    init?(pid: Int32?) {
        guard let pid, let entry = DroneProcessTable.entry(pid), entry.userID == getuid(), !entry.isZombie else { return nil }
        self.pid = pid
        seconds = entry.startSeconds
        microseconds = entry.startMicroseconds
    }
}

struct DroneSavedAgent: Codable, Sendable {
    let sessionID: DroneSessionID
    let controllerID: UUID
    let workspaceID: UUID
    let workspaceKey: String?
    let workingDirectory: String
    let harness: String
    let started: TimeInterval
    let deadline: TimeInterval
    let server: DroneAgentServerIdentity
    let references: [String: String]
    let secretTag: Data
    let createKey: String
    let createTag: Data
    let harvest: DroneHarvestSpec?
    let preserveEscapes: Bool
    var maxOutputBytes: Int?
    var maxMemoryBytes: Int64?
    var jobID: String { sessionID.rawValue.uuidString }

    func validate() throws {
        try DroneToolValidation.validate(workspaceId: workspaceKey ?? workspaceID.uuidString)
        try DroneToolValidation.validate(harness: harness)
        try DroneAuthorization.validateEnvironmentReferences(references)
        if let harvest { try DroneToolValidation.validate(harvest: harvest) }
        guard workingDirectory.hasPrefix("/"), workingDirectory.utf8.count <= 4096, !workingDirectory.utf8.contains(0),
              server.pid > 1, started.isFinite, deadline.isFinite, deadline > started, server.microseconds < 1_000_000,
              maxOutputBytes.map({ $0 > 0 }) ?? true, maxMemoryBytes.map({ $0 > 0 }) ?? true,
              secretTag.count == 32, createTag.count == 32, !createKey.isEmpty, createKey.utf8.count <= 128 else {
            throw DroneWorkerError.invalidResponse
        }
    }
}

actor DroneAgentRecoveryCatalog {
    private struct Header: Decodable { let schemaVersion: Int }
    private struct Catalog: Codable { let schemaVersion: Int; var sessions: [DroneSavedAgent] }
    private let file: URL
    private let authenticationKey: SymmetricKey
    private var records: [DroneSessionID: DroneSavedAgent]
    nonisolated let quarantined: Bool

    init(directory: URL) throws {
        try DroneFileSystem.ensurePrivateDirectory(directory)
        file = directory.appendingPathComponent("agent-sessions.json")
        let keyFile = directory.appendingPathComponent("agent-recovery.key")
        authenticationKey = try DroneFileSystem.withFileLock(at: directory.appendingPathComponent("agent-recovery.lock")) {
            if let data = try DroneFileSystem.readPrivateRegularFile(at: keyFile, maxBytes: 32) {
                guard data.count == 32 else { throw DroneWorkerError.unsafeFile }
                return SymmetricKey(data: data)
            }
            let key = SymmetricKey(size: .bits256)
            try DroneFileSystem.writeAtomically(key.withUnsafeBytes { Data($0) }, to: keyFile, mode: 0o600)
            return key
        }
        guard let bytes = try DroneFileSystem.readPrivateRegularFile(at: file, maxBytes: 2 * 1024 * 1024) else {
            records = [:]; quarantined = false; return
        }
        if let header = try? JSONDecoder().decode(Header.self, from: bytes), header.schemaVersion > 1 {
            throw DroneWorkerError.unsupportedControlVersion
        }
        do {
            let catalog = try JSONDecoder().decode(Catalog.self, from: bytes)
            guard catalog.schemaVersion == 1, catalog.sessions.count <= 256,
                  Set(catalog.sessions.map(\.sessionID)).count == catalog.sessions.count else { throw DroneWorkerError.invalidResponse }
            for record in catalog.sessions { try record.validate() }
            records = Dictionary(uniqueKeysWithValues: catalog.sessions.map { ($0.sessionID, $0) })
            quarantined = false
        } catch {
            let quarantine = directory.appendingPathComponent("quarantine", isDirectory: true)
            try DroneFileSystem.ensurePrivateDirectory(quarantine)
            try FileManager.default.moveItem(at: file, to: quarantine.appendingPathComponent("agent-sessions-" + UUID().uuidString + ".json"))
            records = [:]; quarantined = true
        }
    }

    /// Tags bind replay to the exact original request and the original Keychain values.
    /// The catalog contains only references and tags, including across secret rotation.
    nonisolated func tag<T: Encodable>(_ value: T, domain: String) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var mac = HMAC<SHA256>(key: authenticationKey)
        mac.update(data: Data(domain.utf8))
        mac.update(data: try encoder.encode(value))
        return Data(mac.finalize())
    }

    func snapshots() -> [DroneSavedAgent] { Array(records.values) }

    func match(owner: UUID, key: String, request: DroneCreateBody) throws -> DroneSessionID? {
        guard let item = records.values.first(where: { $0.controllerID == owner && $0.createKey == key }) else { return nil }
        guard try tag(request, domain: "create") == item.createTag else { throw DroneProtocolError.idempotencyConflict }
        return item.sessionID
    }

    func save(_ record: DroneSavedAgent) throws {
        try record.validate()
        guard records.count < 256 || records[record.sessionID] != nil else { throw DroneProtocolError.resourceLimit }
        var next = records
        next[record.sessionID] = record
        try commit(next)
    }

    func remove(_ id: DroneSessionID) throws {
        guard records[id] != nil else { return }
        var next = records
        next.removeValue(forKey: id)
        try commit(next)
    }

    private func commit(_ next: [DroneSessionID: DroneSavedAgent]) throws {
        let ordered = next.values.sorted { $0.jobID < $1.jobID }
        let bytes = try JSONEncoder().encode(Catalog(schemaVersion: 1, sessions: ordered))
        guard bytes.count <= 2 * 1024 * 1024 else { throw DroneProtocolError.resourceLimit }
        try DroneFileSystem.writeAtomically(bytes, to: file, mode: 0o600)
        records = next
    }
}

extension DroneAgentSessionManager {
    func recoveryIdentity(for jobID: String) async throws -> DroneAgentServerIdentity? {
        guard let tmux else { return nil }
        let target = try makeTmuxTarget(for: jobID)
        let env = Self.baseControlEnvironment(requested: [:])
        return try await DroneProcessWorkerPool.io.runAsync {
            let status = try tmux.paneStatus(target: target, environment: env)
            return DroneAgentServerIdentity(pid: status.serverPID)
        }
    }

    func adopt(_ record: DroneSavedAgent, grant: DroneAgentGrantContext) async throws -> DroneAgentSessionState {
        guard let tmux, sessions[record.jobID] == nil, try await recoveryIdentity(for: record.jobID) == record.server,
              let executable = registry.inspectHarness(named: record.harness)?.resolvedExecutablePath else { throw DroneWorkerError.invalidResponse }
        let target = try makeTmuxTarget(for: record.jobID)
        let environment = Self.baseControlEnvironment(requested: [:])
        let status = try await DroneProcessWorkerPool.io.runAsync { try tmux.paneStatus(target: target, environment: environment) }
        guard DroneAgentServerIdentity(pid: status.serverPID) == record.server else { throw DroneWorkerError.invalidResponse }
        let state: DroneAgentSessionState = status.isRunning ? .running : .exited
        let caps = DroneAgentHarnessRegistry.effectiveCaps(global: await quotaGate.currentCaps(), override: registry.definition(named: record.harness)?.resourceCaps)
        let outputLimit = min(record.maxOutputBytes ?? caps.maxOutputBytes, caps.maxOutputBytes)
        let memoryLimit = min(record.maxMemoryBytes ?? caps.maxAgentMemoryBytes, caps.maxAgentMemoryBytes)
        var deadline = record.deadline
        if state == .running {
            guard record.deadline > now() else {
                try await DroneProcessWorkerPool.io.runAsync { try tmux.terminate(target: target, environment: environment) }
                throw DroneWorkerError.processTimedOut
            }
            let lease = try await quotaGate.acquire(jobId: record.jobID, controllerID: record.controllerID, harnessName: record.harness, grant: grant,
                                            requestedDurationSeconds: min(record.deadline - now(), caps.maxAgentDurationSeconds),
                                            requestedMemoryBytes: memoryLimit, requestedOutputBytes: outputLimit, harnessCaps: caps)
            deadline = min(record.deadline, lease.deadlineAt)
        }
        let snapshot = DroneAgentSessionSnapshot(jobId: record.jobID, controllerID: record.controllerID, workspaceId: record.workspaceKey ?? record.workspaceID.uuidString,
                                                 harnessName: record.harness, executable: executable, tmuxTarget: target, state: state, exitCode: status.exitCode,
                                                 startedAt: record.started, deadlineAt: deadline, cursor: .zero, earliestCursor: .zero, outputTruncated: false)
        sessions[record.jobID] = SessionRecord(snapshot: snapshot, controlEnvironment: environment, preserveEscapeSequences: record.preserveEscapes,
                                               finishedAt: state == .running ? nil : now(), scrollback: DroneAgentScrollbackBuffer(maxOutputBytes: outputLimit),
                                               streamingScrubber: scrubberRegistry?.makeStreamingSession(), resumeSessionID: nil, quotaReleased: state != .running)
        return state
    }
}

extension DroneWorkerService {
    func saveDetachedAgent(_ snapshot: DroneAgentSessionSnapshot, session: DroneSessionID, request: DroneCreateBody, createKey: String,
                           workingDirectory: URL, secrets: [String: String], preserveEscapes: Bool) async throws {
        guard let recoveryCatalog, let manager = agentSessionManager, manager.usesPollingBackend else { return }
        guard let server = try await manager.recoveryIdentity(for: snapshot.jobId) else { throw DroneWorkerError.invalidResponse }
        let lease = await manager.quotaGate.lease(for: snapshot.jobId)
        let record = try DroneSavedAgent(sessionID: session, controllerID: snapshot.controllerID, workspaceID: request.workspaceID,
                                         workspaceKey: request.workspaceKey, workingDirectory: workingDirectory.resolvingSymlinksInPath().path,
                                         harness: snapshot.harnessName, started: snapshot.startedAt, deadline: snapshot.deadlineAt, server: server,
                                         references: request.envReferences ?? [:], secretTag: recoveryCatalog.tag(secrets, domain: "secrets"),
                                         createKey: createKey, createTag: recoveryCatalog.tag(request, domain: "create"), harvest: request.harvest,
                                         preserveEscapes: preserveEscapes, maxOutputBytes: lease?.maxOutputBytes, maxMemoryBytes: lease?.maxMemoryBytes)
        try await recoveryCatalog.save(record)
    }

    func adoptDetachedAgents() async {
        guard let recoveryCatalog, let manager = agentSessionManager, manager.usesPollingBackend else { return }
        for saved in await recoveryCatalog.snapshots() {
            if agentSessions[saved.sessionID] != nil { continue }
            var reserved = false
            do {
                guard let identity = try await manager.recoveryIdentity(for: saved.jobID), identity == saved.server else {
                    try await recoveryCatalog.remove(saved.sessionID)
                    continue
                }
                guard !stopping, isPinnedController(saved.controllerID), permissionCeiling.contains(.agent),
                      controllerGrants[saved.controllerID]?.contains(.agent) == true else { throw DroneProtocolError.unauthorized }
                let request = DroneCreateBody(workspaceID: saved.workspaceID, environment: [:], columns: 80, rows: 24, workspaceKey: saved.workspaceKey)
                let directory = try await resolveAgentWorkingDirectory(for: request).resolvingSymlinksInPath()
                guard directory.path == saved.workingDirectory else { throw DroneWorkerError.invalidResponse }
                let environment = try await resolveAgentSecrets(baseEnvironment: [:], envReferences: saved.references)
                let secretValues = environment.environment.filter { environment.injectedVariableNames.contains($0.key) }
                guard try recoveryCatalog.tag(secretValues, domain: "secrets") == saved.secretTag else { throw DroneProtocolError.unauthorized }
                let workspace = request.effectiveWorkspaceId
                try machineGate.adoptExistingJob(jobId: saved.jobID, workspaceId: workspace)
                reserved = true
                if environment.scrubber.hasPatterns {
                    activeScrubbers.register(environment.scrubber, for: saved.jobID)
                    await terminals.refreshOutputTransforms()
                }
                let grant = DroneAgentGrantContext(controllerID: saved.controllerID, grantedPermissions: controllerGrants[saved.controllerID] ?? [], expiresAt: nil)
                let state = try await manager.adopt(saved, grant: grant)
                var entry = AgentSessionEntry(sessionID: saved.sessionID, jobId: saved.jobID, controllerID: saved.controllerID, workspaceId: workspace,
                                              workingDirectory: directory, harvestSpec: saved.harvest, scrubber: environment.scrubber)
                agentJobOwners.register(jobId: saved.jobID, controllerID: saved.controllerID)
                if state == .running { entry.monitorTask = startAgentMonitor(sessionID: saved.sessionID, grant: grant) }
                agentSessions[saved.sessionID] = entry
                if state != .running { _ = await finalizeAgentSessionIfNeeded(sessionID: saved.sessionID, terminalState: state) }
                onAudit?("agent.adopted")
            } catch {
                if reserved { releaseMachineJobGate(jobId: saved.jobID) }
                activeScrubbers.remove(for: saved.jobID)
                await terminals.refreshOutputTransforms()
                storageHealthy = false
                onAudit?("agent.adoptionUnavailable")
            }
        }
    }
}
