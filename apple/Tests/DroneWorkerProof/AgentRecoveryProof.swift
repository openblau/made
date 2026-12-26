import Foundation

extension DroneWorkerProof {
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
