import Darwin
import Foundation

struct DronePaths: Sendable {
    static let productionLabel = "app.blau.drone"

    let root: URL
    let configuration: URL
    let state: URL
    let identity: URL
    let pairings: URL
    let runtime: URL
    let logs: URL
    let releases: URL
    let current: URL
    let launchAgent: URL
    let label: String
    let usesTestOverrides: Bool
    let logLimit: Int
    var workspace: URL?
    var permissionsPolicy: String?
    var listenPort: UInt16?

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        workspaceOverride: URL? = nil,
        permissionsPolicyOverride: String? = nil,
        listenPortOverride: UInt16? = nil
    ) {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let overriddenRoot = environment["BLAU_DRONE_ROOT"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        let resolvedWorkspace = workspaceOverride ?? environment["BLAU_DRONE_WORKSPACE"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        workspace = resolvedWorkspace.map {
            $0.standardizedFileURL.resolvingSymlinksInPath()
        }
        permissionsPolicy = permissionsPolicyOverride ?? environment["BLAU_DRONE_PERMISSIONS"]
        if let listenPortOverride, listenPortOverride > 0 {
            listenPort = listenPortOverride
        } else if let rawPort = environment["BLAU_DRONE_PORT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let parsed = UInt16(rawPort), parsed > 0 {
            listenPort = parsed
        } else {
            listenPort = nil
        }
        let label = environment["BLAU_DRONE_LABEL"] ?? Self.productionLabel
        root = overriddenRoot ?? home
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(Self.productionLabel, isDirectory: true)
        configuration = root.appendingPathComponent("config", isDirectory: true)
        state = root.appendingPathComponent("state", isDirectory: true)
        identity = state.appendingPathComponent("identity", isDirectory: true)
        pairings = state.appendingPathComponent("pairings", isDirectory: true)
        runtime = root.appendingPathComponent("run", isDirectory: true)
        logs = overriddenRoot?.appendingPathComponent("logs", isDirectory: true) ?? home
            .appendingPathComponent("Library/Logs", isDirectory: true)
            .appendingPathComponent(Self.productionLabel, isDirectory: true)
        releases = root.appendingPathComponent("releases", isDirectory: true)
        current = root.appendingPathComponent("current")
        launchAgent = overriddenRoot?
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist") ?? home
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
        self.label = label
        usesTestOverrides = overriddenRoot != nil
        let requestedLogLimit = environment["BLAU_DRONE_LOG_LIMIT"].flatMap(Int.init)
        logLimit = requestedLogLimit.map { min(DroneLog.maximumLimit, max(1_024, $0)) }
            ?? DroneLog.maximumLimit
    }

    var controlSocket: URL {
        runtime.appendingPathComponent("control.sock")
    }

    var installedCLI: URL {
        current.appendingPathComponent("drone")
    }

    var installedDaemon: URL {
        current.appendingPathComponent("droned")
    }

    /// Bootstrap Brewfile & installed harness versions manifest (`bootstrap-manifest.json`).
    var bootstrapManifest: URL {
        state.appendingPathComponent("bootstrap-manifest.json")
    }

    /// Keychain secret reference metadata index (`secret-refs.json`) — names only, NEVER values.
    var secretReferencesIndex: URL {
        state.appendingPathComponent("secret-refs.json")
    }

    /// Root directory containing synced per-workspace git mirrors/worktrees.
    var workspacesRoot: URL {
        state.appendingPathComponent("workspaces", isDirectory: true)
    }

    /// Root directory for staging job harvest tar archives before Pilot reads them.
    var harvestStagingDirectory: URL {
        state.appendingPathComponent("harvest", isDirectory: true)
    }

    /// Persisted machine status / drain state (`machine-state.json`).
    var machineStateFile: URL {
        state.appendingPathComponent("machine-state.json")
    }

    /// Cached throughput benchmark summary (`benchmark.json`).
    var benchmarkCacheFile: URL {
        state.appendingPathComponent("benchmark.json")
    }

    /// Resolves a path-contained directory for a synced workspace under `workspacesRoot`.
    func workspaceDirectory(for workspaceId: String) throws -> URL {
        guard Self.isSafeIdentifier(workspaceId) else { throw DroneWorkerError.unsafeFile }
        return workspacesRoot.appendingPathComponent(workspaceId, isDirectory: true)
    }

    /// Resolves a path-contained harvest staging directory for a job under `harvestStagingDirectory`.
    func harvestDirectory(for jobId: String) throws -> URL {
        guard Self.isSafeIdentifier(jobId) else { throw DroneWorkerError.unsafeFile }
        return harvestStagingDirectory.appendingPathComponent(jobId, isDirectory: true)
    }

    func harvestDirectory(for workspaceId: String, jobId: String) throws -> URL {
        guard Self.isSafeIdentifier(workspaceId), Self.isSafeIdentifier(jobId) else {
            throw DroneWorkerError.unsafeFile
        }
        return harvestStagingDirectory
            .appendingPathComponent(workspaceId, isDirectory: true)
            .appendingPathComponent(jobId, isDirectory: true)
    }

    /// Pilot-side `worktrees.json` registry file in Pilot's Application Support directory
    /// (or `$BLAU_PILOT_ROOT/worktrees.json` for isolated tests).
    static func pilotWorktreesFile(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL {
        if let overridden = environment["BLAU_PILOT_ROOT"], !overridden.isEmpty {
            return URL(fileURLWithPath: overridden, isDirectory: true)
                .appendingPathComponent("worktrees.json")
        }
        let appSupport = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )) ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Pilot", isDirectory: true)
            .appendingPathComponent("worktrees.json")
    }

    private static func isSafeIdentifier(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1 ... 128).contains(bytes.count),
              let first = bytes.first,
              isASCIIAlphaNum(first),
              !value.contains(".."),
              !value.hasSuffix("."),
              !value.lowercased().hasSuffix(".lock")
        else { return false }
        return bytes.allSatisfy { isASCIIAlphaNum($0) || $0 == 46 || $0 == 45 || $0 == 95 }
    }

    private static func isASCIIAlphaNum(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
    }

    func configured(workspace: URL?, permissionsPolicy: String?, listenPort: UInt16? = nil) -> DronePaths {
        var copy = self
        if let workspace {
            copy.workspace = workspace.standardizedFileURL.resolvingSymlinksInPath()
        }
        if let permissionsPolicy {
            copy.permissionsPolicy = permissionsPolicy
        }
        if let listenPort, listenPort > 0 {
            copy.listenPort = listenPort
        }
        return copy
    }

    var daemonEnvironment: [String: String] {
        var environment: [String: String] = [:]
        if usesTestOverrides {
            environment["BLAU_DRONE_ROOT"] = root.path
            environment["BLAU_DRONE_LOG_LIMIT"] = String(logLimit)
        }
        if let workspace {
            environment["BLAU_DRONE_WORKSPACE"] = workspace.path
        }
        if let permissionsPolicy {
            environment["BLAU_DRONE_PERMISSIONS"] = permissionsPolicy
        }
        if let listenPort, listenPort > 0 {
            environment["BLAU_DRONE_PORT"] = String(listenPort)
        }
        return environment
    }

    func prepareWorkerDirectories() throws {
        for directory in [
            root, configuration, state, identity, pairings, runtime, logs,
            workspacesRoot, harvestStagingDirectory,
        ] {
            try DroneFileSystem.ensurePrivateDirectory(directory)
        }
    }

    func prepareInstallationDirectories() throws {
        try prepareWorkerDirectories()
        try DroneFileSystem.ensurePrivateDirectory(releases)
        try DroneFileSystem.ensureDirectory(
            launchAgent.deletingLastPathComponent(),
            mode: 0o755,
            privateDirectory: false
        )
    }

    func validateSocketPath() throws {
        guard controlSocket.path.utf8.count < 104 else { throw DroneWorkerError.unsafeFile }
    }

    func permissionsAreValid() -> Bool {
        let privateDirectories = [root, configuration, state, identity, pairings, runtime, logs, releases]
        let optionalPrivateDirectories = [workspacesRoot, harvestStagingDirectory]
        guard privateDirectories.allSatisfy({ DroneFileSystem.hasMode($0, mode: 0o700) }),
              optionalPrivateDirectories.allSatisfy({
                  !FileManager.default.fileExists(atPath: $0.path)
                      || DroneFileSystem.hasMode($0, mode: 0o700)
              }),
              DroneFileSystem.hasMode(launchAgent, mode: 0o644),
              DroneFileSystem.hasMode(installedCLI, mode: 0o755),
              DroneFileSystem.hasMode(installedDaemon, mode: 0o755)
        else { return false }
        return true
    }
}

