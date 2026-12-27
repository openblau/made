import Darwin
import Foundation

extension DroneCLI {
    func runInstall(options: DroneInstallOptions, launchd: DroneLaunchd, output: DroneCLIOutput) throws {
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
        if output.jsonMode {
            output.printJSON(.object([
                "installed": .bool(true),
                "label": .string(targetPaths.label),
                "execution_enabled": .bool(targetPaths.workspace != nil),
            ]))
        } else if !output.quiet {
            output.printLine("installed \(targetPaths.label); execution \(targetPaths.workspace == nil ? "disabled" : "enabled")")
        }
    }

    func runSetup(options: DroneSetupOptions, launchd: DroneLaunchd, output: DroneCLIOutput) throws {
        let interactive = isatty(STDIN_FILENO) != 0 && !options.assumeYes
        let workspaceURL = try resolveSetupWorkspace(options: options, interactive: interactive)
        let permissionsList = try parseUsage { try options.resolvedPermissions(paths: paths) }
        let permissionsCSV = permissionsList.joined(separator: ",")
        let previousPermissions = DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
            .flatMap { try? DronePermissionsPolicy.parse($0) }
        let targetPaths = paths.configured(
            workspace: workspaceURL,
            permissionsPolicy: permissionsCSV,
            listenPort: options.resolvedPort(paths: paths),
            displayName: options.resolvedDisplayName(paths: paths)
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

        try DroneInstaller(paths: targetPaths, launchd: launchd).install(source: sourceDirectory())

        let bootstrapOutcome: DroneBootstrapOutcome?
        if options.shouldInstallAgentTools {
            let outcome = try DroneBootstrapper(paths: targetPaths).bootstrapOnceIfNeeded()
            bootstrapOutcome = outcome
            if !outcome.wasAlreadyBootstrapped, permissionsList.contains("agent") {
                try launchd.restart()
            }
        } else {
            bootstrapOutcome = nil
        }

        let storedSecrets = try configureSetupSecrets(
            options: options,
            targetPaths: targetPaths,
            interactive: interactive
        )

        let doctorOptions = DroneDoctorOptions(skipBrewCheck: !options.shouldInstallAgentTools)
        guard let ready = waitForReady(launchd: launchd, timeout: 10) else {
            let report = doctor(launchd: launchd, options: doctorOptions)
            if output.jsonMode { output.printJSON(report.toJSON()) } else { output.printLine(report.rendered) }
            throw DroneCLIError("worker did not become ready; inspect the diagnostics above", exitCode: DroneCLIExitCode.usage)
        }
        for verification in storedSecrets {
            _ = try? DroneControlClient(paths: targetPaths, timeout: 5).registerSecretReference(name: verification.name)
        }
        let report = doctor(launchd: launchd, options: doctorOptions)
        guard report.healthy else {
            if output.jsonMode { output.printJSON(report.toJSON()) } else { output.printLine(report.rendered) }
            throw DroneCLIError("worker health check failed", exitCode: DroneCLIExitCode.usage)
        }
        if output.jsonMode {
            output.printJSON(.object([
                "installed": .bool(true),
                "workspace": .string(workspaceURL.path),
                "permissions": .array(permissionsList.map { .string($0) }),
                "status": .string(ready.state.rawValue),
            ]))
            return
        }
        printSetupSummary(
            workspaceURL: workspaceURL,
            permissionsCSV: permissionsCSV,
            targetPaths: targetPaths,
            readyState: ready.state,
            bootstrapOutcome: bootstrapOutcome,
            storedSecrets: storedSecrets,
            permissionsList: permissionsList,
            output: output
        )
        if options.permissions == nil, let previousPermissions, Set(previousPermissions) != Set(permissionsList) {
            output.printLine("Paired Pilots can now use \(permissionsCSV) (was \(previousPermissions.joined(separator: ","))).")
            output.printLine("To undo: drone setup --permissions \(previousPermissions.joined(separator: ","))")
        }
        if let enrolledRecord {
            _ = try? DroneControlClient(paths: targetPaths, timeout: 5).reloadTrustedControllers()
            let mode = enrolledRecord.enrollmentKeyBase64 != nil ? "auto-pair enrollment" : "pre-trusted key"
            output.printLine("Trusted Pilot \(enrolledRecord.controllerID.uuidString) configured (\(mode); grants: \(enrolledRecord.permissions.joined(separator: ","))).")
            return
        }
        guard !options.skipPairing else { return }
        if ready.response?.paired == true {
            output.printLine("Already paired with a Pilot controller. Run 'drone pair' anytime to pair another Mac.")
            return
        }
        if interactive {
            output.printLine("")
            try pairInteractive(grantPermissions: permissionsList, output: output)
        } else {
            output.printLine("Run 'drone pair' on this Mac, then choose Pair or Pair Again in Pilot > Settings > Drones.")
        }
    }

    private func configureSetupSecrets(
        options: DroneSetupOptions,
        targetPaths: DronePaths,
        interactive: Bool
    ) throws -> [DroneSecretVerificationResult] {
        guard options.configureSecrets || !options.secretSpecs.isEmpty else { return [] }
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
            verifications.append(try store.addSecret(name: name, value: value, verifyRoundTrip: true))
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
        permissionsList: [String],
        output: DroneCLIOutput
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
        output.printLine(lines.joined(separator: "\n"))
        if !storedSecrets.isEmpty, !permissionsList.contains("agent") {
            output.printLine(
                "Note: include 'agent' in --permissions (or run 'drone grant <controller-uuid> agent') "
                    + "to authorize agent harness execution."
            )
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

    func runTrustCommand(
        options: DroneTrustedControllerCLIOptions,
        requireEnrollmentToken: Bool,
        output: DroneCLIOutput
    ) throws {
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
        let ceiling = FileManager.default.fileExists(atPath: paths.launchAgent.path)
            ? DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
            : paths.permissionsPolicy ?? DronePermissionsPolicy.defaultPolicy
        let allowed = DronePermissionsPolicy.partition(record.permissions, ceiling: ceiling).allowed
        if output.jsonMode {
            output.printJSON(.object([
                "action": .string(verb),
                "controller_id": .string(record.controllerID.uuidString),
                "grants": .array(allowed.map { .string($0) }),
                "applied_live": .bool(reloaded),
            ]))
            return
        }
        let liveNote = reloaded ? " (applied to running worker)" : " (will apply when worker starts)"
        let active = allowed.isEmpty ? "none" : allowed.joined(separator: ",")
        output.printLine("\(verb) \(record.controllerID.uuidString) grants=\(active)\(liveNote)")
        if let warning = DronePermissionsPolicy.blockedGrantWarning(record.permissions, ceiling: ceiling) {
            output.writeErrorLine(warning)
        }
    }

    func runUntrustCommand(controllerID: UUID, output: DroneCLIOutput) throws {
        let removed = try DroneTrustedControllerStore(paths: paths).remove(controllerID: controllerID)
        _ = try? DroneControlClient(paths: paths, timeout: 5).reloadTrustedControllers()
        if output.jsonMode {
            output.printJSON(.object([
                "controller_id": .string(controllerID.uuidString),
                "removed": .bool(removed),
            ]))
        } else if !output.quiet {
            if removed {
                output.printLine("removed trusted controller \(controllerID.uuidString)")
            } else {
                output.printLine("controller \(controllerID.uuidString) was not in trusted list")
            }
        }
    }

    func runTrustedListCommand(output: DroneCLIOutput) throws {
        let records = try DroneTrustedControllerStore(paths: paths).load()
        if output.jsonMode {
            try output.printEncodableJSON(records)
            return
        }
        for record in records {
            let mode = record.enrollmentKeyBase64 != nil ? "auto-pair" : "key-only"
            output.printLine("\(record.controllerID.uuidString) mode=\(mode) grants=\(record.permissions.joined(separator: ","))")
        }
    }

    func runPairCommand(options: DronePairOptions, output: DroneCLIOutput) throws {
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
        try pairInteractive(grantPermissions: grantPermissions, output: output)
    }

    // MARK: - Push-Event-Driven `pairInteractive`, `waitForReady` & `waitForControllerConnection` (Zero Polling)

    private func pairInteractive(grantPermissions: [String]?, output: DroneCLIOutput) throws {
        let client = DroneControlClient(paths: paths, timeout: 5)
        let v2Client = DroneControlV2Client(paths: paths, timeout: 5)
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
        output.printLine("Waiting for Pilot to pair…")
        var label = hostName
        let bonjourID = paths.configuration.appendingPathComponent("bonjour-id")
        if let service = try? String(contentsOf: bonjourID, encoding: .utf8), service.hasPrefix("drone-"),
           let id = UUID(uuidString: String(service.dropFirst("drone-".count))) {
            label += " (Drone \(id.uuidString.prefix(8)))"
        }
        output.printLine("In Pilot, open Settings > Drones. Choose Pair or Pair Again for \(label).")
        output.printLine("Press Ctrl+C to stop.")

        var handledRequests: Set<UUID> = []
        var finishedPairing = false

        while !finishedPairing {
            if DroneCLISignalGuard.isInterrupted { throw DroneControlV2Error.interrupted }
            var pendingApproval: DroneApprovalSummary?
            try v2Client.streamBlocking(
                method: "events.subscribe",
                params: [
                    "topics": .array([.string("pairing.*"), .string("controller.*"), .string("machine.*")]),
                    "include_snapshot": .bool(true),
                ],
                shouldStop: { DroneCLISignalGuard.isInterrupted },
                onFrame: { frame in
                    if let approval = Self.extractUnhandledApproval(from: frame, handled: handledRequests) {
                        pendingApproval = approval
                        return false
                    }
                    return true
                }
            )
            guard let approval = pendingApproval else { return }
            handledRequests.insert(approval.requestID)
            output.printLine("")
            if approval.isKeyChange {
                output.printLine("WARNING: This controller's identity key changed.")
            }
            output.printLine("Pairing request from Pilot:")
            output.printLine("  Verification code: \(approval.verificationCode)")
            let actionDescription: String = if let grantPermissions {
                "Approve and grant (\(grantPermissions.joined(separator: ",")))"
            } else {
                "Approve pairing"
            }
            let answer = promptLine("Confirm this code matches Pilot. \(actionDescription)? [y/N] ")
            guard try client.status().approvals.contains(where: { $0.requestID == approval.requestID }) else {
                output.printLine("This request ended. Choose Pair Again in Pilot and compare the codes again.")
                guard answer != nil else { return }
                continue
            }
            let normalized = answer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if normalized == "y" || normalized == "yes" {
                var approveParams: [String: DroneControlJSON] = [
                    "request_id": .string(approval.requestID.uuidString),
                ]
                if let grantPermissions {
                    approveParams["permissions"] = .array(grantPermissions.map { .string($0) })
                }
                _ = try v2Client.call(method: "controllers.approve", params: approveParams)
                output.printLine("Approved on this Mac. Waiting for Pilot to finish connecting…")
                switch waitForControllerConnection(v2Client: v2Client, requestID: approval.requestID) {
                case .connected:
                    if let grantPermissions {
                        output.printLine("Paired and granted (\(grantPermissions.joined(separator: ","))). This Mac is ready in Pilot.")
                    } else {
                        output.printLine("Paired. Run 'drone grant <controller-uuid> terminal' when ready to authorize work.")
                    }
                    finishedPairing = true
                case .grantFailed:
                    throw DroneCLIError("Pilot connected, but access could not be granted. Run 'drone doctor'.")
                case .ended:
                    output.printLine("Pairing ended. Choose Pair Again in Pilot. Waiting for a new code…")
                case .unknown:
                    output.printLine("Approved on this Mac. Check for Connected in Pilot and run 'drone status' to verify.")
                    finishedPairing = true
                }
            } else {
                _ = try v2Client.call(
                    method: "controllers.reject",
                    params: ["request_id": .string(approval.requestID.uuidString)]
                )
                output.printLine("Rejected pairing request.")
                guard answer != nil else { return }
                output.printLine("Waiting for Pilot to pair…")
            }
        }
    }

    private static func extractUnhandledApproval(
        from frame: DroneControlV2Response,
        handled: Set<UUID>
    ) -> DroneApprovalSummary? {
        guard let result = frame.result else { return nil }
        if result["type"]?.stringValue == "snapshot",
           let approvals = result["snapshot"]?["status"]?["approvals"]?.arrayValue {
            for item in approvals {
                guard let idStr = item["requestID"]?.stringValue,
                      let uuid = UUID(uuidString: idStr),
                      !handled.contains(uuid),
                      let code = item["verificationCode"]?.stringValue
                else { continue }
                let isKeyChange = item["isKeyChange"]?.boolValue ?? false
                return DroneApprovalSummary(requestID: uuid, verificationCode: code, isKeyChange: isKeyChange)
            }
        }
        if let event = result["event"],
           event["topic"]?.stringValue == "pairing.requested",
           let payload = event["payload"],
           let idStr = payload["request_id"]?.stringValue,
           let uuid = UUID(uuidString: idStr),
           !handled.contains(uuid),
           let code = payload["verification_code"]?.stringValue {
            let isKeyChange = payload["is_key_change"]?.boolValue ?? false
            return DroneApprovalSummary(requestID: uuid, verificationCode: code, isKeyChange: isKeyChange)
        }
        return nil
    }

    /// Blocks on `kqueue` directory notification (until socket appears) and then on
    /// `DroneEventBus` (`events.subscribe` for `machine.*`) with zero busy-polling.
    private func waitForReady(launchd: DroneLaunchd, timeout: TimeInterval) -> DroneStatusReport? {
        let deadline = Date().addingTimeInterval(timeout)
        let v2Client = DroneControlV2Client(paths: paths, timeout: 5)
        while Date() < deadline {
            if DroneCLISignalGuard.isInterrupted { return nil }
            let report = status(launchd: launchd)
            if report.state == .listening || report.state == .paired {
                return report
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            if (try? paths.discoverActiveControlSocket()) != nil {
                var readyReport: DroneStatusReport?
                try? v2Client.streamBlocking(
                    method: "events.subscribe",
                    params: [
                        "topics": .array([.string("machine.*")]),
                        "include_snapshot": .bool(true),
                    ],
                    timeout: remaining,
                    shouldStop: { DroneCLISignalGuard.isInterrupted },
                    onFrame: { _ in
                        let current = status(launchd: launchd)
                        if current.state == .listening || current.state == .paired {
                            readyReport = current
                            return false
                        }
                        return true
                    }
                )
                if let readyReport { return readyReport }
            } else {
                waitForSocketDirectoryChange(timeout: min(remaining, 1.0))
            }
        }
        return nil
    }

    private func waitForSocketDirectoryChange(timeout: TimeInterval) {
        let dir = paths.resolvedControlSocket.deletingLastPathComponent()
        let fd = Darwin.open(dir.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else {
            let ms = max(10, min(200, Int(timeout * 1_000)))
            var pfd = pollfd(fd: -1, events: 0, revents: 0)
            _ = Darwin.poll(&pfd, 0, Int32(ms))
            return
        }
        defer { _ = Darwin.close(fd) }
        let kq = Darwin.kqueue()
        guard kq >= 0 else { return }
        defer { _ = Darwin.close(kq) }
        var change = Darwin.kevent(
            ident: UInt(fd),
            filter: Int16(EVFILT_VNODE),
            flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: UInt32(NOTE_WRITE | NOTE_RENAME | NOTE_EXTEND),
            data: 0,
            udata: nil
        )
        var event = Darwin.kevent()
        let clamped = max(0.01, timeout)
        var ts = timespec(
            tv_sec: Int(clamped),
            tv_nsec: Int((clamped - floor(clamped)) * 1_000_000_000)
        )
        _ = kevent(kq, &change, 1, &event, 1, &ts)
    }

    private enum PairingResult { case connected, ended, grantFailed, unknown }

    /// Blocks purely on `DroneEventBus` push events (`pairing.progress` / snapshot)
    /// until Pilot finishes connecting, fails grant, or ends the request (zero polling).
    private func waitForControllerConnection(v2Client: DroneControlV2Client, requestID: UUID) -> PairingResult {
        var outcome: PairingResult = .unknown
        do {
            try v2Client.streamBlocking(
                method: "events.subscribe",
                params: [
                    "topics": .array([.string("pairing.*"), .string("controller.*")]),
                    "include_snapshot": .bool(true),
                ],
                timeout: 130,
                shouldStop: { DroneCLISignalGuard.isInterrupted },
                onFrame: { frame in
                    guard let result = frame.result else { return true }
                    if result["type"]?.stringValue == "snapshot" {
                        if let progressMap = result["snapshot"]?["status"]?["pairingProgress"]?.objectValue {
                            switch progressMap[requestID.uuidString]?.stringValue {
                            case DronePairingProgress.connected.rawValue:
                                outcome = .connected; return false
                            case DronePairingProgress.grantFailed.rawValue:
                                outcome = .grantFailed; return false
                            case DronePairingProgress.waitingForPilot.rawValue:
                                return true
                            default:
                                outcome = .ended; return false
                            }
                        }
                        return true
                    }
                    if let event = result["event"],
                       event["topic"]?.stringValue == "pairing.progress",
                       let payload = event["payload"],
                       payload["request_id"]?.stringValue == requestID.uuidString {
                        switch payload["progress"]?.stringValue {
                        case DronePairingProgress.connected.rawValue:
                            outcome = .connected; return false
                        case DronePairingProgress.grantFailed.rawValue:
                            outcome = .grantFailed; return false
                        case DronePairingProgress.waitingForPilot.rawValue:
                            return true
                        default:
                            outcome = .ended; return false
                        }
                    }
                    return true
                }
            )
        } catch {
            return .unknown
        }
        return outcome
    }

    private func promptLine(_ prompt: String) -> String? {
        print(prompt, terminator: "")
        fflush(stdout)
        return readLine()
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
            for index in chunk.indices { chunk[index] = 0 }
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
        if let response {
            lines.append("version=\(response.workerVersion)")
            lines.append("protocol=\(response.protocolVersion)")
            lines.append("pid=\(response.processIdentifier)")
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

    func toJSON() -> DroneControlJSON {
        var obj: [String: DroneControlJSON] = [
            "state": .string(state.rawValue),
            "installed": .bool(installed),
            "launchd_loaded": .bool(launchdLoaded),
            "execution_enabled": .bool(response?.executionEnabled == true),
            "machine_status": .string(machineStatus.rawValue),
            "drain_requested": .bool(drainRequested),
            "secret_references": .int(Int64(secretReferenceCount)),
        ]
        if let activeJobId { obj["active_job_id"] = .string(activeJobId) }
        if let response {
            obj["version"] = .string(response.workerVersion)
            obj["protocol_version"] = .int(Int64(response.protocolVersion))
            obj["pid"] = .int(Int64(response.processIdentifier))
            if let port = response.listeningPort, port > 0 {
                obj["listening_port"] = .int(Int64(port))
            }
            if let health = response.workerHealth {
                obj["listener_ready"] = .bool(health.listenerReady)
                obj["paired"] = .bool(health.paired)
                obj["storage_healthy"] = .bool(health.storageHealthy)
            }
        }
        return .object(obj)
    }
}

struct DroneDoctorReport {
    let status: DroneStatusReport
    let controlSocketPath: String
    let socketHealthy: Bool
    let permissionsValid: Bool
    let permissionIssues: [DronePathCheckIssue]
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
                "control_socket_path=\(controlSocketPath)",
                "permissions=\(permissionsValid ? "ok" : "failed")",
                "signatures=\(signaturesValid ? "ok" : "failed")",
                "logs=\(logsBounded ? "bounded" : "unbounded")",
            ].joined(separator: "\n"),
        ]
        if !permissionIssues.isEmpty {
            let issueLines = permissionIssues.map { issue in
                "permission_issue=\(issue.path) expected=\(issue.expectedMode) actual=\(issue.actualMode ?? "missing") reason=\(issue.reason)"
            }
            sections.append(issueLines.joined(separator: "\n"))
        }
        if let bootstrapReport {
            sections.append(bootstrapReport.rendered)
        } else {
            sections.append("bootstrap_gate=skipped")
        }
        return sections.joined(separator: "\n")
    }

    func toJSON() -> DroneControlJSON {
        let issuesJSON = (try? DroneControlJSON.fromEncodable(permissionIssues)) ?? .array([])
        var obj: [String: DroneControlJSON] = [
            "healthy": .bool(healthy),
            "state": .string(state.rawValue),
            "status": status.toJSON(),
            "control_socket_path": .string(controlSocketPath),
            "control_socket_healthy": .bool(socketHealthy),
            "permissions_valid": .bool(permissionsValid),
            "permission_issues": issuesJSON,
            "signatures_valid": .bool(signaturesValid),
            "logs_bounded": .bool(logsBounded),
        ]
        if let bootstrapReport {
            obj["bootstrap_passed"] = .bool(bootstrapReport.passed)
        } else {
            obj["bootstrap_gate"] = .string("skipped")
        }
        return .object(obj)
    }
}
