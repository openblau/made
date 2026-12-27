import CryptoKit
import Darwin
import Foundation

protocol DroneLaunchdManaging {
    var isLoaded: Bool { get throws }
    func bootstrap() throws
    func stop() throws
    func handoffPID(for plist: Data) throws -> Int32?
    func restartKeepingSockets(previousPID: Int32) throws
}

extension DroneLaunchdManaging {
    func handoffPID(for plist: Data) throws -> Int32? { nil }
    func restartKeepingSockets(previousPID: Int32) throws { throw DroneWorkerError.launchdUnavailable }
}

struct DroneLaunchd: DroneLaunchdManaging {
    let paths: DronePaths
    var commandTimeout: TimeInterval = 10
    var execute: ([String], TimeInterval) throws -> Int32 = { arguments, timeout in
        try DroneProcess.run(
            executable: URL(fileURLWithPath: "/bin/launchctl"), arguments: arguments, timeout: timeout
        )
    }

    private var domain: String { "gui/\(getuid())" }
    private var service: String { "\(domain)/\(paths.label)" }

    var isLoaded: Bool {
        get throws { try probe(timeout: commandTimeout) }
    }

    private func probe(timeout: TimeInterval) throws -> Bool {
        switch try runLaunchd(["print", service], timeout: timeout) {
        case 0: return true
        case 113: return false // launchctl's service-not-found result
        default: throw DroneWorkerError.launchdUnavailable
        }
    }

    func bootstrap() throws {
        DroneLaunchAgent.prepareCrashLog(paths: paths)
        guard try runLaunchd(["bootstrap", domain, paths.launchAgent.path]) == 0 else {
            throw DroneWorkerError.launchdUnavailable
        }
    }

    func start() throws {
        guard FileManager.default.fileExists(atPath: paths.launchAgent.path) else {
            throw DroneWorkerError.notInstalled
        }
        if try isLoaded {
            DroneLaunchAgent.prepareCrashLog(paths: paths)
            guard try runLaunchd(["kickstart", service]) == 0 else {
                throw DroneWorkerError.operationFailed
            }
        } else {
            try bootstrap()
        }
    }

    func stop() throws {
        guard commandTimeout.isFinite, commandTimeout > 0 else { throw DroneWorkerError.processTimedOut }
        let deadline = ContinuousClock.now + .seconds(commandTimeout)
        if try probe(timeout: remaining(until: deadline)) {
            guard try runLaunchd(["bootout", service], timeout: remaining(until: deadline)) == 0 else {
                throw DroneWorkerError.operationFailed
            }
            while try probe(timeout: remaining(until: deadline)) {
                let pause = min(0.05, try remaining(until: deadline))
                usleep(useconds_t(pause * 1_000_000))
            }
        }
        try? FileManager.default.removeItem(at: paths.controlSocket)
    }

    func handoffPID(for plist: Data) throws -> Int32? {
        guard let old = try? Data(contentsOf: paths.launchAgent),
              let proposed = try PropertyListSerialization.propertyList(from: plist, format: nil) as? NSDictionary,
              let installed = try PropertyListSerialization.propertyList(from: old, format: nil) as? NSDictionary,
              proposed == installed, let status = try? DroneControlClient(paths: paths, timeout: 2).status(),
              status.socketActivated == true else { return nil }
        return status.processIdentifier
    }

    func restartKeepingSockets(previousPID: Int32) throws {
        guard try runLaunchd(["kill", "SIGUSR1", service]) == 0 else { throw DroneWorkerError.launchdUnavailable }
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            if let status = try? DroneControlClient(paths: paths, timeout: 1).status(), status.processIdentifier != previousPID,
               status.socketActivated == true, !status.executionEnabled || status.workerHealth?.listenerReady == true { return }
            usleep(100_000)
        }
        throw DroneWorkerError.processTimedOut
    }

    func restart() throws {
        guard FileManager.default.fileExists(atPath: paths.launchAgent.path) else {
            throw DroneWorkerError.notInstalled
        }
        try stop()
        try bootstrap()
    }

    private func remaining(until deadline: ContinuousClock.Instant) throws -> TimeInterval {
        let duration = ContinuousClock.now.duration(to: deadline)
        guard duration > .zero else { throw DroneWorkerError.processTimedOut }
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }

    private func runLaunchd(_ arguments: [String], timeout: TimeInterval? = nil) throws -> Int32 {
        try execute(arguments, timeout ?? commandTimeout)
    }

}

struct DroneInstaller {
    let paths: DronePaths
    let launchd: any DroneLaunchdManaging

