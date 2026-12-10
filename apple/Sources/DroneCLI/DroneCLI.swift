import Darwin
import Foundation

@main
enum DroneCLIMain {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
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
        } catch let error as DroneCLIUsageError {
            FileHandle.standardError.write(Data("drone: \(error.rawValue)\n\(DroneCLI.usage)\n".utf8))
            exit(64)
        } catch let error as DroneCLIError {
            FileHandle.standardError.write(Data("drone: \(error.message)\n".utf8))
            exit(error.exitCode)
        } catch DroneWorkerError.rollbackFailed {
            FileHandle.standardError.write(Data(
                "drone: install failed and rollback could not complete; releases retained; run drone doctor\n".utf8
            ))
            exit(1)
        } catch DroneWorkerError.notInstalled {
            FileHandle.standardError.write(Data("drone: worker is not installed\n".utf8))
            exit(1)
        } catch {
            FileHandle.standardError.write(Data("drone: operation failed; run drone doctor\n".utf8))
            exit(1)
        }
    }
}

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
    usage: drone setup [--workspace <dir>] [--permissions <list|all>] [--no-pair] [--yes]
           drone install [--workspace <dir>] [--permissions <list|all>]
           drone pair [--grant <list|all> | --no-grant]
           drone <uninstall|start|stop|restart|status|doctor|pairings|controllers|version>
           drone approve <request-id> [--grant <list|all>]
           drone reject <request-id>
           drone grant <controller-uuid> <terminal,files,jobs,git|all>
           drone revoke-grants <controller-uuid> <terminal,files,jobs,git|all>
           drone grant-tools <controller-uuid> <workspace-uuid> <files,jobs,git> <seconds:1-900>
           drone revoke <controller-uuid>
    """

    private let paths: DronePaths

    init(paths: DronePaths = DronePaths()) {
        self.paths = paths
    }

    func run(arguments: [String]) throws {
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
        case "setup":
            let options = try parseUsage { try DroneSetupOptions.parse(tail) }
            try runSetup(options: options, launchd: launchd)
        case "install":
            let options = try parseUsage { try DroneInstallOptions.parse(tail) }
            try runInstall(options: options, launchd: launchd)
        case "pair":
            let options = try parseUsage { try DronePairOptions.parse(tail) }
            try runPairCommand(options: options)
        case "approve":
            let options = try parseUsage { try DroneApproveOptions.parse(tail) }
            _ = try DroneControlClient(paths: paths).send(DroneControlRequest(
                command: "approve",
                requestID: options.requestID,
                permissions: options.grantPermissions
            ))
            if let grants = options.grantPermissions {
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
        case "status":
            let report = status(launchd: launchd)
            print(report.rendered)
            if report.state == .stopped { exit(1) }
            if report.state == .unhealthy || report.state == .incompatible { exit(2) }
        case "doctor":
            let report = doctor(launchd: launchd)
            print(report.rendered)
            if ![.disabled, .listening, .paired].contains(report.state) { exit(2) }
            if !report.healthy { exit(2) }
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
        let targetPaths = paths.configured(workspace: workspaceURL, permissionsPolicy: permissionsPolicy)
        try DroneInstaller(paths: targetPaths, launchd: launchd).install(source: sourceDirectory())
        print("installed \(targetPaths.label); execution \(targetPaths.workspace == nil ? "disabled" : "enabled")")
    }

    private func runSetup(options: DroneSetupOptions, launchd: DroneLaunchd) throws {
        guard Self.locateTmux() != nil else {
            throw DroneCLIError("tmux is required; install it with 'brew install tmux' and re-run 'drone setup'")
        }
        let interactive = isatty(STDIN_FILENO) != 0 && !options.assumeYes
        let workspaceURL = try resolveSetupWorkspace(options: options, interactive: interactive)
        let permissionsList = try resolveSetupPermissions(options: options)
        let permissionsCSV = permissionsList.joined(separator: ",")
        let targetPaths = paths.configured(workspace: workspaceURL, permissionsPolicy: permissionsCSV)

        try DroneInstaller(paths: targetPaths, launchd: launchd).install(source: sourceDirectory())
        guard let ready = waitForReady(launchd: launchd, timeout: 10) else {
            let report = doctor(launchd: launchd)
            print(report.rendered)
            throw DroneCLIError("worker did not become ready; inspect the diagnostics above", exitCode: 2)
        }
        let report = doctor(launchd: launchd)
        guard report.healthy else {
            print(report.rendered)
            throw DroneCLIError("worker health check failed", exitCode: 2)
        }
        print("""
        Drone is installed and running
          Workspace:   \(workspaceURL.path)
          Permissions: \(permissionsCSV)
          Service:     \(targetPaths.label) (LaunchAgent, starts at login)
          Status:      \(ready.state.rawValue)
        """)
        guard !options.skipPairing else { return }
        if ready.response?.paired == true {
            print("Already paired with a Pilot controller. Run 'drone pair' anytime to pair another Mac.")
            return
        }
        if interactive {
            print("")
            try pairInteractive(grantPermissions: permissionsList)
        } else {
            print("Next: open Pilot > Settings > Drones > Pair, then run 'drone pair' on this Mac.")
        }
    }

    private func resolveSetupWorkspace(options: DroneSetupOptions, interactive: Bool) throws -> URL {
        let chosen: URL
        let explicitWorkspace: Bool
        if let raw = options.workspace {
            chosen = DroneWorkspaceResolver.expandPath(raw)
            explicitWorkspace = true
        } else if let envWorkspace = paths.workspace {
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

    private func resolveSetupPermissions(options: DroneSetupOptions) throws -> [String] {
        if let permissions = options.permissions { return permissions }
        if let envPermissions = paths.permissionsPolicy,
           !envPermissions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try parseUsage { try DronePermissionsPolicy.parse(envPermissions) }
        }
        if let installed = DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent),
           let parsed = try? DronePermissionsPolicy.parse(installed) {
            return parsed
        }
        return DronePermissionsPolicy.allNames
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
            if let configured, let parsed = try? DronePermissionsPolicy.parse(configured) {
                grantPermissions = parsed
            } else {
                grantPermissions = DronePermissionsPolicy.allNames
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
        let hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        print("Waiting for Pilot to pair…")
        print("In Pilot, open Settings > Drones and click Pair on \"\(hostName)\".")
        print("Press Ctrl+C to stop.")
        fflush(stdout)

        let baselineControllers = Set((try? client.send(DroneControlRequest(command: "controllers")).controllers) ?? [])
        var handledRequests: Set<UUID> = []
        while true {
            let current = try client.status()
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
                let normalized = answer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                if normalized == "y" || normalized == "yes" {
                    _ = try client.send(DroneControlRequest(
                        command: "approve",
                        requestID: approval.requestID,
                        permissions: grantPermissions
                    ))
                    print("Approved on this Mac. Waiting for Pilot to finish connecting…")
                    fflush(stdout)
                    if waitForControllerConnection(
                        client: client,
                        requestID: approval.requestID,
                        baselineControllers: baselineControllers,
                        timeout: 30
                    ) {
                        if let grantPermissions {
                            print("Paired and granted (\(grantPermissions.joined(separator: ","))). This Mac is ready in Pilot.")
                        } else {
                            print("Paired. Run 'drone grant <controller-uuid> terminal' when ready to authorize work.")
                        }
                        return
                    }
                    print("Approved, but Pilot has not finished connecting yet. Confirm Approve in Pilot, then check 'drone status'.")
                    return
                }
                _ = try client.send(DroneControlRequest(command: "reject", requestID: approval.requestID))
                print("Rejected pairing request.")
                guard answer != nil else { return }
                print("Waiting for Pilot to pair…")
                fflush(stdout)
            }
            usleep(250_000)
        }
    }

    private func waitForReady(launchd: DroneLaunchd, timeout: TimeInterval) -> DroneStatusReport? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let report = status(launchd: launchd)
            if report.state == .listening || report.state == .paired {
                return report
            }
            usleep(100_000)
        }
        return nil
    }

    private func waitForControllerConnection(
        client: DroneControlClient,
        requestID: UUID,
        baselineControllers: Set<UUID>,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let response = try? client.send(DroneControlRequest(command: "controllers")) {
                let connected = Set(response.controllers ?? [])
                let requestPending = response.approvals.contains { $0.requestID == requestID }
                if !requestPending && (!connected.subtracting(baselineControllers).isEmpty || (baselineControllers.isEmpty && !connected.isEmpty)) {
                    return true
                }
            }
            usleep(200_000)
        }
        return false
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
            for controller in response.controllers ?? [] { print(controller.uuidString) }
        case "grant": print("granted")
        case "revoke-grants": print("grants revoked")
        case "revoke": print("revoked")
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
        return DroneStatusReport(
            state: state,
            response: response,
            installed: FileManager.default.fileExists(atPath: paths.launchAgent.path),
            launchdLoaded: loaded ?? false
        )
    }

    private func doctor(launchd: DroneLaunchd) -> DroneDoctorReport {
        let base = status(launchd: launchd)
        let socketHealthy = base.response != nil
        let permissions = base.installed && paths.permissionsAreValid()
        let signatures = base.installed && DroneSignatureVerifier.verify(paths: paths)
        let log = DroneLog(paths: paths)
        return DroneDoctorReport(
            status: base,
            socketHealthy: socketHealthy,
            permissionsValid: permissions,
            signaturesValid: signatures,
            logsBounded: log.isBounded()
        )
    }
}

struct DroneStatusReport {
    let state: DroneOperationalState
    let response: DroneControlResponse?
    let installed: Bool
    let launchdLoaded: Bool

    var rendered: String {
        var lines = [
            "state=\(state.rawValue)",
            "installed=\(installed)",
            "launchd=\(launchdLoaded)",
            "execution=\(response?.executionEnabled == true ? "configured" : "disabled")",
        ]
        if let response {
            lines.append("version=\(response.workerVersion)")
            lines.append("protocol=\(response.protocolVersion)")
            lines.append("pid=\(response.processIdentifier)")
            if response.executionEnabled {
                lines.append("listener=\(response.workerHealth?.listenerReady == true ? "ready" : "unavailable")")
                lines.append("pairing_store=\(response.workerHealth?.storageHealthy == true ? "ok" : "unavailable")")
            }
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

    var state: DroneOperationalState { status.state }
    var healthy: Bool {
        [.disabled, .listening, .paired].contains(status.state)
            && status.installed && status.launchdLoaded && socketHealthy && permissionsValid
            && signaturesValid && logsBounded
    }

    var rendered: String {
        status.rendered + "\n" + [
            "control_socket=\(socketHealthy ? "ok" : "failed")",
            "permissions=\(permissionsValid ? "ok" : "failed")",
            "signatures=\(signaturesValid ? "ok" : "failed")",
            "logs=\(logsBounded ? "bounded" : "unbounded")",
        ].joined(separator: "\n")
    }
}
