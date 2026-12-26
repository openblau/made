import Foundation
import XCTest
@testable import DroneSupport

final class LinuxPlatformTests: XCTestCase {
    func testPrivateStateRoundTrip() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = DronePaths(environment: ["BLAU_DRONE_ROOT": folder.path])
        try paths.prepareWorkerDirectories()
        let file = paths.state.appendingPathComponent("probe")
        try DroneFileSystem.writeAtomically(Data([4, 5]), to: file, mode: 0o600)
        XCTAssertEqual(try DroneFileSystem.readPrivateRegularFile(at: file, maxBytes: 2), Data([4, 5]))
    }

    func testLinuxXDGPathsMachineIDPartitionAndSunPathLimit() {
        let home = URL(fileURLWithPath: "/home/tester", isDirectory: true)
        let env = [
            "XDG_RUNTIME_DIR": "/run/user/1001",
            "XDG_STATE_HOME": "/data/shared",
            "XDG_CONFIG_HOME": "relative",
        ]
        let id = String(repeating: "ab", count: 16)
        let paths = DronePlatformPaths.linux(home: home, environment: env, override: nil, machineID: id, uid: 1001)
        XCTAssertTrue(paths.hasHostPartition)
        XCTAssertEqual(paths.state.path, "/data/shared/blau-drone/" + id)
        XCTAssertEqual(paths.configuration.path, "/home/tester/.config/blau-drone/" + id)
        XCTAssertEqual(paths.runtime.path, "/run/user/1001/blau-drone")
        XCTAssertEqual(paths.controlSocket.path, "/run/user/1001/blau-drone/control.sock")
        XCTAssertTrue(paths.hasValidControlSocketPathLength)
        XCTAssertLessThan(paths.controlSocket.path.utf8.count, 104)
        XCTAssertEqual(paths.userUnit.path, "/home/tester/.config/systemd/user/blau-drone.service")
        XCTAssertEqual(paths.userSocketUnit?.path, "/home/tester/.config/systemd/user/blau-drone.socket")

        // Reject invalid / traversal / all-zero machine IDs
        XCTAssertFalse(DronePlatformPaths.linux(home: home, environment: env, override: nil, machineID: "../escape", uid: 1001).hasHostPartition)
        XCTAssertFalse(DronePlatformPaths.linux(home: home, environment: env, override: nil, machineID: String(repeating: "0", count: 32), uid: 1001).hasHostPartition)
        XCTAssertFalse(DronePlatformPaths.linux(home: home, environment: env, override: nil, machineID: "abcd", uid: 1001).hasHostPartition)

        // Reject overlong sun_path (>= 104 bytes)
        let longRuntime = "/" + String(repeating: "a", count: 100)
        let longPaths = DronePlatformPaths.linux(home: home, environment: ["XDG_RUNTIME_DIR": longRuntime], override: nil, machineID: id, uid: 1001)
        XCTAssertFalse(longPaths.hasValidControlSocketPathLength)
    }

    func testLinuxHostTelemetryParsers() throws {
        // 10-column modern /proc/stat + 7-column older /proc/stat
        let stat1 = "cpu  100 10 50 800 40 5 5 10 0 0\ncpu0 50 5 25 400 20 2 3 5 0 0\n"
        let stat2 = "cpu  200 10 100 900 40 5 5 10 0 0\n"
        let t1 = try XCTUnwrap(DroneLinuxTelemetryParser.parseCPUTicks(stat1))
        let t2 = try XCTUnwrap(DroneLinuxTelemetryParser.parseCPUTicks(stat2))
        let fraction = try XCTUnwrap(DroneLinuxTelemetryParser.cpuFraction(previous: t1, current: t2))
        // Delta busy = 100 + 50 = 150; delta idle = 100 -> 150 / 250 = 0.6
        XCTAssertEqual(fraction, 0.6, accuracy: 0.0001)

        let olderStat = "cpu  10 0 20 70 0 0 0\n"
        XCTAssertNotNil(DroneLinuxTelemetryParser.parseCPUTicks(olderStat))

        // /proc/meminfo
        let meminfo = """
        MemTotal:       16384000 kB
        MemFree:         2048000 kB
        MemAvailable:    8192000 kB
        """
        let mem = DroneLinuxTelemetryParser.parseMeminfo(meminfo)
        XCTAssertEqual(mem.available, 8_192_000 * 1024)
        XCTAssertEqual(try XCTUnwrap(mem.fraction), 0.5, accuracy: 0.0001)

        // Thermal trips
        XCTAssertEqual(DroneLinuxTelemetryParser.thermalLevel(temperatureMillidegrees: 50_000, tripPoints: [("passive", 70_000)]), 0)
        XCTAssertEqual(DroneLinuxTelemetryParser.thermalLevel(temperatureMillidegrees: 75_000, tripPoints: [("passive", 70_000), ("hot", 85_000)]), 1)
        XCTAssertEqual(DroneLinuxTelemetryParser.thermalLevel(temperatureMillidegrees: 88_000, tripPoints: [("passive", 70_000), ("hot", 85_000)]), 2)
        XCTAssertEqual(DroneLinuxTelemetryParser.thermalLevel(temperatureMillidegrees: 100_000, tripPoints: [("critical", 95_000)]), 3)

        // Power supplies
        XCTAssertEqual(DroneLinuxTelemetryParser.acPowerState(supplies: [("Battery", "1"), ("Mains", "1")]), true)
        XCTAssertEqual(DroneLinuxTelemetryParser.acPowerState(supplies: [("USB_C", "0")]), false)
        XCTAssertNil(DroneLinuxTelemetryParser.acPowerState(supplies: [("Battery", "1")]))
    }

    func testLinuxSecretStoreVaultRoundTripFailClosedAndZeroIndex() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = dir.appendingPathComponent("state", isDirectory: true)
        let identity = dir.appendingPathComponent("identity", isDirectory: true)
        let store = DroneLinuxSecretStore(stateDirectory: state, identityDirectory: identity)

        let secretValue = "sk-live-super-secret-value-987654321"
        try store.setSecret(name: "anthropic.api_key", value: secretValue)
        XCTAssertEqual(try store.readSecret(name: "anthropic.api_key"), secretValue)
        XCTAssertEqual(try store.listSecretNames(), ["anthropic.api_key"])

        // secret-refs.json MUST NEVER contain plaintext secret values.
        let indexText = try String(contentsOf: store.indexURL, encoding: .utf8)
        XCTAssertTrue(indexText.contains("anthropic.api_key"))
        XCTAssertFalse(indexText.contains(secretValue))

        // Resolve valid env ref and reject forbidden loader env vars.
        let resolved = try store.resolveEnvironment(references: ["ANTHROPIC_API_KEY": "anthropic.api_key"])
        XCTAssertEqual(resolved, ["ANTHROPIC_API_KEY": secretValue])
        XCTAssertThrowsError(try store.resolveEnvironment(references: ["LD_PRELOAD": "anthropic.api_key"]))
        XCTAssertThrowsError(try store.resolveEnvironment(references: ["DYLD_INSERT_LIBRARIES": "anthropic.api_key"]))
        XCTAssertThrowsError(try store.resolveEnvironment(references: ["OSC7577_TOKEN": "anthropic.api_key"]))

        // Fail closed when locked.
        store.lock()
        XCTAssertThrowsError(try store.readSecret(name: "anthropic.api_key")) { error in
            XCTAssertEqual(error as? DroneSecretStoreError, .locked)
        }
        store.unlock()
        try store.deleteSecret(name: "anthropic.api_key")
        XCTAssertEqual(try store.listSecretNames(), [])

        // Explicit zeroizer scrubs bytes.
        var sensitive = Array("secret-token".utf8)
        DroneSecretZeroizer.zero(&sensitive)
        XCTAssertTrue(sensitive.allSatisfy { $0 == 0 })
    }

    func testSystemdServiceManagerLingerAndCanonicalUnits() throws {
        final class Recorder: @unchecked Sendable {
            var invocations: [(String, [String])] = []
        }
        let recorder = Recorder()
        let disabledManager = DroneSystemdServiceManager(uid: 1000, userName: "alice") { exe, args in
            recorder.invocations.append((exe, args))
            if exe.hasSuffix("loginctl") { return DroneServiceCommandResult(exitCode: 0, stdout: "no\n") }
            return DroneServiceCommandResult(exitCode: 0)
        }
        try disabledManager.bootstrap()
        XCTAssertEqual(recorder.invocations.count, 2)
        XCTAssertEqual(recorder.invocations[0].1, ["--user", "daemon-reload"])
        XCTAssertEqual(recorder.invocations[1].1, ["--user", "enable", "--now", "blau-drone.socket"])

        let lingerDisabled = disabledManager.checkLingerStatus()
        XCTAssertEqual(lingerDisabled, .disabled(user: "alice"))
        XCTAssertTrue(lingerDisabled.renderedLine.contains("loginctl enable-linger alice"))

        let enabledManager = DroneSystemdServiceManager(uid: 1000, userName: "alice") { _, _ in
            DroneServiceCommandResult(exitCode: 0, stdout: "yes\n")
        }
        XCTAssertEqual(enabledManager.checkLingerStatus(), .enabled)
        XCTAssertTrue(enabledManager.checkLingerStatus().isHealthy)
    }

    func testCgroupV2ScopePolicyAndRusageParsing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // harnesses.json max_agent_memory_bytes cap enforcement
        let harnessesJSON = Data(#"{"default_caps":{"max_agent_memory_bytes":2147483648}}"#.utf8)
        try harnessesJSON.write(to: dir.appendingPathComponent("harnesses.json"))
        let effective = try DroneLinuxCgroupScope.resolveMemoryLimitBytes(configDirectory: dir, environment: [:])
        XCTAssertEqual(effective, 2_147_483_648)

        let leaseScoped = try DroneLinuxCgroupScope.resolveMemoryLimitBytes(requestedBytes: 1_073_741_824, configDirectory: dir, environment: [:])
        XCTAssertEqual(leaseScoped, 1_073_741_824)
        XCTAssertThrowsError(try DroneLinuxCgroupScope.resolveMemoryLimitBytes(requestedBytes: 3_000_000_000, configDirectory: dir, environment: [:]))

        let args = DroneLinuxCgroupScope.systemdRunArguments(unitID: "abc123", memoryMaxBytes: 1_073_741_824, command: ["/usr/local/bin/droned", "--job-supervisor"])
        XCTAssertTrue(args.contains("--user"))
        XCTAssertTrue(args.contains("--scope"))
        XCTAssertTrue(args.contains("--property=MemoryMax=1073741824"))
        XCTAssertTrue(args.contains("--property=OOMPolicy=kill"))

        // Cgroup v2 path & resource usage parsing
        XCTAssertEqual(DroneLinuxCgroupScope.parseUnifiedCgroupPath("0::/user.slice/user-1000.slice/blau-drone-job-abc.scope\n"), "/user.slice/user-1000.slice/blau-drone-job-abc.scope")
        XCTAssertNil(DroneLinuxCgroupScope.parseUnifiedCgroupPath("0::/user.slice/../escape\n"))
        XCTAssertTrue(DroneLinuxCgroupScope.controllersContainMemory("cpu io memory pids"))
        XCTAssertFalse(DroneLinuxCgroupScope.controllersContainMemory("cpu pids"))
        XCTAssertEqual(DroneLinuxCgroupScope.parseMemoryPeak("12582912\n"), 12_582_912)
        let cpu = DroneLinuxCgroupScope.parseCPUStat("usage_usec 50000\nuser_usec 32000\nsystem_usec 18000\n")
        XCTAssertEqual(cpu.userMicros, 32_000)
        XCTAssertEqual(cpu.sysMicros, 18_000)
    }

    func testPlatformAwareHarnessDiscovery() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let claudeBin = dir.appendingPathComponent("claude")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: claudeBin)
        try DroneFileSystem.setMode(0o755, for: claudeBin)

        let discovered = DroneBootstrapManifest.discoverHarnesses(in: [dir.path])
        XCTAssertEqual(discovered["claude-code"], claudeBin.path)

        let linuxDirs = DroneBootstrapManifest.linuxFallbackSearchDirectories(home: URL(fileURLWithPath: "/home/tester"))
        XCTAssertTrue(linuxDirs.contains("/home/tester/.local/bin"))
        XCTAssertTrue(linuxDirs.contains("/usr/bin"))
        XCTAssertTrue(linuxDirs.contains("/home/linuxbrew/.linuxbrew/bin"))
    }

    func testPackagingAndManifestParity() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        // Verify packaging/systemd units match DroneSystemdServiceManager canonical units.
        let serviceDisk = try String(contentsOf: repoRoot.appendingPathComponent("packaging/systemd/blau-drone.service"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let socketDisk = try String(contentsOf: repoRoot.appendingPathComponent("packaging/systemd/blau-drone.socket"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(serviceDisk, DroneSystemdServiceManager.canonicalServiceUnit)
        XCTAssertEqual(socketDisk, DroneSystemdServiceManager.canonicalSocketUnit)

        // Verify packaging/install-drone.sh and workers/web/public/install-drone.sh stay identical.
        let pkgInstaller = try Data(contentsOf: repoRoot.appendingPathComponent("packaging/install-drone.sh"))
        let webInstaller = try Data(contentsOf: repoRoot.appendingPathComponent("workers/web/public/install-drone.sh"))
        XCTAssertEqual(pkgInstaller, webInstaller)

        // Verify every file in apple/Sources/DroneSupport is accounted for in Package.swift.
        let packageManifest = try String(contentsOf: repoRoot.appendingPathComponent("Package.swift"), encoding: .utf8)
        let supportFiles = try FileManager.default
            .contentsOfDirectory(atPath: repoRoot.appendingPathComponent("apple/Sources/DroneSupport").path)
            .filter { $0.hasSuffix(".swift") }
        for file in supportFiles {
            XCTAssertTrue(packageManifest.contains("\"\(file)\""), "DroneSupport file '\(file)' missing from Package.swift")
        }
    }

    #if os(Linux)
    func testLinuxHostTelemetry() async throws {
        let location = FileManager.default.temporaryDirectory
        let sampler = DroneHostTelemetrySampler(workspace: location, state: location)
        let first = await sampler.sample()
        XCTAssertGreaterThan(try XCTUnwrap(first.availableMemory), 0)
        XCTAssertGreaterThan(try XCTUnwrap(first.workspaceFree), 0)
        try await Task.sleep(for: .milliseconds(2100))
        let second = await sampler.sample()
        XCTAssertTrue((0 ... 1).contains(try XCTUnwrap(second.cpu)))
        XCTAssertTrue((0 ... 1).contains(try XCTUnwrap(second.memory)))
    }
    #endif
}