    func install(source: URL, configuration: DroneWorkerConfiguration? = nil) throws {
        try paths.prepareInstallationDirectories()
        let sourceCLI = source.appendingPathComponent("drone")
        let sourceDaemon = source.appendingPathComponent("droned")
        try DroneFileSystem.requireExecutable(sourceCLI)
        try DroneFileSystem.requireExecutable(sourceDaemon)

        let previous = try DroneInstallationSnapshot(paths: paths, wasLoaded: try launchd.isLoaded)
        let release = paths.releases.appendingPathComponent(
            "\(DroneVersion.marketing)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: release, withIntermediateDirectories: false)
        try DroneFileSystem.setMode(0o700, for: release)
        var stoppedPrevious = false
        do {
            try FileManager.default.copyItem(at: sourceCLI, to: release.appendingPathComponent("drone"))
            try FileManager.default.copyItem(at: sourceDaemon, to: release.appendingPathComponent("droned"))
            try FileManager.default.createSymbolicLink(atPath: release.appendingPathComponent("drone-open").path, withDestinationPath: "drone")
            try DroneFileSystem.setMode(0o755, for: release.appendingPathComponent("drone"))
            try DroneFileSystem.setMode(0o755, for: release.appendingPathComponent("droned"))
            let plist = try DroneLaunchAgent.encode(paths: paths)

            let handoff = try previous.wasLoaded ? launchd.handoffPID(for: plist) : nil
            if handoff == nil { try launchd.stop() }
            stoppedPrevious = true
            try configuration?.save(to: paths)
            try DroneFileSystem.replaceSymbolicLink(
                target: "releases/\(release.lastPathComponent)",
                at: paths.current
            )
            try DroneFileSystem.writeAtomically(plist, to: paths.launchAgent, mode: 0o644)
            if let handoff { try launchd.restartKeepingSockets(previousPID: handoff) } else { try launchd.bootstrap() }
            pruneReleases()
        } catch {
            let installationError = error
            if stoppedPrevious {
                do {
                    // A failed bootstrap can still leave a loaded job. Stop it
                    // before restoring the previous release and configuration.
                    try launchd.stop()
                    try previous.restore(paths: paths)
                    if previous.wasLoaded { try launchd.bootstrap() }
                } catch {
                    // Preserve both releases if restoration fails; never delete
                    // binaries that current or a loaded job might still use.
                    throw DroneWorkerError.rollbackFailed
                }
            }
            try? FileManager.default.removeItem(at: release)
            throw installationError
        }
    }

    func uninstall() throws {
        try launchd.stop()
        for item in [paths.launchAgent, paths.current, paths.releases] {
            if FileManager.default.fileExists(atPath: item.path) {
                try FileManager.default.removeItem(at: item)
            }
        }
        try? FileManager.default.removeItem(at: paths.controlSocket)
    }

    private func pruneReleases() {
        guard let releases = try? FileManager.default.contentsOfDirectory(
            at: paths.releases,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let currentRelease = paths.current.resolvingSymlinksInPath().standardizedFileURL
        var executable = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(getpid(), &executable, UInt32(executable.count))
        let runningRelease = length > 0 ? URL(fileURLWithPath: String(decoding: executable.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self))
            .deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL : nil
        let obsolete = releases
            .filter { $0.standardizedFileURL != currentRelease && $0.standardizedFileURL != runningRelease }
            .sorted { lhs, rhs in
                let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return left > right
            }
            .dropFirst()
        for release in obsolete { try? FileManager.default.removeItem(at: release) }
    }
}

enum DroneLaunchAgent {
    static func crashLogURL(paths: DronePaths) -> URL {
        paths.logs.appendingPathComponent("droned-stderr.log")
    }

    static func prepareCrashLog(paths: DronePaths) {
        try? DroneFileSystem.ensurePrivateDirectory(paths.logs)
        let url = crashLogURL(paths: paths)
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid() else { return }
            if info.st_size > off_t(paths.logLimit) {
                let keepBytes = max(1, min(paths.logLimit / 2, Int(info.st_size)))
                if let handle = try? FileHandle(forReadingFrom: url) {
                    try? handle.seek(toOffset: UInt64(max(0, Int64(info.st_size) - Int64(keepBytes))))
                    let tail = (try? handle.read(upToCount: keepBytes)) ?? Data()
                    try? handle.close()
                    try? DroneFileSystem.writeAtomically(tail, to: url, mode: 0o600)
                }
            } else { try? DroneFileSystem.setMode(0o600, for: url) }
        } else if errno == ENOENT {
            let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if fd >= 0 { _ = Darwin.close(fd) }
        }
    }

    static func dictionary(paths: DronePaths) -> [String: Any] {
        var propertyList: [String: Any] = [
            "Label": paths.label,
            "ProgramArguments": [paths.installedDaemon.path],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 5,
            "ExitTimeOut": 10,
            "ProcessType": "Standard",
            "WorkingDirectory": paths.root.path,
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": crashLogURL(paths: paths).path,
        ]
        var environment = paths.daemonEnvironment
        environment["BLAU_DRONE_SOCKET_ACTIVATION"] = "1"
        propertyList["EnvironmentVariables"] = environment
        var sockets: [String: Any] = ["DroneControl": ["SockPathName": paths.controlSocket.path, "SockPathMode": 0o600, "SockType": "stream"]]
        if paths.workspace != nil {
            sockets["DroneLAN"] = ["SockServiceName": String(paths.listenPort ?? paths.defaultActivatedPort()), "SockType": "stream"]
        }
        propertyList["Sockets"] = sockets
        return propertyList
    }

    static func encode(paths: DronePaths) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dictionary(paths: paths), format: .xml, options: 0)
    }
}

enum DroneSignatureVerifier {
    static func verify(paths: DronePaths) -> Bool {
        [paths.installedCLI, paths.installedDaemon].allSatisfy { executable in
            (try? DroneProcess.run(
                executable: URL(fileURLWithPath: "/usr/bin/codesign"),
                arguments: ["--verify", "--strict", executable.path], timeout: 10
            )) == 0
        }
    }
}

enum DroneProcess {
    static func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> Int32 {
        guard timeout.isFinite, timeout >= 0 else { throw DroneWorkerError.processTimedOut }
        let process = Process()
        process.executableURL = executable; process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 0.1) == .timedOut {
                let pid = process.processIdentifier
                if pid > 0 { _ = kill(pid, SIGKILL) }
                _ = exited.wait(timeout: .now() + 2.0)
            }
            process.waitUntilExit()
            throw DroneWorkerError.processTimedOut
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}

struct DroneInstallOptions: Equatable, Sendable {
    var workspace: String?
    var permissions: [String]?
    var port: UInt16?
    var name: String?

    static func parse(_ arguments: [String]) throws -> Self {
        var options = Self()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if try options.consumeCommonFlag(argument, arguments: arguments, index: &index) { continue }
            throw DroneWorkerError.invalidArguments
        }
        try options.validate()
        return options
    }

    mutating func consumeCommonFlag(_ argument: String, arguments: [String], index: inout Int) throws -> Bool {
        switch argument {
        case "--workspace", "-w":
            guard index + 1 < arguments.count, workspace == nil else { throw DroneWorkerError.invalidArguments }
            workspace = arguments[index + 1]; index += 2; return true
        case "--permissions", "-p":
            guard index + 1 < arguments.count, permissions == nil else { throw DroneWorkerError.invalidArguments }
            permissions = try DronePermissionsPolicy.parse(arguments[index + 1]); index += 2; return true
        case "--port":
            guard index + 1 < arguments.count, port == nil,
                  let parsed = UInt16(arguments[index + 1]), parsed > 0
            else { throw DroneWorkerError.invalidArguments }
            port = parsed; index += 2; return true
        case "--name", "-n":
            guard index + 1 < arguments.count, name == nil else { throw DroneWorkerError.invalidArguments }
            name = arguments[index + 1]; index += 2; return true
        default:
            if argument.hasPrefix("--workspace="), workspace == nil {
                workspace = String(argument.dropFirst("--workspace=".count)); index += 1; return true
            }
            if argument.hasPrefix("--permissions="), permissions == nil {
                permissions = try DronePermissionsPolicy.parse(String(argument.dropFirst("--permissions=".count)))
                index += 1; return true
            }
            if argument.hasPrefix("--port="), port == nil,
               let parsed = UInt16(String(argument.dropFirst("--port=".count))), parsed > 0 {
                port = parsed; index += 1; return true
            }
            if argument.hasPrefix("--name="), name == nil {
                name = String(argument.dropFirst("--name=".count)); index += 1; return true
            }
            return false
        }
    }

    mutating func validate() throws {
        if let workspace, workspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DroneWorkerError.invalidArguments
        }
        if let rawName = name {
            guard let sanitized = DroneMachineIdentity.sanitizeDisplayName(rawName) else {
                throw DroneWorkerError.invalidArguments
            }
            name = sanitized
        }
    }
}

