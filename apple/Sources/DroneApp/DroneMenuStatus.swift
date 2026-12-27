import Foundation

struct DroneMenuStatus: Equatable, Sendable {
    enum Phase: String {
        case checking = "Checking"
        case setup = "Set up"
        case stopped = "Stopped"
        case disabled = "Disabled"
        case unhealthy = "Needs attention"
        case incompatible = "Incompatible"
        case listening = "Ready to pair"
        case waiting = "Waiting for Pilot"
        case connected = "Connected"
        case working = "Working"
        case syncing = "Syncing"
        case draining = "Paused"
    }

    enum Glyph { case standby, ready, sweeping, pairing, attention }

    let phase: Phase
    let installed: Bool
    let response: DroneControlResponse?
    let workspace: URL?
    let permissions: [String]
    let displayName: String?
    let bootstrapped: Bool
    let bootstrapHarnessCount: Int

    static let checking = DroneMenuStatus(phase: .checking)

    init(
        phase: Phase, installed: Bool = false, response: DroneControlResponse? = nil,
        workspace: URL? = nil, permissions: [String] = [],
        displayName: String? = nil,
        bootstrapped: Bool = false, bootstrapHarnessCount: Int = 0
    ) {
        self.phase = phase
        self.installed = installed
        self.response = response
        self.workspace = workspace
        self.permissions = permissions
        self.displayName = displayName
        self.bootstrapped = bootstrapped
        self.bootstrapHarnessCount = bootstrapHarnessCount
    }

    static func phase(for response: DroneControlResponse) -> Phase {
        switch DroneStatusEvaluator.state(response: response, launchdLoaded: true) {
        case .incompatible: return .incompatible
        case .disabled: return .disabled
        case .unhealthy: return .unhealthy
        case .stopped: return .stopped
        case .paired, .listening: break
        }
        if response.machineStatus == .syncing { return .syncing }
        if response.machineStatus == .draining { return .draining }
        if response.machineStatus == .busy || (response.activity?.runningJobs ?? 0) > 0 ||
            response.activity?.recentOutput == true { return .working }
        if response.controllers?.isEmpty == false { return .connected }
        return response.paired ? .waiting : .listening
    }

    var glyph: Glyph {
        switch phase {
        case .checking, .setup, .stopped, .disabled: return .standby
        case .unhealthy, .incompatible: return .attention
        default:
            if !approvals.isEmpty { return .pairing }
            return phase == .working || phase == .syncing ? .sweeping : .ready
        }
    }

    var approvals: [DroneApprovalSummary] {
        guard phase != .incompatible, phase != .unhealthy else { return [] }
        return response?.approvals ?? []
    }

    var description: String {
        if response?.drainRequested == true && (phase == .working || phase == .syncing) {
            return "New work is paused. Current work will finish."
        }
        return switch phase {
        case .setup: "Choose a workspace and the access Pilot can request on this Mac."
        case .disabled: "Choose a workspace to enable this worker."
        case .stopped: "Start the worker to accept connections from Pilot."
        case .unhealthy: "Check the worker logs and run drone doctor to review the problem."
        case .incompatible: "Update the worker and menu bar app to compatible versions."
        case .listening: "On your other Mac, open Pilot → Settings → Drones and select this Mac."
        case .waiting: "Paired with Pilot. No Mac is connected right now."
        case .draining: "New jobs and terminals are paused."
        case .syncing: "Updating the workspace from Pilot."
        case .working where response?.activity?.recentOutput == true && response?.activity?.runningJobs == 0:
            "Receiving terminal output."
        default: ""
        }
    }
}

