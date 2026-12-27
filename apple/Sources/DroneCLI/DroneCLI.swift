import Darwin
import Foundation

enum DroneCLIUsageError: String, Error {
    case unknownCommand = "unknown command"
    case unexpectedArguments = "unexpected arguments"
}

struct DroneCLIError: Error {
    let message: String
    let exitCode: Int32

    init(_ message: String, exitCode: Int32 = DroneCLIExitCode.error) {
        self.message = message
        self.exitCode = exitCode
    }
}

struct DroneCLI {
    static let usage = DroneCLIHelpCatalog.rootUsage

    let paths: DronePaths
    let baseOutput: DroneCLIOutput

    init(
        paths: DronePaths = DronePaths(),
        output: DroneCLIOutput = DroneCLIOutput()
    ) {
        self.paths = paths
        self.baseOutput = output
    }

    /// Executes a `drone` invocation and returns the exact semantic exit code
    /// (`0`, `1`, `2`, `3`, `4`, `130`, or child exit code `mod 256` for `run --wait`).
    func execute(arguments: [String], stdinProvider: (() throws -> Data)? = nil) -> Int32 {
        let globals = DroneCLIGlobalOptions.parse(arguments)
        let output = baseOutput.withFlags(jsonMode: globals.json, quiet: globals.quiet)

        if globals.help {
            output.printLine(DroneCLIHelpCatalog.help(for: globals.command))
            return DroneCLIExitCode.ok
        }
        guard let command = globals.command else {
            output.printLine(DroneCLIHelpCatalog.rootUsage)
            return DroneCLIExitCode.ok
        }
        if command == "version" || command == "--version" {
            if globals.subcommandArguments.isEmpty {
                return renderVersion(output: output)
            }
            output.writeErrorEnvelope(DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "Unexpected arguments for 'version'.",
                retryable: false
            ))
            return DroneCLIExitCode.usage
        }

