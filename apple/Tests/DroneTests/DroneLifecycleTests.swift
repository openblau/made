import Darwin
import Foundation
import XCTest

final class DroneLifecycleTests: XCTestCase {
    private var temporaryRoot: URL!

    override func setUpWithError() throws {
        temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("drone-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        try DroneFileSystem.setMode(0o700, for: temporaryRoot)
    }

    override func tearDownWithError() throws {
        if let temporaryRoot { try? FileManager.default.removeItem(at: temporaryRoot) }
    }

    func testWorkerDirectoriesArePrivateAndMarkersCannotClaimPairing() throws {
        let paths = makePaths()
        try paths.prepareWorkerDirectories()
        for directory in [paths.root, paths.configuration, paths.state, paths.identity,
                          paths.pairings, paths.runtime, paths.logs] {
            XCTAssertTrue(DroneFileSystem.hasMode(directory, mode: 0o700))
        }

        let marker = paths.pairings.appendingPathComponent("stable-peer-id")
        let secret = Data("private-pairing-material-that-must-not-be-read".utf8)
        try secret.write(to: marker)
        try DroneFileSystem.setMode(0o600, for: marker)
        let response = DroneControlResponse(paths: paths)
        XCTAssertFalse(response.paired)
        let encoded = try DroneControlCodec.encode(response)
        XCTAssertFalse(encoded.contains(secret))
    }

    func testSymlinkedPrivateDirectoryIsRejected() throws {
        let paths = makePaths()
        let elsewhere = temporaryRoot.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: paths.root.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(symlink(elsewhere.path, paths.root.path), 0)
        XCTAssertThrowsError(try paths.prepareWorkerDirectories()) {
            XCTAssertEqual($0 as? DroneWorkerError, .unsafeFile)
        }
    }

    func testLaunchAgentPolicyIsPerUserAndCrashSupervised() throws {
        let paths = makePaths()
        let plist = DroneLaunchAgent.dictionary(paths: paths)
        XCTAssertEqual(plist["Label"] as? String, "app.blau.drone.test")
        XCTAssertEqual(plist["ProgramArguments"] as? [String], [paths.installedDaemon.path])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? [String: Bool], ["SuccessfulExit": false])
        XCTAssertEqual(plist["ThrottleInterval"] as? Int, 5)
        XCTAssertEqual(plist["ExitTimeOut"] as? Int, 10)
        XCTAssertEqual(plist["StandardOutPath"] as? String, "/dev/null")
        XCTAssertEqual(plist["StandardErrorPath"] as? String, "/dev/null")
        XCTAssertFalse(plist.keys.contains("AbandonProcessGroup"))
        XCTAssertFalse(plist.keys.contains("UserName"))
        XCTAssertEqual(paths.daemonEnvironment["BLAU_DRONE_ROOT"], paths.root.path)
    }