struct DroneSetupSecretSpec:
    Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let name: String
    let value: String?

    init(name: String, value: String?) {
        self.name = name
        self.value = value
    }

    var description: String {
        "DroneSetupSecretSpec(name: \(name), value: \(value == nil ? "<env>" : "<redacted>"))"
    }

    var debugDescription: String {
        description
    }

    var customMirror: Mirror {
        Mirror(self, children: [
            "name": name,
            "hasInlineValue": value != nil,
        ])
    }

    static func parse(_ raw: String) throws -> Self {
        if let equalsIndex = raw.firstIndex(of: "=") {
            let name = String(raw[..<equalsIndex])
            let value = String(raw[raw.index(after: equalsIndex)...])
            guard DroneKeychainSecretValidation.isValidSecretName(name),
                  DroneKeychainSecretValidation.isValidSecretValue(value)
            else { throw DroneWorkerError.invalidArguments }
            return Self(name: name, value: value)
        }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DroneKeychainSecretValidation.isValidSecretName(name) else {
            throw DroneWorkerError.invalidArguments
        }
        return Self(name: name, value: nil)
    }
}

struct DroneSetupOptions: Equatable, Sendable {
    var workspace: String?
    var permissions: [String]?
    var port: UInt16?
    var name: String?
    var ifIdle = false
    var graceful = false
    var wait = false
    var force = false
    var skipPairing = false
    var assumeYes = false
    var configureSecrets = false
    var secretSpecs: [DroneSetupSecretSpec] = []
    var enrollToken: String?
    var trustController: String?
    enum AgentTools: Equatable, Sendable {
        case install, skip
    }
    var installACPAdapters = false
    var agentTools: AgentTools?
    var shouldInstallAgentTools: Bool { agentTools == .install }

    func resolvedTrustedControllerSpec(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let enrollToken { return enrollToken }
        if let trustController { return trustController }
        if let envToken = environment["BLAU_DRONE_ENROLL_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envToken.isEmpty {
            return envToken
        }
        if let envTrusted = environment["BLAU_DRONE_TRUSTED_CONTROLLER"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envTrusted.isEmpty {
            return envTrusted
        }
        return nil
    }

    func resolvedPermissions(paths: DronePaths) throws -> [String] {
        if let permissions { return permissions }
        if let policy = paths.permissionsPolicy,
           !policy.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try DronePermissionsPolicy.parse(policy)
        }
        guard let policy = DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent) else {
            return DronePermissionsPolicy.defaultNames
        }
        let installed = try DronePermissionsPolicy.parse(policy)
        // Pilot's setup command promises a working terminal, so enrolling adds
        // the defaults. It never removes anything the owner added.
        if enrollToken != nil {
            return DronePermissionsPolicy.validNames.filter {
                installed.contains($0) || DronePermissionsPolicy.defaultNames.contains($0)
            }
        }
        return usesFormerDefault(installed, paths: paths) ? DronePermissionsPolicy.defaultNames : installed
    }

    /// Before 0.0.6 a Drone allowed only jobs unless told otherwise. A later
    /// release that says `jobs` was told so, and keeps it.
    func usesFormerDefault(_ installed: [String], paths: DronePaths) -> Bool {
        guard installed == ["jobs"], let version = DroneWorkspaceResolver.installedVersion(current: paths.current) else {
            return false
        }
        return version.compare("0.0.6", options: .numeric) == .orderedAscending
    }

    func resolvedPort(paths: DronePaths) -> UInt16? {
        port ?? paths.listenPort ?? DroneWorkspaceResolver.installedPort(launchAgentURL: paths.launchAgent)
    }

    func resolvedDisplayName(paths: DronePaths) -> String? {
        name ?? paths.displayName ?? DroneWorkspaceResolver.installedDisplayName(launchAgentURL: paths.launchAgent)
    }

    static func parse(_ arguments: [String]) throws -> Self {
        var options = Self()
        var common = DroneInstallOptions()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if try common.consumeCommonFlag(argument, arguments: arguments, index: &index) { continue }
            switch argument {
            case "--if-idle": options.ifIdle = true; index += 1
            case "--graceful": options.graceful = true; index += 1
            case "--wait": options.wait = true; index += 1
            case "--force": options.force = true; index += 1
            case "--no-pair":
                options.skipPairing = true
                index += 1
            case "--yes", "-y":
                options.assumeYes = true
                index += 1
            case "--secrets":
                options.configureSecrets = true
                index += 1
            case "--secret":
                guard index + 1 < arguments.count,
                      options.secretSpecs.count < DroneKeychainSecretLimits.maxTrackedSecrets
                else { throw DroneWorkerError.invalidArguments }
                options.secretSpecs.append(try DroneSetupSecretSpec.parse(arguments[index + 1]))
                options.configureSecrets = true
                index += 2
            case "--install-acp-adapters":
                options.installACPAdapters = true
                index += 1
            case "--install-agent-tools", "--upgrade-agent-tools", "--skip-brew-bundle":
                guard options.agentTools == nil else { throw DroneWorkerError.invalidArguments }
                options.agentTools = argument == "--skip-brew-bundle" ? .skip : .install
                index += 1
            case "--enroll":
                guard index + 1 < arguments.count, options.enrollToken == nil, options.trustController == nil else {
                    throw DroneWorkerError.invalidArguments
                }
                let raw = arguments[index + 1]
                _ = try DroneTrustedControllerParser.parseEnrollmentToken(raw, permissions: DronePermissionsPolicy.defaultNames)
                options.enrollToken = raw
                index += 2
            case "--trust-controller":
                guard index + 1 < arguments.count, options.trustController == nil, options.enrollToken == nil else {
                    throw DroneWorkerError.invalidArguments
                }
                let raw = arguments[index + 1]
                _ = try DroneTrustedControllerParser.parseTrustedControllerSpec(raw, permissions: DronePermissionsPolicy.defaultNames)
                options.trustController = raw
                index += 2
            default:
                if argument.hasPrefix("--secret="),
                   options.secretSpecs.count < DroneKeychainSecretLimits.maxTrackedSecrets {
                    let rawSpec = String(argument.dropFirst("--secret=".count))
                    options.secretSpecs.append(try DroneSetupSecretSpec.parse(rawSpec))
                    options.configureSecrets = true
                    index += 1
                } else if argument.hasPrefix("--enroll="), options.enrollToken == nil, options.trustController == nil {
                    let raw = String(argument.dropFirst("--enroll=".count))
                    _ = try DroneTrustedControllerParser.parseEnrollmentToken(raw, permissions: DronePermissionsPolicy.defaultNames)
                    options.enrollToken = raw
                    index += 1
                } else if argument.hasPrefix("--trust-controller="), options.trustController == nil, options.enrollToken == nil {
                    let raw = String(argument.dropFirst("--trust-controller=".count))
                    _ = try DroneTrustedControllerParser.parseTrustedControllerSpec(raw, permissions: DronePermissionsPolicy.defaultNames)
                    options.trustController = raw
                    index += 1
                } else {
                    throw DroneWorkerError.invalidArguments
                }
            }
        }
        try common.validate()
        options.workspace = common.workspace
        options.permissions = common.permissions
        options.port = common.port
        options.name = common.name
        return options
    }
}

