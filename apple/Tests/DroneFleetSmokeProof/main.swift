import Darwin
import Foundation
import os

// MARK: - Assertions & Process Helpers

struct SmokeFailure: Error, CustomStringConvertible {
    let step: String
    let message: String
    let line: UInt

    var description: String {
        "FAIL [\(step)] (line \(line)): \(message)"
    }
}

private func expect(
    _ condition: Bool,
    step: String,
    _ message: @autoclosure () -> String,
    line: UInt = #line
) throws {
    guard condition else { throw SmokeFailure(step: step, message: message(), line: line) }
}

private func expectValue<T>(
    _ value: T?,
    step: String,
    _ message: @autoclosure () -> String,
    line: UInt = #line
) throws -> T {
    guard let value else { throw SmokeFailure(step: step, message: message(), line: line) }
    return value
}

private struct CommandOutput: Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

private func runSubprocess(
    executable: String,
    arguments: [String],
    environment: [String: String]? = nil,
    currentDirectory: URL? = nil,
    step: String
) throws -> CommandOutput {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.currentDirectoryURL = currentDirectory
    if let environment { process.environment = environment }
    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    do { try process.run() } catch {
        throw SmokeFailure(step: step, message: "Failed launching \(executable): \(error)", line: #line)
    }
    try? stdoutPipe.fileHandleForWriting.close()
    try? stderrPipe.fileHandleForWriting.close()

    let outBox = OSAllocatedUnfairLock(initialState: Data())
    let errBox = OSAllocatedUnfairLock(initialState: Data())
    let group = DispatchGroup()
    let outHandle = stdoutPipe.fileHandleForReading
    let errHandle = stderrPipe.fileHandleForReading
    for (handle, box) in [(outHandle, outBox), (errHandle, errBox)] {
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = (try? handle.readToEnd()) ?? Data()
            box.withLock { $0 = data }
            try? handle.close()
            group.leave()
        }
    }
    process.waitUntilExit()
    group.wait()
    return CommandOutput(
        exitCode: process.terminationStatus,
        stdout: String(decoding: outBox.withLock { $0 }, as: UTF8.self),
        stderr: String(decoding: errBox.withLock { $0 }, as: UTF8.self)
    )
}

private func runGit(
    _ arguments: [String],
    in directory: URL? = nil,
    step: String,
    requireSuccess: Bool = true
) throws -> CommandOutput {
    var env = ProcessInfo.processInfo.environment
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["LC_ALL"] = "C"
    let fullArgs = (directory.map { ["-C", $0.path] } ?? []) + arguments
    let output = try runSubprocess(executable: "/usr/bin/git", arguments: fullArgs, environment: env, step: step)
    if requireSuccess {
        try expect(
            output.exitCode == 0,
            step: step,
            "git \(arguments.joined(separator: " ")) failed (\(output.exitCode)): \(output.stderr)"
        )
    }
    return output
}

