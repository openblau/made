import Darwin
import Foundation

@main
enum DroneCLIMain {
    static func main() {
        umask(0o077)
        var arguments = Array(CommandLine.arguments.dropFirst())
        let globals = arguments.prefix { ["--json", "--quiet", "-q"].contains($0) }
        if !globals.isEmpty, let command = arguments.dropFirst(globals.count).first {
            arguments = [command] + globals + arguments.dropFirst(globals.count + 1)
        }
        let json = arguments.prefix { $0 != "--" }.contains("--json")
        func fail(_ error: DroneControlErrorEnvelope, _ code: Int32, usage: Bool = false) -> Never {
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = isatty(STDERR_FILENO) == 1 ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
                if let payload = try? DroneJSON.from(error), var bytes = try? encoder.encode(DroneJSON.object(["ok": .bool(false), "error": payload])) {
                    bytes.append(10); FileHandle.standardError.write(bytes)
                }
            } else {
                let suggestion = error.didYouMean.map { " (did you mean " + $0 + "?)" } ?? ""
                writeError("drone: " + error.message + suggestion + "\n" + (usage ? DroneCLI.usage + "\n" : ""))
            }
            exit(code)
        }
        if arguments.isEmpty {
            print(DroneCLI.usage)
            return
        }
        if arguments.count == 1 {
            switch arguments[0] {
            case "version", "--version":
                print(DroneVersion.report)
                return
            case "help", "--help", "-h":
                print(DroneCLI.usage)
                return
            default:
                break
            }
        }
        do {
            try DroneCLI().run(arguments: arguments)
        } catch let output as DroneCLIExit {
            exit(output.code)
        } catch let error as DroneControlErrorEnvelope {
            let code: Int32
            switch error.code {
            case "ambiguous_target", "target_not_found": code = 3
            case "invalid_params", "unknown_method", "unknown_topic": code = 2
            default: code = error.retryable ? 4 : 1
            }
            fail(error, code)
        } catch let error as DroneCLIUsageError {
            fail(.init(code: "usage", message: error.rawValue), 2, usage: true)
        } catch DroneWorkerError.invalidArguments, is DecodingError {
            fail(.init(code: "invalid_params", message: "Invalid arguments"), 2)
        } catch DroneWorkerError.processTimedOut {
            fail(.init(code: "timeout", message: "Worker request timed out", retryable: true), 4)
        } catch let error as DroneCLIError {
            fail(.init(code: "command_failed", message: error.message), error.exitCode)
        } catch let error as DroneKeychainSecretError {
            fail(.init(code: "keychain_error", message: error.errorDescription ?? "keychain secret operation failed"), 1)
        } catch let error as DroneBootstrapError {
            fail(.init(code: "bootstrap_failed", message: DroneBootstrapErrorFormatter.describe(error)), 1)
        } catch let error as DroneCLIBenchmarkError {
            fail(.init(code: "benchmark_failed", message: error.errorDescription ?? "benchmark probe failed"), 1)
        } catch DroneWorkerError.rollbackFailed {
            fail(.init(code: "rollback_failed", message: "Install failed and rollback could not complete. Releases are retained. Run drone doctor."), 1)
        } catch DroneWorkerError.notInstalled {
            fail(.init(code: "not_installed", message: "Worker is not installed"), 1)
        } catch {
            fail(.init(code: "operation_failed", message: "Operation failed. Run drone doctor."), 1)
        }
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data(message.utf8))
    }
}

struct DroneCLIExit: Error { let code: Int32 }

enum DroneCLIUsageError: String, Error {
    case unknownCommand = "unknown command"
    case unexpectedArguments = "unexpected arguments"
}

struct DroneCLIError: Error {
    let message: String
    let exitCode: Int32

    init(_ message: String, exitCode: Int32 = 1) {
        self.message = message
        self.exitCode = exitCode
    }
}

struct DroneCLI {
    static let usage = """
    usage: drone setup [--workspace <dir>] [--permissions <list|all>] [--port <1-65535>] [--name <label>]
                       [--enroll <token> | --trust-controller <uuid:pubkey>]
                       [--no-pair] [--yes] [--secrets] [--secret <NAME=VALUE|NAME>]
                       [--install-agent-tools | --upgrade-agent-tools | --skip-brew-bundle] [--install-acp-adapters]
           drone start|restart [--no-restore]
           drone stop [--discard [--yes]]
           drone config reload
           drone upgrade [--if-idle | --graceful] [--wait] [--force]
           drone install [--workspace <dir>] [--permissions <list|all>] [--port <1-65535>] [--name <label>]
           drone pair [--grant <list|all> | --no-grant]
           drone enroll <token> [--grant <list|all>]
           drone trust <controller-uuid:base64-pubkey> [--grant <list|all>]
           drone untrust <controller-uuid>
           drone trusted
           drone secrets <add <name> [value] | list | remove <name> | verify [name]>
           drone policy [check] [--json]
           drone doctor [--skip-brew-check | --brewfile <path>]
           drone doctor --bench [--local | --host <host> [--port <port>]] [--bytes <n>]
           drone drain [--wait]
           drone <resume|uninstall|start|stop|restart|status|pairings|controllers|version>
           drone approve <request-id> [--grant <list|all>]
           drone reject <request-id>
           drone grant <controller-uuid> <terminal,files,jobs,git,agent|all>
           drone revoke-grants <controller-uuid> <terminal,files,jobs,git,agent|all>
           drone grant-tools <controller-uuid> <workspace-uuid> <files,jobs,git,agent> <seconds:1-900|1-3600>
           drone fleet <status|sync|run|jobs|capture|cancel|harvest> [--drone ID|LABEL|smart] [--workspace DIR] [--wait] [--json]
           drone cp [-r] [--progress] [--drone ID|LABEL|smart] [--workspace KEY] <source> <destination>
           drone revoke <controller-uuid [--revoke-secrets] | --secrets>

    New workers use ~/Developer/Drone and let a paired Pilot use terminals, jobs, files,
    and Git. Use --permissions to allow less, or to add agent. Pairing requires approval
    unless a Pilot controller is explicitly enrolled or trusted.
    Use --install-agent-tools to install the optional Homebrew bundle.
    """

    private let paths: DronePaths
    private let console: DroneCLIConsole

    init(paths: DronePaths = DronePaths()) {
        self.paths = paths
        console = DroneCLIConsole()
    }

    func print(_ message: String = "", terminator: String = "\n") {
        console.write(message, terminator: terminator)
    }

    func run(arguments: [String]) throws {
        guard let command = arguments.first else { Swift.print(Self.usage); return }
        let ownOutput = ["policy", "fleet", "cp", "api", "events", "run", "wait", "capture", "send", "send-key", "sessions", "describe", "label", "resolve", "resume-records"]
        var args = Array(arguments.dropFirst())
        let beforeSeparator = args.prefix { $0 != "--" }
        if beforeSeparator.contains("--help") || beforeSeparator.contains("-h") {
            if ownOutput.contains(command) && command != "wait" {
                try runCommand(arguments: [command, "--help"])
            } else { Swift.print(Self.commandHelp(command)) }
            return
        }
        if ownOutput.contains(command) || (command == "config" && args.first == "check") { try runCommand(arguments: arguments); return }
        let quiet = beforeSeparator.contains("-q") || beforeSeparator.contains("--quiet")
        let json = beforeSeparator.contains("--json")
        let split = args.firstIndex(of: "--") ?? args.endIndex
        args = args[..<split].filter { !["--quiet", "-q", "--json"].contains($0) } + Array(args[split...])
        console.configure(json: json, quiet: quiet)
        do {
            try runCommand(arguments: [command] + args)
            try console.finish(command: command)
        } catch let outcome as DroneCLIExit {
            try console.finish(command: command)
            throw outcome
        }
    }