enum DroneSecretsCommand:
    Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case add(name: String, value: String?)
    case list
    case remove(name: String)
    case verify(name: String?)

    var description: String {
        switch self {
        case .add(let name, let value):
            "DroneSecretsCommand.add(name: \(name), value: \(value == nil ? "<stdin>" : "<redacted>"))"
        case .list:
            "DroneSecretsCommand.list"
        case .remove(let name):
            "DroneSecretsCommand.remove(name: \(name))"
        case .verify(let name):
            "DroneSecretsCommand.verify(name: \(name ?? "<all>"))"
        }
    }

    var debugDescription: String {
        description
    }

    var customMirror: Mirror {
        Mirror(self, children: ["summary": description])
    }

    static func parse(_ arguments: [String]) throws -> Self {
        guard let subcommand = arguments.first else {
            throw DroneWorkerError.invalidArguments
        }
        let tail = Array(arguments.dropFirst())
        switch subcommand {
        case "add":
            guard (1 ... 2).contains(tail.count),
                  DroneKeychainSecretValidation.isValidSecretName(tail[0])
            else { throw DroneWorkerError.invalidArguments }
            if tail.count == 2 {
                guard DroneKeychainSecretValidation.isValidSecretValue(tail[1]) else {
                    throw DroneWorkerError.invalidArguments
                }
                return .add(name: tail[0], value: tail[1])
            }
            return .add(name: tail[0], value: nil)
        case "list":
            guard tail.isEmpty else { throw DroneWorkerError.invalidArguments }
            return .list
        case "remove":
            guard tail.count == 1,
                  DroneKeychainSecretValidation.isValidSecretName(tail[0])
            else { throw DroneWorkerError.invalidArguments }
            return .remove(name: tail[0])
        case "verify":
            if tail.isEmpty {
                return .verify(name: nil)
            }
            guard tail.count == 1,
                  DroneKeychainSecretValidation.isValidSecretName(tail[0])
            else { throw DroneWorkerError.invalidArguments }
            return .verify(name: tail[0])
        default:
            throw DroneWorkerError.invalidArguments
        }
    }
}

struct DroneDoctorOptions: Equatable, Sendable {
    func shouldCheckAgentTools(paths: DronePaths) -> Bool {
        !skipBrewCheck && (brewfilePath != nil || FileManager.default.fileExists(atPath: paths.bootstrapManifest.path))
    }

    var skipBrewCheck = false
    var brewfilePath: String?
    var runBenchmark = false
    var benchmarkHost: String?
    var benchmarkPort: UInt16?
    var benchmarkBytes: Int?
    var benchmarkLocal = false