    func testLogsRotateWithTwoBoundedPrivateGenerations() throws {
        let paths = makePaths()
        try paths.prepareWorkerDirectories()
        let file = paths.logs.appendingPathComponent("test.log")
        let log = DroneLog(file: file, limit: 256)
        for index in 0..<200 { log.record("event.\(index)") }
        XCTAssertTrue(log.isBounded())
        XCTAssertLessThanOrEqual(log.totalSize(), 512)
        XCTAssertTrue(DroneFileSystem.hasMode(file, mode: 0o600))
        let rotated = file.appendingPathExtension("1")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: rotated.path),
            "active=\(file.path) rotated=\(rotated.path) total=\(log.totalSize())"
        )
        var info = stat()
        XCTAssertEqual(lstat(rotated.path, &info), 0)
        XCTAssertEqual(info.st_uid, getuid())
        XCTAssertEqual(info.st_mode & 0o7777, 0o600)
    }

    func testStatusDistinguishesEveryOperationalState() {
        let listening = response(paired: false)
        XCTAssertEqual(DroneStatusEvaluator.state(response: nil, launchdLoaded: false), .stopped)
        XCTAssertEqual(DroneStatusEvaluator.state(response: listening, launchdLoaded: true), .listening)
        XCTAssertEqual(DroneStatusEvaluator.state(response: response(paired: true), launchdLoaded: true), .paired)
        XCTAssertEqual(DroneStatusEvaluator.state(response: nil, launchdLoaded: true), .unhealthy)
        XCTAssertEqual(
            DroneStatusEvaluator.state(response: response(protocolVersion: 2), launchdLoaded: true),
            .incompatible
        )
        XCTAssertEqual(
            DroneStatusEvaluator.state(response: response(controlVersion: 2), launchdLoaded: true),
            .incompatible
        )
    }

    func testEnabledWorkerRequiresLiveListenerAndHealthyStorage() throws {
        let paths = DronePaths(environment: [
            "BLAU_DRONE_ROOT": temporaryRoot.path,
            "BLAU_DRONE_WORKSPACE": temporaryRoot.path,
        ])
        let unavailable = DroneControlResponse(paths: paths)
        XCTAssertEqual(DroneStatusEvaluator.state(response: unavailable, launchdLoaded: true), .unhealthy)
        for health in [
            DroneWorkerHealthSnapshot(listenerReady: false, paired: true, storageHealthy: true),
            DroneWorkerHealthSnapshot(listenerReady: true, paired: true, storageHealthy: false),
        ] {
            let response = DroneControlResponse(paths: paths, workerHealth: health)
            XCTAssertEqual(DroneStatusEvaluator.state(response: response, launchdLoaded: true), .unhealthy)
        }
        let ready = DroneControlResponse(paths: paths, workerHealth: DroneWorkerHealthSnapshot(
            listenerReady: true, paired: true, storageHealthy: true
        ))
        XCTAssertTrue(ready.paired)
        XCTAssertEqual(DroneStatusEvaluator.state(response: ready, launchdLoaded: true), .paired)
        XCTAssertEqual(try DroneControlCodec.decodeResponse(DroneControlCodec.encode(ready)), ready)
    }

    func testDisabledWorkerDoesNotClaimLANListenerAndLegacyHealthFailsClosed() throws {
        let disabled = DroneControlResponse(paths: makePaths())
        XCTAssertEqual(DroneStatusEvaluator.state(response: disabled, launchdLoaded: true), .disabled)
        let legacy = Data("""
        {"version":1,"workerVersion":"1.0.0","protocolVersion":1,"paired":true,
         "processIdentifier":42,"executionEnabled":true,"approvals":[]}
        """.utf8)
        let decoded = try DroneControlCodec.decodeResponse(legacy)
        XCTAssertNil(decoded.workerHealth)
        XCTAssertEqual(DroneStatusEvaluator.state(response: decoded, launchdLoaded: true), .unhealthy)
    }

    func testControlRepliesContainNoStatePathsOrPairingIdentifiers() throws {
        let paths = makePaths()
        let response = DroneControlResponse(paths: paths)
        let data = try DroneControlCodec.encode(response)
        let rendered = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(rendered.contains(paths.root.path))
        XCTAssertFalse(rendered.contains("pairing"))
        XCTAssertEqual(try DroneControlCodec.decodeResponse(data), response)
        XCTAssertThrowsError(try DroneControlCodec.decodeResponse(Data(repeating: 1, count: 16 * 1_024 + 1)))
    }

    func testAtomicPlistReplacementAndVersionReporting() throws {
        let paths = makePaths()
        try paths.prepareInstallationDirectories()
        let first = try DroneLaunchAgent.encode(paths: paths)
        try DroneFileSystem.writeAtomically(first, to: paths.launchAgent, mode: 0o644)
        try DroneFileSystem.writeAtomically(first, to: paths.launchAgent, mode: 0o644)
        XCTAssertTrue(DroneFileSystem.hasMode(paths.launchAgent, mode: 0o644))
        let decoded = try PropertyListSerialization.propertyList(from: first, format: nil) as? NSDictionary
        XCTAssertEqual(decoded, DroneLaunchAgent.dictionary(paths: paths) as NSDictionary)
        XCTAssertNotNil(DroneVersion.marketing.wholeMatch(of: /(0|[1-9]\d*)(\.(0|[1-9]\d*)){2}/))
        XCTAssertTrue(DroneVersion.report.contains("protocol 1"))
        XCTAssertTrue(DroneVersion.report.contains("execution opt-in"))
    }

    func testControllerGrantOwnerCommandsValidateExactPermissionSets() throws {
        let controller = UUID()
        for command in ["grant", "revoke-grants"] {
            let request = try DroneOwnerCommand.parse([command, controller.uuidString, "terminal,jobs"])
            XCTAssertEqual(request.command, command)
            XCTAssertEqual(request.controllerID, controller)
            XCTAssertEqual(request.permissions, ["terminal", "jobs"])
            XCTAssertNil(request.workspaceID)
            XCTAssertNil(request.lifetimeSeconds)
            try request.validate()
        }
        let toolLease = try DroneOwnerCommand.parse([
            "grant-tools", controller.uuidString, "00000000-0000-0000-0000-000000000001", "files,git", "60",
        ])
        XCTAssertEqual(toolLease.permissions, ["files", "git"])
        XCTAssertEqual(toolLease.lifetimeSeconds, 60)

        for arguments in [
            ["grant", controller.uuidString, ""],
            ["grant", controller.uuidString, "terminal,terminal"],
            ["grant", controller.uuidString, "terminal,unknown"],
            ["grant", controller.uuidString, "terminal", "extra"],
            ["revoke-grants", "not-a-uuid", "terminal"],
            ["revoke-grants", controller.uuidString, "jobs", "60"],
        ] {
            XCTAssertThrowsError(try DroneOwnerCommand.parse(arguments))
        }
    }

    func testUnixSocketPathsAreBoundedBeforeAllocation() {
        let longRoot = temporaryRoot.appendingPathComponent(String(repeating: "x", count: 120))
        let paths = DronePaths(environment: [
            "BLAU_DRONE_ROOT": longRoot.path,
            "BLAU_DRONE_LABEL": "app.blau.drone.test",
        ])
        XCTAssertThrowsError(try paths.validateSocketPath())
        XCTAssertThrowsError(try DroneUnixSocket.address(for: paths.controlSocket))
    }

    func testSetupInstallPairAndApproveOptionParsing() throws {
        XCTAssertEqual(try DronePermissionsPolicy.parse("all"), ["terminal", "jobs", "files", "git"])
        XCTAssertEqual(try DronePermissionsPolicy.parse("terminal,jobs"), ["terminal", "jobs"])
        for invalid in ["", "terminal,terminal", "terminal,bogus", "all,terminal"] {
            XCTAssertThrowsError(try DronePermissionsPolicy.parse(invalid))
        }

        let install = try DroneInstallOptions.parse(["--workspace", "/tmp/work", "--permissions=all"])
        XCTAssertEqual(install.workspace, "/tmp/work")
        XCTAssertEqual(install.permissions, ["terminal", "jobs", "files", "git"])
        XCTAssertEqual(try DroneInstallOptions.parse([]), DroneInstallOptions())
        for invalid in [
            ["--workspace"],
            ["--workspace", "   "],
            ["--workspace", "/a", "-w", "/b"],
            ["--permissions", "unknown"],
            ["--unknown"],
        ] {
            XCTAssertThrowsError(try DroneInstallOptions.parse(invalid))
        }

        let setup = try DroneSetupOptions.parse(["-w", "~/Developer", "-p", "terminal,git", "--no-pair", "-y"])
        XCTAssertEqual(setup.workspace, "~/Developer")
        XCTAssertEqual(setup.permissions, ["terminal", "git"])
        XCTAssertTrue(setup.skipPairing)
        XCTAssertTrue(setup.assumeYes)
        XCTAssertThrowsError(try DroneSetupOptions.parse(["--workspace="]))
        XCTAssertThrowsError(try DroneSetupOptions.parse(["--bogus"]))

        let pair = try DronePairOptions.parse(["--grant", "all"])
        XCTAssertEqual(pair.grantPermissions, ["terminal", "jobs", "files", "git"])
        XCTAssertFalse(pair.skipGrant)
        XCTAssertTrue(try DronePairOptions.parse(["--no-grant"]).skipGrant)
        XCTAssertThrowsError(try DronePairOptions.parse(["--no-grant", "--grant", "terminal"]))
        XCTAssertThrowsError(try DronePairOptions.parse(["--grant", "terminal", "--no-grant"]))

        let requestID = UUID()
        let plainApprove = try DroneApproveOptions.parse([requestID.uuidString])
        XCTAssertEqual(plainApprove.requestID, requestID)
        XCTAssertNil(plainApprove.grantPermissions)
        let grantApprove = try DroneApproveOptions.parse([requestID.uuidString, "--grant", "terminal,files"])
        XCTAssertEqual(grantApprove.grantPermissions, ["terminal", "files"])
        let equalsApprove = try DroneApproveOptions.parse([requestID.uuidString, "--grant=all"])
        XCTAssertEqual(equalsApprove.grantPermissions, ["terminal", "jobs", "files", "git"])
        XCTAssertThrowsError(try DroneApproveOptions.parse(["not-a-uuid"]))
        XCTAssertThrowsError(try DroneApproveOptions.parse([requestID.uuidString, "--grant"]))
        XCTAssertThrowsError(try DroneApproveOptions.parse([requestID.uuidString, "--grant", "bad"]))

        let validApprove = DroneControlRequest(command: "approve", requestID: requestID, permissions: ["terminal"])
        try validApprove.validate()
        let invalidApprove = DroneControlRequest(command: "approve", requestID: requestID, permissions: ["terminal", "terminal"])
        XCTAssertThrowsError(try invalidApprove.validate())
        let invalidReject = DroneControlRequest(command: "reject", requestID: requestID, permissions: ["terminal"])
        XCTAssertThrowsError(try invalidReject.validate())
    }

    func testSetupReplacesOnlyTheFormerJobsOnlyDefault() throws {
        let paths = makePaths()
        try paths.prepareInstallationDirectories()
        func resolved(_ policy: String, installedBy version: String?, _ arguments: [String] = []) throws -> [String] {
            let configured = paths.configured(workspace: nil, permissionsPolicy: policy)
            try DroneFileSystem.writeAtomically(DroneLaunchAgent.encode(paths: configured), to: paths.launchAgent, mode: 0o644)
            try? FileManager.default.removeItem(at: paths.current)
            if let version {
                try DroneFileSystem.replaceSymbolicLink(target: "releases/\(version)-\(UUID().uuidString)", at: paths.current)
            }
            return try DroneSetupOptions.parse(arguments).resolvedPermissions(paths: paths)
        }
        let defaults = DronePermissionsPolicy.defaultNames
        XCTAssertEqual(try resolved("jobs", installedBy: "0.0.5.1"), defaults)
        XCTAssertEqual(try resolved("jobs", installedBy: "0.0.5"), defaults)
        // Anything else was chosen by the owner.
        XCTAssertEqual(try resolved("jobs", installedBy: "0.0.6"), ["jobs"])
        XCTAssertEqual(try resolved("jobs", installedBy: "0.0.10"), ["jobs"])
        XCTAssertEqual(try resolved("jobs", installedBy: nil), ["jobs"])
        XCTAssertEqual(try resolved("files,git", installedBy: "0.0.5.1"), ["files", "git"])
        XCTAssertEqual(try resolved("jobs", installedBy: "0.0.5.1", ["--permissions", "jobs"]), ["jobs"])
    }

    func testFreshSetupAllowsTerminalsAndLeavesAgentToolsOptional() throws {
        let paths = makePaths()
        XCTAssertEqual(DronePermissionsPolicy.defaultPolicy, "terminal,jobs,files,git")

        let options = try DroneSetupOptions.parse(["--yes"])
        XCTAssertEqual(try options.resolvedPermissions(paths: paths), DronePermissionsPolicy.defaultNames)
        XCTAssertNil(options.resolvedPort(paths: paths))
        XCTAssertNil(options.agentTools)
        XCTAssertFalse(options.shouldInstallAgentTools)
        XCTAssertEqual(try DroneSetupOptions.parse(["--install-agent-tools"]).agentTools, .install)
        XCTAssertTrue(try DroneSetupOptions.parse(["--install-agent-tools"]).shouldInstallAgentTools)
        XCTAssertEqual(try DroneSetupOptions.parse(["--skip-brew-bundle"]).agentTools, .skip)
        XCTAssertFalse(try DroneSetupOptions.parse(["--skip-brew-bundle"]).shouldInstallAgentTools)
        XCTAssertThrowsError(try DroneSetupOptions.parse(["--skip-brew-bundle", "--install-agent-tools"]))
        XCTAssertThrowsError(try DroneSetupOptions.parse(["--install-agent-tools", "--skip-brew-bundle"]))
        XCTAssertThrowsError(try DroneSetupOptions.parse(["--skip-brew-bundle", "--skip-brew-bundle"]))

        XCTAssertFalse(DroneDoctorOptions().shouldCheckAgentTools(paths: paths))
        XCTAssertTrue(DroneDoctorOptions(brewfilePath: "/tmp/Brewfile").shouldCheckAgentTools(paths: paths))
        try paths.prepareWorkerDirectories()
        try Data().write(to: paths.bootstrapManifest)
        XCTAssertTrue(DroneDoctorOptions().shouldCheckAgentTools(paths: paths))
        XCTAssertFalse(DroneDoctorOptions(skipBrewCheck: true).shouldCheckAgentTools(paths: paths))
    }

    func testWorkspaceResolverAndConfiguredPathsRoundTripLaunchAgent() throws {
        let fakeHome = temporaryRoot.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        let developer = fakeHome.appendingPathComponent("Developer", isDirectory: true)
        let expected = developer.appendingPathComponent("Drone", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        XCTAssertEqual(DroneWorkspaceResolver.defaultWorkspace(home: fakeHome), expected)
        XCTAssertEqual(
            DroneWorkspaceResolver.defaultWorkspace(home: URL(fileURLWithPath: "/Users/admin", isDirectory: true)).path,
            "/Users/admin/Developer/Drone"
        )
        try FileManager.default.createDirectory(at: developer, withIntermediateDirectories: true)
        XCTAssertEqual(DroneWorkspaceResolver.defaultWorkspace(home: fakeHome), expected)
        XCTAssertEqual(
            DroneWorkspaceResolver.expandPath("~/Developer", home: fakeHome),
            developer.standardizedFileURL.resolvingSymlinksInPath()
        )

        let base = makePaths()
        let configured = base.configured(
            workspace: developer,
            permissionsPolicy: "terminal,jobs",
            listenPort: 9443,
            displayName: "Mini 1"
        )
        XCTAssertEqual(configured.workspace, developer.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(configured.permissionsPolicy, "terminal,jobs")
        XCTAssertEqual(configured.displayName, "Mini 1")
        try configured.prepareInstallationDirectories()
        let plist = try DroneLaunchAgent.encode(paths: configured)
        try DroneFileSystem.writeAtomically(plist, to: configured.launchAgent, mode: 0o644)
        XCTAssertEqual(
            DroneWorkspaceResolver.installedWorkspace(launchAgentURL: configured.launchAgent),
            developer.standardizedFileURL.resolvingSymlinksInPath()
        )
        XCTAssertEqual(
            DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: configured.launchAgent),
            "terminal,jobs"
        )
        XCTAssertEqual(
            DroneWorkspaceResolver.installedDisplayName(launchAgentURL: configured.launchAgent),
            "Mini 1"
        )
        let setup = try DroneSetupOptions.parse([])
        XCTAssertEqual(try setup.resolvedPermissions(paths: base), ["terminal", "jobs"])
        XCTAssertEqual(setup.resolvedPort(paths: base), 9443)
        XCTAssertEqual(setup.resolvedDisplayName(paths: base), "Mini 1")
        let environment = base.configured(
            workspace: nil,
            permissionsPolicy: "files",
            listenPort: 9444,
            displayName: "Env Mini"
        )
        XCTAssertEqual(try setup.resolvedPermissions(paths: environment), ["files"])
        XCTAssertEqual(setup.resolvedPort(paths: environment), 9444)
        XCTAssertEqual(setup.resolvedDisplayName(paths: environment), "Env Mini")
        let explicit = try DroneSetupOptions.parse(["-p", "git", "--port", "9445", "--name", "Flag Mini"])
        XCTAssertEqual(try explicit.resolvedPermissions(paths: environment), ["git"])
        XCTAssertEqual(explicit.resolvedPort(paths: environment), 9445)
        XCTAssertEqual(explicit.resolvedDisplayName(paths: environment), "Flag Mini")
        XCTAssertThrowsError(try DroneSetupOptions.parse(["--name", "   "]))
        XCTAssertThrowsError(try DroneInstallOptions.parse(["--name="]))
    }

    func testMachineIdentityGeneratesReadableBonjourInstanceIDsAndSanitizesNames() {
        let hostBased = DroneMachineIdentity.makeBonjourInstanceID(
            hostName: "Joes-Mac-Mini.local",
            fallbackName: "Joe's Mac mini",
            randomHex: "a1b2c3d4e5f67890"
        )
        XCTAssertEqual(hostBased, "joes-mac-mini-a1b2c3d4e5f6")
        XCTAssertTrue((16 ... 63).contains(hostBased.utf8.count))

        let customNamed = DroneMachineIdentity.makeBonjourInstanceID(
            configuredName: "Build Mini #2",
            hostName: "mac-mini.local",
            randomHex: "deadbeef12345678"
        )
        XCTAssertEqual(customNamed, "build-mini-2-deadbeef1234")

        let emojiFallback = DroneMachineIdentity.makeBonjourInstanceID(
            configuredName: "💻",
            hostName: nil,
            fallbackName: "💻",
            randomHex: "0123456789abcdef"
        )
        XCTAssertEqual(emojiFallback, "drone-0123456789ab")
        XCTAssertTrue((16 ... 63).contains(emojiFallback.utf8.count))

        XCTAssertEqual(DroneMachineIdentity.sanitizeDisplayName("  💻\tMini\n1 \u{0007} "), "💻 Mini 1")
        XCTAssertNil(DroneMachineIdentity.sanitizeDisplayName(" \n\t "))
    }

    private func makePaths() -> DronePaths {
        DronePaths(environment: [
            "BLAU_DRONE_ROOT": temporaryRoot.appendingPathComponent("worker", isDirectory: true).path,
            "BLAU_DRONE_LABEL": "app.blau.drone.test",
            "BLAU_DRONE_LOG_LIMIT": "1024",
        ])
    }

    private func response(
        paired: Bool = false,
        protocolVersion: UInt16 = 1,
        controlVersion: Int = 1
    ) -> DroneControlResponse {
        DroneControlResponse(
            version: controlVersion,
            workerVersion: DroneVersion.marketing,
            protocolVersion: protocolVersion,
            paired: paired,
            processIdentifier: 42,
            executionEnabled: true,
            workerHealth: DroneWorkerHealthSnapshot(listenerReady: true, paired: paired, storageHealthy: true)
        )
    }
}