    private static func commandHelp(_ command: String) -> String {
        let relevant = usage.split(separator: "\n").first { $0.contains("drone " + command + " ") || $0.contains("drone " + command + "]") }
        let line = relevant.map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "usage: ", with: "") } ?? "drone " + command
        return line + " [--json] [--quiet]"
    }

    private func runCommand(arguments: [String]) throws {
        guard let command = arguments.first else {
            print(Self.usage)
            return
        }
        if ["controllers", "grant", "revoke-grants", "grant-tools", "revoke"].contains(command) {
            try runOwnerCommand(arguments)
            return
        }
        let tail = Array(arguments.dropFirst())
        let launchd = DroneLaunchd(paths: paths)
        switch command {
        case "run": try runJob(tail, client: DroneControlClient(paths: paths))
        case "wait":
            if tail == ["--help"] { print("drone wait TARGET [--json] [-q]"); return }
            let flags = ["--json", "--quiet", "-q"]
            let targets = tail.filter { !flags.contains($0) }
            guard targets.count == 1 else { throw DroneWorkerError.invalidArguments }
            try waitJob(targets[0], json: tail.contains("--json"), quiet: tail.contains("-q") || tail.contains("--quiet"), client: DroneControlClient(paths: paths))
        case "capture", "send", "send-key": try runTerminalControl(command, arguments: tail, client: DroneControlClient(paths: paths))
        case "sessions", "describe", "label", "resolve", "resume-records":
            try runTargetCommand(command, arguments: tail, client: DroneControlClient(paths: paths))
        case "fleet": try runFleet(tail, paths: paths)
        case "cp": try runCopy(tail, paths: paths)
        case "start", "restart":
            guard tail == ["--no-restore"] else {
                guard tail.isEmpty else { throw DroneWorkerError.invalidArguments }
                try runSimpleCommand(command, launchd: launchd)
                return
            }
            try paths.prepareWorkerDirectories()
            if command == "restart" { try launchd.stop() } else if try launchd.isLoaded {
                print("already running")
                return
            }
            try DroneFileSystem.writeAtomically(Data("no-restore".utf8), to: paths.noRestoreRequest, mode: 0o600)
            do { try launchd.start() } catch {
                _ = try? paths.consumeNoRestoreRequest()
                throw error
            }
            print("safe-mode start requested")
        case "stop" where tail.contains("--discard"):
            guard tail == ["--discard"] || tail == ["--discard", "--yes"] || tail == ["--yes", "--discard"] else {
                throw DroneWorkerError.invalidArguments
            }
            if !tail.contains("--yes") {
                guard isatty(STDIN_FILENO) != 0 else { throw DroneCLIError("Use --yes to discard session snapshots without a terminal") }
                guard promptLine("Stop Drone and discard saved sessions? [y/N] ")?.lowercased() == "y" else { print("cancelled"); return }
            }
            try launchd.stop()
            try paths.prepareWorkerDirectories()
            try DroneFileSystem.withFileLock(at: paths.daemonLock, wait: false) { try paths.discardSessionCatalogs() }
            print("stopped and discarded saved sessions")
        case "config":
            if tail == ["--help"] { print("drone config check|reload [--json]"); return }
            if tail.first == "check" {
                try runTargetCommand(command, arguments: tail, client: DroneControlClient(paths: paths))
                return
            }
            guard tail.first == "reload" else { throw DroneWorkerError.invalidArguments }
            try runAPI(["call", "config.reload"] + Array(tail.dropFirst()), client: DroneControlClient(paths: paths))
        case "api": try runAPI(tail, client: DroneControlClient(paths: paths))
        case "events": try runEvents(tail, client: DroneControlClient(paths: paths))
        case "setup":
            let options = try parseUsage { try DroneSetupOptions.parse(tail) }
            try runSetup(options: options, launchd: launchd)
        case "upgrade":
            guard tail.allSatisfy({ ["--if-idle", "--graceful", "--wait", "--force"].contains($0) }) else {
                throw DroneWorkerError.invalidArguments
            }
            let options = try DroneSetupOptions.parse(tail)
            let admission = try admitUpgrade(options, launchd: launchd)
            guard admission != .deferred else { print("upgrade=deferred"); return }
            defer { restoreAdmission(admission, launchd: launchd) }
            let existing = try DroneWorkerConfiguration.load(from: paths)
            let settings = existing?.applying(to: paths) ?? paths
            let targetPaths = settings.configured(workspace: settings.workspace ?? DroneWorkspaceResolver.installedWorkspace(launchAgentURL: paths.launchAgent),
                                               permissionsPolicy: try existing?.permissions?.joined(separator: ",") ?? options.resolvedPermissions(paths: settings).joined(separator: ","),
                                               listenPort: options.resolvedPort(paths: settings), displayName: options.resolvedDisplayName(paths: settings))
            try DroneInstaller(paths: targetPaths, launchd: launchd).install(source: sourceDirectory())
            print("upgrade=installed")
        case "install":
            let options = try parseUsage { try DroneInstallOptions.parse(tail) }
            try runInstall(options: options, launchd: launchd)
        case "pair":
            let options = try parseUsage { try DronePairOptions.parse(tail) }
            try runPairCommand(options: options)
        case "enroll":
            let options = try parseUsage {
                try DroneTrustedControllerCLIOptions.parse(tail, requireEnrollmentToken: true)
            }
            try runTrustCommand(options: options, requireEnrollmentToken: true)
        case "trust":
            let options = try parseUsage {
                try DroneTrustedControllerCLIOptions.parse(tail, requireEnrollmentToken: false)
            }
            try runTrustCommand(options: options, requireEnrollmentToken: false)
        case "untrust":
            guard tail.count == 1, let controllerID = UUID(uuidString: tail[0]) else {
                throw DroneCLIUsageError.unexpectedArguments
            }
            try runUntrustCommand(controllerID: controllerID)
        case "trusted":
            guard tail.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
            try runTrustedListCommand()
        case "secrets":
            let secretsCommand = try parseUsage { try DroneSecretsCommand.parse(tail) }
            try runSecretsCommand(secretsCommand)
        case "policy": try runPolicy(tail)
        case "doctor":
            let options = try parseUsage { try DroneDoctorOptions.parse(tail) }
            try runDoctorCommand(options: options, launchd: launchd)
        case "approve":
            let options = try parseUsage { try DroneApproveOptions.parse(tail) }
            let grants = try options.grantPermissions
                ?? DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
                .map(DronePermissionsPolicy.parse)
            _ = try DroneControlClient(paths: paths).send(DroneControlRequest(
                command: "approve",
                requestID: options.requestID,
                permissions: grants
            ))
            if let grants {
                print("approved \(options.requestID.uuidString) (granting \(grants.joined(separator: ",")) on connect)")
            } else {
                print("approved \(options.requestID.uuidString)")
            }
        case "reject":
            guard tail.count == 1, let requestID = UUID(uuidString: tail[0]) else {
                throw DroneCLIUsageError.unexpectedArguments
            }
            _ = try DroneControlClient(paths: paths).send(DroneControlRequest(
                command: "reject",
                requestID: requestID
            ))
            print("rejected \(requestID.uuidString)")
        case "drain":
            guard tail.isEmpty || tail == ["--wait"] else { throw DroneCLIUsageError.unexpectedArguments }
            try runDrainCommand(wait: !tail.isEmpty)
        default:
            guard tail.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
            try runSimpleCommand(command, launchd: launchd)
        }
    }

    private func runSimpleCommand(_ command: String, launchd: DroneLaunchd) throws {
        switch command {
        case "uninstall":
            try DroneInstaller(paths: paths, launchd: launchd).uninstall()
            print("uninstalled; retained configuration, identity, pairing state, and logs")
        case "start":
            try launchd.start()
            print("start requested")
        case "stop":
            try launchd.stop()
            print("stopped")
        case "restart":
            try launchd.restart()
            print("restart requested")
        case "resume":
            try runResumeCommand()
        case "status":
            let report = status(launchd: launchd)
            console.value = try report.json()
            print(report.rendered)
            if report.state == .stopped { throw DroneCLIExit(code: 1) }
            if report.state == .unhealthy || report.state == .incompatible { throw DroneCLIExit(code: 2) }
        case "pairings":
            let response = try DroneControlClient(paths: paths).status()
            for approval in response.approvals {
                print("\(approval.requestID.uuidString) \(approval.verificationCode) changed=\(approval.isKeyChange)")
            }
        case "version", "--version":
            print(DroneVersion.report)
        case "help", "--help", "-h":
            print(Self.usage)
        default:
            throw DroneCLIUsageError.unknownCommand
        }
    }

    private func parseUsage<T>(_ parse: () throws -> T) throws -> T {
        do { return try parse() } catch { throw DroneCLIUsageError.unexpectedArguments }
    }

    private func runDrainCommand(wait: Bool) throws {
        let client = DroneControlClient(paths: paths, timeout: 10)
        var response = try client.drain()
        if wait, response.activeJobId != nil {
            try client.waitForEvent(topics: ["machine.*", "job.*"], controlAPIVersion: response.controlAPIVersion) {
                response = try client.status()
                return response.activeJobId == nil
            }
        }
        let machineStatus = response.machineStatus ?? .draining
        print("machine_status=\(machineStatus.rawValue)")
        if let activeJobId = response.activeJobId {
            print("active_job_id=\(activeJobId)")
        }
        print("drain_requested=true")
    }

    private func runResumeCommand() throws {
        let response = try DroneControlClient(paths: paths, timeout: 10).resume()
        let machineStatus = response.machineStatus ?? .idle
        print("machine_status=\(machineStatus.rawValue)")
        if let activeJobId = response.activeJobId {
            print("active_job_id=\(activeJobId)")
        }
        print("drain_requested=false")
    }

    private func runPolicy(_ arguments: [String]) throws {
        if arguments == ["--help"] { print("drone policy [check] [--json] [-q]"); return }
        let options = arguments.filter { !["--json", "--quiet", "-q"].contains($0) }
        guard options.isEmpty || options == ["check"] else { throw DroneCLIUsageError.unexpectedArguments }
        let policy = DevicePolicy.load(.drone)
        if arguments.contains("--json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.keyEncodingStrategy = .convertToSnakeCase
            Swift.print(String(decoding: try encoder.encode(policy), as: UTF8.self))
        } else if !arguments.contains("--quiet") && !arguments.contains("-q") {
            for store in policy.stores { print("\(store.health.rawValue)  \(store.source) (\(store.scope))") }
            for (key, feature) in policy.features.sorted(by: { $0.key < $1.key }) {
                let detail = feature.allowed ? "allowed" : "locked by " + feature.lockedBy.joined(separator: ", ")
                print("\(key)  \(detail)")
            }
            if !policy.managedBy.isEmpty { print("Managed by " + policy.managedBy.joined(separator: ", ")) }
        }
        if policy.isUntrusted { throw DroneCLIExit(code: 1) }
    }

    private func runDoctorCommand(options: DroneDoctorOptions, launchd: DroneLaunchd) throws {
        if options.runBenchmark {
            let result = try runBenchmark(options: options)
            print(result.rendered)
            return
        }
        let report = doctor(launchd: launchd, options: options)
        let policy = DevicePolicy.load(.drone)
        console.value = .object(["policy_digest": .string(policy.digest), "managed_by": .array(policy.managedBy.map(DroneJSON.string)),
                                 "status": try report.status.json(), "healthy": .bool(report.healthy), "socket_healthy": .bool(report.socketHealthy),
                                 "permissions_valid": .bool(report.permissionsValid), "path_findings": try .from(paths.permissionFindings()),
                                 "signatures_valid": .bool(report.signaturesValid), "logs_bounded": .bool(report.logsBounded),
                                 "bootstrap": try .from(report.bootstrapReport)])
        print(report.rendered)
        print("Device policy " + policy.digest + (policy.managedBy.isEmpty ? "" : " · " + policy.managedBy.joined(separator: ", ")))
        if !report.healthy { throw DroneCLIExit(code: 2) }
    }

    private func runBenchmark(options: DroneDoctorOptions) throws -> DroneCLIBenchmarkResult {
        let requestedBytes = options.benchmarkBytes ?? DroneCLIBenchmarkProbe.defaultProbeBytes
        if options.benchmarkLocal {
            return try DroneCLIBenchmarkProbe.runLoopback(totalBytes: requestedBytes)
        }
        if let host = options.benchmarkHost {
            return try DroneCLIBenchmarkProbe.runDirect(
                host: host,
                port: options.benchmarkPort,
                totalBytes: requestedBytes
            )
        }
        if let response = try? DroneControlClient(paths: paths, timeout: 60).bench(bytes: options.benchmarkBytes),
           let summary = response.benchmarkSummary {
            return DroneCLIBenchmarkResult.from(
                summary: summary,
                probeMode: "control",
                probeBytes: requestedBytes
            )
        }
        return try DroneCLIBenchmarkProbe.runLoopback(totalBytes: requestedBytes)
    }

    private func runSecretsCommand(_ command: DroneSecretsCommand) throws {
        let store = DroneKeychainSecretStore(paths: paths)
        switch command {
        case .add(let name, let suppliedValue):
            try DroneKeychainSecretValidation.validateSecretName(name)
            let secretValue: String
            if let suppliedValue {
                secretValue = suppliedValue
            } else {
                secretValue = try DroneSecretInputReader.readSingleSecretValue(for: name)
            }
            let verification = try store.addSecret(
                name: name,
                value: secretValue,
                verifyRoundTrip: true
            )
            _ = try? DroneControlClient(paths: paths, timeout: 5).registerSecretReference(name: name)
            print(
                "stored secret reference \(verification.name) "
                    + "(service=\(verification.keychainService), verified=\(verification.verified), "
                    + "access=\(verification.accessPolicy))"
            )
        case .list:
            let names = try store.listSecretReferences()
            for name in names {
                print(name)
            }
        case .remove(let name):
            try store.deleteSecret(name: name)
            _ = try? DroneControlClient(paths: paths, timeout: 5).removeSecretReference(name: name)
            print("removed secret reference \(name)")
        case .verify(let name):
            if let name {
                let result = try store.verifySecret(name: name)
                print("verified=\(result.verified) name=\(result.name) service=\(result.keychainService)")
                if !result.verified {
                    throw DroneCLIError("secret reference '\(result.name)' failed verification")
                }
                return
            }
            let results = try store.verifyAllSecrets()
            if results.isEmpty {
                print("no secret references configured")
                return
            }
            for result in results {
                print("verified=\(result.verified) name=\(result.name) service=\(result.keychainService)")
            }
            if results.contains(where: { !$0.verified }) {
                throw DroneCLIError("one or more secret references failed verification")
            }
        }
    }

    private func runInstall(options: DroneInstallOptions, launchd: DroneLaunchd) throws {
        var workspaceURL: URL?
        if let rawWorkspace = options.workspace {
            let expanded = DroneWorkspaceResolver.expandPath(rawWorkspace)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else {
                throw DroneCLIError("workspace directory does not exist: \(expanded.path)")
            }
            workspaceURL = expanded
        }
        let permissionsPolicy: String?
        if let permissions = options.permissions {
            permissionsPolicy = permissions.joined(separator: ",")
        } else if workspaceURL != nil, paths.permissionsPolicy == nil {
            permissionsPolicy = DronePermissionsPolicy.defaultPolicy
        } else {
            permissionsPolicy = nil
        }
        let targetPaths = paths.configured(
            workspace: workspaceURL,
            permissionsPolicy: permissionsPolicy,
            listenPort: options.port,
            displayName: options.name
        )
        try DroneInstaller(paths: targetPaths, launchd: launchd).install(source: sourceDirectory())
        print("installed \(targetPaths.label); execution \(targetPaths.workspace == nil ? "disabled" : "enabled")")
    }

    private enum UpgradeAdmission { case allowed, drained, deferred }

    private func admitUpgrade(_ options: DroneSetupOptions, launchd: DroneLaunchd) throws -> UpgradeAdmission {
        guard !(options.ifIdle && options.graceful) else { throw DroneWorkerError.invalidArguments }
        if options.force || !(options.ifIdle || options.graceful || options.wait) { return .allowed }
        guard try launchd.isLoaded else { return .allowed }
        let client = DroneControlClient(paths: paths, timeout: 10)
        var response = try client.status()
        func busy(_ status: DroneControlResponse) -> Bool {
            status.activeJobId != nil || status.machineStatus == .busy || status.machineStatus == .syncing
                || (status.activity?.runningJobs ?? 0) > 0 || (status.activity?.liveTerminals ?? 0) > 0
        }
        if options.ifIdle, !options.wait, busy(response) { return .deferred }
        let alreadyDrained = response.drainRequested == true
        _ = try client.drain()
        do {
            response = try client.status()
            if busy(response), options.ifIdle && !options.wait {
                if !alreadyDrained { _ = try client.resume() }
                return .deferred
            }
            if busy(response) {
                try client.waitForEvent(topics: ["machine.*", "job.*", "session.*"], controlAPIVersion: response.controlAPIVersion) {
                    !busy(try client.status())
                }
            }
            if options.graceful, response.socketActivated == true {
                _ = try client.send(DroneControlRequest(command: "restart-hint"))
            }
            return alreadyDrained ? .allowed : .drained
        } catch {
            if !alreadyDrained { _ = try? client.resume() }
            throw error
        }
    }

    private func restoreAdmission(_ admission: UpgradeAdmission, launchd: DroneLaunchd) {
        guard admission == .drained else { return }
        _ = waitForReady(launchd: launchd, timeout: 10)
        _ = try? DroneControlClient(paths: paths, timeout: 10).resume()
    }

    private func runSetup(options: DroneSetupOptions, launchd: DroneLaunchd) throws {
        if DroneTerminalBackendMode.fromEnvironment() == .legacyTmux, Self.locateTmux() == nil {
            throw DroneCLIError("The legacy terminal backend requires tmux. Install it with 'brew install tmux' and re-run 'drone setup'")
        }
        let interactive = isatty(STDIN_FILENO) != 0 && !options.assumeYes
        let existing = try DroneWorkerConfiguration.load(from: paths)
        let settings = existing?.applying(to: paths) ?? paths
        let workspaceURL = try resolveSetupWorkspace(options: options, interactive: interactive, settings: settings)
        let permissionsList = try parseUsage { try options.permissions ?? existing?.permissions ?? options.resolvedPermissions(paths: settings) }
        let permissionsCSV = permissionsList.joined(separator: ",")
        let previousPermissions = DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
            .flatMap { try? DronePermissionsPolicy.parse($0) }
        let targetPaths = paths.configured(
            workspace: workspaceURL,
            permissionsPolicy: permissionsCSV,
            listenPort: options.resolvedPort(paths: settings),
            displayName: options.resolvedDisplayName(paths: settings)
        )

        var enrolledRecord: DroneTrustedControllerRecord?
        if let spec = options.resolvedTrustedControllerSpec() {
            try targetPaths.prepareWorkerDirectories()
            let store = DroneTrustedControllerStore(paths: targetPaths)
            if DroneTrustedControllerParser.isEnrollmentToken(spec) {
                let hostBindings = DroneTrustedControllerParser.localHostBindingCandidates(
                    identity: DroneMachineIdentity.current(configuredName: targetPaths.displayName)
                )
                enrolledRecord = try parseUsage {
                    try store.enroll(spec, permissions: permissionsList, hostBindings: hostBindings)
                }
            } else {
                let record = try parseUsage {
                    try DroneTrustedControllerParser.parseTrustedControllerSpec(spec, permissions: permissionsList)
                }
                _ = try store.upsert(record)
                enrolledRecord = record
            }
        }

        let admission = try admitUpgrade(options, launchd: launchd)
        guard admission != .deferred else { print("upgrade=deferred"); return }
        defer { restoreAdmission(admission, launchd: launchd) }

        if options.installACPAdapters { try DroneBootstrapper(paths: targetPaths).installACPAdapters() }
        let bootstrapOutcome: DroneBootstrapOutcome?
        if options.shouldInstallAgentTools {
            let outcome = try DroneBootstrapper(paths: targetPaths).bootstrapOnceIfNeeded()
            bootstrapOutcome = outcome
        } else {
            bootstrapOutcome = nil
        }

        let configuration = DroneWorkerConfiguration(workspace: workspaceURL.path, permissions: permissionsList,
                                                   displayName: targetPaths.displayName, listenPort: targetPaths.listenPort)
        try DroneInstaller(paths: targetPaths, launchd: launchd).install(source: sourceDirectory(), configuration: configuration)

        let storedSecrets = try configureSetupSecrets(
            options: options,
            targetPaths: targetPaths,
            interactive: interactive
        )

        let doctorOptions = DroneDoctorOptions(skipBrewCheck: !options.shouldInstallAgentTools)
        guard let ready = waitForReady(launchd: launchd, timeout: 10) else {
            let report = doctor(launchd: launchd, options: doctorOptions)
            print(report.rendered)
            throw DroneCLIError("worker did not become ready; inspect the diagnostics above", exitCode: 2)
        }
        for verification in storedSecrets {
            _ = try? DroneControlClient(paths: targetPaths, timeout: 5).registerSecretReference(
                name: verification.name
            )
        }
        let report = doctor(launchd: launchd, options: doctorOptions)
        guard report.healthy else {
            print(report.rendered)
            throw DroneCLIError("worker health check failed", exitCode: 2)
        }
        printSetupSummary(
            workspaceURL: workspaceURL,
            permissionsCSV: permissionsCSV,
            targetPaths: targetPaths,
            readyState: ready.state,
            bootstrapOutcome: bootstrapOutcome,
            storedSecrets: storedSecrets,
            permissionsList: permissionsList
        )
        if options.permissions == nil, let previousPermissions, Set(previousPermissions) != Set(permissionsList) {
            print("Paired Pilots can now use \(permissionsCSV) (was \(previousPermissions.joined(separator: ","))).")
            print("To undo: drone setup --permissions \(previousPermissions.joined(separator: ","))")
        }
        if let enrolledRecord {
            _ = try? DroneControlClient(paths: targetPaths, timeout: 5).reloadTrustedControllers()
            let mode = enrolledRecord.enrollmentKeyBase64 != nil ? "auto-pair enrollment" : "pre-trusted key"
            print("Trusted Pilot \(enrolledRecord.controllerID.uuidString) configured (\(mode); grants: \(enrolledRecord.permissions.joined(separator: ","))).")
            return
        }
        guard !options.skipPairing else { return }
        if ready.response?.paired == true {
            print("Already paired with a Pilot controller. Run 'drone pair' anytime to pair another Mac.")
            return
        }
        if interactive {
            print("")
            try pairInteractive(grantPermissions: permissionsList)
        } else {
            print("Run 'drone pair' on this Mac, then choose Pair or Pair Again in Pilot > Settings > Drones.")
        }
    }

    private func configureSetupSecrets(
        options: DroneSetupOptions,
        targetPaths: DronePaths,
        interactive: Bool
    ) throws -> [DroneSecretVerificationResult] {
        guard options.configureSecrets || !options.secretSpecs.isEmpty else {
            return []
        }
        let secretsToStore = try DroneSecretInputReader.collectSetupSecrets(
            specs: options.secretSpecs,
            includeEnvironmentAndStdin: options.configureSecrets,
            interactive: interactive
        )
        if secretsToStore.isEmpty {
            if interactive {
                print("No Keychain secrets added.")
                return []
            }
            throw DroneCLIError(
                "no secrets provided; pass --secret NAME=VALUE, set BLAU_DRONE_SECRET_<NAME>, or pipe NAME=VALUE on stdin"
            )
        }
        let store = DroneKeychainSecretStore(paths: targetPaths)
        var verifications: [DroneSecretVerificationResult] = []
        verifications.reserveCapacity(secretsToStore.count)
        for (name, value) in secretsToStore {
            let verified = try store.addSecret(
                name: name,
                value: value,
                verifyRoundTrip: true
            )
            verifications.append(verified)
        }
        return verifications
    }

    private func printSetupSummary(
        workspaceURL: URL,
        permissionsCSV: String,
        targetPaths: DronePaths,
        readyState: DroneOperationalState,
        bootstrapOutcome: DroneBootstrapOutcome?,
        storedSecrets: [DroneSecretVerificationResult],
        permissionsList: [String]
    ) {
        let identity = DroneMachineIdentity.current(configuredName: targetPaths.displayName)
        var lines = [
            "Drone is installed and running",
            "  Name:        \(identity.displayName)",
            "  Workspace:   \(workspaceURL.path)",
            "  Permissions: \(permissionsCSV)",
            "  Service:     \(targetPaths.label) (LaunchAgent, starts at login)",
            "  Status:      \(readyState.rawValue)",
        ]
        if let bootstrapOutcome {
            let count = bootstrapOutcome.record.installedVersions.count
            if bootstrapOutcome.wasAlreadyBootstrapped {
                lines.append("  Bootstrap:   already bootstrapped (\(count) harnesses recorded; brew bundle skipped)")
            } else {
                lines.append("  Bootstrap:   completed (\(count) harnesses recorded)")
            }
        } else {
            lines.append("  Agent tools: unchanged (use --install-agent-tools to install)")
        }
        if !storedSecrets.isEmpty {
            let names = storedSecrets.map(\.name).joined(separator: ", ")
            lines.append("  Secrets:     \(storedSecrets.count) stored and verified (\(names))")
        }
        print(lines.joined(separator: "\n"))
        if !storedSecrets.isEmpty, !permissionsList.contains("agent") {
            print(
                "Note: include 'agent' in --permissions (or run 'drone grant <controller-uuid> agent') "
                    + "to authorize agent harness execution."
            )
        }
    }

    private func resolveSetupWorkspace(options: DroneSetupOptions, interactive: Bool, settings: DronePaths) throws -> URL {
        let chosen: URL
        let explicitWorkspace: Bool
        if let raw = options.workspace {
            chosen = DroneWorkspaceResolver.expandPath(raw)
            explicitWorkspace = true
        } else if let envWorkspace = settings.workspace {
            chosen = envWorkspace
            explicitWorkspace = true
        } else {
            let fallback = DroneWorkspaceResolver.installedWorkspace(launchAgentURL: paths.launchAgent)
                ?? DroneWorkspaceResolver.defaultWorkspace()
            if interactive {
                let answer = promptLine("Workspace directory [\(fallback.path)]: ")
                let trimmed = answer?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                chosen = trimmed.isEmpty ? fallback : DroneWorkspaceResolver.expandPath(trimmed)
            } else {
                chosen = fallback
            }
            explicitWorkspace = false
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: chosen.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw DroneCLIError("workspace path is not a directory: \(chosen.path)")
            }
            return chosen.standardizedFileURL.resolvingSymlinksInPath()
        }
        if interactive, !explicitWorkspace {
            let answer = promptLine("Directory '\(chosen.path)' does not exist. Create it? [Y/n] ")
            let normalized = answer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            guard normalized.isEmpty || normalized == "y" || normalized == "yes" else {
                throw DroneCLIError("setup cancelled; workspace directory was not created")
            }
        }
        do {
            try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        } catch {
            throw DroneCLIError("could not create workspace directory: \(chosen.path)")
        }
        return chosen.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func runTrustCommand(options: DroneTrustedControllerCLIOptions, requireEnrollmentToken: Bool) throws {
        try paths.prepareWorkerDirectories()
        let grants: [String]
        if let explicit = options.grantPermissions {
            grants = explicit
        } else if let configured = DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
            ?? paths.permissionsPolicy {
            grants = try parseUsage { try DronePermissionsPolicy.parse(configured) }
        } else {
            grants = DronePermissionsPolicy.defaultNames
        }
        let store = DroneTrustedControllerStore(paths: paths)
        let record: DroneTrustedControllerRecord
        if requireEnrollmentToken || DroneTrustedControllerParser.isEnrollmentToken(options.spec) {
            let configuredName = paths.displayName
                ?? DroneWorkspaceResolver.installedDisplayName(launchAgentURL: paths.launchAgent)
            let hostBindings = DroneTrustedControllerParser.localHostBindingCandidates(
                identity: DroneMachineIdentity.current(configuredName: configuredName)
            )
            record = try parseUsage {
                try store.enroll(options.spec, permissions: grants, hostBindings: hostBindings)
            }
        } else {
            let parsed = try parseUsage {
                try DroneTrustedControllerParser.parseTrustedControllerSpec(options.spec, permissions: grants)
            }
            _ = try store.upsert(parsed)
            record = parsed
        }
        let reloaded = (try? DroneControlClient(paths: paths, timeout: 5).reloadTrustedControllers()) != nil
        let verb = record.enrollmentKeyBase64 != nil ? "enrolled" : "trusted"
        let liveNote = reloaded ? " (applied to running worker)" : " (will apply when worker starts)"
        let ceiling = FileManager.default.fileExists(atPath: paths.launchAgent.path)
            ? DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
            : paths.permissionsPolicy ?? DronePermissionsPolicy.defaultPolicy
        let allowed = DronePermissionsPolicy.partition(record.permissions, ceiling: ceiling).allowed
        let active = allowed.isEmpty ? "none" : allowed.joined(separator: ",")
        print("\(verb) \(record.controllerID.uuidString) grants=\(active)\(liveNote)")
        if let warning = DronePermissionsPolicy.blockedGrantWarning(record.permissions, ceiling: ceiling) {
            FileHandle.standardError.write(Data((warning + "\n").utf8))
        }
    }

    private func runUntrustCommand(controllerID: UUID) throws {
        let removed = try DroneTrustedControllerStore(paths: paths).remove(controllerID: controllerID)
        _ = try? DroneControlClient(paths: paths, timeout: 5).reloadTrustedControllers()
        if removed {
            print("removed trusted controller \(controllerID.uuidString)")
        } else {
            print("controller \(controllerID.uuidString) was not in trusted list")
        }
    }

    private func runTrustedListCommand() throws {
        let records = try DroneTrustedControllerStore(paths: paths).load()
        for record in records {
            let mode = record.enrollmentKeyBase64 != nil ? "auto-pair" : "key-only"
            print("\(record.controllerID.uuidString) mode=\(mode) grants=\(record.permissions.joined(separator: ","))")
        }
    }

    private func runPairCommand(options: DronePairOptions) throws {
        let grantPermissions: [String]?
        if options.skipGrant {
            grantPermissions = nil
        } else if let explicit = options.grantPermissions {
            grantPermissions = explicit
        } else {
            let configured = DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
                ?? paths.permissionsPolicy
            if let configured {
                grantPermissions = try parseUsage { try DronePermissionsPolicy.parse(configured) }
            } else {
                grantPermissions = DronePermissionsPolicy.defaultNames
            }
        }
        try pairInteractive(grantPermissions: grantPermissions)
    }

    private func pairInteractive(grantPermissions: [String]?) throws {
        let client = DroneControlClient(paths: paths, timeout: 5)
        let initialStatus: DroneControlResponse
        do {
            initialStatus = try client.status()
        } catch {
            throw DroneCLIError("worker is not running; run 'drone setup' first")
        }
        guard initialStatus.executionEnabled else {
            throw DroneCLIError("worker execution is disabled; run 'drone setup' first")
        }
        let configuredName = paths.displayName
            ?? DroneWorkspaceResolver.installedDisplayName(launchAgentURL: paths.launchAgent)
        let hostName = DroneMachineIdentity.current(configuredName: configuredName).displayName
        print("Waiting for Pilot to pair…")
        var label = hostName
        let bonjourID = paths.configuration.appendingPathComponent("bonjour-id")
        if let service = try? String(contentsOf: bonjourID, encoding: .utf8), service.hasPrefix("drone-"),
           let id = UUID(uuidString: String(service.dropFirst("drone-".count))) {
            label += " (Drone \(id.uuidString.prefix(8)))"
        }
        print("In Pilot, open Settings > Drones. Choose Pair or Pair Again for \(label).")
        print("Press Ctrl+C to stop.")
        fflush(stdout)

        var handledRequests: Set<UUID> = []
        while true {
            var current = initialStatus
            try client.waitForEvent(topics: ["pairing.*", "controller.*"], controlAPIVersion: initialStatus.controlAPIVersion) {
                current = try client.status()
                return current.approvals.contains { !handledRequests.contains($0.requestID) }
            }
            if let approval = current.approvals.first(where: { !handledRequests.contains($0.requestID) }) {
                handledRequests.insert(approval.requestID)
                print("")
                if approval.isKeyChange {
                    print("WARNING: This controller's identity key changed.")
                }
                print("Pairing request from Pilot:")
                print("  Verification code: \(approval.verificationCode)")
                let actionDescription: String
                if let grantPermissions {
                    actionDescription = "Approve and grant (\(grantPermissions.joined(separator: ",")))"
                } else {
                    actionDescription = "Approve pairing"
                }
                let answer = promptLine("Confirm this code matches Pilot. \(actionDescription)? [y/N] ")
                guard try client.status().approvals.contains(where: { $0.requestID == approval.requestID }) else {
                    print("This request ended. Choose Pair Again in Pilot and compare the codes again.")
                    guard answer != nil else { return }
                    fflush(stdout)
                    continue
                }
                let normalized = answer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                if normalized == "y" || normalized == "yes" {
                    _ = try client.send(DroneControlRequest(
                        command: "approve",
                        requestID: approval.requestID,
                        permissions: grantPermissions
                    ))
                    print("Approved on this Mac. Waiting for Pilot to finish connecting…")
                    fflush(stdout)
                    switch waitForControllerConnection(client: client, requestID: approval.requestID) {
                    case .connected:
                        if let grantPermissions {
                            print("Paired and granted (\(grantPermissions.joined(separator: ","))). This Mac is ready in Pilot.")
                        } else {
                            print("Paired. Run 'drone grant <controller-uuid> terminal' when ready to authorize work.")
                        }
                        return
                    case .grantFailed:
                        throw DroneCLIError("Pilot connected, but access could not be granted. Run 'drone doctor'.")
                    case .ended:
                        print("Pairing ended. Choose Pair Again in Pilot. Waiting for a new code…")
                        fflush(stdout)
                        continue
                    case .unknown:
                        print("Approved on this Mac. Check for Connected in Pilot and run 'drone status' to verify.")
                        return
                    }
                }
                _ = try client.send(DroneControlRequest(command: "reject", requestID: approval.requestID))
                print("Rejected pairing request.")
                guard answer != nil else { return }
                print("Waiting for Pilot to pair…")
                fflush(stdout)
            }
        }
    }

    private func waitForReady(launchd: DroneLaunchd, timeout: TimeInterval) -> DroneStatusReport? {
        let deadline = Date().addingTimeInterval(timeout)
        let client = DroneControlClient(paths: paths)
        let initial = status(launchd: launchd)
        if initial.state == .listening || initial.state == .paired { return initial }
        guard client.waitForSocket(until: deadline) else { return nil }
        var ready: DroneStatusReport?
        do {
            try client.waitForEvent(topics: ["machine.*", "controller.*"], deadline: deadline, controlAPIVersion: try client.status().controlAPIVersion) {
                let report = status(launchd: launchd)
                if report.state == .listening || report.state == .paired { ready = report }
                return ready != nil
            }
        } catch { return nil }
        return ready
    }

    private enum PairingResult { case connected, ended, grantFailed, unknown }

    private func waitForControllerConnection(client: DroneControlClient, requestID: UUID) -> PairingResult {
        var result = PairingResult.unknown
        do {
            try client.waitForEvent(topics: ["pairing.*", "controller.*"], deadline: Date().addingTimeInterval(130), controlAPIVersion: try client.status().controlAPIVersion) {
                let response = try client.send(DroneControlRequest(command: "controllers"))
                guard let progress = response.pairingProgress else { return true }
                switch progress[requestID] {
                case .connected: result = .connected
                case .waitingForPilot: return false
                case .grantFailed: result = .grantFailed
                case nil: result = .ended
                }
                return true
            }
        } catch { return .unknown }
        return result
    }

    private func promptLine(_ prompt: String) -> String? {
        print(prompt, terminator: "")
        fflush(stdout)
        return readLine()
    }

    private static func locateTmux() -> String? {
        for candidate in ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"] {
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for directory in path.split(separator: ":") {
                let candidate = "\(directory)/tmux"
                if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        return nil
    }

    private func runOwnerCommand(_ arguments: [String]) throws {
        if arguments == ["revoke", "--secrets"] {
            let removed = try DroneKeychainSecretStore(paths: paths).revokeAllSecrets()
            _ = try? DroneControlClient(paths: paths, timeout: 5).revokeSecretReferences()
            let label = removed.count == 1 ? "secret" : "secrets"
            print("revoked \(removed.count) keychain \(label)")
            return
        }
        let request: DroneControlRequest
        do { request = try DroneOwnerCommand.parse(arguments) } catch {
            throw DroneCLIUsageError.unexpectedArguments
        }
        let response = try DroneControlClient(paths: paths, timeout: 10).send(request)
        switch request.command {
        case "grant-tools":
            guard let lease = response.toolLease, lease.controllerID == request.controllerID,
                  lease.workspaceID == request.workspaceID, lease.expiresAt.isFinite,
                  lease.expiresAt > Date().timeIntervalSince1970 else { throw DroneWorkerError.invalidResponse }
            print(String(decoding: try DroneControlCodec.encode(lease), as: UTF8.self))
        case "controllers":
            if let transports = response.controllerTransports {
                for connection in transports { print(connection.rendered) }
            } else {
                for controller in response.controllers ?? [] { print(controller.uuidString) }
            }
        case "grant": print("granted")
        case "revoke-grants": print("grants revoked")
        case "revoke":
            var removedCount = response.revokedSecretCount ?? 0
            if request.revokeSecrets == true, response.revokedSecretCount == nil {
                removedCount = try DroneKeychainSecretStore(paths: paths).revokeAllSecrets().count
                _ = try? DroneControlClient(paths: paths, timeout: 5).revokeSecretReferences()
            }
            print("revoked")
            if removedCount > 0 {
                let label = removedCount == 1 ? "secret" : "secrets"
                print("removed \(removedCount) keychain \(label)")
            }
        default: throw DroneCLIUsageError.unknownCommand
        }
    }

    private func sourceDirectory() throws -> URL {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw DroneWorkerError.invalidInstallation
        }
        return executable.deletingLastPathComponent()
    }

    private func status(launchd: DroneLaunchd) -> DroneStatusReport {
        let response = try? DroneControlClient(paths: paths).status()
        let loaded = try? launchd.isLoaded
        let state = loaded.map { DroneStatusEvaluator.state(response: response, launchdLoaded: $0) } ?? .unhealthy
        let persistedMachineState = try? DroneMachineStateGate.readPersistedState(at: paths.machineStateFile)
        let machineStatus = response?.machineStatus ?? persistedMachineState?.status ?? .idle
        let activeJobId = response?.activeJobId ?? persistedMachineState?.activeJobId
        let drainRequested = persistedMachineState?.drainRequested ?? (machineStatus == .draining)
        let bootstrapRecord = try? DroneBootstrapRecord.load(from: paths.bootstrapManifest)
        let secretReferenceCount = response?.secretReferenceCount
            ?? response?.secretReferences?.count
            ?? ((try? DroneKeychainSecretStore(paths: paths).listSecretReferences().count) ?? 0)
        let worktrees = DroneCLIWorktreeReader.load(from: DronePaths.pilotWorktreesFile())
        return DroneStatusReport(
            state: state,
            response: response,
            installed: FileManager.default.fileExists(atPath: paths.launchAgent.path),
            launchdLoaded: loaded ?? false,
            machineStatus: machineStatus,
            activeJobId: activeJobId,
            drainRequested: drainRequested,
            bootstrapState: response?.bootstrapState,
            bootstrapRecord: bootstrapRecord,
            secretReferenceCount: secretReferenceCount,
            worktrees: worktrees,
            installedVersion: DroneWorkspaceResolver.installedVersion(current: paths.current)
        )
    }

    private func doctor(
        launchd: DroneLaunchd,
        options: DroneDoctorOptions = DroneDoctorOptions()
    ) -> DroneDoctorReport {
        let base = status(launchd: launchd)
        let socketHealthy = base.response != nil
        let permissions = base.installed && paths.permissionsAreValid()
        let signatures = base.installed && DroneSignatureVerifier.verify(paths: paths)
        let log = DroneLog(paths: paths)
        let bootstrapReport: DroneBootstrapDoctorReport?
        if !options.shouldCheckAgentTools(paths: paths) {
            bootstrapReport = nil
        } else {
            let explicitBrewfile = options.brewfilePath.map {
                URL(fileURLWithPath: $0).standardizedFileURL
            }
            bootstrapReport = DroneBootstrapper(paths: paths).runDoctorChecks(
                brewfileURL: explicitBrewfile
            )
        }
        return DroneDoctorReport(
            status: base,
            socketHealthy: socketHealthy,
            permissionsValid: permissions,
            signaturesValid: signatures,
            logsBounded: log.isBounded(),
            bootstrapReport: bootstrapReport
        )
    }
}