    static func parse(_ arguments: [String]) throws -> Self {
        var options = Self()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--skip-brew-check":
                options.skipBrewCheck = true
                index += 1
            case "--brewfile":
                guard index + 1 < arguments.count, options.brewfilePath == nil else {
                    throw DroneWorkerError.invalidArguments
                }
                options.brewfilePath = arguments[index + 1]
                index += 2
            case "--bench":
                options.runBenchmark = true
                index += 1
            case "--local":
                options.benchmarkLocal = true
                index += 1
            case "--host":
                guard index + 1 < arguments.count, options.benchmarkHost == nil else {
                    throw DroneWorkerError.invalidArguments
                }
                options.benchmarkHost = arguments[index + 1]
                index += 2
            case "--port":
                guard index + 1 < arguments.count, options.benchmarkPort == nil,
                      let parsedPort = UInt16(arguments[index + 1]), parsedPort > 0
                else { throw DroneWorkerError.invalidArguments }
                options.benchmarkPort = parsedPort
                index += 2
            case "--bytes":
                guard index + 1 < arguments.count, options.benchmarkBytes == nil,
                      let parsedBytes = Int(arguments[index + 1]),
                      (1 ... DroneControlRequest.maxBenchmarkBytes).contains(parsedBytes)
                else { throw DroneWorkerError.invalidArguments }
                options.benchmarkBytes = parsedBytes
                index += 2
            default:
                if argument.hasPrefix("--brewfile="), options.brewfilePath == nil {
                    options.brewfilePath = String(argument.dropFirst("--brewfile=".count))
                    index += 1
                } else if argument.hasPrefix("--host="), options.benchmarkHost == nil {
                    options.benchmarkHost = String(argument.dropFirst("--host=".count))
                    index += 1
                } else if argument.hasPrefix("--port="), options.benchmarkPort == nil {
                    let raw = String(argument.dropFirst("--port=".count))
                    guard let parsedPort = UInt16(raw), parsedPort > 0 else {
                        throw DroneWorkerError.invalidArguments
                    }
                    options.benchmarkPort = parsedPort
                    index += 1
                } else if argument.hasPrefix("--bytes="), options.benchmarkBytes == nil {
                    let raw = String(argument.dropFirst("--bytes=".count))
                    guard let parsedBytes = Int(raw),
                          (1 ... DroneControlRequest.maxBenchmarkBytes).contains(parsedBytes)
                    else { throw DroneWorkerError.invalidArguments }
                    options.benchmarkBytes = parsedBytes
                    index += 1
                } else {
                    throw DroneWorkerError.invalidArguments
                }
            }
        }
        try options.validate()
        return options
    }

    private func validate() throws {
        if let brewfilePath {
            guard !brewfilePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !brewfilePath.utf8.contains(0)
            else { throw DroneWorkerError.invalidArguments }
        }
        if let host = benchmarkHost {
            guard Self.isValidHost(host) else { throw DroneWorkerError.invalidArguments }
        }
        let hasBenchmarkParameter = benchmarkHost != nil || benchmarkPort != nil
            || benchmarkBytes != nil || benchmarkLocal
        if hasBenchmarkParameter && !runBenchmark {
            throw DroneWorkerError.invalidArguments
        }
        if benchmarkLocal && (benchmarkHost != nil || benchmarkPort != nil) {
            throw DroneWorkerError.invalidArguments
        }
        if benchmarkPort != nil && benchmarkHost == nil {
            throw DroneWorkerError.invalidArguments
        }
        if runBenchmark && (skipBrewCheck || brewfilePath != nil) {
            throw DroneWorkerError.invalidArguments
        }
        if skipBrewCheck && brewfilePath != nil {
            throw DroneWorkerError.invalidArguments
        }
    }

    private static func isValidHost(_ host: String) -> Bool {
        let bytes = Array(host.utf8)
        guard (1 ... 253).contains(bytes.count),
              !bytes.contains(0),
              bytes.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }),
              !host.contains("/")
        else { return false }
        return true
    }
}

enum DroneWorkspaceResolver {
    static func defaultWorkspace(home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL {
        home.appendingPathComponent("Developer/Drone", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
    }

    static func expandPath(_ raw: String, home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" {
            return home.standardizedFileURL.resolvingSymlinksInPath()
        }
        if trimmed.hasPrefix("~/") {
            let relative = String(trimmed.dropFirst(2))
            return home.appendingPathComponent(relative, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
        }
        return URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    }

    static func installedEnvironment(launchAgentURL: URL) -> [String: String]? {
        guard let data = try? Data(contentsOf: launchAgentURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let env = plist["EnvironmentVariables"] as? [String: String]
        else { return nil }
        return env
    }

    static func installedWorkspace(launchAgentURL: URL) -> URL? {
        guard let raw = installedEnvironment(launchAgentURL: launchAgentURL)?["BLAU_DRONE_WORKSPACE"],
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    }

    static func installedPermissionsPolicy(launchAgentURL: URL) -> String? {
        installedEnvironment(launchAgentURL: launchAgentURL)?["BLAU_DRONE_PERMISSIONS"]
    }

    /// `current` links to `releases/<version>-<uuid>`.
    static func installedVersion(current: URL) -> String? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path),
              let version = (target as NSString).lastPathComponent.split(separator: "-").first,
              version.allSatisfy({ $0.isNumber || $0 == "." })
        else { return nil }
        return String(version)
    }

    static func installedPort(launchAgentURL: URL) -> UInt16? {
        guard let raw = installedEnvironment(launchAgentURL: launchAgentURL)?["BLAU_DRONE_PORT"],
              let port = UInt16(raw), port > 0 else { return nil }
        return port
    }

    static func installedDisplayName(launchAgentURL: URL) -> String? {
        DroneMachineIdentity.sanitizeDisplayName(
            installedEnvironment(launchAgentURL: launchAgentURL)?["BLAU_DRONE_NAME"]
        )
    }
}

enum DroneCLIBenchmarkError: Error, Equatable, Sendable, LocalizedError {
    case invalidParameters
    case portRequiredForRemoteHost
    case connectionFailed(String)
    case transferFailed(String)
    case checksumMismatch
    case byteCountMismatch

    var errorDescription: String? {
        switch self {
        case .invalidParameters:
            "invalid benchmark probe parameters"
        case .portRequiredForRemoteHost:
            "--port is required when benchmarking a non-loopback --host"
        case .connectionFailed(let detail):
            "benchmark connection failed: \(detail)"
        case .transferFailed(let detail):
            "benchmark probe transfer failed: \(detail)"
        case .checksumMismatch:
            "benchmark probe checksum verification failed"
        case .byteCountMismatch:
            "benchmark probe byte count mismatch"
        }
    }
}

struct DroneCLIBenchmarkResult: Equatable, Sendable {
    static let resultTTLSeconds: TimeInterval = 24 * 60 * 60

    let probeMode: String
    let probeBytes: Int
    let latencyMs: Double
    let throughputMbps: Double
    let linkClass: String
    let measuredAt: Date
    let expiresAt: Date

    var bundleCompressionPolicy: String {
        Self.bundleCompressionPolicy(for: linkClass)
    }

    var rendered: String {
        let isoStyle = Date.ISO8601FormatStyle(timeZone: TimeZone(secondsFromGMT: 0) ?? .gmt)
        return [
            "probe_mode=\(probeMode)",
            "probe_bytes=\(probeBytes)",
            "latency_ms=\(String(format: "%.2f", latencyMs))",
            "throughput_mbps=\(String(format: "%.2f", throughputMbps))",
            "link_class=\(linkClass)",
            "bundle_compression=\(bundleCompressionPolicy)",
            "expires_at=\(expiresAt.formatted(isoStyle))",
        ].joined(separator: "\n")
    }

    static func classify(latencyMs: Double, throughputMbps: Double) -> String {
        guard latencyMs.isFinite, latencyMs >= 0,
              throughputMbps.isFinite, throughputMbps >= 0
        else { return "remote" }
        if latencyMs < 5.0 && throughputMbps > 500.0 {
            return "local"
        }
        if latencyMs <= 50.0 {
            return "tailnet"
        }
        return "remote"
    }