private func writeExecutableScript(_ content: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(content.utf8).write(to: url, options: .atomic)
    guard chmod(url.path, 0o755) == 0 else {
        throw SmokeFailure(step: "setup", message: "chmod failed for \(url.path)", line: #line)
    }
}

private func makeShortTempDirectory(prefix: String) throws -> URL {
    let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    let url = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("\(prefix)-\(token)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    guard chmod(url.path, 0o700) == 0 else {
        throw SmokeFailure(step: "setup", message: "chmod 0700 failed for \(url.path)", line: #line)
    }
    return url.standardizedFileURL.resolvingSymlinksInPath()
}

private func verifyWorktreeFiles(
    at worktreeURL: URL,
    alpha: String,
    beta: String,
    gamma: String,
    step: String
) throws {
    let actualAlpha = try String(contentsOf: worktreeURL.appendingPathComponent("alpha.txt"), encoding: .utf8)
    let actualBeta = try String(contentsOf: worktreeURL.appendingPathComponent("beta.txt"), encoding: .utf8)
    let actualGamma = try String(contentsOf: worktreeURL.appendingPathComponent("nested/gamma.txt"), encoding: .utf8)
    try expect(actualAlpha == alpha, step: step, "alpha.txt mismatch: \(actualAlpha)")
    try expect(actualBeta == beta, step: step, "beta.txt mismatch: \(actualBeta)")
    try expect(actualGamma == gamma, step: step, "nested/gamma.txt mismatch: \(actualGamma)")
}

private func verifyNoGitRemotes(worktreeURL: URL, mirrorURL: URL, step: String) throws {
    let worktreeRemotes = try runGit(["remote"], in: worktreeURL, step: step)
        .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    try expect(worktreeRemotes.isEmpty, step: step, "Drone worktree must have zero git remotes, found: \(worktreeRemotes)")
    let mirrorRemotes = try runGit(["--git-dir", mirrorURL.path, "remote"], step: step)
        .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    try expect(mirrorRemotes.isEmpty, step: step, "Drone mirror must have zero git remotes, found: \(mirrorRemotes)")
}

// MARK: - Keychain Mock, Detached Process Fallback, Control Socket & Clock Fixtures

private final class MockKeychainCommandRunner: DroneKeychainCommandRunner {
    private struct Key: Hashable {
        let service: String
        let account: String
    }

    private struct State {
        var entries: [Key: String] = [:]
        var aclPaths: [Key: String] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func run(arguments: [String], timeout _: TimeInterval) throws -> DroneKeychainCommandOutput {
        guard let subcommand = arguments.first else {
            return DroneKeychainCommandOutput(exitCode: 1, standardError: Data("missing subcommand".utf8))
        }
        let key = Key(service: flagValue("-s", in: arguments) ?? "", account: flagValue("-a", in: arguments) ?? "")
        switch subcommand {
        case "add-generic-password":
            guard let password = flagValue("-w", in: arguments), let aclPath = flagValue("-T", in: arguments) else {
                return DroneKeychainCommandOutput(exitCode: 1, standardError: Data("missing -w or -T".utf8))
            }
            state.withLock {
                $0.entries[key] = password
                $0.aclPaths[key] = aclPath
            }
            return DroneKeychainCommandOutput(exitCode: 0)
        case "find-generic-password":
            guard let value = state.withLock({ $0.entries[key] }) else {
                return DroneKeychainCommandOutput(exitCode: 44, standardError: Data("item not found".utf8))
            }
            return DroneKeychainCommandOutput(exitCode: 0, standardOutput: Data("\(value)\n".utf8))
        case "delete-generic-password":
            let removed = state.withLock { $0.entries.removeValue(forKey: key) != nil }
            return removed
                ? DroneKeychainCommandOutput(exitCode: 0)
                : DroneKeychainCommandOutput(exitCode: 44, standardError: Data("item not found".utf8))
        default:
            return DroneKeychainCommandOutput(exitCode: 1, standardError: Data("unsupported subcommand".utf8))
        }
    }

    private func flagValue(_ flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}

private final class DetachedProcessTmuxFallback: DroneAgentTmuxControlling {
    private struct RunningSession {
        let process: Process
        let outputURL: URL
        let processGroupID: pid_t
    }

    private let sessions = OSAllocatedUnfairLock(initialState: [String: RunningSession]())
    private let stagingDirectory: URL

    init(stagingDirectory: URL) { self.stagingDirectory = stagingDirectory }

    func launchDetached(
        target: DroneAgentTmuxTarget,
        command: DroneResolvedAgentCommand,
        workingDirectory: String,
        columns _: UInt16,
        rows _: UInt16,
        environment: [String: String],
        historyLimit _: Int
    ) throws {
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let outputURL = stagingDirectory.appendingPathComponent("\(target.sessionName).log")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: Data()) else {
            throw DroneAgentHarnessError.tmuxLaunchFailed(status: 1)
        }
        _ = chmod(outputURL.path, 0o600)
        let writeHandle = try FileHandle(forWritingTo: outputURL)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = writeHandle
        process.standardError = writeHandle
        try process.run()
        try? writeHandle.close()
        sessions.withLock {
            $0[target.sessionName] = RunningSession(process: process, outputURL: outputURL, processGroupID: process.processIdentifier)
        }
    }

    func paneStatus(target: DroneAgentTmuxTarget, environment _: [String: String]) throws -> DroneAgentTmuxPaneStatus {
        guard let session = sessions.withLock({ $0[target.sessionName] }) else {
            return DroneAgentTmuxPaneStatus(isRunning: false, exitCode: nil, panePID: nil, currentCommand: nil)
        }
        let running = session.process.isRunning
        return DroneAgentTmuxPaneStatus(
            isRunning: running,
            exitCode: running ? nil : session.process.terminationStatus,
            panePID: session.process.processIdentifier,
            currentCommand: "fallback"
        )
    }

    func captureScrollback(
        target: DroneAgentTmuxTarget,
        environment _: [String: String],
        preserveEscapeSequences _: Bool,
        outputLimit: Int
    ) throws -> Data {
        guard let session = sessions.withLock({ $0[target.sessionName] }) else { return Data() }
        let raw = (try? Data(contentsOf: session.outputURL)) ?? Data()
        return raw.count <= outputLimit ? raw : Data(raw.suffix(outputLimit))
    }

    func sendInput(_: Data, target _: DroneAgentTmuxTarget, environment _: [String: String]) throws {}

    func interrupt(target: DroneAgentTmuxTarget, environment _: [String: String]) throws {
        if let session = sessions.withLock({ $0[target.sessionName] }), session.process.isRunning {
            _ = Darwin.kill(session.processGroupID, SIGINT)
        }
    }

    func terminate(target: DroneAgentTmuxTarget, environment _: [String: String]) throws {
        if let session = sessions.withLock({ $0.removeValue(forKey: target.sessionName) }) {
            if session.process.isRunning {
                session.process.terminate()
                session.process.waitUntilExit()
            }
            try? FileManager.default.removeItem(at: session.outputURL)
        }
    }
}

private final class SmokeControlSocketServer: Sendable {
    private let paths: DronePaths
    private let gate: DroneMachineStateGate
    private let listenerFD: Int32
    private let stopped = OSAllocatedUnfairLock(initialState: false)
    private let workerDone = DispatchGroup()

    init(paths: DronePaths, gate: DroneMachineStateGate) throws {
        self.paths = paths
        self.gate = gate
        try paths.prepareWorkerDirectories()
        try paths.validateSocketPath()
        if FileManager.default.fileExists(atPath: paths.controlSocket.path) {
            try FileManager.default.removeItem(at: paths.controlSocket)
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SmokeFailure(step: "Step 9", message: "Failed creating AF_UNIX socket.", line: #line)
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var address = try DroneUnixSocket.address(for: paths.controlSocket)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(paths.controlSocket.path, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
            _ = Darwin.close(fd)
            throw SmokeFailure(step: "Step 9", message: "Failed binding/listening on control.sock.", line: #line)
        }
        listenerFD = fd
        workerDone.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            self.serveLoop()
            self.workerDone.leave()
        }
    }

    func stop() {
        stopped.withLock { $0 = true }
        workerDone.wait()
        _ = Darwin.close(listenerFD)
        try? FileManager.default.removeItem(at: paths.controlSocket)
    }

    private func serveLoop() {
        while !stopped.withLock({ $0 }) {
            var pollDescriptor = pollfd(fd: listenerFD, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&pollDescriptor, 1, 50) <= 0 { continue }
            var address = sockaddr_un()
            var length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let client = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    Darwin.accept(listenerFD, socketAddress, &length)
                }
            }
            if client >= 0 { handleClient(client) }
        }
    }

    private func handleClient(_ client: Int32) {
        defer { _ = Darwin.close(client) }
        var uid = uid_t()
        var gid = gid_t()
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid(),
              let line = try? DroneUnixSocket.readLine(from: client, maximum: DroneControlCodec.maximumBytes),
              let request = try? JSONDecoder().decode(DroneControlRequest.self, from: line),
              (try? request.validate()) != nil
        else { return }
        switch request.command {
        case "drain": _ = gate.drain()
        case "resume": _ = gate.resume()
        case "status": break
        default: return
        }
        let snapshot = gate.snapshot()
        let health = DroneWorkerHealthSnapshot(listenerReady: true, paired: true, storageHealthy: true)
        var response = DroneControlResponse(paths: paths, workerHealth: health)
        response.machineStatus = snapshot.status
        response.drainRequested = snapshot.drainRequested
        response.activeJobId = snapshot.activeJobId
        if var encoded = try? DroneControlCodec.encode(response) {
            encoded.append(0x0A)
            try? DroneUnixSocket.writeAll(encoded, to: client)
        }
    }
}

private final class SimulatedBenchmarkClock: Sendable {
    private let seconds = OSAllocatedUnfairLock(initialState: 1_000.0)
    func now() -> Double { seconds.withLock { $0 } }
    func advance(by delta: Double) { seconds.withLock { $0 += delta } }
}

// MARK: - Shared Smoke Constants

private enum SmokeConstants {
    static let workspaceId = "fleet-smoke-ws"
    static let workspaceUUID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    static let controllerID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    static let node1ID = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
    static let node2ID = UUID(uuidString: "20000000-0000-0000-0000-000000000002")!
}

// MARK: - Steps 1 to 5: Bootstrap, Full/Delta Sync, Corruption & Workspace Lock Retry

private enum FleetSyncSmokeSteps {
    struct InitialSyncResult {
        let tip: String
        let worktreeURL: URL
    }

    static func step1BootstrapAndDoctor(root: URL, droneCLIURL: URL?) throws {
        let step = "Step 1"
        let miniRoot = root.appendingPathComponent("step1-mini", isDirectory: true)
        let miniWorkspace = root.appendingPathComponent("step1-ws", isDirectory: true)
        let mockBinDir = root.appendingPathComponent("step1-bin", isDirectory: true)
        for dir in [miniWorkspace, mockBinDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let brewLogURL = root.appendingPathComponent("step1-brew.log")
        let brewMarkerURL = root.appendingPathComponent("step1-brew.bootstrapped")
        try writeExecutableScript(
            makeMockBrewScript(binDir: mockBinDir, logFile: brewLogURL, markerFile: brewMarkerURL),
            to: mockBinDir.appendingPathComponent("brew")
        )
        let miniPaths = DronePaths(environment: [
            "BLAU_DRONE_ROOT": miniRoot.path,
            "BLAU_DRONE_WORKSPACE": miniWorkspace.path,
            "BLAU_DRONE_PERMISSIONS": "terminal,jobs,files,git,agent",
        ])
        try miniPaths.prepareWorkerDirectories()

        let runner = DroneSystemBootstrapCommandRunner(
            baseEnvironment: ["PATH": "\(mockBinDir.path):/usr/bin:/bin", "HOME": miniRoot.path]
        )
        let bootstrapper = DroneBootstrapper(paths: miniPaths, runner: runner, searchPaths: [mockBinDir.path])

        try expect(try bootstrapper.loadBootstrapRecord() == nil, step: step, "Expected no bootstrap record before setup")
        let preDoctor = bootstrapper.runDoctorChecks()
        try expect(!preDoctor.passed && preDoctor.missingBinaries.count == 6, step: step, "Expected failing pre-bootstrap doctor")

        let firstOutcome = try bootstrapper.bootstrapOnceIfNeeded()
        try expect(!firstOutcome.wasAlreadyBootstrapped, step: step, "First bootstrap must run brew bundle")
        let firstRecord = firstOutcome.record
        let expectedVersions: [String: String] = [
            "claude-code": "1.0.42", "codex": "0.14.0", "cursor-cli": "0.9.5",
            "antigravity-cli": "1.2.0", "grok-build": "0.4.1", "opencode": "2.1.4",
        ]
        try expect(
            firstRecord.isBootstrapped
                && firstRecord.brewfileSHA256 == DroneBootstrapManifest.canonicalBrewfileSHA256
                && firstRecord.installedVersions == expectedVersions,
            step: step,
            "Bootstrap record or versions mismatch: \(firstRecord.installedVersions)"
        )
        try expect(try DroneBootstrapRecord.load(from: miniPaths.bootstrapManifest) == firstRecord, step: step, "Manifest reload mismatch")

        let callsAfterFirst = readLogLines(from: brewLogURL)
        let bundleCalls = callsAfterFirst.filter { $0.hasPrefix("bundle --file ") && $0.contains("--no-upgrade") }
        try expect(bundleCalls.count == 1, step: step, "Expected exactly 1 brew bundle install call")

        let secondOutcome = try bootstrapper.bootstrapOnceIfNeeded()
        try expect(secondOutcome.wasAlreadyBootstrapped && secondOutcome.record == firstRecord, step: step, "Second setup must skip brew")
        try expect(readLogLines(from: brewLogURL).count == callsAfterFirst.count, step: step, "Second setup invoked brew unexpectedly")

        let postDoctor = bootstrapper.runDoctorChecks()
        try expect(
            postDoctor.passed && postDoctor.brewBundleCheckPassed && postDoctor.allBinariesFound && postDoctor.binaries.count == 6
                && postDoctor.rendered.contains("bootstrap_gate=ok"),
            step: step,
            "Post-bootstrap doctor failed:\n\(postDoctor.rendered)"
        )
        if let droneCLIURL {
            var cliEnv = ProcessInfo.processInfo.environment
            cliEnv["BLAU_DRONE_ROOT"] = miniRoot.path
            cliEnv["PATH"] = "\(mockBinDir.path):/usr/bin:/bin"
            let cliDoctor = try runSubprocess(executable: droneCLIURL.path, arguments: ["doctor"], environment: cliEnv, step: step)
            try expect(
                cliDoctor.stdout.contains("brew_bundle_check=ok")
                    && cliDoctor.stdout.contains("bootstrapped=true")
                    && cliDoctor.stdout.contains("bootstrap_gate=ok"),
                step: step,
                "CLI `drone doctor` bootstrap gate failed:\n\(cliDoctor.stdout)"
            )
            for entry in DroneBootstrapManifest.entries {
                try expect(cliDoctor.stdout.contains("harness_\(entry.packageName)=ok"), step: step, "Missing harness_\(entry.packageName)=ok")
            }
        }
        print("Step 1 PASS: Brewfile bootstrapped once, 6 harness versions recorded, second setup skipped brew, doctor clean.")
    }

    static func step2InitialFullBundleSync(
        pilotRepoURL: URL,
        planner: DroneGitBundleSyncPlanner,
        syncEngine: DroneWorkspaceSyncEngine
    ) async throws -> InitialSyncResult {
        let step = "Step 2"
        _ = try runGit(["init", "--quiet", "-b", "main"], in: pilotRepoURL, step: step)
        _ = try runGit(["config", "user.name", "Fleet Smoke Pilot"], in: pilotRepoURL, step: step)
        _ = try runGit(["config", "user.email", "pilot@smoke.invalid"], in: pilotRepoURL, step: step)
        let nestedDir = pilotRepoURL.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try "alpha-v1\n".write(to: pilotRepoURL.appendingPathComponent("alpha.txt"), atomically: true, encoding: .utf8)
        try "beta-v1\n".write(to: pilotRepoURL.appendingPathComponent("beta.txt"), atomically: true, encoding: .utf8)
        try "gamma-v1\n".write(to: nestedDir.appendingPathComponent("gamma.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["add", "."], in: pilotRepoURL, step: step)
        _ = try runGit(["commit", "-qm", "initial 3-file commit"], in: pilotRepoURL, step: step)
        let tip1 = try runGit(["rev-parse", "HEAD"], in: pilotRepoURL, step: step)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            _ = try await syncEngine.requireSynced(workspaceId: SmokeConstants.workspaceId)
            throw SmokeFailure(step: step, message: "Expected sync_required before first toolSync", line: #line)
        } catch let error as DroneWorkspaceSyncError {
            try expect(error.wireErrorCode == DroneWireErrorCode.syncRequired, step: step, "Unexpected error before sync: \(error)")
        }

        let plan = try planner.planSync(repoURL: pilotRepoURL, workspaceId: SmokeConstants.workspaceId, linkClass: .local)
        guard case .sync(let fullBundle) = plan else {
            throw SmokeFailure(step: step, message: "Expected initial full .sync bundle", line: #line)
        }
        try expect(!fullBundle.isDelta && fullBundle.baseRef == nil && fullBundle.compression == .none && fullBundle.tip == tip1, step: step, "Full bundle metadata mismatch")

        let chunks = try fullBundle.makeChunkedSyncRequests(maxChunkBytes: 192)
        try expect(chunks.count > 1, step: step, "Expected multi-chunk bundle transfer")
        var completedResult: DroneToolSyncResult?
        for chunk in chunks {
            switch try await syncEngine.receiveChunk(chunk) {
            case .chunkAck(let ack):
                try expect(!chunk.isFinalChunk && ack.chunkIndex == chunk.chunkIndex, step: step, "Chunk ack mismatch")
            case .completed(let result):
                try expect(chunk.isFinalChunk, step: step, "Completed returned before final chunk")
                completedResult = result
            }
        }
        let syncResult = try expectValue(completedResult, step: step, "Final chunk did not return sync result")
        try expect(syncResult.status == "ok" && syncResult.tip == tip1, step: step, "Full toolSync result mismatch")
        try planner.recordAckedSync(repoURL: pilotRepoURL, workspaceId: SmokeConstants.workspaceId, tip: tip1)
        try expect(
            try planner.planSync(repoURL: pilotRepoURL, workspaceId: SmokeConstants.workspaceId, linkClass: .local).isUpToDate,
            step: step,
            "Redundant planSync after ack should be upToDate"
        )

        let syncedRecord = try await syncEngine.requireSynced(workspaceId: SmokeConstants.workspaceId)
        let worktreeHead = try runGit(["rev-parse", "HEAD"], in: syncedRecord.worktreeURL, step: step)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try expect(worktreeHead == tip1, step: step, "Drone worktree HEAD \(worktreeHead) != \(tip1)")
        try verifyWorktreeFiles(at: syncedRecord.worktreeURL, alpha: "alpha-v1\n", beta: "beta-v1\n", gamma: "gamma-v1\n", step: step)
        try verifyNoGitRemotes(worktreeURL: syncedRecord.worktreeURL, mirrorURL: syncedRecord.mirrorURL, step: step)
        print("Step 2 PASS: Full bundle toolSync verified exact tip \(tip1.prefix(12)), 3 files, and zero git remotes.")
        return InitialSyncResult(tip: tip1, worktreeURL: syncedRecord.worktreeURL)
    }

    static func step3DeltaBundleSync(
        pilotRepoURL: URL,
        previousTip: String,
        planner: DroneGitBundleSyncPlanner,
        syncEngine: DroneWorkspaceSyncEngine
    ) async throws -> String {
        let step = "Step 3"
        try "beta-v2-delta\n".write(to: pilotRepoURL.appendingPathComponent("beta.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["commit", "-qam", "modify beta.txt for delta sync"], in: pilotRepoURL, step: step)
        let tip2 = try runGit(["rev-parse", "HEAD"], in: pilotRepoURL, step: step)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try expect(tip2 != previousTip, step: step, "Expected new commit SHA for Step 3")

        let plan = try planner.planSync(repoURL: pilotRepoURL, workspaceId: SmokeConstants.workspaceId, linkClass: .local)
        guard case .sync(let deltaBundle) = plan else {
            throw SmokeFailure(step: step, message: "Expected .sync plan for delta bundle", line: #line)
        }
        try expect(deltaBundle.isDelta && deltaBundle.baseRef == previousTip && deltaBundle.tip == tip2, step: step, "Delta bundle refs mismatch")
        let header = try DroneGitBundleHeader.verifyBundleIntegrity(deltaBundle.wireBundleData)
        try expect(header.prerequisites == [previousTip], step: step, "Delta bundle must carry Step 2 prerequisite SHA")

        let result = try await syncEngine.sync(deltaBundle.makeSyncRequest())
        try expect(result.status == "ok" && result.tip == tip2, step: step, "Delta toolSync result mismatch")
        try planner.recordAckedSync(repoURL: pilotRepoURL, workspaceId: SmokeConstants.workspaceId, tip: tip2)

        let record = try await syncEngine.requireSynced(workspaceId: SmokeConstants.workspaceId)
        let worktreeHead = try runGit(["rev-parse", "HEAD"], in: record.worktreeURL, step: step)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try expect(worktreeHead == tip2, step: step, "Worktree HEAD did not advance to delta tip \(tip2)")
        try verifyWorktreeFiles(at: record.worktreeURL, alpha: "alpha-v1\n", beta: "beta-v2-delta\n", gamma: "gamma-v1\n", step: step)
        try verifyNoGitRemotes(worktreeURL: record.worktreeURL, mirrorURL: record.mirrorURL, step: step)
        print("Step 3 PASS: Delta bundle (\(previousTip.prefix(8))..\(tip2.prefix(8))) synced cleanly to Drone.")
        return tip2
    }

    static func step4CorruptBundleRejected(
        pilotRepoURL: URL,
        step3Tip: String,
        worktreeURL: URL,
        planner: DroneGitBundleSyncPlanner,
        syncEngine: DroneWorkspaceSyncEngine
    ) async throws -> DronePreparedGitBundle {
        let step = "Step 4"
        try "alpha-v3-after-retry\n".write(to: pilotRepoURL.appendingPathComponent("alpha.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["commit", "-qam", "modify alpha.txt for corruption and lock retry"], in: pilotRepoURL, step: step)
        let tip3 = try runGit(["rev-parse", "HEAD"], in: pilotRepoURL, step: step)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)

        let plan = try planner.planSync(repoURL: pilotRepoURL, workspaceId: SmokeConstants.workspaceId, linkClass: .local)
        guard case .sync(let validBundle) = plan else {
            throw SmokeFailure(step: step, message: "Expected delta bundle for Step 4", line: #line)
        }
        try expect(validBundle.tip == tip3 && validBundle.baseRef == step3Tip, step: step, "Unexpected Step 4 bundle refs")

        var corruptedBytes = validBundle.wireBundleData
        corruptedBytes[corruptedBytes.count - 5] ^= 0x01
        for (label, sha) in [
            ("corrupt wire SHA", validBundle.wireBundleSHA256),
            ("corrupt git packfile", DroneGitBundleSyncValidation.sha256Hex(corruptedBytes)),
        ] {
            let request = DroneToolSyncRequest(
                workspaceId: SmokeConstants.workspaceId,
                bundle: corruptedBytes,
                tip: validBundle.tip,
                baseRef: validBundle.baseRef,
                compression: validBundle.compression,
                totalBytes: corruptedBytes.count,
                bundleSHA256: sha
            )
            do {
                _ = try await syncEngine.sync(request)
                throw SmokeFailure(step: step, message: "Corrupt bundle (\(label)) was unexpectedly accepted", line: #line)
            } catch let error as DroneWorkspaceSyncError {
                guard case .bundleApplyFailed = error else {
                    throw SmokeFailure(step: step, message: "Expected bundleApplyFailed (\(label)), got \(error)", line: #line)
                }
                try expect(error.wireErrorCode == DroneWireErrorCode.bundleApplyFailed && !error.isRetryable, step: step, "Wire error mismatch")
            }
        }

        let unchanged = try await syncEngine.requireSynced(workspaceId: SmokeConstants.workspaceId)
        let headOnDisk = try runGit(["rev-parse", "HEAD"], in: worktreeURL, step: step)
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try expect(unchanged.tip == step3Tip && headOnDisk == step3Tip, step: step, "Tree mutated after corrupt bundle")
        try verifyWorktreeFiles(at: worktreeURL, alpha: "alpha-v1\n", beta: "beta-v2-delta\n", gamma: "gamma-v1\n", step: step)
        print("Step 4 PASS: 1-byte bundle corruption rejected with bundle_apply_failed; tree untouched at \(step3Tip.prefix(12)).")
        return validBundle
    }

    static func step5WorkspaceLockedAutoRetry(
        pilotRepoURL: URL,
        pendingBundle: DronePreparedGitBundle,
        worktreeURL: URL,
        gate: DroneMachineLockGate,
        planner: DroneGitBundleSyncPlanner,
        syncEngine: DroneWorkspaceSyncEngine
    ) async throws {
        let step = "Step 5"
        let activeJobId = "job-step5-lock-holder"
        try await gate.beginJob(jobId: activeJobId, workspaceId: SmokeConstants.workspaceId)
        try expect(await gate.status == .busy, step: step, "Expected gate status .busy while active job holds workspace")

        do {
            _ = try await syncEngine.sync(pendingBundle.makeSyncRequest())
            throw SmokeFailure(step: step, message: "toolSync succeeded while workspace was locked", line: #line)
        } catch let error as DroneWorkspaceSyncError {
            guard case .workspaceLocked(let lockedWS, let retryAfterMs, let holderJob) = error else {
                throw SmokeFailure(step: step, message: "Expected workspaceLocked, got \(error)", line: #line)
            }
            try expect(
                lockedWS == SmokeConstants.workspaceId
                    && retryAfterMs >= DroneWorkspaceLockRetryPolicy.minRetryAfterMs
                    && holderJob == activeJobId
                    && error.wireErrorCode == DroneWireErrorCode.workspaceLocked
                    && error.isRetryable
                    && error.errorBody.retryAfterMs == retryAfterMs,
                step: step,
                "workspace_locked metadata mismatch: \(error)"
            )
        }

        let retries = OSAllocatedUnfairLock(initialState: [(attempt: Int, delayMs: Int)]())
        let releaseTask = Task {
            try await Task.sleep(for: .milliseconds(120))
            await gate.finishJob(jobId: activeJobId)
        }
        defer { releaseTask.cancel() }

        let policy = DroneWorkspaceLockRetryPolicy(maxAttempts: 5, initialDelayMs: 80, maxDelayMs: 120, backoffMultiplier: 1.5)
        let syncedResult = try await syncEngine.syncWithAutoRetry(
            pendingBundle.makeSyncRequest(),
            policy: policy,
            onRetry: { attempt, delayMs in retries.withLock { $0.append((attempt: attempt, delayMs: delayMs)) } }
        )
        try await releaseTask.value

        let recordedRetries = retries.withLock { $0 }
        try expect(!recordedRetries.isEmpty && recordedRetries.allSatisfy { $0.delayMs > 0 }, step: step, "Expected positive auto-retry")
        try expect(syncedResult.status == "ok" && syncedResult.tip == pendingBundle.tip, step: step, "Retry sync tip mismatch")
        try planner.recordAckedSync(repoURL: pilotRepoURL, workspaceId: SmokeConstants.workspaceId, tip: pendingBundle.tip)
        try verifyWorktreeFiles(at: worktreeURL, alpha: "alpha-v3-after-retry\n", beta: "beta-v2-delta\n", gamma: "gamma-v1\n", step: step)
        print("Step 5 PASS: Received workspace_locked with retry_after_ms and auto-retried cleanly (\(recordedRetries.count) retry) to \(pendingBundle.tip.prefix(12)).")
    }

    private static func makeMockBrewScript(binDir: URL, logFile: URL, markerFile: URL) -> String {
        """
        #!/bin/sh
        set -eu
        printf '%s\\n' "$*" >> "\(logFile.path)"
        if [ "${1:-}" = "bundle" ] && [ "${2:-}" = "check" ]; then
          [ -f "\(markerFile.path)" ] && { echo "The Brewfile's dependencies are satisfied."; exit 0; }
          echo "Dependencies missing" >&2; exit 1
        fi
        if [ "${1:-}" = "bundle" ]; then
          for bin in claude codex cursor-agent agy grok opencode; do
            printf '#!/bin/sh\\necho "mock-harness $0"\\n' > "\(binDir.path)/$bin"
            chmod 755 "\(binDir.path)/$bin"
          done
          touch "\(markerFile.path)"; exit 0
        fi
        if [ "${1:-}" = "list" ] && [ "${2:-}" = "--versions" ]; then echo "opencode 2.1.4"; exit 0; fi
        if [ "${1:-}" = "list" ] && [ "${2:-}" = "--cask" ] && [ "${3:-}" = "--versions" ]; then
          printf 'claude-code 1.0.42\\ncodex 0.14.0\\ncursor-cli 0.9.5\\nantigravity-cli 1.2.0\\ngrok-build 0.4.1\\n'
          exit 0
        fi
        exit 1
        """
    }

    private static func readLogLines(from url: URL) -> [String] {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return content.split(whereSeparator: \.isNewline).map(String.init)
    }
}

// MARK: - Steps 6 & 7: Detached Agent + Scrubber + Harvest + Clean Next Sync

private enum FleetAgentAndHarvestSteps {
    private struct ScrollbackAccumulation {
        let text: String
        let firstStartOffset: UInt64
        let nextOffset: UInt64
        let snapshot: DroneAgentSessionSnapshot
    }

    static func step6DetachedAgentAndSecretScrubbing(
        shortRoot: URL,
        node1Paths: DronePaths,
        worktreeURL: URL
    ) async throws {
        let step = "Step 6"
        let secretToken = "sk-ant-smoke-secret-998877665544332211"
        let secretRefName = "ANTHROPIC_API_KEY"
        let secretStore = DroneKeychainSecretStore(paths: node1Paths, runner: MockKeychainCommandRunner())
        let verified = try secretStore.addSecret(
            name: secretRefName,
            value: secretToken,
            dronedBinaryPath: node1Paths.installedDaemon.path,
            verifyRoundTrip: true
        )
        try expect(verified.verified && verified.name == secretRefName, step: step, "Keychain secret verification failed")
        let refsDiskText = try String(contentsOf: node1Paths.secretReferencesIndex, encoding: .utf8)
        try expect(refsDiskText.contains(secretRefName) && !refsDiskText.contains(secretToken), step: step, "secret-refs.json leaked plaintext")

        let envRefs = ["ANTHROPIC_API_KEY": secretRefName]
        let resolvedSecrets = try secretStore.resolveEnvironment(references: envRefs)
        try expect(
            resolvedSecrets.environment["ANTHROPIC_API_KEY"] == secretToken && String(describing: resolvedSecrets) == "<redacted>",
            step: step,
            "Keychain secret resolution or redaction failed"
        )

        let (sessionManager, tmuxController, usedRealTmux, triggerFile, scrubber) = try makeAgentHarnessManager(
            shortRoot: shortRoot,
            secretValues: resolvedSecrets.secretValues
        )
        let createBody = DroneCreateBody(
            workspaceID: SmokeConstants.workspaceUUID,
            environment: ["TERM": "xterm-256color"],
            columns: 120,
            rows: 40,
            workspaceKey: SmokeConstants.workspaceId,
            envReferences: envRefs,
            harness: DroneKnownHarness.claudeCode.rawValue,
            commandTemplate: ["{{trigger}}", "{{prompt}}"]
        )
        let launchRequest = try DroneAgentLaunchRequest(
            from: createBody,
            workingDirectory: worktreeURL,
            jobId: "agent-step6",
            templateVariables: ["trigger": triggerFile.path, "prompt": "smoke-detached-agent"]
        )

        let nonAgentGrant = DroneAgentGrantContext(controllerID: SmokeConstants.controllerID, grantedPermissions: .all, expiresAt: Date().timeIntervalSince1970 + 600)
        do {
            _ = try await sessionManager.launch(launchRequest, grant: nonAgentGrant, resolvedSecrets: resolvedSecrets.environment)
            throw SmokeFailure(step: step, message: "Agent launch succeeded without .agent grant", line: #line)
        } catch let error as DroneAgentHarnessError {
            try expect(error == .agentGrantRequired, step: step, "Expected agentGrantRequired, got \(error)")
        }

        let agentGrant = DroneAgentGrantContext(controllerID: SmokeConstants.controllerID, grantedPermissions: .allWithAgent, expiresAt: Date().timeIntervalSince1970 + 600)
        let launched = try await sessionManager.launch(launchRequest, grant: agentGrant, resolvedSecrets: resolvedSecrets.environment)
        try expect(launched.state == .running, step: step, "Expected running detached agent session")

        let phase1 = try await collectScrollbackUntil(
            sessionManager: sessionManager, jobId: "agent-step6", grant: agentGrant,
            startOffset: 0, timeoutSeconds: 8, step: step
        ) { text, _ in text.contains("PHASE1_READY") }
        try expect(
            phase1.snapshot.state == .running
                && phase1.text.contains("AGENT_START prompt=smoke-detached-agent")
                && phase1.text.contains("TOKEN_LEN=\(secretToken.count)")
                && !phase1.text.contains(secretToken)
                && !phase1.text.contains("LEAK_LINE_PHASE1"),
            step: step,
            "Phase 1 output/scrubbing check failed: \(phase1.text)"
        )

        let disconnectOffset = phase1.nextOffset
        try Data("go\n".utf8).write(to: triggerFile, options: .atomic)
        let finishDeadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < finishDeadline {
            let status = try tmuxController.paneStatus(
                target: launched.tmuxTarget,
                environment: ["HOME": NSHomeDirectory(), "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
            )
            if !status.isRunning { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let phase2 = try await collectScrollbackUntil(
            sessionManager: sessionManager, jobId: "agent-step6", grant: agentGrant,
            startOffset: disconnectOffset, timeoutSeconds: 8, step: step
        ) { text, snapshot in snapshot.state == .exited && text.contains("AGENT_DONE") }

        try expect(
            phase2.snapshot.state == .exited && phase2.snapshot.exitCode == 0
                && phase2.firstStartOffset == disconnectOffset
                && phase2.text.contains("PHASE2_AFTER_RECONNECT_OK")
                && phase2.text.contains("AGENT_DONE")
                && !phase2.text.contains("PHASE1_READY")
                && !phase2.text.contains(secretToken)
                && !phase2.text.contains("LEAK_LINE_PHASE2"),
            step: step,
            "Phase 2 reconnect/scrubbing check failed: \(phase2.text)"
        )
        let allWireBytes = Data((phase1.text + phase2.text).utf8)
        try expect(scrubber.assertNoSecretsInSerializedPayload(allWireBytes), step: step, "Scrubber detected secret in wire payload")

        try await sessionManager.close(jobId: "agent-step6", controllerID: SmokeConstants.controllerID)
        let backendLabel = usedRealTmux ? "real tmux" : "detached process fallback"
        print("Step 6 PASS: Detached agent (\(backendLabel)) survived disconnect, resumed from offset \(disconnectOffset), scrubbed all secret lines.")
    }

    static func step7HarvestAndCleanNextSync(
        shortRoot: URL,
        pilotRepoURL: URL,
        node1Paths: DronePaths,
        node1WorkspaceSeed: URL,
        worktreeURL: URL,
        planner: DroneGitBundleSyncPlanner,
        syncEngine: DroneWorkspaceSyncEngine
    ) async throws -> String {
        let step = "Step 7"
        let harvestManager = DroneHarvestManager(stagingRoot: node1Paths.harvestStagingDirectory)
        let workspaceRegistry = try DroneWorkspaceRegistry(workspaces: [SmokeConstants.workspaceUUID: node1WorkspaceSeed])
        try workspaceRegistry.registerSyncedWorktree(
            worktreeURL,
            forWorkspaceId: SmokeConstants.workspaceId,
            mappedWorkspaceID: SmokeConstants.workspaceUUID
        )
        let jobEngine = try DroneJobEngine(
            stateURL: node1Paths.state.appendingPathComponent("jobs-step7.json"),
            workspaces: workspaceRegistry,
            harvestManager: harvestManager
        )
        let toolEngine = DroneJobToolEngine(jobs: jobEngine, syncEngine: syncEngine, harvestManager: harvestManager)

        let jobScript = [
            "mkdir -p build reports",
            "printf 'harvested-artifact-v1\\n' > build/output.txt",
            "printf '{\"step\":7,\"ok\":true}\\n' > reports/summary.json",
            "printf 'ephemeral-unharvested-file\\n' > scratch-unharvested.tmp",
        ].joined(separator: " && ")
        let createdJob = try jobEngine.createJob(DroneJobCreate(
            controllerID: SmokeConstants.controllerID,
            idempotencyKey: "smoke-step7-harvest-job-0001",
            request: DroneJobRequest(
                workspaceID: SmokeConstants.workspaceUUID,
                operation: .process(DroneProcessOperation(executablePath: "/bin/sh", arguments: ["-c", jobScript])),
                workspaceKey: SmokeConstants.workspaceId,
                harvest: DroneHarvestSpec(patterns: ["build/output.txt", "reports/*.json"], discardUnharvested: true)
            )
        ))
        let completedSnapshot = try await waitForJobTerminal(jobEngine: jobEngine, jobID: createdJob.id, timeoutSeconds: 10, step: step)
        try expect(completedSnapshot.state == .completed, step: step, "Harvest job failed: \(String(describing: completedSnapshot.failure))")
        let artifact = try expectValue(completedSnapshot.harvestArtifact, step: step, "Missing harvestArtifact on job completion")
        try expect(artifact.includedPaths == ["build/output.txt", "reports/summary.json"], step: step, "Harvest includedPaths mismatch")

        let lease = DroneToolLease(
            id: UUID(), controllerID: SmokeConstants.controllerID, droneID: SmokeConstants.node1ID,
            jobID: DroneJobID(), workspaceID: SmokeConstants.workspaceUUID, expiresAt: Date().timeIntervalSince1970 + 600
        )
        let (fetchedTar, readChunkCount) = try await fetchArchiveViaToolRead(toolEngine: toolEngine, archivePath: artifact.archivePath, lease: lease)
        try expect(fetchedTar.count == artifact.byteCount, step: step, "Fetched archive byte count mismatch")
        if let expectedSHA = artifact.sha256 {
            try expect(DroneGitBundleSyncValidation.sha256Hex(fetchedTar) == expectedSHA, step: step, "Fetched archive SHA-256 mismatch")
        }
        try extractAndVerifyHarvestTar(fetchedTar, shortRoot: shortRoot, step: step)

        try "gamma-v2-post-harvest\n".write(to: pilotRepoURL.appendingPathComponent("nested/gamma.txt"), atomically: true, encoding: .utf8)
        _ = try runGit(["commit", "-qam", "post-harvest commit"], in: pilotRepoURL, step: step)
        let tip4 = try runGit(["rev-parse", "HEAD"], in: pilotRepoURL, step: step).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard case .sync(let nextBundle) = try planner.planSync(repoURL: pilotRepoURL, workspaceId: SmokeConstants.workspaceId, linkClass: .local) else {
            throw SmokeFailure(step: step, message: "Expected post-harvest delta bundle", line: #line)
        }
        let syncResult = try await toolEngine.sync(
            nextBundle.makeSyncRequest(),
            context: DroneToolRequestContext(lease: lease, requestID: UUID(), idempotencyKey: "smoke-step7-sync-\(UUID().uuidString.prefix(12))")
        )
        try expect(syncResult.status == "ok" && syncResult.tip == tip4, step: step, "Post-harvest toolSync failed")
        try planner.recordAckedSync(repoURL: pilotRepoURL, workspaceId: SmokeConstants.workspaceId, tip: tip4)

        try expect(
            !FileManager.default.fileExists(atPath: worktreeURL.appendingPathComponent("scratch-unharvested.tmp").path)
                && !FileManager.default.fileExists(atPath: worktreeURL.appendingPathComponent("build/output.txt").path)
                && !FileManager.default.fileExists(atPath: worktreeURL.appendingPathComponent("reports/summary.json").path),
            step: step,
            "Next toolSync did not wipe generated/unharvested files"
        )
        let porcelain = try runGit(["status", "--porcelain"], in: worktreeURL, step: step).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        try expect(porcelain.isEmpty, step: step, "Worktree not clean after next toolSync: \(porcelain)")
        try verifyWorktreeFiles(at: worktreeURL, alpha: "alpha-v3-after-retry\n", beta: "beta-v2-delta\n", gamma: "gamma-v2-post-harvest\n", step: step)
        let remaining = try await harvestManager.artifacts(forWorkspace: SmokeConstants.workspaceId)
        try expect(remaining.isEmpty, step: step, "Expected unharvested staged archives to be discarded on next sync")

        print("Step 7 PASS: Harvest tar fetched via toolRead (\(readChunkCount) chunks) & extracted; next toolSync wiped tree and discarded staged archives.")
        return tip4
    }

    private static func makeAgentHarnessManager(
        shortRoot: URL,
        secretValues: [String]
    ) throws -> (DroneAgentSessionManager, any DroneAgentTmuxControlling, Bool, URL, DroneSecretScrubber) {
        let harnessBinDir = shortRoot.appendingPathComponent("agent-bin", isDirectory: true)
        let mockAgentURL = harnessBinDir.appendingPathComponent("mock-claude")
        let triggerFile = shortRoot.appendingPathComponent("step6-phase2.trigger")
        try writeExecutableScript(
            """
            #!/bin/sh
            set -eu
            trigger="$1"; prompt="$2"
            token_len="$(printf '%s' "${ANTHROPIC_API_KEY:-}" | wc -c | tr -d ' ')"
            printf 'AGENT_START prompt=%s\\nTOKEN_LEN=%s\\n' "$prompt" "$token_len"
            printf 'LEAK_LINE_PHASE1 token=%s\\nPHASE1_READY\\n' "${ANTHROPIC_API_KEY:-}"
            waited=0
            while [ ! -f "$trigger" ] && [ "$waited" -lt 200 ]; do sleep 0.05; waited=$((waited + 1)); done
            printf 'LEAK_LINE_PHASE2 bearer=%s\\nPHASE2_AFTER_RECONNECT_OK\\nAGENT_DONE\\n' "${ANTHROPIC_API_KEY:-}"
            """,
            to: mockAgentURL
        )
        let harnessDef = DroneAgentHarnessDefinition(
            name: DroneKnownHarness.claudeCode.rawValue,
            binary: mockAgentURL.path,
            defaultCommandTemplate: ["{{trigger}}", "{{prompt}}"],
            allowCustomCommandTemplate: true,
            allowedEnvironmentReferences: ["ANTHROPIC_API_KEY"]
        )
        let registry = try DroneAgentHarnessRegistry(overrides: [harnessDef], includeBuiltIns: true, searchPaths: [harnessBinDir.path])
        let scrubber = DroneSecretScrubber(secretValues: secretValues, mode: .stripLine)
        let tmuxSocketDir = shortRoot.appendingPathComponent("tm", isDirectory: true)
        try FileManager.default.createDirectory(at: tmuxSocketDir, withIntermediateDirectories: true)
        _ = chmod(tmuxSocketDir.path, 0o700)

        let usedRealTmux: Bool
        let tmuxController: any DroneAgentTmuxControlling
        if let realTmux = try? DroneAgentTmuxRunner(), probeTmuxUsable(runner: realTmux, socketDir: tmuxSocketDir) {
            tmuxController = realTmux
            usedRealTmux = true
        } else {
            tmuxController = DetachedProcessTmuxFallback(stagingDirectory: tmuxSocketDir)
            usedRealTmux = false
        }
        let manager = try DroneAgentSessionManager(
            registry: registry,
            quotaGate: try DroneAgentQuotaGate(),
            tmux: tmuxController,
            socketPrefix: "dfsmk",
            socketDirectory: tmuxSocketDir,
            outputScrubber: { scrubber.scrubData($0) }
        )
        return (manager, tmuxController, usedRealTmux, triggerFile, scrubber)
    }

    private static func probeTmuxUsable(runner: DroneAgentTmuxRunner, socketDir: URL) -> Bool {
        let target = DroneAgentTmuxTarget(socketName: "probe", socketPath: socketDir.appendingPathComponent("probe.sock").path, sessionName: "probe")
        let env = ["HOME": NSHomeDirectory(), "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
        let command = DroneResolvedAgentCommand(
            harnessName: DroneKnownHarness.claudeCode.rawValue, executable: "/bin/echo", arguments: ["tmux-probe-ok"],
            workingDirectory: socketDir.path, environmentReferences: [:], effectiveCaps: .default
        )
        defer { try? runner.terminate(target: target, environment: env) }
        do {
            try runner.launchDetached(target: target, command: command, workingDirectory: socketDir.path, columns: 80, rows: 24, environment: env, historyLimit: 1_000)
            usleep(150_000)
            let captured = try runner.captureScrollback(target: target, environment: env, preserveEscapeSequences: false, outputLimit: 4_096)
            return String(decoding: captured, as: UTF8.self).contains("tmux-probe-ok")
        } catch { return false }
    }

    private static func collectScrollbackUntil(
        sessionManager: DroneAgentSessionManager,
        jobId: String,
        grant: DroneAgentGrantContext,
        startOffset: UInt64,
        timeoutSeconds: Int,
        step: String,
        predicate: (String, DroneAgentSessionSnapshot) -> Bool
    ) async throws -> ScrollbackAccumulation {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        var cursor = startOffset
        var firstStartOffset: UInt64?
        var accumulated = Data()
        while ContinuousClock.now < deadline {
            let result = try await sessionManager.refreshAndReadScrollback(
                jobId: jobId, controllerID: SmokeConstants.controllerID, grant: grant, afterByteOffset: cursor
            )
            if firstStartOffset == nil { firstStartOffset = result.chunk.startByteOffset }
            if !result.chunk.data.isEmpty {
                accumulated.append(result.chunk.data)
                cursor = result.chunk.nextByteOffset
            }
            let text = String(decoding: accumulated, as: UTF8.self)
            if predicate(text, result.snapshot) {
                return ScrollbackAccumulation(text: text, firstStartOffset: firstStartOffset ?? startOffset, nextOffset: cursor, snapshot: result.snapshot)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw SmokeFailure(step: step, message: "Timed out waiting for agent scrollback: \(String(decoding: accumulated, as: UTF8.self))", line: #line)
    }

    private static func fetchArchiveViaToolRead(
        toolEngine: DroneJobToolEngine,
        archivePath: String,
        lease: DroneToolLease
    ) async throws -> (Data, Int) {
        var fetched = Data()
        var offset: UInt64 = 0
        var chunkCount = 0
        while true {
            let context = DroneToolRequestContext(
                lease: lease, requestID: UUID(), idempotencyKey: "smoke-step7-read-\(chunkCount)-\(UUID().uuidString.prefix(8))"
            )
            let chunk = try await toolEngine.read(DroneToolReadRequest(path: archivePath, maxBytes: 512, offset: offset), context: context)
            fetched.append(chunk.data)
            offset += UInt64(chunk.data.count)
            chunkCount += 1
            if !chunk.truncated { return (fetched, chunkCount) }
        }
    }

    private static func extractAndVerifyHarvestTar(_ tarData: Data, shortRoot: URL, step: String) throws {
        let extractDir = shortRoot.appendingPathComponent("step7-extracted", isDirectory: true)
        let downloadedTarURL = shortRoot.appendingPathComponent("step7-fetched.tar")
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        try tarData.write(to: downloadedTarURL, options: .atomic)
        let tarResult = try runSubprocess(executable: "/usr/bin/tar", arguments: ["-xf", downloadedTarURL.path, "-C", extractDir.path], step: step)
        try expect(tarResult.exitCode == 0, step: step, "tar extraction failed: \(tarResult.stderr)")
        let outputText = try String(contentsOf: extractDir.appendingPathComponent("build/output.txt"), encoding: .utf8)
        let reportText = try String(contentsOf: extractDir.appendingPathComponent("reports/summary.json"), encoding: .utf8)
        try expect(outputText == "harvested-artifact-v1\n" && reportText == "{\"step\":7,\"ok\":true}\n", step: step, "Extracted harvest files mismatch")
        try expect(!FileManager.default.fileExists(atPath: extractDir.appendingPathComponent("scratch-unharvested.tmp").path), step: step, "Unharvested file leaked into tar")
    }

    private static func waitForJobTerminal(
        jobEngine: DroneJobEngine,
        jobID: DroneJobID,
        timeoutSeconds: Int,
        step: String
    ) async throws -> DroneJobSnapshot {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while ContinuousClock.now < deadline {
            let snapshot = try jobEngine.snapshot(id: jobID, controllerID: SmokeConstants.controllerID)
            if snapshot.state.isTerminal { return snapshot }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw SmokeFailure(step: step, message: "Timed out waiting for harvest job \(jobID.rawValue)", line: #line)
    }
}

// MARK: - Steps 8 & 9: Tailscale Benchmark, Fleet Routing, Drain & worktrees.json Recovery

private enum FleetRoutingAndDrainSteps {
    static func step8TailscaleBenchmarkAndRouting(
        pilotRepoURL: URL,
        pilotStateDir: URL,
        tip: String,
        planner: DroneGitBundleSyncPlanner,
        node2SyncEngine: DroneWorkspaceSyncEngine
    ) async throws -> DroneFleetScheduler {
        let step = "Step 8"
        let hostListURL = pilotStateDir.appendingPathComponent("tailscale-hosts.json")
        let resolver = DroneTailscaleResolver(storageURL: hostListURL)
        try await resolver.setTailnetDomain("tail9a2f.ts.net")
        let node1Endpoint = try await resolver.addHost("mini-local.lan:9443", displayName: "Mini Local")
        let node2Magic = try await resolver.addHost("mini-remote.tail9a2f.ts.net:9443", displayName: "Mini Tailnet")
        let node2IPv4 = try DroneTailscaleResolver.resolve("100.88.12.42:9443")
        let node2IPv6 = try DroneTailscaleResolver.resolve("[fd7a:115c:a1e0::42]:9443")
        try expect(
            node1Endpoint.addressKind == .lanHost && !node1Endpoint.addressKind.isTailscale
                && node2Magic.addressKind == .magicDNS && node2Magic.addressKind.isTailscale
                && node2IPv4.addressKind == .tailscaleIPv4 && node2IPv6.addressKind == .tailscaleIPv6,
            step: step,
            "Tailscale address classification mismatch"
        )
        let savedHosts = try await DroneTailscaleResolver(storageURL: hostListURL).loadSavedHosts()
        try expect(savedHosts == [node1Endpoint, node2Magic], step: step, "Persisted Tailscale host list mismatch")

        let node1Bench = try await runBenchmarkProbe(pingLatencySeconds: 0.0008, perChunkSeconds: 0.002, probeBytes: 1_048_576, chunkBytes: 262_144)
        let node2Bench = try await runBenchmarkProbe(pingLatencySeconds: 0.022, perChunkSeconds: 0.025, probeBytes: 1_048_576, chunkBytes: 262_144)
        try expect(
            node1Bench.linkClass == .local && node1Bench.recommendedBundleCompression == .none
                && node2Bench.linkClass == .tailnet && node2Bench.recommendedBundleCompression == .zstd,
            step: step,
            "Link classification mismatch: node1=\(node1Bench.linkClass), node2=\(node2Bench.linkClass)"
        )

        let benchCache = DroneBenchmarkCache()
        try await benchCache.store(node1Bench, for: SmokeConstants.node1ID)
        try await benchCache.store(node2Bench, for: SmokeConstants.node2ID)
        let cached1 = await benchCache.bundleCompression(for: SmokeConstants.node1ID)
        let cached2 = await benchCache.bundleCompression(for: SmokeConstants.node2ID, droneAdvertisedCompression: DroneBundleCompression.none)
        try expect(cached1 == .none && cached2 == .zstd, step: step, "BenchmarkCache compression policy mismatch")

        let now = Date()
        let scheduler = try DroneFleetScheduler(initialNodes: [
            DroneFleetNodeSnapshot(
                droneId: SmokeConstants.node2ID, hostname: node2Magic.host, status: .idle,
                benchmark: node2Bench, lastHeartbeatAt: now, supportedHarnesses: ["claude-code", "codex"], hasAgentGrant: true
            ),
            DroneFleetNodeSnapshot(
                droneId: SmokeConstants.node1ID, hostname: node1Endpoint.host, status: .idle,
                benchmark: node1Bench, lastHeartbeatAt: now, supportedHarnesses: ["claude-code", "codex"], hasAgentGrant: true
            ),
        ])

        let reqA = DroneFleetWorkRequest(workspaceId: SmokeConstants.workspaceId, requiredHarness: "claude-code", requiresAgentGrant: true)
        let reqB = DroneFleetWorkRequest(workspaceId: "ws-node2", requiredHarness: "claude-code", requiresAgentGrant: true)
        let reqC = DroneFleetWorkRequest(workspaceId: "ws-queued", requiredHarness: "claude-code", requiresAgentGrant: true)
        try expect(try scheduler.schedule(reqA, now: now) == .assign(droneId: SmokeConstants.node1ID, hostname: node1Endpoint.host, compression: .none), step: step, "Job A routing mismatch")
        try expect(try scheduler.schedule(reqB, now: now) == .assign(droneId: SmokeConstants.node2ID, hostname: node2Magic.host, compression: .zstd), step: step, "Job B capacity routing mismatch")
        guard case .queued(let position, let eta) = try scheduler.schedule(reqC, now: now), position == 1, (eta ?? 0) > 0 else {
            throw SmokeFailure(step: step, message: "Job C should queue at position 1 with positive ETA", line: #line)
        }
        _ = scheduler.cancelQueued(requestId: reqC.id)

        guard case .sync(let localBundle) = try planner.planSync(repoURL: pilotRepoURL, workspaceId: "ws-n1-check", benchmark: node1Bench, forceFullBundle: true),
              case .sync(let zstdBundle) = try planner.planSync(repoURL: pilotRepoURL, workspaceId: "ws-node2", benchmark: node2Bench, forceFullBundle: true)
        else { throw SmokeFailure(step: step, message: "Expected sync bundles for Node 1 and Node 2", line: #line) }
        try expect(localBundle.compression == .none && zstdBundle.compression == .zstd, step: step, "Bundle compression mismatch")
        try DroneGitBundleHeader.verifyWireBundleHeader(localBundle.wireBundleData, compression: .none)
        try DroneGitBundleHeader.verifyWireBundleHeader(zstdBundle.wireBundleData, compression: .zstd)

        let node2Synced = try await node2SyncEngine.sync(zstdBundle.makeSyncRequest())
        try expect(node2Synced.status == "ok" && node2Synced.tip == tip, step: step, "Node 2 zstd toolSync failed")
        let node2Record = try await node2SyncEngine.requireSynced(workspaceId: "ws-node2")
        try verifyWorktreeFiles(at: node2Record.worktreeURL, alpha: "alpha-v3-after-retry\n", beta: "beta-v2-delta\n", gamma: "gamma-v2-post-harvest\n", step: step)
        try verifyNoGitRemotes(worktreeURL: node2Record.worktreeURL, mirrorURL: node2Record.mirrorURL, step: step)

        scheduler.releaseReservation(droneId: SmokeConstants.node1ID, status: .idle, now: now)
        scheduler.releaseReservation(droneId: SmokeConstants.node2ID, status: .idle, now: now)
        print("Step 8 PASS: Tailscale Node 2 paired; benchmark classified local (.none) vs tailnet (.zstd); capacity routing & real zstd bundle sync verified.")
        return scheduler
    }

    static func step9DrainRedirectAndWorktreeRecovery(
        droneCLIURL: URL?,
        node1Paths: DronePaths,
        pilotStateDir: URL,
        tip: String,
        scheduler: DroneFleetScheduler
    ) async throws {
        let step = "Step 9"
        let node1MachineGate = DroneMachineStateGate(persistenceURL: node1Paths.machineStateFile)
        let activeJob = "job-mid-flight-node1"
        guard case .success = node1MachineGate.tryBeginJob(jobId: activeJob, workspaceId: SmokeConstants.workspaceId) else {
            throw SmokeFailure(step: step, message: "Failed starting mid-flight job on Node 1 gate", line: #line)
        }
        try scheduler.updateHeartbeat(droneId: SmokeConstants.node1ID, heartbeat: DroneHeartbeatBody(status: .busy, activeJobId: activeJob))

        let unixSocketAvailable = canConnectUnixSocket(in: node1Paths.runtime)
        let controlServer: SmokeControlSocketServer? = unixSocketAvailable ? try SmokeControlSocketServer(paths: node1Paths, gate: node1MachineGate) : nil
        defer { controlServer?.stop() }

        try invokeDrainAndVerifyMidFlight(
            unixSocketAvailable: unixSocketAvailable, droneCLIURL: droneCLIURL,
            node1Paths: node1Paths, gate: node1MachineGate, activeJob: activeJob, step: step
        )
        try expect(node1MachineGate.isDrainRequested && !node1MachineGate.isAcceptingWork, step: step, "Draining Node 1 must refuse new work")
        if case .failure(.draining) = node1MachineGate.tryBeginSync(workspaceId: "blocked-ws") {
            // Expected rejection while draining.
        } else { throw SmokeFailure(step: step, message: "Draining Node 1 accepted new sync", line: #line) }

        try expect(node1MachineGate.finishJob(jobId: activeJob) && node1MachineGate.status == .draining, step: step, "Expected atomic .busy -> .draining")
        let persistedDrain = try DroneMachineStateGate.readPersistedState(at: node1Paths.machineStateFile)
        let restoredGate = try DroneMachineStateGate.restore(persistenceURL: node1Paths.machineStateFile)
        try expect(
            persistedDrain?.status == .draining && persistedDrain?.drainRequested == true
                && restoredGate.status == .draining && restoredGate.isDrainRequested,
            step: step,
            "Draining state did not survive machine-state.json persistence/restore"
        )

        let interrupted = DroneFleetWorkRequest(workspaceId: SmokeConstants.workspaceId, requiredHarness: "claude-code", requiresAgentGrant: true)
        let rebalance = try scheduler.rebalanceAfterDrain(drainingDroneId: SmokeConstants.node1ID, interruptedRequests: [interrupted])
        try expect(
            rebalance.drainingDroneId == SmokeConstants.node1ID
                && rebalance.reassigned == [DroneFleetAssignment(request: interrupted, droneId: SmokeConstants.node2ID, hostname: "mini-remote.tail9a2f.ts.net", compression: .zstd)]
                && rebalance.stillQueued.isEmpty,
            step: step,
            "Interrupted job was not immediately redirected to Node 2: \(rebalance.reassigned)"
        )
        scheduler.releaseReservation(droneId: SmokeConstants.node2ID, status: .idle)
        let followUp = DroneFleetWorkRequest(workspaceId: "ws-followup", requiredHarness: "claude-code", requiresAgentGrant: true)
        try expect(
            try scheduler.schedule(followUp) == .assign(droneId: SmokeConstants.node2ID, hostname: "mini-remote.tail9a2f.ts.net", compression: .zstd),
            step: step,
            "Follow-up job did not route to remaining idle Node 2"
        )
        try invokeResumeAndVerifyIdle(unixSocketAvailable: unixSocketAvailable, droneCLIURL: droneCLIURL, node1Paths: node1Paths, gate: node1MachineGate, step: step)
        try await verifyAtomicWorktreesCrashRecovery(pilotStateDir: pilotStateDir, tip: tip, step: step)
        print("Step 9 PASS: `drone drain` redirected fleet jobs immediately to Node 2; atomic worktrees.json crash recovery verified.")
    }

    private static func runBenchmarkProbe(
        pingLatencySeconds: Double,
        perChunkSeconds: Double,
        probeBytes: Int,
        chunkBytes: Int
    ) async throws -> DroneThroughputBenchmarkResult {
        let clock = SimulatedBenchmarkClock()
        let responder = DroneBenchmarkResponder(monotonicClock: { clock.now() })
        let benchmarker = DroneThroughputBenchmarker(probeByteCount: probeBytes, chunkByteCount: chunkBytes, monotonicClock: { clock.now() })
        return try await benchmarker.run(probeBytes: probeBytes, chunkBytes: chunkBytes, requireChecksum: true) { request in
            let receipt = try await responder.handle(request)
            clock.advance(by: (request.totalChunks == 1 && request.totalBytes <= 64) ? pingLatencySeconds : perChunkSeconds)
            return receipt
        }
    }

    private static func invokeDrainAndVerifyMidFlight(
        unixSocketAvailable: Bool,
        droneCLIURL: URL?,
        node1Paths: DronePaths,
        gate: DroneMachineStateGate,
        activeJob: String,
        step: String
    ) throws {
        try expect(try DroneOwnerCommand.parse(["drain"]).command == "drain", step: step, "Failed parsing drain CLI command")
        if unixSocketAvailable, let droneCLIURL {
            var env = ProcessInfo.processInfo.environment
            env["BLAU_DRONE_ROOT"] = node1Paths.root.path
            let output = try runSubprocess(executable: droneCLIURL.path, arguments: ["drain"], environment: env, step: step)
            try expect(
                output.exitCode == 0 && output.stdout.contains("drain_requested=true")
                    && output.stdout.contains("machine_status=busy") && output.stdout.contains("active_job_id=\(activeJob)"),
                step: step,
                "Unexpected `drone drain` output: \(output.stdout) \(output.stderr)"
            )
        } else if unixSocketAvailable {
            let response = try DroneControlClient(paths: node1Paths, timeout: 5).drain()
            try expect(response.drainRequested == true && response.machineStatus == .busy, step: step, "Control drain failed")
        } else {
            let snap = gate.drain()
            try expect(snap.status == .busy && snap.drainRequested && snap.activeJobId == activeJob, step: step, "Direct gate drain mismatch")
            if let droneCLIURL {
                var env = ProcessInfo.processInfo.environment
                env["BLAU_DRONE_ROOT"] = node1Paths.root.path
                let status = try runSubprocess(executable: droneCLIURL.path, arguments: ["status"], environment: env, step: step)
                try expect(
                    status.stdout.contains("machine_status=busy") && status.stdout.contains("drain_requested=true")
                        && status.stdout.contains("active_job_id=\(activeJob)"),
                    step: step,
                    "CLI `drone status` did not reflect persisted mid-job drain:\n\(status.stdout)"
                )
            }
        }
    }

    private static func invokeResumeAndVerifyIdle(
        unixSocketAvailable: Bool,
        droneCLIURL: URL?,
        node1Paths: DronePaths,
        gate: DroneMachineStateGate,
        step: String
    ) throws {
        if unixSocketAvailable, let droneCLIURL {
            var env = ProcessInfo.processInfo.environment
            env["BLAU_DRONE_ROOT"] = node1Paths.root.path
            let output = try runSubprocess(executable: droneCLIURL.path, arguments: ["resume"], environment: env, step: step)
            try expect(
                output.exitCode == 0 && output.stdout.contains("machine_status=idle") && output.stdout.contains("drain_requested=false"),
                step: step,
                "`drone resume` failed: \(output.stdout) \(output.stderr)"
            )
        } else {
            if let droneCLIURL {
                var env = ProcessInfo.processInfo.environment
                env["BLAU_DRONE_ROOT"] = node1Paths.root.path
                let status = try runSubprocess(executable: droneCLIURL.path, arguments: ["status"], environment: env, step: step)
                try expect(
                    status.stdout.contains("machine_status=draining") && status.stdout.contains("active_job_id=none"),
                    step: step,
                    "CLI `drone status` did not show drained state:\n\(status.stdout)"
                )
            }
            let resumed = gate.resume()
            try expect(resumed.status == .idle && !resumed.drainRequested, step: step, "Machine gate resume failed")
        }
    }

    private static func verifyAtomicWorktreesCrashRecovery(pilotStateDir: URL, tip: String, step: String) async throws {
        let worktreesURL = pilotStateDir.appendingPathComponent("worktrees.json")
        let writer = DroneWorktreeRegistry(fileURL: worktreesURL)
        _ = try await writer.recordSync(workspaceId: SmokeConstants.workspaceId, droneHostname: "mini-local.lan", tip: tip)
        _ = try await writer.recordJobCreate(workspaceId: SmokeConstants.workspaceId, jobId: "job-mid-flight-node1")
        _ = try await writer.recordSync(workspaceId: "ws-node2", droneHostname: "mini-remote.tail9a2f.ts.net", tip: tip)
        _ = try await writer.recordJobCreate(workspaceId: "ws-node2", jobId: "job-redirected-node2")

        try expect(DroneFileSystem.hasMode(worktreesURL, mode: 0o600), step: step, "worktrees.json must have 0600 permissions")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: pilotStateDir.path)
        try expect(!siblings.contains { $0.hasSuffix(".tmp") }, step: step, "Leftover temp files found: \(siblings)")

        let recoveredRegistry = DroneWorktreeRegistry(fileURL: worktreesURL)
        let recovered = try await recoveredRegistry.loadRecoveryMap()
        try expect(
            recovered.count == 2
                && recovered[SmokeConstants.workspaceId]?.droneHostname == "mini-local.lan"
                && recovered[SmokeConstants.workspaceId]?.lastSyncedTip == tip
                && recovered[SmokeConstants.workspaceId]?.activeJobId == "job-mid-flight-node1"
                && recovered["ws-node2"]?.droneHostname == "mini-remote.tail9a2f.ts.net"
                && recovered["ws-node2"]?.activeJobId == "job-redirected-node2",
            step: step,
            "Recovered worktree map mismatch: \(recovered)"
        )

        _ = try await recoveredRegistry.recordJobComplete(workspaceId: SmokeConstants.workspaceId, jobId: "job-mid-flight-node1")
        _ = try await recoveredRegistry.recordSync(workspaceId: SmokeConstants.workspaceId, droneHostname: "mini-remote.tail9a2f.ts.net", tip: tip)
        let postFailoverRegistry = DroneWorktreeRegistry(fileURL: worktreesURL)
        let postFailover = try await postFailoverRegistry.loadRecoveryMap()
        try expect(
            postFailover[SmokeConstants.workspaceId]?.droneHostname == "mini-remote.tail9a2f.ts.net"
                && postFailover[SmokeConstants.workspaceId]?.activeJobId == nil,
            step: step,
            "Post-failover worktree recovery mismatch"
        )
        let table = try await postFailoverRegistry.fleetStatusTable()
        try expect(table.contains("mini-remote.tail9a2f.ts.net") && table.contains(SmokeConstants.workspaceId), step: step, "Fleet status table mismatch")

        let corruptURL = pilotStateDir.appendingPathComponent("corrupt-worktrees.json")
        try Data("{\"schema_version\":1,\"worktrees\":{".utf8).write(to: corruptURL, options: .atomic)
        do {
            _ = try await DroneWorktreeRegistry(fileURL: corruptURL).loadRecoveryMap()
            throw SmokeFailure(step: step, message: "Corrupted worktrees.json was unexpectedly loaded", line: #line)
        } catch let error as DroneWorktreeRegistryError {
            try expect(error == .corruptedRegistry, step: step, "Expected .corruptedRegistry, got \(error)")
        }
    }

    private static func canConnectUnixSocket(in directory: URL) -> Bool {
        let probeURL = directory.appendingPathComponent("probe-ipc.sock")
        try? FileManager.default.removeItem(at: probeURL)
        defer { try? FileManager.default.removeItem(at: probeURL) }
        guard var address = try? DroneUnixSocket.address(for: probeURL) else { return false }
        let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverFD >= 0 else { return false }
        defer { _ = Darwin.close(serverFD) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(serverFD, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(serverFD, 1) == 0 else { return false }
        let clientFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard clientFD >= 0 else { return false }
        defer { _ = Darwin.close(clientFD) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.connect(clientFD, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return connected == 0
    }
}

// MARK: - Executable Entrypoint (§11 9-Step Smoke Test Sequence)

@main
enum DroneFleetSmokeProof {
    static func main() async {
        do {
            let cliURL = parseDroneCLIURL(from: Array(CommandLine.arguments.dropFirst()))
            try await runAllSteps(droneCLIURL: cliURL)
            print("ALL 9 DRONE FLEET SMOKE PROOF STEPS PASSED.")
        } catch {
            FileHandle.standardError.write(Data("DroneFleetSmokeProof failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func parseDroneCLIURL(from arguments: [String]) -> URL? {
        guard let index = arguments.firstIndex(of: "--drone-cli"), index + 1 < arguments.count else { return nil }
        return URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL
    }

    private static func runAllSteps(droneCLIURL: URL?) async throws {
        let shortRoot = try makeShortTempDirectory(prefix: "dfs")
        defer { try? FileManager.default.removeItem(at: shortRoot) }

        let pilotRepoURL = shortRoot.appendingPathComponent("pilot-repo", isDirectory: true)
        let pilotStateDir = shortRoot.appendingPathComponent("pilot-state", isDirectory: true)
        let node1Root = shortRoot.appendingPathComponent("n1", isDirectory: true)
        let node2Root = shortRoot.appendingPathComponent("n2", isDirectory: true)
        let node1WorkspaceSeed = shortRoot.appendingPathComponent("n1-seed", isDirectory: true)
        for dir in [pilotRepoURL, pilotStateDir, node1WorkspaceSeed] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let node1Paths = DronePaths(environment: [
            "BLAU_DRONE_ROOT": node1Root.path,
            "BLAU_DRONE_WORKSPACE": node1WorkspaceSeed.path,
            "BLAU_DRONE_PERMISSIONS": "terminal,jobs,files,git,agent",
        ])
        let node2Paths = DronePaths(environment: [
            "BLAU_DRONE_ROOT": node2Root.path,
            "BLAU_DRONE_WORKSPACE": node1WorkspaceSeed.path,
            "BLAU_DRONE_PERMISSIONS": "terminal,jobs,files,git,agent",
        ])
        try node1Paths.prepareWorkerDirectories()
        try node2Paths.prepareWorkerDirectories()

        let planner = DroneGitBundleSyncPlanner()
        let node1Gate = DroneMachineLockGate(retryAfterMs: 500)
        let node1SyncEngine = try DroneWorkspaceSyncEngine(workspacesRoot: node1Paths.workspacesRoot, lockGate: node1Gate)
        let node2SyncEngine = try DroneWorkspaceSyncEngine(workspacesRoot: node2Paths.workspacesRoot, lockGate: DroneMachineLockGate(retryAfterMs: 500))

        try FleetSyncSmokeSteps.step1BootstrapAndDoctor(root: shortRoot, droneCLIURL: droneCLIURL)
        let step2 = try await FleetSyncSmokeSteps.step2InitialFullBundleSync(
            pilotRepoURL: pilotRepoURL, planner: planner, syncEngine: node1SyncEngine
        )
        let tip2 = try await FleetSyncSmokeSteps.step3DeltaBundleSync(
            pilotRepoURL: pilotRepoURL, previousTip: step2.tip, planner: planner, syncEngine: node1SyncEngine
        )
        let step4Bundle = try await FleetSyncSmokeSteps.step4CorruptBundleRejected(
            pilotRepoURL: pilotRepoURL, step3Tip: tip2, worktreeURL: step2.worktreeURL,
            planner: planner, syncEngine: node1SyncEngine
        )
        try await FleetSyncSmokeSteps.step5WorkspaceLockedAutoRetry(
            pilotRepoURL: pilotRepoURL, pendingBundle: step4Bundle, worktreeURL: step2.worktreeURL,
            gate: node1Gate, planner: planner, syncEngine: node1SyncEngine
        )
        try await FleetAgentAndHarvestSteps.step6DetachedAgentAndSecretScrubbing(
            shortRoot: shortRoot, node1Paths: node1Paths, worktreeURL: step2.worktreeURL
        )
        let tip4 = try await FleetAgentAndHarvestSteps.step7HarvestAndCleanNextSync(
            shortRoot: shortRoot, pilotRepoURL: pilotRepoURL, node1Paths: node1Paths,
            node1WorkspaceSeed: node1WorkspaceSeed, worktreeURL: step2.worktreeURL,
            planner: planner, syncEngine: node1SyncEngine
        )
        let scheduler = try await FleetRoutingAndDrainSteps.step8TailscaleBenchmarkAndRouting(
            pilotRepoURL: pilotRepoURL, pilotStateDir: pilotStateDir, tip: tip4,
            planner: planner, node2SyncEngine: node2SyncEngine
        )
        try await FleetRoutingAndDrainSteps.step9DrainRedirectAndWorktreeRecovery(
            droneCLIURL: droneCLIURL, node1Paths: node1Paths, pilotStateDir: pilotStateDir,
            tip: tip4, scheduler: scheduler
        )
    }
}