enum DroneSecretInputReader {
    private static let maxBatchInputBytes = 1 * 1_024 * 1_024
    private static let envPrefix = "BLAU_DRONE_SECRET_"
    private static let knownHarnessEnvironmentVariables = [
        "ANTHROPIC_API_KEY",
        "OPENAI_API_KEY",
        "CURSOR_API_KEY",
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "XAI_API_KEY",
        "GROK_API_KEY",
        "OPENCODE_API_KEY",
    ]

    static func readSingleSecretValue(for name: String) throws -> String {
        if isatty(STDIN_FILENO) != 0 {
            let raw = try readHiddenTTYLine(prompt: "Secret value for \(name): ")
            try DroneKeychainSecretValidation.validateSecretValue(raw)
            return raw
        }
        let rawBytes = try readBoundedStdin(maxBytes: DroneKeychainSecretLimits.maxSecretValueBytes + 2)
        var trimmed = rawBytes
        if trimmed.count >= 2,
           trimmed[trimmed.index(trimmed.endIndex, offsetBy: -2)] == 0x0D,
           trimmed[trimmed.index(before: trimmed.endIndex)] == 0x0A {
            trimmed.removeLast(2)
        } else if trimmed.last == 0x0A {
            trimmed.removeLast()
        }
        guard let value = String(data: trimmed, encoding: .utf8) else {
            throw DroneKeychainSecretError.invalidSecretValue
        }
        try DroneKeychainSecretValidation.validateSecretValue(value)
        return value
    }