    static func bundleCompressionPolicy(for linkClass: String) -> String {
        linkClass == "local" ? "uncompressed" : "zstd"
    }

    static func from(
        summary: DroneControlBenchmarkSummary,
        probeMode: String,
        probeBytes: Int
    ) -> Self {
        Self(
            probeMode: probeMode,
            probeBytes: summary.probeBytes ?? probeBytes,
            latencyMs: summary.latencyMs,
            throughputMbps: summary.throughputMbps,
            linkClass: summary.linkClass,
            measuredAt: summary.measuredAt,
            expiresAt: summary.expiresAt
        )
    }
}

/// Self-contained TCP throughput benchmark probe (§6) for `drone doctor --bench`,
/// using streaming 256 KB chunks and CryptoKit SHA-256 verification without depending on `Sources/Shared`.
enum DroneCLIBenchmarkProbe {
    static let defaultProbeBytes = DroneControlRequest.maxBenchmarkBytes
    static let chunkBytes = 256 * 1_024
    static let pingBytes = 64
    static let pingIterations = 3
    static let defaultTimeout: TimeInterval = 30

    private static let requestMagic: [UInt8] = Array("DBP1".utf8)
    private static let ackMagic: [UInt8] = Array("DBA1".utf8)
    private static let modePing: UInt8 = 1
    private static let modeBulk: UInt8 = 2

    static func runLoopback(
        totalBytes: Int = defaultProbeBytes,
        timeout: TimeInterval = defaultTimeout
    ) throws -> DroneCLIBenchmarkResult {
        guard (1 ... DroneControlRequest.maxBenchmarkBytes).contains(totalBytes),
              timeout.isFinite, timeout > 0
        else { throw DroneCLIBenchmarkError.invalidParameters }

        let (clientFD, serverFD) = try openLoopbackPair(timeout: timeout)
        configureSocket(clientFD, timeout: timeout)
        configureSocket(serverFD, timeout: timeout)

        let serverGroup = DispatchGroup()
        serverGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                _ = Darwin.close(serverFD)
                serverGroup.leave()
            }
            serveProbe(on: serverFD, maxTotalBytes: totalBytes)
        }

        var clientClosed = false
        defer {
            if !clientClosed {
                _ = Darwin.close(clientFD)
            }
            serverGroup.wait()
        }