enum DroneFileSystem {
    static func ensurePrivateDirectory(_ url: URL) throws {
        try ensureDirectory(url, mode: 0o700, privateDirectory: true)
    }

    static func ensureDirectory(_ url: URL, mode: mode_t, privateDirectory: Bool) throws {
        let path = url.path
        var info = stat()
        if lstat(path, &info) == 0 {
            guard (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == getuid(),
                  !privateDirectory || info.st_mode & 0o077 == 0
            else { throw DroneWorkerError.unsafeFile }
            if privateDirectory { try setMode(mode, for: url) }
            return
        }
        guard errno == ENOENT else { throw DroneWorkerError.unsafeFile }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try setMode(mode, for: url)
        try ensureDirectory(url, mode: mode, privateDirectory: privateDirectory)
    }

    static func setMode(_ mode: mode_t, for url: URL) throws {
        guard chmod(url.path, mode) == 0 else { throw DroneWorkerError.unsafeFile }
    }

    static func hasMode(_ url: URL, mode: mode_t) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_uid == getuid() else { return false }
        return info.st_mode & 0o7777 == mode
    }

    static func requireExecutable(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              access(url.path, X_OK) == 0
        else { throw DroneWorkerError.invalidInstallation }
    }

    static func writeAtomically(_ data: Data, to url: URL, mode: mode_t) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data) else {
            throw DroneWorkerError.operationFailed
        }
        do {
            try setMode(mode, for: temporary)
            guard rename(temporary.path, url.path) == 0 else { throw DroneWorkerError.operationFailed }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    static func replaceSymbolicLink(target: String, at url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard symlink(target, temporary.path) == 0 else { throw DroneWorkerError.operationFailed }
        guard rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw DroneWorkerError.operationFailed
        }
    }
}
