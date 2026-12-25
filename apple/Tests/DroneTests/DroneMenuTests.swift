import Foundation
import Synchronization
import Testing

struct DroneMenuTests {
    private func response(paired: Bool = true) -> DroneControlResponse {
        DroneControlResponse(
            version: DroneVersion.control, workerVersion: DroneVersion.marketing,
            protocolVersion: DroneVersion.protocolVersion, paired: paired,
            processIdentifier: 123, executionEnabled: true,
            workerHealth: DroneWorkerHealthSnapshot(listenerReady: true, paired: paired, storageHealthy: true)
        )
    }

    private func status(_ response: DroneControlResponse) -> DroneMenuStatus {
        DroneMenuStatus(phase: DroneMenuStatus.phase(for: response), response: response)
    }

    @Test func pairingIsDistinctFromAnActiveConnection() {
        var current = response(paired: false)
        #expect(status(current).phase == .listening)
        current = response()
        #expect(status(current).phase == .waiting)
        current.controllers = [UUID()]
        #expect(status(current).phase == .connected)
        #expect(status(current).glyph == .ready)
        current.approvals = [.init(requestID: UUID(), verificationCode: "123456", isKeyChange: true)]
        #expect(status(current).glyph == .pairing)
    }

    @Test func activityOnlySweepsWhileWorking() throws {
        var current = response()
        current.controllers = [UUID()]
        // An older worker can omit activity and machine state.
        let previous = try DroneControlCodec.decodeResponse(DroneControlCodec.encode(current))
        #expect(previous.activity == nil)
        #expect(status(previous).glyph == .ready)
        current.activity = .init(runningJobs: 0, liveTerminals: 3, attachedTerminals: 1, recentOutput: false)
        #expect(status(current).glyph == .ready)
        current.activity = .init(runningJobs: 0, liveTerminals: 3, attachedTerminals: 1, recentOutput: true)
        #expect(status(current).glyph == .sweeping)
        current.activity = .init(runningJobs: 2, liveTerminals: 0, attachedTerminals: 0, recentOutput: false)
        let decoded = try DroneControlCodec.decodeResponse(DroneControlCodec.encode(current))
        #expect(decoded.activity == current.activity)
        #expect(status(decoded).phase == .working)
        current.activity = nil
        current.machineStatus = .syncing
        #expect(status(current).phase == .syncing)
        #expect(status(current).glyph == .sweeping)
        current.drainRequested = true
        current.machineStatus = .busy
        #expect(status(current).glyph == .sweeping)
        current.machineStatus = .draining
        #expect(status(current).phase == .draining)
        #expect(status(current).glyph != .sweeping)
    }

    @Test func unhealthyWorkersCannotShowApprovalActionsOrBusyState() {
        var current = DroneControlResponse(
            paths: DronePaths(workspaceOverride: URL(fileURLWithPath: "/tmp")),
            workerHealth: .init(listenerReady: true, paired: true, storageHealthy: false)
        )
        current.machineStatus = .busy
        current.approvals = [.init(requestID: UUID(), verificationCode: "123456", isKeyChange: false)]
        #expect(status(current).phase == .unhealthy)
        #expect(status(current).glyph == .attention)
        #expect(status(current).approvals.isEmpty)
    }

    @Test func openingAnUnconfiguredWorkerDoesNotInstallIt() async {
        let root = URL(fileURLWithPath: "/tmp/menu-\(UUID().uuidString)")
        let worker = DroneLocalWorker(paths: DronePaths(environment: ["BLAU_DRONE_ROOT": root.path]))
        let initial = await worker.read()
        #expect(initial.phase == .setup)
        #expect(!initial.installed)
        #expect(!initial.bootstrapped)
        #expect(initial.bootstrapHarnessCount == 0)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func configuringInstallsJobsOnlyAndRequiresOptInForAgentTools() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-menu-defaults-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: sandbox)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let fakeHome = sandbox.appendingPathComponent("admin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        let defaultWorkspace = DroneWorkspaceResolver.defaultWorkspace(home: fakeHome)
        #expect(defaultWorkspace.path == fakeHome.resolvingSymlinksInPath().path + "/Developer/Drone")

        let helpers = sandbox.appendingPathComponent("Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        for name in ["drone", "droned"] {
            let tool = helpers.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tool)
            try DroneFileSystem.setMode(0o755, for: tool)
        }