        let result = try executeProbe(
            on: clientFD,
            totalBytes: totalBytes,
            probeMode: "loopback"
        )
        _ = Darwin.close(clientFD)
        clientClosed = true
        return result
    }

    private static func openLoopbackPair(timeout: TimeInterval) throws -> (clientFD: Int32, serverFD: Int32) {
        if let tcpPair = try? openTCPLoopbackPair(timeout: timeout) {
            return tcpPair
        }
        var pair: [Int32] = [-1, -1]
        guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw DroneCLIBenchmarkError.connectionFailed("loopback socket creation failed")
        }
        _ = fcntl(pair[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(pair[1], F_SETFD, FD_CLOEXEC)
        return (pair[0], pair[1])
    }

    private static func openTCPLoopbackPair(timeout: TimeInterval) throws -> (clientFD: Int32, serverFD: Int32) {
        let (listenerFD, port) = try openLoopbackListener()
        defer { _ = Darwin.close(listenerFD) }

        let clientFD = try connectTCP(host: "127.0.0.1", port: port, timeout: timeout)
        var clientAddr = sockaddr_in()
        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let serverFD = withUnsafeMutablePointer(to: &clientAddr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.accept(listenerFD, socketAddress, &clientLen)
            }
        }
        guard serverFD >= 0 else {
            _ = Darwin.close(clientFD)
            throw DroneCLIBenchmarkError.connectionFailed("loopback accept failed")
        }
        _ = fcntl(serverFD, F_SETFD, FD_CLOEXEC)
        return (clientFD, serverFD)
    }

    static func runDirect(
        host: String,
        port: UInt16?,
        totalBytes: Int = defaultProbeBytes,
        timeout: TimeInterval = defaultTimeout
    ) throws -> DroneCLIBenchmarkResult {
        guard (1 ... DroneControlRequest.maxBenchmarkBytes).contains(totalBytes),
              timeout.isFinite, timeout > 0
        else { throw DroneCLIBenchmarkError.invalidParameters }

        if port == nil {
            let normalized = host.lowercased()
            if normalized == "127.0.0.1" || normalized == "localhost" || normalized == "::1" {
                return try runLoopback(totalBytes: totalBytes, timeout: timeout)
            }
            throw DroneCLIBenchmarkError.portRequiredForRemoteHost
        }

        guard let targetPort = port else {
            throw DroneCLIBenchmarkError.portRequiredForRemoteHost
        }
        let clientFD = try connectTCP(host: host, port: targetPort, timeout: timeout)
        defer { _ = Darwin.close(clientFD) }
        return try executeProbe(
            on: clientFD,
            totalBytes: totalBytes,
            probeMode: "direct"
        )
    }

    private static func executeProbe(
        on descriptor: Int32,
        totalBytes: Int,
        probeMode: String
    ) throws -> DroneCLIBenchmarkResult {
        var rttSamplesMs: [Double] = []
        rttSamplesMs.reserveCapacity(pingIterations)
        let pingPayload = Data(repeating: 0x5A, count: pingBytes)
        let pingHeader = makeRequestHeader(mode: modePing, length: pingBytes)

        for _ in 0 ..< pingIterations {
            let start = ContinuousClock.now
            try writeAll(pingHeader, to: descriptor)
            try writeAll(pingPayload, to: descriptor)
            let echoed = try readExact(pingBytes, from: descriptor)
            let end = ContinuousClock.now
            guard echoed == pingPayload else {
                throw DroneCLIBenchmarkError.checksumMismatch
            }
            rttSamplesMs.append(elapsedSeconds(from: start, to: end) * 1_000.0)
        }
        let latencyMs = median(rttSamplesMs)

        var template = [UInt8](repeating: 0, count: min(chunkBytes, totalBytes))
        for index in template.indices {
            template[index] = UInt8(truncatingIfNeeded: (index &* 31) &+ 17)
        }
        let templateData = Data(template)
        let bulkHeader = makeRequestHeader(mode: modeBulk, length: totalBytes)

        var hasher = SHA256()
        var remaining = totalBytes
        let bulkStart = ContinuousClock.now
        try writeAll(bulkHeader, to: descriptor)
        while remaining > 0 {
            let length = min(templateData.count, remaining)
            if length == templateData.count {
                hasher.update(data: templateData)
                try writeAll(templateData, to: descriptor)
            } else {
                let slice = Data(templateData.prefix(length))
                hasher.update(data: slice)
                try writeAll(slice, to: descriptor)
            }
            remaining -= length
        }

        let ack = try readExact(4 + 8 + 32, from: descriptor)
        let bulkEnd = ContinuousClock.now
        guard Array(ack.prefix(4)) == ackMagic else {
            throw DroneCLIBenchmarkError.transferFailed("unexpected benchmark ack header")
        }
        let receivedBytes = readBE64(ack, at: 4)
        guard receivedBytes == UInt64(totalBytes) else {
            throw DroneCLIBenchmarkError.byteCountMismatch
        }
        let expectedDigest = Data(hasher.finalize())
        let actualDigest = Data(ack.suffix(32))
        guard actualDigest == expectedDigest else {
            throw DroneCLIBenchmarkError.checksumMismatch
        }

        let durationSeconds = elapsedSeconds(from: bulkStart, to: bulkEnd)
        let throughputMbps = durationSeconds > 0
            ? (Double(totalBytes) * 8.0) / (durationSeconds * 1_000_000.0)
            : 0.0
        let linkClass = DroneCLIBenchmarkResult.classify(
            latencyMs: latencyMs,
            throughputMbps: throughputMbps
        )
        let now = Date()
        return DroneCLIBenchmarkResult(
            probeMode: probeMode,
            probeBytes: totalBytes,
            latencyMs: latencyMs,
            throughputMbps: throughputMbps,
            linkClass: linkClass,
            measuredAt: now,
            expiresAt: now.addingTimeInterval(DroneCLIBenchmarkResult.resultTTLSeconds)
        )
    }

    private static func openLoopbackListener() throws -> (Int32, UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw DroneCLIBenchmarkError.connectionFailed("socket creation failed")
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 1) == 0 else {
            _ = Darwin.close(fd)
            throw DroneCLIBenchmarkError.connectionFailed("loopback bind/listen failed")
        }

        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &assigned) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.getsockname(fd, socketAddress, &length)
            }
        }
        guard gotName == 0 else {
            _ = Darwin.close(fd)
            throw DroneCLIBenchmarkError.connectionFailed("loopback getsockname failed")
        }
        return (fd, UInt16(bigEndian: assigned.sin_port))
    }

    private static func serveProbe(
        on clientFD: Int32,
        maxTotalBytes: Int
    ) {
        var readBuffer = [UInt8](repeating: 0, count: chunkBytes)
        while true {
            guard let header = try? readExact(13, from: clientFD) else { return }
            guard Array(header.prefix(4)) == requestMagic else { return }
            let mode = header[header.startIndex + 4]
            let lengthU64 = readBE64(header, at: 5)
            guard let length = Int(exactly: lengthU64), length > 0 else { return }

            if mode == modePing {
                guard length <= chunkBytes,
                      let payload = try? readExact(length, from: clientFD),
                      (try? writeAll(payload, to: clientFD)) != nil
                else { return }
            } else if mode == modeBulk {
                guard length <= maxTotalBytes else { return }
                var hasher = SHA256()
                var received = 0
                while received < length {
                    let wanted = min(readBuffer.count, length - received)
                    let bytesRead = readBuffer.withUnsafeMutableBytes { raw in
                        Darwin.read(clientFD, raw.baseAddress, wanted)
                    }
                    if bytesRead < 0, errno == EINTR { continue }
                    guard bytesRead > 0 else { return }
                    readBuffer.withUnsafeBytes { raw in
                        hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw.prefix(bytesRead)))
                    }
                    received += bytesRead
                }
                let digest = Data(hasher.finalize())
                var ack = Data(capacity: 44)
                ack.append(contentsOf: ackMagic)
                withUnsafeBytes(of: UInt64(received).bigEndian) { ack.append(contentsOf: $0) }
                ack.append(digest)
                _ = try? writeAll(ack, to: clientFD)
                return
            } else {
                return
            }
        }
    }

    private static func connectTCP(host: String, port: UInt16, timeout: TimeInterval) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC
        var resultList: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &resultList)
        guard status == 0, let head = resultList else {
            throw DroneCLIBenchmarkError.connectionFailed("could not resolve host \(host)")
        }
        defer { freeaddrinfo(head) }

        var cursor: UnsafeMutablePointer<addrinfo>? = head
        while let entry = cursor {
            let info = entry.pointee
            let fd = Darwin.socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            if fd >= 0 {
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                if connectNonBlocking(fd: fd, address: info.ai_addr, length: info.ai_addrlen, timeout: timeout) {
                    configureSocket(fd, timeout: timeout)
                    return fd
                }
                _ = Darwin.close(fd)
            }
            cursor = info.ai_next
        }
        throw DroneCLIBenchmarkError.connectionFailed("unable to connect to \(host):\(port)")
    }

    private static func connectNonBlocking(
        fd: Int32,
        address: UnsafeMutablePointer<sockaddr>?,
        length: socklen_t,
        timeout: TimeInterval
    ) -> Bool {
        guard let address else { return false }
        let originalFlags = fcntl(fd, F_GETFL, 0)
        guard originalFlags >= 0,
              fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK) == 0
        else { return false }

        let result = Darwin.connect(fd, address, length)
        var connected = result == 0
        if !connected && errno == EINPROGRESS {
            var pollDescriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let timeoutMs = Int32(min(max(timeout, 1), 30) * 1_000)
            if Darwin.poll(&pollDescriptor, 1, timeoutMs) > 0 {
                var socketError: Int32 = 0
                var errorLength = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &errorLength) == 0 {
                    connected = socketError == 0
                }
            }
        }
        _ = fcntl(fd, F_SETFL, originalFlags)
        return connected
    }

    private static func configureSocket(_ fd: Int32, timeout: TimeInterval) {
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        let clamped = min(max(timeout, 1), 120)
        var tv = timeval(
            tv_sec: Int(clamped),
            tv_usec: __darwin_suseconds_t((clamped - floor(clamped)) * 1_000_000)
        )
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func makeRequestHeader(mode: UInt8, length: Int) -> Data {
        var header = Data(capacity: 13)
        header.append(contentsOf: requestMagic)
        header.append(mode)
        withUnsafeBytes(of: UInt64(length).bigEndian) { header.append(contentsOf: $0) }
        return header
    }

    private static func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        let base = data.startIndex + offset
        var value: UInt64 = 0
        for index in 0 ..< 8 {
            value = (value << 8) | UInt64(data[base + index])
        }
        return value
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let bytesWritten = Darwin.write(descriptor, base.advanced(by: written), raw.count - written)
                if bytesWritten < 0, errno == EINTR { continue }
                guard bytesWritten > 0 else {
                    throw DroneCLIBenchmarkError.transferFailed("socket write interrupted")
                }
                written += bytesWritten
            }
        }
    }

    private static func readExact(_ count: Int, from descriptor: Int32) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(descriptor, base.advanced(by: offset), count - offset)
            }
            if bytesRead < 0, errno == EINTR { continue }
            guard bytesRead > 0 else {
                throw DroneCLIBenchmarkError.transferFailed("unexpected end of stream")
            }
            offset += bytesRead
        }
        return Data(buffer)
    }

    private static func elapsedSeconds(
        from start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant
    ) -> Double {
        let duration = start.duration(to: end)
        let components = duration.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        return max(0, seconds)
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }
}