    static func collectSetupSecrets(
        specs: [DroneSetupSecretSpec],
        includeEnvironmentAndStdin: Bool,
        interactive: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> [(name: String, value: String)] {
        var resolved: [String: String] = [:]

        if includeEnvironmentAndStdin {
            try mergeEnvironmentSecrets(into: &resolved, environment: environment)
        }

        if includeEnvironmentAndStdin, specs.isEmpty {
            if interactive {
                try mergeInteractiveSecrets(into: &resolved)
            } else if isatty(STDIN_FILENO) == 0 {
                let shouldReadStdin = resolved.isEmpty || hasPendingStdinData()
                if shouldReadStdin {
                    let stdinData = try readBoundedStdin(maxBytes: maxBatchInputBytes)
                    try parseKeyValueLines(stdinData, into: &resolved)
                }
            }
        }

        for spec in specs {
            try DroneKeychainSecretValidation.validateSecretName(spec.name)
            let value: String
            if let inlineValue = spec.value {
                value = inlineValue
            } else if let envValue = environment[spec.name] {
                value = envValue
            } else {
                throw DroneCLIError("environment variable '\(spec.name)' is not set for --secret \(spec.name)")
            }
            try DroneKeychainSecretValidation.validateSecretValue(value)
            resolved[spec.name] = value
        }

        guard resolved.count <= DroneKeychainSecretLimits.maxTrackedSecrets else {
            throw DroneCLIError(
                "too many secrets provided (maximum \(DroneKeychainSecretLimits.maxTrackedSecrets))"
            )
        }
        return resolved.keys.sorted().compactMap { name in
            resolved[name].map { (name: name, value: $0) }
        }
    }

    private static func mergeEnvironmentSecrets(
        into resolved: inout [String: String],
        environment: [String: String]
    ) throws {
        if let batchRaw = environment["BLAU_DRONE_SECRETS"], !batchRaw.isEmpty {
            let data = Data(batchRaw.utf8)
            guard data.count <= maxBatchInputBytes else {
                throw DroneKeychainSecretError.invalidSecretValue
            }
            try parseKeyValueLines(data, into: &resolved)
        }
        for (key, value) in environment where key.hasPrefix(envPrefix) {
            let name = String(key.dropFirst(envPrefix.count))
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            try DroneKeychainSecretValidation.validateSecretName(name)
            try DroneKeychainSecretValidation.validateSecretValue(value)
            resolved[name] = value
        }
        for key in knownHarnessEnvironmentVariables {
            guard let value = environment[key],
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            try DroneKeychainSecretValidation.validateSecretValue(value)
            if resolved[key] == nil {
                resolved[key] = value
            }
        }
    }

    private static func mergeInteractiveSecrets(into resolved: inout [String: String]) throws {
        while resolved.count < DroneKeychainSecretLimits.maxTrackedSecrets {
            FileHandle.standardError.write(Data("Secret name (blank to finish): ".utf8))
            guard let rawName = readLine() else { break }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { break }
            try DroneKeychainSecretValidation.validateSecretName(name)
            let value = try readHiddenTTYLine(prompt: "Secret value for \(name): ")
            try DroneKeychainSecretValidation.validateSecretValue(value)
            resolved[name] = value
        }
    }

    private static func parseKeyValueLines(_ data: Data, into resolved: inout [String: String]) throws {
        guard !data.isEmpty else { return }
        guard let text = String(data: data, encoding: .utf8) else {
            throw DroneKeychainSecretError.invalidSecretValue
        }
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            guard let equalsIndex = line.firstIndex(of: "=") else {
                throw DroneCLIError("invalid secret entry format; expected NAME=VALUE")
            }
            let name = String(line[..<equalsIndex]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: equalsIndex)...])
            try DroneKeychainSecretValidation.validateSecretName(name)
            try DroneKeychainSecretValidation.validateSecretValue(value)
            guard resolved.count < DroneKeychainSecretLimits.maxTrackedSecrets || resolved[name] != nil else {
                throw DroneCLIError(
                    "too many secrets provided (maximum \(DroneKeychainSecretLimits.maxTrackedSecrets))"
                )
            }
            resolved[name] = value
        }
    }

    private static func readHiddenTTYLine(prompt: String) throws -> String {
        FileHandle.standardError.write(Data(prompt.utf8))
        var original = termios()
        let savedTermios = tcgetattr(STDIN_FILENO, &original) == 0
        if savedTermios {
            var noEcho = original
            noEcho.c_lflag &= ~tcflag_t(ECHO)
            _ = tcsetattr(STDIN_FILENO, TCSANOW, &noEcho)
        }
        defer {
            if savedTermios {
                var restore = original
                _ = tcsetattr(STDIN_FILENO, TCSANOW, &restore)
            }
            FileHandle.standardError.write(Data("\n".utf8))
        }
        guard let line = readLine() else {
            throw DroneKeychainSecretError.invalidSecretValue
        }
        return line
    }

    private static func hasPendingStdinData() -> Bool {
        var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&descriptor, 1, 10)
        return ready > 0 && (descriptor.revents & Int16(POLLIN)) != 0
    }

    private static func readBoundedStdin(maxBytes: Int) throws -> Data {
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        defer {
            for index in chunk.indices {
                chunk[index] = 0
            }
        }
        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(STDIN_FILENO, base, raw.count)
            }
            if bytesRead > 0 {
                guard result.count + bytesRead <= maxBytes else {
                    throw DroneKeychainSecretError.invalidSecretValue
                }
                result.append(contentsOf: chunk.prefix(bytesRead))
            } else if bytesRead == 0 {
                return result
            } else if errno == EINTR {
                continue
            } else {
                throw DroneCLIError("failed to read secret input from stdin")
            }
        }
    }
}

