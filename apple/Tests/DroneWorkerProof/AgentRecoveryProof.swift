import Foundation

extension DroneWorkerProof {
    static func expectProcessStopped(_ pid: Int32) async throws {
        for _ in 0..<120 {
            if kill(pid, 0) == -1 && errno == ESRCH { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ProofError.failed("owned process survived cancellation/shutdown")
    }

    static func verifyAgentRecovery(in root: URL, workspace: URL) async throws {
        let state = root.appendingPathComponent("recovery-fixture")
        let catalog = try DroneAgentRecoveryCatalog(directory: state)
        let file = state.appendingPathComponent("agent-sessions.json")
        guard let tmux = try? DroneAgentTmuxRunner() else { return }
        let executable = state.appendingPathComponent("claude")
        try DroneFileSystem.writeAtomically(Data("#!/bin/sh\nexec /bin/sleep 60\n".utf8), to: executable, mode: 0o700)
        let registry = try DroneAgentHarnessRegistry(searchPaths: [state.path])
        let owner = UUID()
        let session = DroneSessionID()
        let grant = DroneAgentGrantContext(controllerID: owner, grantedPermissions: .agent)
        let create = DroneCreateBody(workspaceID: UUID(), environment: [:], columns: 80, rows: 24, harness: "claude-code",
                                     templateVariables: ["prompt": "private-recovery-fixture"])
        let request = try DroneAgentLaunchRequest(from: create, workingDirectory: workspace, jobId: session.rawValue.uuidString)
        let before = try DroneAgentSessionManager(registry: registry, quotaGate: DroneAgentQuotaGate(), tmux: tmux)
        let snapshot = try await before.launch(request, grant: grant)
        defer { try? tmux.terminate(target: snapshot.tmuxTarget, environment: ["PATH": "/usr/bin:/bin:/opt/homebrew/bin"]) }
        guard let identity = try await before.recoveryIdentity(for: snapshot.jobId) else { throw DroneWorkerError.invalidResponse }
        let record = try DroneSavedAgent(sessionID: session, controllerID: owner, workspaceID: create.workspaceID, workspaceKey: nil,
                                         workingDirectory: workspace.path, harness: "claude-code", started: snapshot.startedAt,
                                         deadline: snapshot.deadlineAt, server: identity, references: [:],
                                         secretTag: catalog.tag([String: String](), domain: "secrets"), createKey: "fixture",
                                         createTag: catalog.tag(create, domain: "create"), harvest: nil, preserveEscapes: false)
        try await catalog.save(record)
        let raw = try Data(contentsOf: file)
        expect(DroneFileSystem.hasMode(file, mode: 0o600), "owner-only agent catalog")
        expect(raw.range(of: Data("private-recovery-fixture".utf8)) == nil, "prompt entered agent catalog")
        let reopened = try DroneAgentRecoveryCatalog(directory: state)
        let match = try await reopened.match(owner: owner, key: "fixture", request: create)
        expect(match == session, "saved agent idempotency key lost")
        let after = try DroneAgentSessionManager(registry: registry, quotaGate: DroneAgentQuotaGate(), tmux: tmux)
        let adopted = try await after.adopt(record, grant: grant)
        expect(adopted == .running, "detached agent did not survive manager replacement")
        let verifiedIdentity = try await after.recoveryIdentity(for: snapshot.jobId)
        expect(verifiedIdentity == identity, "adoption replaced the running tmux process")
        _ = try await after.cancel(jobId: snapshot.jobId, controllerID: owner)
        let future = Data(#"{"schemaVersion":7,"sessions":{"unknown":true}}"#.utf8)
        try DroneFileSystem.writeAtomically(future, to: file, mode: 0o600)
        do { _ = try DroneAgentRecoveryCatalog(directory: state); throw DroneWorkerError.invalidResponse } catch DroneWorkerError.unsupportedControlVersion {}
        let untouched = try Data(contentsOf: file)
        expect(untouched == future, "downgrade modified a future agent catalog")
    }
}

extension DroneWorkerProof {
    static func verifyLiveReload(paths: DronePaths, service: DroneWorkerService, port: UInt16, unaffected: UUID,
                                 run: ([String]) async throws -> Int32) async throws {
        let restricted = try await connectController(service: service, port: port)
        defer { restricted.transport.stop() }
        let grant = try await run(["grant", restricted.controllerID.uuidString, "jobs"])
        expect(grant == 0, "could not seed reload grants")
        var configuration = DroneWorkerConfiguration(workspace: paths.workspace?.path, permissions: ["terminal"], displayName: "Reload fixture")
        try configuration.save(to: paths)
        let harnesses = paths.configuration.appendingPathComponent("harnesses.json")
        try DroneFileSystem.writeAtomically(Data("{".utf8), to: harnesses, mode: 0o600)
        let invalid = try await run(["config", "reload", "--quiet"])
        expect(invalid != 0, "invalid harness definitions were accepted during live reload")
        let initial = await service.connectedControllerIDs()
        expect(initial.contains(unaffected) && initial.contains(restricted.controllerID), "invalid configuration disconnected a Pilot")
        try FileManager.default.removeItem(at: harnesses)
        let valid = try await run(["config", "reload", "--quiet"])
        expect(valid == 0, "valid configuration failed to reload")
        for _ in 0..<100 {
            if !(await service.connectedControllerIDs()).contains(restricted.controllerID) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let remaining = await service.connectedControllerIDs()
        expect(remaining.contains(unaffected) && !remaining.contains(restricted.controllerID), "configuration reload failed to isolate the revoked controller")
        configuration.permissions = ["terminal", "jobs", "files", "git", "agent"]
        try configuration.save(to: paths)
        let restored = try await run(["config", "reload", "--quiet"])
        expect(restored == 0, "reload did not restore the permission ceiling")
    }
}