/// Read-only decoder for Pilot's `worktrees.json` registry (§9), kept independent of `Sources/Shared`
/// and `Sources/Pilot` so `DroneCLI` renders fleet worktree summaries safely without target coupling.
struct DroneCLIWorktreeRecord: Codable, Equatable, Sendable {
    let workspaceId: String
    let droneHostname: String
    let lastSyncedTip: String
    let activeJobId: String?
    let updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case workspaceId = "workspace_id"
        case droneHostname = "drone_hostname"
        case lastSyncedTip = "last_synced_tip"
        case activeJobId = "active_job_id"
        case updatedAt = "updated_at"
    }

    func isValid() -> Bool {
        guard Self.isSafeWorkspaceId(workspaceId),
              !droneHostname.isEmpty,
              droneHostname.utf8.count <= 253,
              !droneHostname.utf8.contains(0),
              droneHostname.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }),
              !droneHostname.contains("/"),
              !droneHostname.contains("@"),
              lastSyncedTip.count == 40 || lastSyncedTip.count == 64,
              lastSyncedTip.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { return false }
        if let activeJobId {
            guard (1 ... 128).contains(activeJobId.utf8.count),
                  !activeJobId.utf8.contains(0),
                  activeJobId.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E })
            else { return false }
        }
        return true
    }

    private static func isSafeWorkspaceId(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1 ... 128).contains(bytes.count),
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !value.contains("..")
        else { return false }
        return bytes.allSatisfy { isASCIIAlphaNum($0) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }
}

struct DroneCLIWorktreeSummary: Equatable, Sendable {
    let totalWorktrees: Int
    let droneCount: Int
    let activeJobCount: Int
    let records: [DroneCLIWorktreeRecord]

    var renderedLines: [String] {
        var lines = [
            "fleet_worktrees=\(totalWorktrees)",
            "fleet_drones=\(droneCount)",
            "fleet_active_jobs=\(activeJobCount)",
        ]
        let isoStyle = Date.ISO8601FormatStyle(timeZone: TimeZone(secondsFromGMT: 0) ?? .gmt)
        for record in records {
            let shortTip = String(record.lastSyncedTip.prefix(12))
            let job = record.activeJobId ?? "none"
            let updated = record.updatedAt.formatted(isoStyle)
            lines.append(
                "fleet_worktree=\(record.workspaceId) drone=\(record.droneHostname) tip=\(shortTip) active_job=\(job) updated=\(updated)"
            )
        }
        return lines
    }
}

enum DroneCLIWorktreeLoadResult: Equatable, Sendable {
    case absent
    case loaded(DroneCLIWorktreeSummary)
    case invalid
}

enum DroneCLIWorktreeReader {
    static let currentSchemaVersion = 1
    static let maxFileBytes = 4 * 1_024 * 1_024
    static let maxRecords = 4_096

    private struct Snapshot: Codable {
        let schemaVersion: Int
        let worktrees: [String: DroneCLIWorktreeRecord]

        private enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case worktrees
        }
    }

    static func load(
        from url: URL = DronePaths.pilotWorktreesFile()
    ) -> DroneCLIWorktreeLoadResult {
        let standardized = url.standardizedFileURL
        let fd = Darwin.open(standardized.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .absent : .invalid
        }
        defer { _ = Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_size >= 0,
              info.st_size <= Int64(maxFileBytes)
        else { return .invalid }

        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1_024)
        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, raw.count)
            }
            if bytesRead > 0 {
                guard data.count + bytesRead <= maxFileBytes else { return .invalid }
                data.append(contentsOf: chunk.prefix(bytesRead))
            } else if bytesRead == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return .invalid
            }
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(Snapshot.self, from: data),
              decoded.schemaVersion == currentSchemaVersion,
              decoded.worktrees.count <= maxRecords
        else { return .invalid }

        var validRecords: [DroneCLIWorktreeRecord] = []
        validRecords.reserveCapacity(decoded.worktrees.count)
        for (key, record) in decoded.worktrees {
            guard key == record.workspaceId, record.isValid() else {
                return .invalid
            }
            validRecords.append(record)
        }

        validRecords.sort { lhs, rhs in
            if lhs.droneHostname != rhs.droneHostname {
                return lhs.droneHostname < rhs.droneHostname
            }
            return lhs.workspaceId < rhs.workspaceId
        }
        let droneCount = Set(validRecords.map(\.droneHostname)).count
        let activeJobCount = validRecords.reduce(0) { $0 + ($1.activeJobId == nil ? 0 : 1) }
        return .loaded(DroneCLIWorktreeSummary(
            totalWorktrees: validRecords.count,
            droneCount: droneCount,
            activeJobCount: activeJobCount,
            records: validRecords
        ))
    }
}
