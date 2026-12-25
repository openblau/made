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

        // 3b. Granted everything the Drone allowed, this controller follows its settings.
        let grantsURL = state.appendingPathComponent("grants/controller-grants.json")
        let store = DroneControllerGrantStore(directory: grantsURL.deletingLastPathComponent())
        let pins = DronePairingStore(role: .worker, storage: workerPairingStorage)
        func loaded(_ ceiling: DroneControllerPermissions) -> DroneControllerPermissions? {
            store.load(pairingStore: pins, ceiling: ceiling).grants[controllerID]
        }
        expect(loaded(.all) == .all, "a full grant did not follow the widened ceiling")
        expect(loaded(.jobs) == .jobs, "a full grant exceeded the narrowed ceiling")
        // A narrower grant stays as the owner gave it, even if it is only jobs.
        try store.save([controllerID: .jobs], followers: [])
        expect(loaded(.all) == .jobs, "a deliberate jobs-only grant was widened")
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
}