final class DroneInstallerTests: XCTestCase {
    private var root: URL!
    private var paths: DronePaths!
    private var source: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("drone-install-\(UUID())")
        paths = DronePaths(environment: ["BLAU_DRONE_ROOT": root.appendingPathComponent("worker").path])
        try paths.prepareInstallationDirectories()
        source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for name in ["drone", "droned"] {
            let executable = source.appendingPathComponent(name)
            try Data("new executable".utf8).write(to: executable)
            try DroneFileSystem.setMode(0o755, for: executable)
        }
    }

    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }

    func testFailedUpgradeRestoresLoadedReleasePlistAndState() throws {
        try preparePrevious()
        let launchd = FakeLaunchd(loaded: true, bootstrapFailures: 1)
        XCTAssertThrowsError(try DroneInstaller(paths: paths, launchd: launchd).install(source: source)) {
            XCTAssertEqual($0 as? DroneWorkerError, .launchdUnavailable)
        }
        try assertPreviousRestored()
        XCTAssertTrue(launchd.isLoaded)
        XCTAssertEqual(launchd.bootstrapCalls, 2)
        XCTAssertEqual(launchd.stopCalls, 2)
        XCTAssertEqual(try releaseNames(), ["old"])
    }

    func testFailedUpgradePreservesStoppedService() throws {
        try preparePrevious()
        let launchd = FakeLaunchd(loaded: false, bootstrapFailures: 1)
        XCTAssertThrowsError(try DroneInstaller(paths: paths, launchd: launchd).install(source: source))
        try assertPreviousRestored()
        XCTAssertFalse(launchd.isLoaded)
        XCTAssertEqual(launchd.bootstrapCalls, 1)
    }

    func testFailedFirstInstallRemovesNewLinkAndPlist() throws {
        let launchd = FakeLaunchd(loaded: false, bootstrapFailures: 1)
        XCTAssertThrowsError(try DroneInstaller(paths: paths, launchd: launchd).install(source: source))
        XCTAssertThrowsError(try FileManager.default.destinationOfSymbolicLink(atPath: paths.current.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.launchAgent.path))
        XCTAssertEqual(try releaseNames(), [])
        XCTAssertFalse(launchd.isLoaded)
    }

    func testStopFailureDoesNotSwitchReleaseOrPlist() throws {
        try preparePrevious()
        let launchd = FakeLaunchd(loaded: true, bootstrapFailures: 0)
        launchd.failStop = true
        XCTAssertThrowsError(try DroneInstaller(paths: paths, launchd: launchd).install(source: source))
        try assertPreviousRestored()
        XCTAssertTrue(launchd.isLoaded)
        XCTAssertEqual(launchd.bootstrapCalls, 0)
        XCTAssertEqual(try releaseNames(), ["old"])
    }

    func testRollbackFailureRetainsReleasesAndReportsDistinctError() throws {
        try preparePrevious()
        let launchd = FakeLaunchd(loaded: true, bootstrapFailures: 2)
        XCTAssertThrowsError(try DroneInstaller(paths: paths, launchd: launchd).install(source: source)) {
            XCTAssertEqual($0 as? DroneWorkerError, .rollbackFailed)
        }
        try assertPreviousRestored()
        XCTAssertEqual(try releaseNames().count, 2)
    }

    func testRemovalQueryTimeoutPreservesInstallationAndSocket() throws {
        try assertRemovalFailurePreservesFiles(status: nil)
    }

    func testRemovalQueryErrorPreservesInstallationAndSocket() throws {
        try assertRemovalFailurePreservesFiles(status: 5)
    }

    private func assertRemovalFailurePreservesFiles(status: Int32?) throws {
        try preparePrevious()
        try Data("socket fixture".utf8).write(to: paths.controlSocket)
        var bootedOut = false
        let launchd = DroneLaunchd(paths: paths, commandTimeout: 0.1, execute: { args, _ in
            if args.first == "bootout" { bootedOut = true; return 0 }
            if args.first == "print" {
                if !bootedOut { return 0 }
                if let status { return status }
                throw DroneWorkerError.processTimedOut
            }
            return 0
        })
        XCTAssertThrowsError(try DroneInstaller(paths: paths, launchd: launchd).install(source: source))
        try assertPreviousRestored()
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.controlSocket.path))
        XCTAssertEqual(try releaseNames(), ["old"])
        XCTAssertThrowsError(try DroneInstaller(paths: paths, launchd: launchd).uninstall())
        try assertPreviousRestored()
    }

    func testInitialQueryErrorDoesNotMutateInstallation() throws {
        try preparePrevious()
        let launchd = DroneLaunchd(paths: paths, execute: { _, _ in 5 })
        XCTAssertThrowsError(try DroneInstaller(paths: paths, launchd: launchd).install(source: source))
        try assertPreviousRestored()
        XCTAssertEqual(try releaseNames(), ["old"])
    }

    func testRemovalWaitsForConfirmedAbsence() throws {
        try Data("socket fixture".utf8).write(to: paths.controlSocket)
        var prints = 0
        var budgets: [TimeInterval] = []
        let launchd = DroneLaunchd(paths: paths, commandTimeout: 0.5, execute: { args, timeout in
            budgets.append(timeout)
            if args.first == "print" {
                prints += 1
                return prints < 3 ? 0 : 113
            }
            return 0
        })
        try launchd.stop()
        XCTAssertEqual(prints, 3)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.controlSocket.path))
        XCTAssertTrue(zip(budgets, budgets.dropFirst()).allSatisfy { $0 >= $1 })
        XCTAssertLessThan(try XCTUnwrap(budgets.last), 0.5)
    }

    func testRemovalTimeoutKeepsSocketWhileLoaded() throws {
        try Data("socket fixture".utf8).write(to: paths.controlSocket)
        let launchd = DroneLaunchd(paths: paths, commandTimeout: 0.05, execute: { _, _ in 0 })
        XCTAssertThrowsError(try launchd.stop()) {
            XCTAssertEqual($0 as? DroneWorkerError, .processTimedOut)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.controlSocket.path))
    }

    func testConfiguredInstallWritesWorkspaceAndPermissionsIntoLaunchAgent() throws {
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let configured = paths.configured(workspace: workspace, permissionsPolicy: "terminal,jobs,files,git")
        let launchd = FakeLaunchd(loaded: false, bootstrapFailures: 0)
        try DroneInstaller(paths: configured, launchd: launchd).install(source: source)
        XCTAssertTrue(launchd.isLoaded)
        XCTAssertEqual(
            DroneWorkspaceResolver.installedWorkspace(launchAgentURL: configured.launchAgent),
            workspace.standardizedFileURL.resolvingSymlinksInPath()
        )
        XCTAssertEqual(
            DroneWorkspaceResolver.installedPermissionsPolicy(launchAgentURL: configured.launchAgent),
            "terminal,jobs,files,git"
        )
    }

    private func preparePrevious() throws {
        let old = paths.releases.appendingPathComponent("old")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("old executable".utf8).write(to: old.appendingPathComponent("droned"))
        try DroneFileSystem.replaceSymbolicLink(target: "releases/old", at: paths.current)
        try DroneFileSystem.writeAtomically(Data("old plist".utf8), to: paths.launchAgent, mode: 0o600)
        try Data("retained state".utf8).write(to: paths.state.appendingPathComponent("fixture"))
    }

    private func assertPreviousRestored() throws {
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: paths.current.path), "releases/old")
        XCTAssertEqual(try Data(contentsOf: paths.launchAgent), Data("old plist".utf8))
        XCTAssertTrue(DroneFileSystem.hasMode(paths.launchAgent, mode: 0o600))
        XCTAssertEqual(try Data(contentsOf: paths.installedDaemon), Data("old executable".utf8))
        XCTAssertEqual(try Data(contentsOf: paths.state.appendingPathComponent("fixture")), Data("retained state".utf8))
    }

    private func releaseNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: paths.releases.path).sorted()
    }
}

private final class FakeLaunchd: DroneLaunchdManaging {
    var isLoaded: Bool
    var bootstrapFailures: Int
    var bootstrapCalls = 0
    var stopCalls = 0
    var failStop = false

    init(loaded: Bool, bootstrapFailures: Int) {
        isLoaded = loaded
        self.bootstrapFailures = bootstrapFailures
    }

    func bootstrap() throws {
        bootstrapCalls += 1
        // Model launchctl loading a job even when bootstrap reports failure.
        isLoaded = true
        if bootstrapFailures > 0 {
            bootstrapFailures -= 1
            throw DroneWorkerError.launchdUnavailable
        }
    }

    func stop() throws {
        stopCalls += 1
        if failStop { throw DroneWorkerError.operationFailed }
        isLoaded = false
    }
}
