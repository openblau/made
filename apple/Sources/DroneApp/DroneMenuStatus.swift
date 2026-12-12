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

    static let checking = DroneMenuStatus(phase: .checking)

    init(
        phase: Phase, installed: Bool = false, response: DroneControlResponse? = nil,
        workspace: URL? = nil, permissions: [String] = []
    ) {
        self.phase = phase
        self.installed = installed
        self.response = response
        self.workspace = workspace
        self.permissions = permissions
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

    init(paths: DronePaths = DronePaths()) {
        self.paths = paths
    }

    func read() -> DroneMenuStatus {
        let installed = FileManager.default.fileExists(atPath: paths.launchAgent.path)
        let workspace = DroneWorkspaceResolver.installedWorkspace(launchAgentURL: paths.launchAgent)
        let permissions = DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
            .flatMap { try? DronePermissionsPolicy.parse($0) } ?? []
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
                phase = (try? DroneLaunchd(paths: paths).isLoaded) == false ? .stopped : .unhealthy
            default: phase = .unhealthy
            }
        }
        return DroneMenuStatus(
            phase: phase, installed: installed, response: response, workspace: workspace, permissions: permissions
        )
    }

    enum Action: Sendable {
        case configure(URL, [String])
        case start, stop
        case control(DroneControlRequest)
    }

    func perform(_ action: Action) throws {
        let launchd = DroneLaunchd(paths: paths)
        switch action {
        case .configure(let folder, let permissions):
            let policy = try DronePermissionsPolicy.parse(permissions.joined(separator: ","))
            guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw DroneWorkerError.invalidArguments
            }
            let configured = paths.configured(workspace: folder, permissionsPolicy: policy.joined(separator: ","))
            let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
            try DroneInstaller(paths: configured, launchd: launchd).install(source: helpers)
        case .start: try launchd.start()
        case .stop: try launchd.stop()
        case .control(let request):
            _ = try DroneControlClient(paths: paths, timeout: 10).send(request)
        }
    }
}
