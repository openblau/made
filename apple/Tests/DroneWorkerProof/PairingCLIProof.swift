import Foundation

extension DroneWorkerProof {
    /// Exercise the interactive CLI against a temporary daemon while a different
    /// controller is connected. Cancel after worker approval, then pair again.
    static func verifyPairCLI(service: DroneWorkerService, port: UInt16, workspace: URL, pins: ProofPairingStorage) async throws {
        guard let index = CommandLine.arguments.firstIndex(of: "--proof-cli"),
              CommandLine.arguments.indices.contains(index + 1) else { throw ProofError.failed("CLI missing") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pair-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let environment = [
            "PATH": "/usr/bin:/bin", "HOME": root.path,
            "BLAU_DRONE_ROOT": root.path, "BLAU_DRONE_WORKSPACE": workspace.path,
        ]
        let paths = DronePaths(environment: environment)
        let daemon = try DroneDaemon(paths: paths, workerService: service)
        try daemon.startControlListener()
        defer { daemon.stopControlListener() }
        try Data("drone-AABBCCDD-0000-4000-8000-000000000001".utf8)
            .write(to: paths.configuration.appendingPathComponent("bonjour-id"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[index + 1])
        process.environment = environment
        process.arguments = ["pair", "--grant", "jobs"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        let identity = DroneIdentityStore(role: .controller, storage: ProofPairingStorage())
        let controllerID = try identity.loadOrCreatePeerID().rawValue
        let controllerPins = DronePairingStore(role: .controller, storage: ProofPairingStorage())
        let peer = DronePeerID()
        let store = DroneControllerGrantStore(directory: workspace.deletingLastPathComponent().appendingPathComponent("state/grants"))
        func grants() -> DroneControllerPermissions? {
            store.load(pairingStore: DronePairingStore(role: .worker, storage: pins), ceiling: .all).grants[controllerID]
        }

        for cancel in [true, false] {
            let pilot = DroneLANTransport(role: .controller, identityStore: identity, pairingStore: controllerPins)
            defer { pilot.stop() }
            pilot.onEvent = { [weak pilot] event in
                if case .pairingRequired(let request) = event, !cancel {
                    pilot?.resolvePairing(requestID: request.id, approved: true)
                }
            }
            pilot.pair(peerID: peer, host: "127.0.0.1", port: port)
            try await waitForPairing { !(await service.approvalSummaries()).isEmpty }
            guard let request = await service.approvalSummaries().first else { throw ProofError.failed("missing CLI request") }
            try input.fileHandleForWriting.write(contentsOf: Data("y\n".utf8))
            if cancel {
                try await waitForPairing { await service.pairingProgress()[request.requestID] == .waitingForPilot }
                expect(process.isRunning && grants() == nil, "unrelated Pilot completed pairing")
                pilot.stop()
                try await waitForPairing { await service.pairingProgress()[request.requestID] == nil }
            } else {
                try await waitForPairing { !process.isRunning }
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                expect(process.terminationStatus == 0 && text.contains("Drone AABBCCDD"), "CLI omitted saved Mac ID")
                expect(text.contains("Pairing ended") && text.contains("Paired and granted (jobs)"), "CLI lost the retry")
                expect(grants() == .jobs, "CLI failed to persist exactly the jobs grant")
            }
        }
    }

    private static func waitForPairing(_ ready: () async -> Bool) async throws {
        for _ in 0..<500 {
            if await ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw ProofError.failed("timed out waiting for CLI pairing")
    }
}
