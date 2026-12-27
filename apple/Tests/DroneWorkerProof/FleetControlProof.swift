import Foundation

extension DroneWorkerProof {
    @MainActor static func verifyFleetCLI(service: DroneWorkerService, workerID: UUID) async throws {
        // Both Unix sockets must fit Darwin's sockaddr_un. This directory is
        // also the child CLI's Foundation home, keeping live Pilot state separate.
        let home = URL(fileURLWithPath: "/tmp/made-fleet-" + UUID().uuidString.prefix(12), isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let repo = home.appendingPathComponent("checkout", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
        try Data("fleet proof\n".utf8).write(to: repo.appendingPathComponent("sample.txt"))
        try runProcess("/usr/bin/git", ["init", "-q"], directory: repo)
        try runProcess("/usr/bin/git", ["add", "sample.txt"], directory: repo)
        try runProcess("/usr/bin/git", ["-c", "user.name=Fixture", "-c", "user.email=fixture@localhost", "commit", "-qm", "fixture"], directory: repo)
        let observed = ProofObserved()
        await service.setOnListening { observed.set(port: $0) }
        await service.start(bonjourInstanceID: "fleet-proof-" + UUID().uuidString)
        do {
            let deadline = ContinuousClock.now + .seconds(15)
            while observed.port == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            guard let port = observed.port else { throw ProofError.failed("fleet worker did not listen") }
            let factory = DroneLANTransportFactory(
                identityStore: DroneIdentityStore(role: .controller, storage: ProofPairingStorage()),
                pairingStore: DronePairingStore(role: .controller, storage: ProofPairingStorage()))
            let store = DroneStore(persistence: DroneRegistryPersistence(url: home.appendingPathComponent("pilot.json")),
                                   transport: factory, discovery: DroneDiscovery(allowsNetwork: false))
            let id = try store.addManual(name: "Fixture", host: "127.0.0.1", port: String(port))
            store.start()
            defer { store.stop() }
            while store.states[id]?.isConnected != true, ContinuousClock.now < deadline {
                for request in store.pairingRequests.values { store.resolvePairing(requestID: request.id, approved: true) }
                for request in await service.approvalSummaries() { await service.resolvePairing(requestID: request.requestID, approved: true) }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard id != workerID, store.toolTransport(for: id)?.authenticatedDroneID == workerID else {
                throw ProofError.failed("manual record did not receive the authenticated worker identity")
            }
            // Manual pin approval does not grant Git, file, or job execution.
            // Exercise the worker owner's normal grant path before requesting leases.
            try await service.grantController(store.authenticatedControllerID, permissions: [.files, .jobs, .git])
            let coordinator = PilotFleetCoordinator(store: store)
            try coordinator.start(directory: home.appendingPathComponent(".pilot"))
            defer { coordinator.stop() }
            try await exerciseFleetCLI(home: home, repo: repo)
        } catch {
            await service.stop()
            throw error
        }
        await service.stop()
    }

    static func runCLI(_ executable: String, arguments: [String], root: URL) async throws -> ProofCLIResult {
        try await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = [
                "PATH": "/usr/bin:/bin", "HOME": root.path, "CFFIXED_USER_HOME": root.path,
                "TMPDIR": FileManager.default.temporaryDirectory.path, "BLAU_DRONE_ROOT": root.path,
            ]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return ProofCLIResult(status: process.terminationStatus, output: bytes)
        }.value
    }

    private static func exerciseFleetCLI(home: URL, repo: URL) async throws {
        guard let index = CommandLine.arguments.firstIndex(of: "--proof-cli"), CommandLine.arguments.indices.contains(index + 1) else {
            throw ProofError.failed("fleet proof needs the CLI executable")
        }
        let cli = CommandLine.arguments[index + 1]
        func invoke(_ args: [String]) async throws -> DroneJSON {
            let result = try await runCLI(cli, arguments: ["fleet"] + args, root: home)
            guard result.status == 0 else { throw ProofError.failed("fleet \(args[0]) exited \(result.status): \(String(decoding: result.output, as: UTF8.self).prefix(300))") }
            return try JSONDecoder().decode(DroneJSON.self, from: result.output)
        }
        let selection = ["--drone", "Fixture", "--workspace", repo.path, "--json"]
        let status = try await invoke(["status", "--drone", "Fixture", "--json"])
        guard case .array(let machines) = status, machines.count == 1 else { throw ProofError.failed("fleet status omitted paired worker") }
        _ = try await invoke(["sync"] + selection)
        let run = try await invoke(["run", "--wait", "--harvest-pattern", "result.txt"] + selection
                                   + ["--", "sh", "-c", "cat sample.txt > result.txt && cat result.txt"])
        guard let id = run.fields?["id"]?.text else { throw ProofError.failed("fleet run omitted job ID") }
        let captured = try await invoke(["capture", id, "--json"])
        guard captured.text?.contains("fleet proof") == true else { throw ProofError.failed("fleet capture lost process output") }
        let archive = home.appendingPathComponent("result.tar")
        _ = try await invoke(["harvest", id, archive.path, "--json"])
        guard let data = try? Data(contentsOf: archive), !data.isEmpty else { throw ProofError.failed("fleet harvest was not published") }
        let running = try await invoke(["run"] + selection + ["--", "sleep", "60"])
        guard let liveID = running.fields?["id"]?.text else { throw ProofError.failed("fleet async run omitted ID") }
        let canceled = try await invoke(["cancel", liveID, "--json"])
        guard canceled.fields?["status"]?.text == "cancelled" else { throw ProofError.failed("fleet cancel did not finalize job") }
        try await exerciseCopyCLI(cli: cli, home: home)
    }

    private static func exerciseCopyCLI(cli: String, home: URL) async throws {
        let localDir = home.appendingPathComponent("non-git-bundle", isDirectory: true)
        let nestedDir = localDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let envSource = localDir.appendingPathComponent(".env")
        try Data("DRONE_CP_TEST=ok\n".utf8).write(to: envSource)
        try Data(repeating: 0x33, count: 64 * 1024).write(to: nestedDir.appendingPathComponent("blob.bin"))

        // Single-file push with --progress (including gitignored .env).
        let pushEnv = try await runCLI(cli, arguments: ["cp", "--progress", "--json", envSource.path, "Fixture:.env"], root: home)
        guard pushEnv.status == 0 else {
            throw ProofError.failed("drone cp push .env failed: \(String(decoding: pushEnv.output, as: UTF8.self).prefix(300))")
        }
        // Directory copy without -r must fail pre-flight.
        let missingR = try await runCLI(cli, arguments: ["cp", localDir.path, "Fixture:copied-dir"], root: home)
        guard missingR.status != 0 else { throw ProofError.failed("drone cp directory without -r succeeded") }

        // Recursive directory push of a non-Git folder.
        let pushDir = try await runCLI(cli, arguments: ["cp", "-r", "--json", localDir.path, "Fixture:copied-dir"], root: home)
        guard pushDir.status == 0 else {
            throw ProofError.failed("drone cp -r push failed: \(String(decoding: pushDir.output, as: UTF8.self).prefix(300))")
        }

        // Pre-flight conflict: pushing a directory onto existing regular file .env must fail.
        let conflict = try await runCLI(cli, arguments: ["cp", "-r", localDir.path, "Fixture:.env"], root: home)
        guard conflict.status != 0 else { throw ProofError.failed("drone cp -r onto regular file succeeded") }

        // Pull back single file & recursive directory and verify byte-for-byte integrity.
        let pulledEnv = home.appendingPathComponent("pulled.env")
        let pullFile = try await runCLI(cli, arguments: ["cp", "--drone", "Fixture", ":.env", pulledEnv.path], root: home)
        guard pullFile.status == 0, try Data(contentsOf: pulledEnv) == Data("DRONE_CP_TEST=ok\n".utf8) else {
            throw ProofError.failed("drone cp pull .env failed or differed")
        }
        let pulledDir = home.appendingPathComponent("pulled-dir", isDirectory: true)
        let pullRecursive = try await runCLI(cli, arguments: ["cp", "-r", "Fixture:copied-dir", pulledDir.path], root: home)
        guard pullRecursive.status == 0,
              try Data(contentsOf: pulledDir.appendingPathComponent("sub/blob.bin")) == Data(repeating: 0x33, count: 64 * 1024) else {
            throw ProofError.failed("drone cp -r pull failed or differed")
        }
        print("drone cp proof passed: atomic .env push/pull, -r non-Git directory round trip, --progress, and pre-flight conflict checks.")
    }
}