        let workerRoot = sandbox.appendingPathComponent("worker", isDirectory: true)
        let paths = DronePaths(environment: ["BLAU_DRONE_ROOT": workerRoot.path])
        let fakeLaunchd = MenuTestLaunchd()
        let bootstrapCounter = BootstrapCallCounter()

        let worker = DroneLocalWorker(
            paths: paths,
            defaultWorkspace: defaultWorkspace,
            helpersDirectory: helpers,
            makeLaunchd: { _ in fakeLaunchd },
            runBootstrap: { configuredPaths in
                bootstrapCounter.increment()
                let versions: [String: String] = [
                    "claude-code": "1.0.42",
                    "codex": "0.24.0",
                    "cursor-cli": "2025.4.1",
                    "antigravity-cli": "0.9.1",
                    "grok-build": "0.3.2",
                    "opencode": "2.0.4",
                ]
                let record = DroneBootstrapRecord(
                    bootstrappedAt: Date(timeIntervalSinceReferenceDate: 780_000_000),
                    brewfileSHA256: DroneBootstrapManifest.canonicalBrewfileSHA256,
                    installedVersions: versions,
                    brewPath: "/opt/homebrew/bin/brew"
                )
                try record.save(to: configuredPaths.bootstrapManifest)
                return .bootstrapped(record)
            }
        )

        try await worker.perform(.configure(defaultWorkspace, DronePermissionsPolicy.defaultNames, "Mini 1"))

        #expect(FileManager.default.fileExists(atPath: defaultWorkspace.path))
        #expect(fakeLaunchd.isLoaded)
        #expect(fakeLaunchd.bootstrapCount == 1)
        #expect(bootstrapCounter.value == 0)

        let plistData = try Data(contentsOf: paths.launchAgent)
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        )
        #expect(plist["Label"] as? String == DronePaths.productionLabel)
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(
            DroneWorkspaceResolver.installedWorkspace(launchAgentURL: paths.launchAgent)?.path == defaultWorkspace.path
        )
        #expect(
            DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: paths.launchAgent)
                == DronePermissionsPolicy.defaultPolicy
        )
        #expect(
            DroneWorkspaceResolver.installedDisplayName(launchAgentURL: paths.launchAgent) == "Mini 1"
        )

        let snapshot = await worker.read()
        #expect(snapshot.installed)
        #expect(snapshot.workspace?.path == defaultWorkspace.path)
        #expect(snapshot.permissions == DronePermissionsPolicy.defaultNames)
        #expect(snapshot.displayName == "Mini 1")
        #expect(!snapshot.bootstrapped)
        #expect(snapshot.bootstrapHarnessCount == 0)

        try await worker.perform(.configure(defaultWorkspace, ["jobs"], "Mini 1", installAgentTools: true))
        let optedIn = await worker.read()
        #expect(bootstrapCounter.value == 1)
        #expect(optedIn.bootstrapped)
        #expect(optedIn.bootstrapHarnessCount == 6)
        #expect(optedIn.permissions == ["jobs"])
    }

    @Test func defaultRunnerEnvironmentPreservesPathAndAppendsHomebrewFallbacks() {
        let environment = DroneBootstrapManifest.defaultRunnerEnvironment(
            base: ["PATH": "/custom/bin:/usr/bin:/bin"]
        )
        let components = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(components == ["/custom/bin", "/usr/bin", "/bin", "/opt/homebrew/bin", "/usr/local/bin"])
    }
}

private final class BootstrapCallCounter: Sendable {
    private let count = Mutex<Int>(0)

    var value: Int {
        count.withLock { $0 }
    }

    func increment() {
        count.withLock { $0 += 1 }
    }
}

private final class MenuTestLaunchd: DroneLaunchdManaging, Sendable {
    private let state = Mutex<(loaded: Bool, bootstraps: Int)>((false, 0))

    var isLoaded: Bool {
        state.withLock { $0.loaded }
    }

    var bootstrapCount: Int {
        state.withLock { $0.bootstraps }
    }

    func bootstrap() throws {
        state.withLock {
            $0.loaded = true
            $0.bootstraps += 1
        }
    }

    func stop() throws {
        state.withLock { $0.loaded = false }
    }
}