        do {
            return try dispatch(
                command: command,
                tail: globals.subcommandArguments,
                output: output,
                stdinProvider: stdinProvider
            )
        } catch let error as DroneCLIUsageError {
            let detail = DroneControlErrorDetail(
                code: DroneControlErrorCode.invalidParams,
                message: "\(error.rawValue).",
                retryable: false,
                didYouMean: error == .unknownCommand
                    ? DroneStringSuggestions.didYouMean(for: command, candidates: Self.allCommandNames)
                    : nil
            )
            output.writeErrorEnvelope(detail)
            if !output.jsonMode {
                output.writeErrorLine(DroneCLIHelpCatalog.help(for: error == .unknownCommand ? nil : command))
            }
            return DroneCLIExitCode.usage
        } catch let error as DroneControlV2Error {
            if case .interrupted = error {
                return DroneCLIExitCode.interrupted
            }
            output.writeErrorEnvelope(error.errorDetail)
            return DroneCLIExitCode.forControlError(error.errorDetail)
        } catch let error as DroneTargetResolveError {
            output.writeErrorEnvelope(error.errorDetail)
            return DroneCLIExitCode.forControlError(error.errorDetail)
        } catch let error as DroneCLIError {
            output.writeErrorEnvelope(DroneControlErrorDetail(
                code: error.exitCode == DroneCLIExitCode.usage ? DroneControlErrorCode.invalidParams : DroneControlErrorCode.internalError,
                message: error.message,
                retryable: false
            ))
            return error.exitCode
        } catch let error as DroneKeychainSecretError {
            output.writeErrorEnvelope(DroneControlErrorDetail(
                code: DroneControlErrorCode.secretResolutionFailed,
                message: error.errorDescription ?? "Keychain secret operation failed.",
                retryable: false
            ))
            return DroneCLIExitCode.error
        } catch let error as DroneBootstrapError {
            output.writeErrorEnvelope(DroneControlErrorDetail(
                code: DroneControlErrorCode.internalError,
                message: DroneBootstrapErrorFormatter.describe(error),
                retryable: false
            ))
            return DroneCLIExitCode.error
        } catch let error as DroneCLIBenchmarkError {
            output.writeErrorEnvelope(DroneControlErrorDetail(
                code: DroneControlErrorCode.internalError,
                message: error.errorDescription ?? "Benchmark probe failed.",
                retryable: false
            ))
            return DroneCLIExitCode.error
        } catch DroneWorkerError.rollbackFailed {
            output.writeErrorEnvelope(DroneControlErrorDetail(
                code: DroneControlErrorCode.internalError,
                message: "Install failed and rollback could not complete; releases retained; run drone doctor.",
                retryable: false
            ))
            return DroneCLIExitCode.error
        } catch DroneWorkerError.notInstalled {
            output.writeErrorEnvelope(DroneControlErrorDetail(
                code: DroneControlErrorCode.daemonUnavailable,
                message: "Worker is not installed.",
                retryable: false
            ))
            return DroneCLIExitCode.error
        } catch {
            output.writeErrorEnvelope(DroneControlErrorDetail(
                code: DroneControlErrorCode.internalError,
                message: "Operation failed; run drone doctor.",
                retryable: false
            ))
            return DroneCLIExitCode.error
        }
    }

    static let allCommandNames = [
        "api", "events", "sessions", "describe", "label", "close",
        "run", "wait", "capture", "send", "send-key",
        "setup", "install", "uninstall", "start", "stop", "restart",
        "status", "doctor", "drain", "resume", "pair", "pairings",
        "enroll", "trust", "untrust", "trusted", "controllers",
        "approve", "reject", "grant", "revoke-grants", "grant-tools",
        "revoke", "secrets", "version", "help",
    ]

    private func renderVersion(output: DroneCLIOutput) -> Int32 {
        if output.jsonMode {
            if let response = try? DroneControlV2Client(paths: paths, timeout: 1).call(method: "server.version"),
               let result = response.result {
                output.printJSON(result)
            } else {
                output.printJSON(DroneControlSchemaRegistry.serverVersionJSON())
            }
        } else {
            output.printLine(DroneVersion.report)
        }
        return DroneCLIExitCode.ok
    }

    private func dispatch(
        command: String,
        tail: [String],
        output: DroneCLIOutput,
        stdinProvider: (() throws -> Data)?
    ) throws -> Int32 {
        if ["controllers", "grant", "revoke-grants", "grant-tools", "revoke"].contains(command) {
            try runOwnerCommand([command] + tail, output: output)
            return DroneCLIExitCode.ok
        }
        let launchd = DroneLaunchd(paths: paths)
        switch command {
        case "api":
            try runAPICommand(tail, output: output, stdinProvider: stdinProvider)
            return DroneCLIExitCode.ok
        case "events":
            try runEventsCommand(tail, output: output)
            return DroneCLIExitCode.ok
        case "sessions":
            try runSessionsCommand(tail, output: output)
            return DroneCLIExitCode.ok
        case "describe":
            try runDescribeCommand(tail, output: output)
            return DroneCLIExitCode.ok
        case "label":
            try runLabelCommand(tail, output: output)
            return DroneCLIExitCode.ok
        case "close":
            try runCloseCommand(tail, output: output)
            return DroneCLIExitCode.ok
        case "run":
            return try runExecCommand(tail, output: output)
        case "wait":
            return try runWaitCommand(tail, output: output)
        case "capture":
            try runCaptureCommand(tail, output: output)
            return DroneCLIExitCode.ok
        case "send":
            try runSendCommand(tail, output: output, stdinProvider: stdinProvider)
            return DroneCLIExitCode.ok
        case "send-key":
            try runSendKeyCommand(tail, output: output)
            return DroneCLIExitCode.ok
        case "drain":
            try runDrainV2Command(tail, output: output)
            return DroneCLIExitCode.ok
        case "setup":
            let options = try parseUsage { try DroneSetupOptions.parse(tail) }
            try runSetup(options: options, launchd: launchd, output: output)
            return DroneCLIExitCode.ok
        case "install":
            let options = try parseUsage { try DroneInstallOptions.parse(tail) }
            try runInstall(options: options, launchd: launchd, output: output)
            return DroneCLIExitCode.ok
        case "pair":
            let options = try parseUsage { try DronePairOptions.parse(tail) }
            try runPairCommand(options: options, output: output)
            return DroneCLIExitCode.ok
        case "enroll":
            let options = try parseUsage {
                try DroneTrustedControllerCLIOptions.parse(tail, requireEnrollmentToken: true)
            }
            try runTrustCommand(options: options, requireEnrollmentToken: true, output: output)
            return DroneCLIExitCode.ok
        case "trust":
            let options = try parseUsage {
                try DroneTrustedControllerCLIOptions.parse(tail, requireEnrollmentToken: false)
            }
            try runTrustCommand(options: options, requireEnrollmentToken: false, output: output)
            return DroneCLIExitCode.ok
        case "untrust":
            guard tail.count == 1, let controllerID = UUID(uuidString: tail[0]) else {
                throw DroneCLIUsageError.unexpectedArguments
            }
            try runUntrustCommand(controllerID: controllerID, output: output)
            return DroneCLIExitCode.ok
        case "trusted":
            guard tail.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
            try runTrustedListCommand(output: output)
            return DroneCLIExitCode.ok
        case "secrets":
            let secretsCommand = try parseUsage { try DroneSecretsCommand.parse(tail) }
            try runSecretsCommand(secretsCommand, output: output)
            return DroneCLIExitCode.ok
        case "doctor":
            let options = try parseUsage { try DroneDoctorOptions.parse(tail) }
            return try runDoctorCommand(options: options, launchd: launchd, output: output)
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
            if output.jsonMode {
                output.printJSON(.object([
                    "approved": .bool(true),
                    "request_id": .string(options.requestID.uuidString),
                    "permissions": .array((grants ?? []).map { .string($0) }),
                ]))
            } else if !output.quiet {
                if let grants {
                    output.printLine("approved \(options.requestID.uuidString) (granting \(grants.joined(separator: ",")) on connect)")
                } else {
                    output.printLine("approved \(options.requestID.uuidString)")
                }
            }
            return DroneCLIExitCode.ok
        case "reject":
            guard tail.count == 1, let requestID = UUID(uuidString: tail[0]) else {
                throw DroneCLIUsageError.unexpectedArguments
            }
            _ = try DroneControlClient(paths: paths).send(DroneControlRequest(
                command: "reject",
                requestID: requestID
            ))
            if output.jsonMode {
                output.printJSON(.object(["rejected": .bool(true), "request_id": .string(requestID.uuidString)]))
            } else if !output.quiet {
                output.printLine("rejected \(requestID.uuidString)")
            }
            return DroneCLIExitCode.ok
        default:
            guard tail.isEmpty else { throw DroneCLIUsageError.unexpectedArguments }
            return try runSimpleCommand(command, launchd: launchd, output: output)
        }
    }

    private func runSimpleCommand(_ command: String, launchd: DroneLaunchd, output: DroneCLIOutput) throws -> Int32 {
        switch command {
        case "uninstall":
            try DroneInstaller(paths: paths, launchd: launchd).uninstall()
            if output.jsonMode {
                output.printJSON(.object(["uninstalled": .bool(true)]))
            } else if !output.quiet {
                output.printLine("uninstalled; retained configuration, identity, pairing state, and logs")
            }
            return DroneCLIExitCode.ok
        case "start":
            try launchd.start()
            if output.jsonMode {
                output.printJSON(.object(["started": .bool(true)]))
            } else if !output.quiet {
                output.printLine("start requested")
            }
            return DroneCLIExitCode.ok
        case "stop":
            try launchd.stop()
            if output.jsonMode {
                output.printJSON(.object(["stopped": .bool(true)]))
            } else if !output.quiet {
                output.printLine("stopped")
            }
            return DroneCLIExitCode.ok
        case "restart":
            try launchd.restart()
            if output.jsonMode {
                output.printJSON(.object(["restarted": .bool(true)]))
            } else if !output.quiet {
                output.printLine("restart requested")
            }
            return DroneCLIExitCode.ok
        case "resume":
            let response = try DroneControlClient(paths: paths, timeout: 10).resume()
            let machineStatus = response.machineStatus ?? .idle
            if output.jsonMode {
                var obj: [String: DroneControlJSON] = [
                    "machine_status": .string(machineStatus.rawValue),
                    "drain_requested": .bool(false),
                ]
                if let activeJobId = response.activeJobId { obj["active_job_id"] = .string(activeJobId) }
                output.printJSON(.object(obj))
            } else if !output.quiet {
                output.printLine("machine_status=\(machineStatus.rawValue)")
                if let activeJobId = response.activeJobId { output.printLine("active_job_id=\(activeJobId)") }
                output.printLine("drain_requested=false")
            }
            return DroneCLIExitCode.ok
        case "status":
            let report = status(launchd: launchd)
            if output.jsonMode {
                output.printJSON(report.toJSON())
            } else {
                output.printLine(report.rendered)
            }
            if report.state == .stopped { return DroneCLIExitCode.error }
            if report.state == .unhealthy || report.state == .incompatible { return DroneCLIExitCode.usage }
            return DroneCLIExitCode.ok
        case "pairings":
            let response = try DroneControlClient(paths: paths).status()
            if output.jsonMode {
                try output.printEncodableJSON(response.approvals)
            } else {
                for approval in response.approvals {
                    output.printLine("\(approval.requestID.uuidString) \(approval.verificationCode) changed=\(approval.isKeyChange)")
                }
            }
            return DroneCLIExitCode.ok
        default:
            throw DroneCLIUsageError.unknownCommand
        }
    }

    func parseUsage<T>(_ parse: () throws -> T) throws -> T {
        do { return try parse() } catch { throw DroneCLIUsageError.unexpectedArguments }
    }

    private func runDoctorCommand(
        options: DroneDoctorOptions,
        launchd: DroneLaunchd,
        output: DroneCLIOutput
    ) throws -> Int32 {
        if options.runBenchmark {
            let result = try runBenchmark(options: options)
            if output.jsonMode {
                try output.printEncodableJSON(result)
            } else {
                output.printLine(result.rendered)
            }
            return DroneCLIExitCode.ok
        }
        let report = doctor(launchd: launchd, options: options)
        if output.jsonMode {
            output.printJSON(report.toJSON())
        } else {
            output.printLine(report.rendered)
        }
        if ![.disabled, .listening, .paired].contains(report.state) || !report.healthy {
            return DroneCLIExitCode.usage
        }
        return DroneCLIExitCode.ok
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

    private func runSecretsCommand(_ command: DroneSecretsCommand, output: DroneCLIOutput) throws {
        let store = DroneKeychainSecretStore(paths: paths)
        switch command {
        case .add(let name, let suppliedValue):
            try DroneKeychainSecretValidation.validateSecretName(name)
            let secretValue = try suppliedValue ?? DroneSecretInputReader.readSingleSecretValue(for: name)
            let verification = try store.addSecret(name: name, value: secretValue, verifyRoundTrip: true)
            _ = try? DroneControlClient(paths: paths, timeout: 5).registerSecretReference(name: name)
            if output.jsonMode {
                try output.printEncodableJSON(verification)
            } else if !output.quiet {
                output.printLine(
                    "stored secret reference \(verification.name) "
                        + "(service=\(verification.keychainService), verified=\(verification.verified), "
                        + "access=\(verification.accessPolicy))"
                )
            }
        case .list:
            let names = try store.listSecretReferences()
            if output.jsonMode {
                output.printJSON(.object(["references": .array(names.map { .string($0) })]))
            } else {
                for name in names { output.printLine(name) }
            }
        case .remove(let name):
            try store.deleteSecret(name: name)
            _ = try? DroneControlClient(paths: paths, timeout: 5).removeSecretReference(name: name)
            if output.jsonMode {
                output.printJSON(.object(["removed": .bool(true), "name": .string(name)]))
            } else if !output.quiet {
                output.printLine("removed secret reference \(name)")
            }
        case .verify(let name):
            if let name {
                let result = try store.verifySecret(name: name)
                if output.jsonMode {
                    try output.printEncodableJSON(result)
                } else {
                    output.printLine("verified=\(result.verified) name=\(result.name) service=\(result.keychainService)")
                }
                if !result.verified {
                    throw DroneCLIError("secret reference '\(result.name)' failed verification")
                }
                return
            }
            let results = try store.verifyAllSecrets()
            if output.jsonMode {
                try output.printEncodableJSON(results)
            } else if results.isEmpty {
                output.printLine("no secret references configured")
                return
            } else {
                for result in results {
                    output.printLine("verified=\(result.verified) name=\(result.name) service=\(result.keychainService)")
                }
            }
            if results.contains(where: { !$0.verified }) {
                throw DroneCLIError("one or more secret references failed verification")
            }
        }
    }

    private func runOwnerCommand(_ arguments: [String], output: DroneCLIOutput) throws {
        if arguments == ["revoke", "--secrets"] {
            let removed = try DroneKeychainSecretStore(paths: paths).revokeAllSecrets()
            _ = try? DroneControlClient(paths: paths, timeout: 5).revokeSecretReferences()
            if output.jsonMode {
                output.printJSON(.object(["revoked_secret_count": .int(Int64(removed.count))]))
            } else {
                let label = removed.count == 1 ? "secret" : "secrets"
                output.printLine("revoked \(removed.count) keychain \(label)")
            }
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
            if output.jsonMode {
                try output.printEncodableJSON(lease)
            } else {
                output.printLine(String(decoding: try DroneControlCodec.encode(lease), as: UTF8.self))
            }
        case "controllers":
            if output.jsonMode {
                output.printJSON(.object([
                    "controllers": .array((response.controllers ?? []).map { .string($0.uuidString) }),
                ]))
            } else {
                for controller in response.controllers ?? [] { output.printLine(controller.uuidString) }
            }
        case "grant":
            if output.jsonMode { output.printJSON(.object(["granted": .bool(true)])) } else { output.printLine("granted") }
        case "revoke-grants":
            if output.jsonMode { output.printJSON(.object(["revoked_grants": .bool(true)])) } else { output.printLine("grants revoked") }
        case "revoke":
            var removedCount = response.revokedSecretCount ?? 0
            if request.revokeSecrets == true, response.revokedSecretCount == nil {
                removedCount = try DroneKeychainSecretStore(paths: paths).revokeAllSecrets().count
                _ = try? DroneControlClient(paths: paths, timeout: 5).revokeSecretReferences()
            }
            if output.jsonMode {
                output.printJSON(.object([
                    "revoked": .bool(true),
                    "revoked_secret_count": .int(Int64(removedCount)),
                ]))
            } else {
                output.printLine("revoked")
                if removedCount > 0 {
                    let label = removedCount == 1 ? "secret" : "secrets"
                    output.printLine("removed \(removedCount) keychain \(label)")
                }
            }
        default: throw DroneCLIUsageError.unknownCommand
        }
    }

    func sourceDirectory() throws -> URL {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else {
            throw DroneWorkerError.invalidInstallation
        }
        return executable.deletingLastPathComponent()
    }

    func status(launchd: DroneLaunchd) -> DroneStatusReport {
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
            worktrees: worktrees
        )
    }

    func doctor(
        launchd: DroneLaunchd,
        options: DroneDoctorOptions = DroneDoctorOptions()
    ) -> DroneDoctorReport {
        let base = status(launchd: launchd)
        let socketHealthy = base.response != nil
        let permissionIssues = paths.permissionIssues(includeControlSocket: true)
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
            controlSocketPath: ((try? paths.discoverActiveControlSocket()) ?? paths.resolvedControlSocket).path,
            socketHealthy: socketHealthy,
            permissionsValid: permissions,
            permissionIssues: permissionIssues,
            signaturesValid: signatures,
            logsBounded: log.isBounded(),
            bootstrapReport: bootstrapReport
        )
    }
}