/// Serializes blocking local socket and launchctl calls away from the main actor.
actor DroneLocalWorker {
    let paths: DronePaths
    private let defaultWorkspace: URL
    private let helpersDirectory: URL
    private let makeLaunchd: @Sendable (DronePaths) -> any DroneLaunchdManaging
    private let runBootstrap: @Sendable (DronePaths) throws -> DroneBootstrapOutcome

    init(
        paths: DronePaths = DronePaths(),
        defaultWorkspace: URL = DroneWorkspaceResolver.defaultWorkspace(),
        helpersDirectory: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true),
        makeLaunchd: @escaping @Sendable (DronePaths) -> any DroneLaunchdManaging = { DroneLaunchd(paths: $0) },
        runBootstrap: @escaping @Sendable (DronePaths) throws -> DroneBootstrapOutcome = {
            try DroneBootstrapper(paths: $0).bootstrapOnceIfNeeded()
        }
    ) {
        self.paths = paths
        self.defaultWorkspace = defaultWorkspace.standardizedFileURL.resolvingSymlinksInPath()
        self.helpersDirectory = helpersDirectory
        self.makeLaunchd = makeLaunchd
        self.runBootstrap = runBootstrap
    }

    func read() -> DroneMenuStatus {
        let installed = FileManager.default.fileExists(atPath: paths.launchAgent.path)
        let workspace = DroneWorkspaceResolver.installedWorkspace(launchAgentURL: paths.launchAgent)
        let permissions = DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
            .flatMap { try? DronePermissionsPolicy.parse($0) } ?? []
        let displayName = DroneWorkspaceResolver.installedDisplayName(launchAgentURL: paths.launchAgent)
        let bootstrapRecord = try? DroneBootstrapRecord.load(from: paths.bootstrapManifest)
        let response: DroneControlResponse?
        let phase: DroneMenuStatus.Phase
        do {
            let current = try DroneControlClient(paths: paths).send(DroneControlRequest(command: "controllers"))
            response = current
            phase = DroneMenuStatus.phase(for: current)
        } catch {
            response = nil
            switch error {
            case DroneWorkerError.unsupportedControlVersion: phase = .incompatible
            case DroneWorkerError.notInstalled where !installed: phase = .setup
            case DroneWorkerError.notInstalled:
                phase = (try? makeLaunchd(paths).isLoaded) == false ? .stopped : .unhealthy
            default: phase = .unhealthy
            }
        }
        return DroneMenuStatus(
            phase: phase, installed: installed, response: response, workspace: workspace, permissions: permissions,
            displayName: displayName,
            bootstrapped: bootstrapRecord?.isBootstrapped ?? false,
            bootstrapHarnessCount: bootstrapRecord?.installedVersions.count ?? 0
        )
    }

    /// Streams live `DroneMenuStatus` snapshots driven by Control API v2 `events.subscribe`
    /// (`DroneEventBus`) as the single local status-push transport with zero polling loops
    /// while connected. Falls back to bounded reconnect attempts only when `droned` is offline.
    func statusUpdates(reconnectDelay: Duration = .seconds(2)) -> AsyncStream<DroneMenuStatus> {
        let client = DroneControlV2Client(paths: paths)
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                while !Task.isCancelled {
                    let initial = await self.read()
                    continuation.yield(initial)
                    do {
                        let stream = client.stream(
                            method: "events.subscribe",
                            params: [
                                "topics": .array([
                                    .string("machine.*"),
                                    .string("pairing.*"),
                                    .string("controller.*"),
                                    .string("session.*"),
                                    .string("job.*"),
                                ]),
                                "include_snapshot": .bool(true),
                            ]
                        )
                        for try await frame in stream {
                            guard !Task.isCancelled else { break }
                            let updated = await self.statusFromEventFrame(frame)
                            continuation.yield(updated)
                        }
                    } catch {
                        // Daemon is stopped, restarting, or speaking v1; yield refreshed offline/v1
                        // status and retry connecting to `events.subscribe` after a bounded pause.
                    }
                    guard !Task.isCancelled else { break }
                    let offline = await self.read()
                    continuation.yield(offline)
                    do {
                        try await Task.sleep(for: reconnectDelay)
                    } catch {
                        break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func statusFromEventFrame(_ frame: DroneControlV2Response) -> DroneMenuStatus {
        if frame.result?["type"]?.stringValue == "snapshot",
           let statusObj = frame.result?["snapshot"]?["status"],
           let data = try? JSONEncoder().encode(statusObj),
           let decoded = try? JSONDecoder().decode(DroneControlResponse.self, from: data) {
            return makeMenuStatus(from: decoded)
        }
        return read()
    }

    private func makeMenuStatus(from response: DroneControlResponse) -> DroneMenuStatus {
        let installed = FileManager.default.fileExists(atPath: paths.launchAgent.path)
        let workspace = DroneWorkspaceResolver.installedWorkspace(launchAgentURL: paths.launchAgent)
        let permissions = DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
            .flatMap { try? DronePermissionsPolicy.parse($0) } ?? []
        let displayName = DroneWorkspaceResolver.installedDisplayName(launchAgentURL: paths.launchAgent)
        let bootstrapRecord = try? DroneBootstrapRecord.load(from: paths.bootstrapManifest)
        return DroneMenuStatus(
            phase: DroneMenuStatus.phase(for: response),
            installed: installed,
            response: response,
            workspace: workspace,
            permissions: permissions,
            displayName: displayName,
            bootstrapped: bootstrapRecord?.isBootstrapped ?? false,
            bootstrapHarnessCount: bootstrapRecord?.installedVersions.count ?? 0
        )
    }

    enum Action: Sendable {
        case configure(URL, [String], String? = nil, installAgentTools: Bool = false, enrollToken: String? = nil)
        case start, stop
        case control(DroneControlRequest)
    }

    func perform(_ action: Action) throws {
        switch action {
        case .configure(let folder, let permissions, let displayName, let installAgentTools, let enrollToken):
            let policy = try DronePermissionsPolicy.parse(permissions.joined(separator: ","))
            let normalizedFolder = folder.standardizedFileURL.resolvingSymlinksInPath()
            if normalizedFolder.path == defaultWorkspace.path {
                try FileManager.default.createDirectory(at: normalizedFolder, withIntermediateDirectories: true)
            }
            guard try normalizedFolder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw DroneWorkerError.invalidArguments
            }
            let configured = paths.configured(
                workspace: normalizedFolder,
                permissionsPolicy: policy.joined(separator: ","),
                listenPort: paths.listenPort ?? DroneWorkspaceResolver.installedPort(launchAgentURL: paths.launchAgent),
                displayName: DroneMachineIdentity.sanitizeDisplayName(displayName)
            )
            if let rawToken = enrollToken?.trimmingCharacters(in: .whitespacesAndNewlines), !rawToken.isEmpty {
                try configured.prepareWorkerDirectories()
                let record = try DroneTrustedControllerParser.parseTrustedControllerSpec(rawToken, permissions: policy)
                _ = try DroneTrustedControllerStore(paths: configured).upsert(record)
            }
            let launchd = makeLaunchd(configured)
            try DroneInstaller(paths: configured, launchd: launchd).install(source: helpersDirectory)
            guard installAgentTools else { return }
            let outcome = try runBootstrap(configured)
            if !outcome.wasAlreadyBootstrapped, policy.contains("agent") {
                try launchd.stop()
                try launchd.bootstrap()
            }
        case .start:
            let launchd = makeLaunchd(paths)
            if let systemLaunchd = launchd as? DroneLaunchd {
                try systemLaunchd.start()
            } else {
                try launchd.bootstrap()
            }
        case .stop:
            try makeLaunchd(paths).stop()
        case .control(let request):
            _ = try DroneControlClient(paths: paths, timeout: 10).send(request)
        }
    }
}
