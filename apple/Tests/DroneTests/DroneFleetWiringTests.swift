import CryptoKit
import Foundation
import Testing

@Suite("Drone Fleet End-to-End Wiring Regressions")
struct DroneFleetWiringTests {
    @Test("DroneCreateBody templateVariables resolve all built-in harnesses over the wire")
    func createBodyTemplateVariablesResolveBuiltInHarnesses() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-wiring-harness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let binDir = root.appendingPathComponent("bin", isDirectory: true)
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let claudeBin = binDir.appendingPathComponent("claude")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: claudeBin)
        _ = chmod(claudeBin.path, 0o755)

        let body = DroneCreateBody(
            workspaceID: DroneWorkspaceIDs.default,
            environment: ["TERM": "xterm-256color"],
            columns: 120,
            rows: 40,
            harness: DroneKnownHarness.claudeCode.rawValue,
            templateVariables: ["prompt": "summarize the diff"]
        )
        let envelope = DroneEnvelope(
            kind: .create,
            requestID: UUID(),
            idempotencyKey: "wiring-template-vars",
            body: .create(body)
        )
        let decoded = try DroneProtocolCodec.decode(DroneProtocolCodec.encode(envelope))
        guard case .create(let wireBody) = decoded.body else {
            Issue.record("Expected create body")
            return
        }
        #expect(wireBody.templateVariables == ["prompt": "summarize the diff"])

        let registry = try DroneAgentHarnessRegistry(searchPaths: [binDir.path])
        let grant = DroneAgentGrantContext(controllerID: UUID(), grantedPermissions: .agent, expiresAt: nil)
        let resolved = try registry.resolveCreate(wireBody, workingDirectory: workDir, grant: grant)
        #expect(resolved.arguments == ["--print", "summarize the diff"])

        let launchRequest = try DroneAgentLaunchRequest(from: wireBody, workingDirectory: workDir, jobId: "job-1")
        #expect(launchRequest.templateVariables == ["prompt": "summarize the diff"])

        let invalidWithoutHarness = DroneCreateBody(
            workspaceID: DroneWorkspaceIDs.default,
            environment: [:],
            columns: 80,
            rows: 24,
            templateVariables: ["prompt": "missing harness"]
        )
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneAuthorization.validateCreateFields(invalidWithoutHarness)
        }
    }

    @Test("Noise IK handshake negotiates fleet.v1 along with worker-advertised agent and harness capabilities")
    func handshakeNegotiatesFleetAndWorkerAdvertisedCapabilities() throws {
        let controllerKey = Curve25519.KeyAgreement.PrivateKey()
        let workerKey = Curve25519.KeyAgreement.PrivateKey()
        let started = try DroneHandshake.start(
            localKey: controllerKey,
            pinnedWorkerKey: workerKey.publicKey,
            hello: DroneHello(capabilities: DroneProtocol.supportedCapabilities)
        )
        let workerHello = DroneHello(capabilities: DroneProtocol.supportedCapabilities + [
            DroneProtocol.agentCapability,
            "harness:claude-code",
            "harness:codex",
            "unsolicited.invalid",
        ])
        let accepted = try DroneHandshake.accept(
            localKey: workerKey,
            pinnedControllerKey: controllerKey.publicKey,
            message: started.message,
            hello: workerHello
        )
        let completed = try started.pending.receive(accepted.response)
        #expect(completed.peerHello.capabilities.contains("fleet.v1"))
        #expect(completed.peerHello.capabilities.contains("agent.v1"))
        #expect(completed.peerHello.capabilities.contains("harness:claude-code"))
        #expect(completed.peerHello.capabilities.contains("harness:codex"))
        #expect(!completed.peerHello.capabilities.contains("unsolicited.invalid"))
    }

    @Test("Wire benchmark verifies streaming SHA-256 over .benchmarkProbe / .benchmarkAck envelopes")
    func wireBenchmarkVerifiesPayloadSHA256() async throws {
        let responder = DroneBenchmarkResponder()
        let benchmarker = DroneThroughputBenchmarker(
            probeByteCount: 512 * 1_024,
            chunkByteCount: 256 * 1_024
        )
        let result = try await benchmarker.runOverEnvelope { envelope in
            try await responder.handleEnvelope(envelope)
        }
        #expect(result.throughputMbps > 0)

        let tamperedResponder = DroneBenchmarkResponder()
        await #expect(throws: DroneThroughputBenchmarkError.self) {
            _ = try await benchmarker.runOverEnvelope { envelope in
                let response = try await tamperedResponder.handleEnvelope(envelope)
                guard case .benchmarkAck(let ack) = response.body, ack.complete else { return response }
                let badAck = DroneBenchmarkProbeAck(
                    probeId: ack.probeId,
                    chunkIndex: ack.chunkIndex,
                    receivedBytes: ack.receivedBytes,
                    totalReceivedBytes: ack.totalReceivedBytes,
                    complete: true,
                    serverProcessingMs: ack.serverProcessingMs,
                    payloadSHA256: String(repeating: "0", count: 64)
                )
                return DroneEnvelope(kind: .benchmarkAck, requestID: response.requestID, body: .benchmarkAck(badAck))
            }
        }
    }

    @Test("Harvest ownership persists across restart, fails closed, and rejects malformed patterns at create")
    func harvestOwnershipPersistsAndFailsClosed() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-wiring-harvest-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("work", isDirectory: true)
        let staging = root.appendingPathComponent("harvest", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("artifact-bytes\n".utf8).write(to: workspace.appendingPathComponent("report.txt"))
        let ownerA = UUID()
        let ownerB = UUID()

        let manager = DroneHarvestManager(stagingRoot: staging)
        _ = try await manager.harvest(
            workspaceRoot: workspace,
            workspaceId: "ws-harvest",
            jobId: "job-owner-check",
            spec: DroneHarvestSpec(patterns: ["report.txt"]),
            ownerControllerId: ownerA
        )

        // Fresh manager instance simulates droned restart with empty in-memory caches.
        let restarted = DroneHarvestManager(stagingRoot: staging)
        #expect(await restarted.authorizesController(ownerA, workspaceId: "ws-harvest", jobId: "job-owner-check"))
        #expect(!(await restarted.authorizesController(ownerB, workspaceId: "ws-harvest", jobId: "job-owner-check")))
        #expect(!(await restarted.authorizesController(ownerA, workspaceId: "ws-harvest", jobId: "missing-job")))

        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneToolValidation.validate(harvest: DroneHarvestSpec(patterns: ["a/***"]))
        }
        #expect(throws: DroneProtocolError.malformedMessage) {
            try DroneToolValidation.validate(harvest: DroneHarvestSpec(patterns: [String(repeating: "*a", count: 17)]))
        }
    }

    @Test("Secret scrubber strips lowercase and uppercase hex-encoded secret leaks")
    func secretScrubberStripsHexVariants() {
        let secret = "sk-hex-secret-42"
        let lowerHex = secret.utf8.map { String(format: "%02x", $0) }.joined()
        let upperHex = lowerHex.uppercased()
        let scrubber = DroneSecretScrubber(secretValues: [secret])

        let input = "safe-1\nlower=\(lowerHex)\nsafe-2\nupper=\(upperHex)\nsafe-3\n"
        let scrubbed = scrubber.scrubText(input)
        #expect(scrubbed == "safe-1\nsafe-2\nsafe-3\n")
        #expect(!scrubbed.contains(lowerHex))
        #expect(!scrubbed.contains(upperHex))
    }

    @Test("Workspace ID validation rejects trailing dot/.lock and CLI/paths persist --port / BLAU_DRONE_PORT")
    func workspaceValidationAndPortConfig() throws {
        #expect(throws: DroneProtocolError.invalidIdentifier) {
            try DroneToolValidation.validate(workspaceId: "ws.")
        }
        #expect(throws: DroneProtocolError.invalidIdentifier) {
            try DroneToolValidation.validate(workspaceId: "ws.lock")
        }

        let paths = DronePaths(environment: ["BLAU_DRONE_PORT": "9443"])
        #expect(paths.listenPort == 9443)
        #expect(paths.daemonEnvironment["BLAU_DRONE_PORT"] == "9443")
        #expect(throws: DroneWorkerError.unsafeFile) {
            _ = try paths.workspaceDirectory(for: "ws.lock")
        }

        let setup = try DroneSetupOptions.parse(["--port", "9443", "--no-pair", "--yes"])
        #expect(setup.port == 9443)
        let install = try DroneInstallOptions.parse(["--port=9444"])
        #expect(install.port == 9444)
        #expect(throws: DroneWorkerError.invalidArguments) {
            _ = try DroneSetupOptions.parse(["--port", "0"])
        }

        let summary = DroneControlBenchmarkSummary(
            latencyMs: 1.5,
            throughputMbps: 820,
            linkClass: "local",
            measuredAt: Date(),
            expiresAt: Date().addingTimeInterval(3600),
            probeBytes: 4 * 1_024 * 1_024
        )
        let cliResult = DroneCLIBenchmarkResult.from(
            summary: summary,
            probeMode: "control",
            probeBytes: 64 * 1_024 * 1_024
        )
        #expect(cliResult.probeBytes == 4 * 1_024 * 1_024)
    }
}