struct DroneStatusReport {
    let state: DroneOperationalState
    let response: DroneControlResponse?
    let installed: Bool
    let launchdLoaded: Bool
    let machineStatus: DroneControlMachineStatus
    let activeJobId: String?
    let drainRequested: Bool
    let bootstrapState: DroneControlBootstrapState?
    let bootstrapRecord: DroneBootstrapRecord?
    let secretReferenceCount: Int
    let worktrees: DroneCLIWorktreeLoadResult
    var installedVersion: String?

    func json() throws -> DroneJSON {
        .object(["state": .string(state.rawValue), "installed": .bool(installed), "launchd_loaded": .bool(launchdLoaded),
                 "machine_status": .string(machineStatus.rawValue), "active_job_id": activeJobId.map(DroneJSON.string) ?? .null,
                 "drain_requested": .bool(drainRequested), "secret_reference_count": .integer(Int64(secretReferenceCount)),
                 "installed_version": installedVersion.map(DroneJSON.string) ?? .null,
                 "running_version": response.map { .string($0.workerVersion) } ?? .null, "worker": try .from(response)])
    }

    var rendered: String {
        var lines = [
            "state=\(state.rawValue)",
            "installed=\(installed)",
            "launchd=\(launchdLoaded)",
            "execution=\(response?.executionEnabled == true ? "configured" : "disabled")",
            "machine_status=\(machineStatus.rawValue)",
            "active_job_id=\(activeJobId ?? "none")",
        ]
        if drainRequested && machineStatus != .draining {
            lines.append("drain_requested=true")
        }
        if let installedVersion { lines.append("installed_version=\(installedVersion)") }
        if let response {
            if let installedVersion { lines.append("version_skew=\(installedVersion != response.workerVersion)") }
            lines.append("version=\(response.workerVersion)")
            lines.append("protocol=\(response.protocolVersion)")
            lines.append("pid=\(response.processIdentifier)")
            lines.append(contentsOf: response.controllerTransports?.map(\.rendered) ?? [])
            if response.executionEnabled {
                lines.append("listener=\(response.workerHealth?.listenerReady == true ? "ready" : "unavailable")")
                if let port = response.listeningPort, port > 0 {
                    lines.append("listen_port=\(port)")
                }
                lines.append("pairing_store=\(response.workerHealth?.storageHealthy == true ? "ok" : "unavailable")")
            }
        }
        if let bootstrapState {
            lines.append("bootstrap=\(bootstrapState.completed ? "bootstrapped" : "pending")")
            lines.append("bootstrap_harnesses=\(bootstrapState.installedHarnesses.count)")
        } else if let bootstrapRecord {
            lines.append("bootstrap=\(bootstrapRecord.isBootstrapped ? "bootstrapped" : "pending")")
            lines.append("bootstrap_harnesses=\(bootstrapRecord.installedVersions.count)")
        } else {
            lines.append("bootstrap=not_bootstrapped")
            lines.append("bootstrap_harnesses=0")
        }
        lines.append("secret_references=\(secretReferenceCount)")
        if let benchmark = response?.benchmarkSummary, !benchmark.isExpired() {
            lines.append("link_class=\(benchmark.linkClass)")
            lines.append(
                "bundle_compression=\(DroneCLIBenchmarkResult.bundleCompressionPolicy(for: benchmark.linkClass))"
            )
        }
        switch worktrees {
        case .absent:
            break
        case .loaded(let summary):
            lines.append(contentsOf: summary.renderedLines)
        case .invalid:
            lines.append("fleet_worktrees=invalid")
        }
        return lines.joined(separator: "\n")
    }
}

struct DroneDoctorReport {
    let status: DroneStatusReport
    let socketHealthy: Bool
    let permissionsValid: Bool
    let signaturesValid: Bool
    let logsBounded: Bool
    let bootstrapReport: DroneBootstrapDoctorReport?

    var state: DroneOperationalState { status.state }
    var healthy: Bool {
        let baseHealthy = [.disabled, .listening, .paired].contains(status.state)
            && status.installed && status.launchdLoaded && socketHealthy && permissionsValid
            && signaturesValid && logsBounded
        guard let bootstrapReport else { return baseHealthy }
        return baseHealthy && bootstrapReport.passed
    }

    var rendered: String {
        var sections = [
            status.rendered,
            [
                "control_socket=\(socketHealthy ? "ok" : "failed")",
                "permissions=\(permissionsValid ? "ok" : "failed")",
                "signatures=\(signaturesValid ? "ok" : "failed")",
                "logs=\(logsBounded ? "bounded" : "unbounded")",
            ].joined(separator: "\n"),
        ]
        if let bootstrapReport {
            sections.append(bootstrapReport.rendered)
        } else {
            sections.append("bootstrap_gate=skipped")
        }
        return sections.joined(separator: "\n")
    }
}
