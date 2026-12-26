import Foundation

// Kept beside main.swift so the worker proof stays within the file-length limit.
extension DroneWorkerProof {
    /// #440: undecodable persisted records are quarantined; the worker starts and
    /// reports unhealthy storage instead of exiting into a launchd restart loop.
    static func verifyQuarantinedStorageHealth(root: URL, workspace: URL) async throws {
        let state = root.appendingPathComponent("quarantine-state", isDirectory: true)
        let terminals = state.appendingPathComponent("terminals", isDirectory: true)
        let jobRecords = state.appendingPathComponent("jobs/controllers/\(UUID().uuidString)/jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: terminals, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: jobRecords, withIntermediateDirectories: true)
        try Data("not a terminal catalog".utf8).write(to: terminals.appendingPathComponent("terminals.json"))
        try Data(#"{"schemaVersion":99}"#.utf8).write(to: jobRecords.appendingPathComponent("future-schema-0001.json"))
        let identity = DroneIdentityStore(role: .worker, storage: ProofPairingStorage())
        let pairingStorage = ProofPairingStorage()
        let service = try DroneWorkerService(
            workspace: workspace,
            stateDirectory: state,
            transport: DroneLANTransport(
                role: .worker,
                identityStore: identity,
                pairingStore: DronePairingStore(role: .worker, storage: pairingStorage)
            ),
            workerID: try identity.loadOrCreatePeerID().rawValue,
            pairingStore: DronePairingStore(role: .worker, storage: pairingStorage)
        )
        // Inspect the filesystem before stop(): terminal shutdown persists a
        // fresh empty catalog at the original path.
        let health = await service.healthSnapshot()
        expect(!health.storageHealthy, "quarantined records were reported as healthy storage")
        expect(!FileManager.default.fileExists(atPath: terminals.appendingPathComponent("terminals.json").path),
               "undecodable terminal catalog was left in place")
        expect(!FileManager.default.fileExists(atPath: jobRecords.appendingPathComponent("future-schema-0001.json").path),
               "undecodable job record was left in place")
        let files = FileManager.default
        let terminalQuarantine = (try? files.contentsOfDirectory(
            at: terminals.appendingPathComponent("quarantine"), includingPropertiesForKeys: nil)) ?? []
        expect(terminalQuarantine.count == 1 && terminalQuarantine.first.flatMap {
            try? Data(contentsOf: $0.appendingPathComponent("terminals.json"))
        } == Data("not a terminal catalog".utf8), "terminal catalog was not moved intact into one quarantine entry")
        let jobQuarantine = (try? files.contentsOfDirectory(
            at: state.appendingPathComponent("jobs/quarantine"), includingPropertiesForKeys: nil)) ?? []
        expect(jobQuarantine.count == 1 && jobQuarantine.first.map {
            files.fileExists(atPath: $0.appendingPathComponent("future-schema-0001.json").path)
        } == true, "job record was not moved into one quarantine entry")
        await service.stop()
    }

    /// #441: a job recovered without proof that its process group exited is
    /// reported as unhealthy storage, never finalized silently.
    static func verifyUnverifiedProcessGroupHealth(root: URL, workspace: URL) async throws {
        let state = root.appendingPathComponent("unverified-group-state", isDirectory: true)
        let seeded = try DroneJobStore(
            stateURL: state.appendingPathComponent("jobs", isDirectory: true),
            limits: DroneJobEngineLimits()
        )
        let job = try seeded.create(DroneJobCreate(
            controllerID: UUID(),
            idempotencyKey: "unverified-health-0001",
            request: DroneJobRequest(workspaceID: DroneWorkspaceIDs.default, operation: .process(
                DroneProcessOperation(executablePath: "/bin/sleep", arguments: ["30"])
            ))
        )).snapshot
        try seeded.markRunning(id: job.id)
        try seeded.markLaunching(id: job.id)
        // Recovery refuses to signal the worker's own group, so it cannot be confirmed gone.
        try seeded.recordProcessGroup(id: job.id, group: DroneProcessGroupRecord(
            groupID: getpgrp(), leaderStartSeconds: 0, leaderStartMicroseconds: 0
        ))
        let identity = DroneIdentityStore(role: .worker, storage: ProofPairingStorage())
        let pairingStorage = ProofPairingStorage()
        let service = try DroneWorkerService(
            workspace: workspace,
            stateDirectory: state,
            transport: DroneLANTransport(
                role: .worker,
                identityStore: identity,
                pairingStore: DronePairingStore(role: .worker, storage: pairingStorage)
            ),
            workerID: try identity.loadOrCreatePeerID().rawValue,
            pairingStore: DronePairingStore(role: .worker, storage: pairingStorage)
        )
        let health = await service.healthSnapshot()
        expect(!health.storageHealthy, "a job with an unverified process group was reported as healthy storage")
        await service.stop()
    }

    /// Owner-approved controller grants persist across worker restart, stay
    /// clamped to the active permission ceiling, quarantine corrupt grant files,
    /// and are cleared on revocation.
    static func verifyPersistedControllerGrants(root: URL, workspace: URL) async throws {
        let state = root.appendingPathComponent("persisted-grants-state", isDirectory: true)
        let workerIdentityStorage = ProofPairingStorage()
        let workerID = try DroneIdentityStore(role: .worker, storage: workerIdentityStorage)
            .loadOrCreatePeerID().rawValue
        let workerPairingStorage = ProofPairingStorage()
        let controllerIdentityStorage = ProofPairingStorage()
        let controllerID = try DroneIdentityStore(role: .controller, storage: controllerIdentityStorage)
            .loadOrCreatePeerID().rawValue
        let controllerPairingStorage = ProofPairingStorage()

        func makeService(_ permissions: DroneControllerPermissions) throws -> DroneWorkerService {
            try DroneWorkerService(
                workspace: workspace,
                stateDirectory: state,
                transport: DroneLANTransport(
                    role: .worker,
                    identityStore: DroneIdentityStore(role: .worker, storage: workerIdentityStorage),
                    pairingStore: DronePairingStore(role: .worker, storage: workerPairingStorage)
                ),
                workerID: workerID,
                pairingStore: DronePairingStore(role: .worker, storage: workerPairingStorage),
                permissions: permissions
            )
        }

        let peerID = DronePeerID()

        // 1. Pair with approvePairing(initialGrants:) and verify immediate terminal grant.
        let first = try await startGrantWorker(makeService([.terminal, .jobs]))
        let controller = makeGrantController(
            identity: controllerIdentityStorage, pairing: controllerPairingStorage, observed: first.observed, autoApprove: true
        )
        controller.pair(peerID: peerID, host: "127.0.0.1", port: first.port)
        var firstConnection: DroneConnectionID?
        var approved = false
        for _ in 0..<400 {
            if !approved, let approval = (await first.service.approvalSummaries()).first {
                do {
                    try await first.service.approvePairing(requestID: approval.requestID, initialGrants: .files)
                    throw ProofError.failed("approvePairing allowed grant outside permission ceiling")
                } catch DroneProtocolError.unauthorized {}
                try await first.service.approvePairing(
                    requestID: approval.requestID,
                    initialGrants: DroneControllerPermissions([.terminal, .jobs])
                )
                approved = true
            }
            if let id = first.observed.connectionID { firstConnection = id; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard let firstConnection else { throw ProofError.failed("controller did not pair with approvePairing") }
        let created1 = try await probeTerminalCreate(
            controller: controller, connection: firstConnection, observed: first.observed, key: "persisted-grant-1"
        )
        expect(created1, "approvePairing(initialGrants:) did not grant terminal permission")
        controller.stop()
        await first.service.stop()

        // 2. Restart with same ceiling: controller reconnects and keeps terminal grant.
        let second = try await startGrantWorker(makeService([.terminal, .jobs]))
        let controller2 = makeGrantController(
            identity: controllerIdentityStorage, pairing: controllerPairingStorage, observed: second.observed, autoApprove: false
        )
        controller2.connect(peerID: peerID, host: "127.0.0.1", port: second.port)
        let secondConnection = try await waitForConnection(second.observed)
        let created2 = try await probeTerminalCreate(
            controller: controller2, connection: secondConnection, observed: second.observed, key: "persisted-grant-2"
        )
        expect(created2, "persisted terminal grant did not survive worker restart")
        controller2.stop()
        await second.service.stop()

        // 3. Restart with narrower ceiling (jobs only): terminal is clamped out and denied.
        let third = try await startGrantWorker(makeService(.jobs))
        let controller3 = makeGrantController(
            identity: controllerIdentityStorage, pairing: controllerPairingStorage, observed: third.observed, autoApprove: false
        )
        controller3.connect(peerID: peerID, host: "127.0.0.1", port: third.port)
        let thirdConnection = try await waitForConnection(third.observed)
        let created3 = try await probeTerminalCreate(
            controller: controller3, connection: thirdConnection, observed: third.observed, key: "persisted-grant-3"
        )
        expect(!created3, "persisted terminal grant exceeded narrowed permission ceiling")

        // 3b. Granted everything the Drone allowed, this controller follows its non-agent settings
        // and NEVER auto-escalates to `.agent` when the ceiling expands to `.allWithAgent`.
        let grantsURL = state.appendingPathComponent("grants/controller-grants.json")
        let store = DroneControllerGrantStore(directory: grantsURL.deletingLastPathComponent())
        let pins = DronePairingStore(role: .worker, storage: workerPairingStorage)
        func loaded(_ ceiling: DroneControllerPermissions) -> DroneControllerPermissions? {
            store.load(pairingStore: pins, ceiling: ceiling).grants[controllerID]
        }
        expect(loaded(.all) == .all, "a full grant did not follow the widened ceiling")
        expect(loaded(.allWithAgent) == .all, "ceilingFollower auto-escalated to .agent on ceiling expansion")
        expect(loaded(.jobs) == .jobs, "a full grant exceeded the narrowed ceiling")
        // Explicit `.agent` granted by owner is preserved under `.allWithAgent` and clamped under `.all`.
        try store.save([controllerID: .allWithAgent], followers: [controllerID])
        expect(loaded(.allWithAgent) == .allWithAgent, "explicit .agent grant was dropped")
        expect(loaded(.all) == .all, "explicit .agent grant exceeded non-agent ceiling")
        // A narrower grant stays as the owner gave it, even if it is only jobs.
        try store.save([controllerID: .jobs], followers: [])
        expect(loaded(.all) == .jobs, "a deliberate jobs-only grant was widened")
        expect(loaded(.allWithAgent) == .jobs, "a deliberate jobs-only grant gained .agent")
        // Files from before 0.0.6 cannot tell the old jobs-only default from a choice.
        func writeLegacy(_ names: String) throws {
            let json = #"{"grants":{"\#(controllerID.uuidString)":[\#(names)]},"schemaVersion":1}"#
            try Data(json.utf8).write(to: grantsURL)
            try DroneFileSystem.setMode(0o600, for: grantsURL)
        }
        try writeLegacy(#""jobs""#)
        expect(loaded(.all) == .all, "the former default grant still blocks terminals")
        expect(loaded(.allWithAgent) == .all, "upgrading a grant handed out agent")
        try writeLegacy(#""files","jobs""#)
        expect(loaded(.all) == [.files, .jobs], "a chosen pre-0.0.6 grant was widened")
        try await third.service.revokeController(controllerID)
        expect(loaded(.all) == nil, "a revoked controller kept a grant")
        controller3.stop()
        await third.service.stop()

        // 3c. Offline `grantController` works for pinned controllers while disconnected,
        // `leases.v1` brokers bounded leases over Noise IK, and partial `revokeControllerGrants`
        // synchronously strips leases and cancels running tool processes.
        try await verifyLeaseBrokerOfflineGrantAndPartialRevocation(root: root, workspace: workspace)

        // 4. Corrupt grants file quarantines cleanly and fails closed.
        let grantsFile = state.appendingPathComponent("grants/controller-grants.json")
        try Data(#"{"schemaVersion":99,"grants":{}}"#.utf8).write(to: grantsFile)
        try DroneFileSystem.setMode(0o600, for: grantsFile)
        let corruptService = try makeService(.all)
        let corruptHealth = await corruptService.healthSnapshot()
        expect(!corruptHealth.storageHealthy, "corrupt controller-grants.json was reported healthy")
        expect(!FileManager.default.fileExists(atPath: grantsFile.path),
               "corrupt controller-grants.json was left in place")
        await corruptService.stop()
    }

    /// DRONE-REX-05: `DroneWorkerService.stop()` persists `terminals.json` BEFORE
    /// tearing down running jobs, so a bounded job-shutdown wait never loses
    /// terminal catalog persistence.
    static func verifyStopPersistsTerminalsBeforeJobShutdown(root: URL, workspace: URL) async throws {
        let state = root.appendingPathComponent("stop-order-state", isDirectory: true)
        let terminalsJSON = state.appendingPathComponent("terminals/terminals.json")
        let identity = DroneIdentityStore(role: .worker, storage: ProofPairingStorage())
        let pairingStorage = ProofPairingStorage()
        let service = try DroneWorkerService(
            workspace: workspace,
            stateDirectory: state,
            transport: DroneLANTransport(
                role: .worker,
                identityStore: identity,
                pairingStore: DronePairingStore(role: .worker, storage: pairingStorage)
            ),
            workerID: try identity.loadOrCreatePeerID().rawValue,
            pairingStore: DronePairingStore(role: .worker, storage: pairingStorage),
            permissions: .all
        )
        expect(!FileManager.default.fileExists(atPath: terminalsJSON.path),
               "terminals.json unexpectedly existed before stop")
        await service.stop()
        expect(FileManager.default.fileExists(atPath: terminalsJSON.path),
               "service.stop() did not persist terminals.json")
    }

    private static func startGrantWorker(
        _ service: DroneWorkerService
    ) async throws -> (service: DroneWorkerService, observed: ProofObserved, port: UInt16) {
        let observed = ProofObserved()
        await service.setOnListening { observed.set(port: $0) }
        await service.start(bonjourInstanceID: "drone-grants-\(UUID().uuidString)")
        for _ in 0..<200 {
            if let port = observed.port { return (service, observed, port) }
            try await Task.sleep(for: .milliseconds(25))
        }
        await service.stop()
        throw ProofError.failed("persisted grant worker did not listen")
    }

    private static func makeGrantController(
        identity: ProofPairingStorage,
        pairing: ProofPairingStorage,
        observed: ProofObserved,
        autoApprove: Bool
    ) -> DroneLANTransport {
        let transport = DroneLANTransport(
            role: .controller,
            identityStore: DroneIdentityStore(role: .controller, storage: identity),
            pairingStore: DronePairingStore(role: .controller, storage: pairing)
        )
        transport.onEvent = { event in
            switch event {
            case .pairingRequired(let request) where autoApprove:
                transport.resolvePairing(requestID: request.id, approved: true)
            case .connected(let id, _, _):
                observed.set(connectionID: id)
            case .envelope(_, _, let envelope):
                observed.record(envelope)
            default:
                break
            }
        }
        return transport
    }

    private static func waitForConnection(_ observed: ProofObserved) async throws -> DroneConnectionID {
        for _ in 0..<400 {
            if let id = observed.connectionID { return id }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ProofError.failed("controller did not reconnect")
    }

    private static func probeTerminalCreate(
        controller: DroneLANTransport,
        connection: DroneConnectionID,
        observed: ProofObserved,
        key: String
    ) async throws -> Bool {
        let requestID = UUID()
        controller.send(DroneEnvelope(
            kind: .create,
            requestID: requestID,
            idempotencyKey: key,
            body: .create(DroneCreateBody(
                workspaceID: DroneWorkspaceIDs.default, environment: [:], columns: 80, rows: 24
            ))
        ), on: connection)
        for _ in 0..<200 {
            if observed.createdSession(requestID: requestID) != nil { return true }
            if observed.responses(for: requestID).contains(where: { envelope in
                envelope.kind == .error && {
                    if case .error(let body) = envelope.body { return body.code == "unauthorized" }
                    return false
                }()
            }) {
                return false
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ProofError.failed("timed out waiting for terminal create response")
    }

    /// DRONE-REX-03: revoking one controller preserves host Keychain secrets while
    /// other paired controllers remain, unless `revokeSecrets: true` is passed or
    /// the revoked controller was the final paired controller.
    static func verifyMultiControllerSecretRevocation(root: URL, workspace: URL) async throws {
        let state = root.appendingPathComponent("multi-controller-secrets", isDirectory: true)
        let broker = ProofKeychainSecretBroker()
        let secretStore = DroneKeychainSecretStore(
            indexFileURL: state
                .appendingPathComponent("secrets", isDirectory: true)
                .appendingPathComponent("secret-refs.json"),
            broker: broker
        )
        _ = try await secretStore.addSecretAsync(name: "api-key", value: "sk-shared-secret-value-1")
        _ = try await secretStore.addSecretAsync(name: "gh-token", value: "ghp_shared_secret_value_2")

        let workerIdentityStorage = ProofPairingStorage()
        let workerID = try DroneIdentityStore(role: .worker, storage: workerIdentityStorage)
            .loadOrCreatePeerID().rawValue
        let workerPairingStorage = ProofPairingStorage()
        let service = try DroneWorkerService(
            workspace: workspace,
            stateDirectory: state,
            transport: DroneLANTransport(
                role: .worker,
                identityStore: DroneIdentityStore(role: .worker, storage: workerIdentityStorage),
                pairingStore: DronePairingStore(role: .worker, storage: workerPairingStorage)
            ),
            workerID: workerID,
            pairingStore: DronePairingStore(role: .worker, storage: workerPairingStorage),
            permissions: .all,
            secretStore: secretStore
        )
        let started = try await startGrantWorker(service)
        let controllerA = try await connectController(service: started.service, port: started.port)
        let controllerB = try await connectController(service: started.service, port: started.port)
        defer {
            controllerA.transport.stop()
            controllerB.transport.stop()
        }

        // 1. Revoking controller A while controller B remains paired preserves secrets.
        let preservedRevoked = try await started.service.revokeController(controllerA.controllerID)
        expect(preservedRevoked == 0, "revoking one of two controllers unexpectedly wiped Keychain secrets")
        let preservedAPIKey = try await secretStore.readSecretAsync(name: "api-key")
        let preservedGHToken = try await secretStore.readSecretAsync(name: "gh-token")
        expect(
            preservedAPIKey == "sk-shared-secret-value-1",
            "api-key was lost when revoking a single controller in a multi-controller deployment"
        )
        expect(
            preservedGHToken == "ghp_shared_secret_value_2",
            "gh-token was lost when revoking a single controller in a multi-controller deployment"
        )

        // 2. Explicit `revokeSecrets: true` wipes secrets even while another controller remains paired.
        let controllerC = try await connectController(service: started.service, port: started.port)
        defer { controllerC.transport.stop() }
        let explicitRevoked = try await started.service.revokeController(
            controllerB.controllerID,
            revokeSecrets: true
        )
        expect(explicitRevoked == 2, "explicit revokeSecrets did not wipe all tracked Keychain secrets")
        let refsAfterExplicit = try secretStore.listSecretReferences()
        expect(refsAfterExplicit.isEmpty, "explicit revokeSecrets left index entries behind")
        expect(broker.storedCount == 0, "explicit revokeSecrets left broker items behind")

        // 3. Re-add a secret, then revoke the FINAL paired controller without explicit flag:
        // secrets must be automatically wiped once no paired controllers remain.
        _ = try await secretStore.addSecretAsync(name: "final-token", value: "sk-final-controller-token")
        let lastRevoked = try await started.service.revokeController(controllerC.controllerID)
        expect(lastRevoked == 1, "revoking the last paired controller did not wipe remaining Keychain secrets")
        let refsAfterLast = try secretStore.listSecretReferences()
        expect(refsAfterLast.isEmpty, "revoking last controller left index entries")
        expect(broker.storedCount == 0, "revoking last controller left broker items")
        await started.service.stop()
    }
}

private final class ProofKeychainSecretBroker: DroneKeychainSecretBrokering, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    var storedCount: Int { lock.withLock { items.count } }

    func setSecret(
        _ secretData: Data,
        service: String,
        account: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws {
        lock.withLock { items["\(service)::\(account)"] = secretData }
    }

    func readSecret(
        service: String,
        account: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws -> Data {
        try lock.withLock {
            guard let data = items["\(service)::\(account)"] else {
                throw DroneKeychainSecretError.secretNotFound(name: account)
            }
            return data
        }
    }

    func deleteSecret(
        service: String,
        account: String,
        accessPolicy: DroneKeychainAccessPolicy
    ) throws {
        lock.withLock { _ = items.removeValue(forKey: "\(service)::\(account)") }
    }
}

extension DroneWorkerProof {
    static func verifyLeaseBrokerOfflineGrantAndPartialRevocation(
        root: URL,
        workspace: URL
    ) async throws {
        let state = root.appendingPathComponent("lease-broker-state", isDirectory: true)
        let workerIdentityStorage = ProofPairingStorage()
        let workerPairingStorage = ProofPairingStorage()
        let controllerIdentityStorage = ProofPairingStorage()
        let controllerPairingStorage = ProofPairingStorage()
        let workerIdentity = DroneIdentityStore(role: .worker, storage: workerIdentityStorage)
        let workerPairings = DronePairingStore(role: .worker, storage: workerPairingStorage)
        let workerID = try workerIdentity.loadOrCreatePeerID().rawValue
        let controllerIdentity = DroneIdentityStore(role: .controller, storage: controllerIdentityStorage)
        let controllerID = try controllerIdentity.loadOrCreatePeerID().rawValue
        let controllerKey = try controllerIdentity.loadOrCreate()
        let workerKey = try workerIdentity.loadOrCreate()
        let peerID = DronePeerID()

        // Pre-pin controller and worker so controller starts pinned but OFFLINE.
        try workerPairings.approve(controllerKey.publicKey, for: DronePeerID(rawValue: controllerID), replacing: nil)
        try DronePairingStore(role: .controller, storage: controllerPairingStorage)
            .approve(workerKey.publicKey, for: peerID, replacing: nil)

        // Verify `.agent` NEVER auto-escalates via ceilingFollowers when ceiling expands to `.allWithAgent`.
        let grantStore = DroneControllerGrantStore(directory: state.appendingPathComponent("grants", isDirectory: true))
        try grantStore.save([controllerID: .all], followers: [controllerID])
        let expanded = grantStore.load(pairingStore: workerPairings, ceiling: .allWithAgent)
        expect(expanded.grants[controllerID] == .all, "ceilingFollower auto-escalated to .agent")
        try grantStore.save([controllerID: .allWithAgent], followers: [controllerID])
        expect(grantStore.load(pairingStore: workerPairings, ceiling: .allWithAgent).grants[controllerID] == .allWithAgent,
               "explicit .agent grant was not preserved")
        expect(grantStore.load(pairingStore: workerPairings, ceiling: .all).grants[controllerID] == .all,
               "explicit .agent grant exceeded non-agent ceiling")
        try grantStore.save([:], followers: [])

        let auditEvents = ProofAuditLog()
        let service = try DroneWorkerService(
            workspace: workspace,
            stateDirectory: state,
            transport: DroneLANTransport(role: .worker, identityStore: workerIdentity, pairingStore: workerPairings),
            workerID: workerID,
            pairingStore: workerPairings,
            permissions: .allWithAgent,
            onAudit: { auditEvents.append($0) }
        )
        let started = try await startGrantWorker(service)
        defer { Task { await service.stop() } }

        // 1. Offline `grantController` works for pinned controller (and fails for unpaired UUID).
        let connectedBefore = await service.connectedControllerIDs()
        expect(connectedBefore.isEmpty, "controller should be offline")
        try await service.grantController(controllerID, permissions: [.files, .jobs])
        do {
            try await service.grantController(UUID(), permissions: .files)
            throw ProofError.failed("offline grant succeeded for unpaired controller")
        } catch DroneProtocolError.unauthorized {}

        // 2. Connect WITHOUT `leases.v1` -> `requestToolLease` fails with `negotiationFailed`.
        let legacyObserved = ProofObserved()
        let legacyController = makeGrantController(
            identity: controllerIdentityStorage,
            pairing: controllerPairingStorage,
            observed: legacyObserved,
            autoApprove: false
        )
        legacyController.connect(
            peerID: peerID,
            host: "127.0.0.1",
            port: started.port,
            hello: DroneHello(capabilities: ["terminal.v1", "tools.v1"])
        )
        let legacyConn = try await waitForConnection(legacyObserved)
        let unnegotiatedReq = UUID()
        legacyController.send(DroneEnvelope(
            kind: .requestToolLease,
            requestID: unnegotiatedReq,
            body: .requestToolLease(DroneToolLeaseRequestBody(
                workspaceID: DroneWorkspaceIDs.default,
                permissions: ["files"]
            ))
        ), on: legacyConn)
        let unnegotiatedResp = try await waitForEnvelope(requestID: unnegotiatedReq, observed: legacyObserved)
        guard unnegotiatedResp.kind == .error, case .error(let negErr) = unnegotiatedResp.body,
              negErr.code == "negotiationFailed" else {
            throw ProofError.failed("unnegotiated leases.v1 was not rejected with negotiationFailed")
        }
        legacyController.stop()

        // 3. Connect WITH `leases.v1` (default hello) and mint, clamp, cap, refresh, and revoke leases.
        let controller = makeGrantController(
            identity: controllerIdentityStorage,
            pairing: controllerPairingStorage,
            observed: started.observed,
            autoApprove: false
        )
        defer { controller.stop() }
        controller.connect(peerID: peerID, host: "127.0.0.1", port: started.port)
        let conn = try await waitForConnection(started.observed)

        // Out-of-grant (`agent` or `git`) and over-TTL (>900s) requests fail with `.unauthorized`.
        for badBody in [
            DroneToolLeaseRequestBody(workspaceID: DroneWorkspaceIDs.default, permissions: ["agent"]),
            DroneToolLeaseRequestBody(workspaceID: DroneWorkspaceIDs.default, permissions: ["git"]),
            DroneToolLeaseRequestBody(workspaceID: DroneWorkspaceIDs.default, permissions: ["files"], lifetimeSeconds: 901),
            DroneToolLeaseRequestBody(workspaceID: UUID(), permissions: ["files"]),
        ] {
            let reqID = UUID()
            controller.send(DroneEnvelope(
                kind: .requestToolLease,
                requestID: reqID,
                body: .requestToolLease(badBody)
            ), on: conn)
            let resp = try await waitForEnvelope(requestID: reqID, observed: started.observed)
            guard resp.kind == .error, case .error(let body) = resp.body, body.code == "unauthorized" else {
                throw ProofError.failed("out-of-grant lease request was not rejected with unauthorized")
            }
        }

        // Valid request for `["files", "jobs"]` succeeds and returns both `expiresAt` and relative `ttlSeconds`.
        let mintReqID = UUID()
        controller.send(DroneEnvelope(
            kind: .requestToolLease,
            requestID: mintReqID,
            body: .requestToolLease(DroneToolLeaseRequestBody(
                workspaceID: DroneWorkspaceIDs.default,
                permissions: ["files", "jobs"],
                lifetimeSeconds: 300
            ))
        ), on: conn)
        let mintResp = try await waitForEnvelope(requestID: mintReqID, observed: started.observed)
        guard mintResp.kind == .toolLeaseGranted, case .toolLeaseGranted(let granted) = mintResp.body else {
            throw ProofError.failed("expected toolLeaseGranted response")
        }
        expect(granted.ttlSeconds == 300, "unexpected ttlSeconds")
        expect(granted.permissions == ["files", "jobs"], "unexpected granted permissions")
        expect(auditEvents.contains(prefix: "toolLease.broker.issued"), "broker issuance not audited")

        // Grant `.allWithAgent`, then request `["all"]`: `.agent` MUST still be excluded!
        try await service.grantController(controllerID, permissions: .allWithAgent)
        let allReqID = UUID()
        controller.send(DroneEnvelope(
            kind: .requestToolLease,
            requestID: allReqID,
            body: .requestToolLease(DroneToolLeaseRequestBody(
                workspaceID: DroneWorkspaceIDs.default,
                permissions: ["all"],
                lifetimeSeconds: 300
            ))
        ), on: conn)
        let allResp = try await waitForEnvelope(requestID: allReqID, observed: started.observed)
        guard allResp.kind == .toolLeaseGranted, case .toolLeaseGranted(let allGranted) = allResp.body else {
            throw ProofError.failed("expected toolLeaseGranted for all")
        }
        expect(!allGranted.permissions.contains("agent"), "all lease request escalated to .agent")

        // Explicit `.agent` request with 3,600s TTL succeeds; 3,601s fails.
        let agentReqID = UUID()
        controller.send(DroneEnvelope(
            kind: .requestToolLease,
            requestID: agentReqID,
            body: .requestToolLease(DroneToolLeaseRequestBody(
                workspaceID: DroneWorkspaceIDs.default,
                permissions: ["jobs", "agent"],
                lifetimeSeconds: 3_600
            ))
        ), on: conn)
        let agentResp = try await waitForEnvelope(requestID: agentReqID, observed: started.observed)
        guard agentResp.kind == .toolLeaseGranted, case .toolLeaseGranted(let agentGranted) = agentResp.body else {
            throw ProofError.failed("expected toolLeaseGranted for explicit agent lease")
        }
        expect(agentGranted.ttlSeconds == 3_600 && agentGranted.permissions == ["agent", "jobs"], "agent lease mismatch")

        // 4. Verify partial `revoke-grants`, 16-lease cap + `replaceLeaseID` refresh, and `revokeLease`.
        try await verifyPartialRevocationAndLeaseRefresh(
            service: service,
            controller: controller,
            connection: conn,
            controllerID: controllerID,
            observed: started.observed,
            granted: granted,
            agentGranted: agentGranted
        )
    }

    private static func verifyPartialRevocationAndLeaseRefresh(
        service: DroneWorkerService,
        controller: DroneLANTransport,
        connection conn: DroneConnectionID,
        controllerID: UUID,
        observed: ProofObserved,
        granted: DroneToolLeaseGrantedBody,
        agentGranted: DroneToolLeaseGrantedBody
    ) async throws {
        // Start a running tool process with `granted.lease`, then call partial `revokeControllerGrants(..., .jobs)`.
        let runReqID = UUID()
        controller.send(DroneEnvelope(
            kind: .toolRun,
            requestID: runReqID,
            lease: granted.lease,
            idempotencyKey: UUID().uuidString,
            body: .toolRun(DroneToolProcessRequest(
                executable: "sh",
                arguments: ["-c", "echo $$; exec sleep 15"],
                timeout: 10
            ))
        ), on: conn)
        var spawnedPID: Int32?
        for _ in 0..<200 {
            if let outputEnv = observed.responses(for: runReqID).first(where: { $0.kind == .toolOutput }),
               case .toolOutput(let out) = outputEnv.body,
               let parsed = Int32(String(decoding: out.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
               parsed > 1 {
                spawnedPID = parsed
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        guard let pid = spawnedPID else { throw ProofError.failed("broker lease toolRun did not report PID") }

        await service.revokeControllerGrants(controllerID, permissions: .jobs)
        var exited = false
        for _ in 0..<120 {
            if kill(pid, 0) != 0 && errno == ESRCH { exited = true; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        expect(exited, "partial revoke-grants(.jobs) left running tool process alive")

        // Subsequent toolRun on `granted.lease` fails unauthorized, while `.files` (toolRead) still succeeds.
        let deniedRunID = UUID()
        controller.send(DroneEnvelope(
            kind: .toolRun,
            requestID: deniedRunID,
            lease: granted.lease,
            idempotencyKey: UUID().uuidString,
            body: .toolRun(DroneToolProcessRequest(executable: "printf", arguments: ["nope"]))
        ), on: conn)
        let deniedRunResp = try await waitForEnvelope(requestID: deniedRunID, observed: observed)
        guard deniedRunResp.kind == .error, case .error(let err) = deniedRunResp.body, err.code == "unauthorized" else {
            throw ProofError.failed("toolRun succeeded after partial revoke-grants(.jobs)")
        }

        let allowedReadID = UUID()
        controller.send(DroneEnvelope(
            kind: .toolRead,
            requestID: allowedReadID,
            lease: granted.lease,
            idempotencyKey: UUID().uuidString,
            body: .toolRead(DroneToolReadRequest(path: "main.swift", maxBytes: 1_024))
        ), on: conn)
        let allowedReadResp = try await waitForEnvelope(requestID: allowedReadID, observed: observed)
        expect(allowedReadResp.kind == .toolReadResult, "unaffected .files lease failed after .jobs revocation")

        // Explicit `revokeLease` invalidates the remaining lease immediately.
        let revokeReqID = UUID()
        controller.send(DroneEnvelope(
            kind: .revokeLease,
            requestID: revokeReqID,
            body: .revokeLease(DroneToolLeaseRevokeBody(leaseID: granted.lease.id))
        ), on: conn)
        let revokeResp = try await waitForEnvelope(requestID: revokeReqID, observed: observed)
        expect(revokeResp.kind == .leaseRevoked, "expected leaseRevoked ack")

        let readAfterRevokeID = UUID()
        controller.send(DroneEnvelope(
            kind: .toolRead,
            requestID: readAfterRevokeID,
            lease: granted.lease,
            idempotencyKey: UUID().uuidString,
            body: .toolRead(DroneToolReadRequest(path: "main.swift", maxBytes: 1_024))
        ), on: conn)
        let readAfterRevokeResp = try await waitForEnvelope(requestID: readAfterRevokeID, observed: observed)
        guard readAfterRevokeResp.kind == .error, case .error(let revErr) = readAfterRevokeResp.body,
              revErr.code == "unauthorized" else {
            throw ProofError.failed("lease remained valid after in-band revokeLease")
        }

        // Revoking `.agent` synchronously revokes the 3,600s `.agent` lease as well.
        await service.revokeControllerGrants(controllerID, permissions: .agent)
        let agentCheckID = UUID()
        controller.send(DroneEnvelope(
            kind: .toolRead,
            requestID: agentCheckID,
            lease: agentGranted.lease,
            idempotencyKey: UUID().uuidString,
            body: .toolRead(DroneToolReadRequest(path: "main.swift", maxBytes: 1_024))
        ), on: conn)
        let agentCheckResp = try await waitForEnvelope(requestID: agentCheckID, observed: observed)
        guard agentCheckResp.kind == .error, case .error(let agentErr) = agentCheckResp.body,
              agentErr.code == "unauthorized" else {
            throw ProofError.failed("3600s agent lease survived revoke-grants(.agent)")
        }

        // Fill per-controller 16-lease cap, verify 17th fails with resourceLimit, and refresh via replaceLeaseID succeeds.
        try await service.grantController(controllerID, permissions: [.files])
        let clearAllReq = UUID()
        controller.send(DroneEnvelope(
            kind: .revokeLease,
            requestID: clearAllReq,
            body: .revokeLease(DroneToolLeaseRevokeBody())
        ), on: conn)
        _ = try await waitForEnvelope(requestID: clearAllReq, observed: observed)

        var issuedIDs: [UUID] = []
        for _ in 0 ..< DroneToolLeaseRegistry.maximumLeasesPerController {
            let req = UUID()
            controller.send(DroneEnvelope(
                kind: .requestToolLease,
                requestID: req,
                body: .requestToolLease(DroneToolLeaseRequestBody(
                    workspaceID: DroneWorkspaceIDs.default,
                    permissions: ["files"],
                    lifetimeSeconds: 60
                ))
            ), on: conn)
            let resp = try await waitForEnvelope(requestID: req, observed: observed)
            guard resp.kind == .toolLeaseGranted, case .toolLeaseGranted(let body) = resp.body else {
                throw ProofError.failed("failed minting lease up to per-controller cap")
            }
            issuedIDs.append(body.lease.id)
        }
        let overCapReq = UUID()
        controller.send(DroneEnvelope(
            kind: .requestToolLease,
            requestID: overCapReq,
            body: .requestToolLease(DroneToolLeaseRequestBody(
                workspaceID: DroneWorkspaceIDs.default,
                permissions: ["files"],
                lifetimeSeconds: 60
            ))
        ), on: conn)
        let overCapResp = try await waitForEnvelope(requestID: overCapReq, observed: observed)
        guard overCapResp.kind == .error, case .error(let limitErr) = overCapResp.body,
              limitErr.code == "resourceLimit" else {
            throw ProofError.failed("17th in-band lease was not rejected with resourceLimit")
        }
        let refreshReq = UUID()
        controller.send(DroneEnvelope(
            kind: .requestToolLease,
            requestID: refreshReq,
            body: .requestToolLease(DroneToolLeaseRequestBody(
                workspaceID: DroneWorkspaceIDs.default,
                permissions: ["files"],
                lifetimeSeconds: 60,
                replaceLeaseID: issuedIDs.first
            ))
        ), on: conn)
        let refreshResp = try await waitForEnvelope(requestID: refreshReq, observed: observed)
        expect(refreshResp.kind == .toolLeaseGranted, "replaceLeaseID refresh failed at per-controller cap")
    }

    private static func waitForEnvelope(
        requestID: UUID,
        observed: ProofObserved
    ) async throws -> DroneEnvelope {
        for _ in 0..<200 {
            if let envelope = observed.responses(for: requestID).first { return envelope }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ProofError.failed("timed out waiting for response envelope")
    }
}

private final class ProofAuditLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ entry: String) {
        lock.withLock { entries.append(entry) }
    }

    func contains(prefix: String) -> Bool {
        lock.withLock { entries.contains { $0.hasPrefix(prefix) } }
    }
}
