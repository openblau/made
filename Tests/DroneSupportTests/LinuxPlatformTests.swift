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

    #if os(Linux)
    func testXDGHostPartitionAndPrivateRuntime() {
        let home = URL(fileURLWithPath: "/home/tester")
        let env = ["XDG_RUNTIME_DIR": "/run/user/1001", "XDG_STATE_HOME": "/data/shared", "XDG_CONFIG_HOME": "relative"]
        let id = String(repeating: "ab", count: 16)
        let paths = DronePlatformPaths(home: home, environment: env, override: nil, machineID: id)
        XCTAssertTrue(paths.hasHostPartition)
        XCTAssertEqual(paths.state.path, "/data/shared/blau-drone/" + id)
        XCTAssertEqual(paths.configuration.path, "/home/tester/.config/blau-drone/" + id)
        XCTAssertEqual(paths.runtime.path, "/run/user/1001/blau-drone")
        XCTAssertFalse(DronePlatformPaths(home: home, environment: env, override: nil, machineID: "../escape").hasHostPartition)
    }

    func testLinuxHostTelemetry() async throws {
        let location = FileManager.default.temporaryDirectory
        let sampler = DroneHostTelemetrySampler(workspace: location, state: location)
        let first = await sampler.sample()
        XCTAssertGreaterThan(try XCTUnwrap(first.availableMemory), 0)
        XCTAssertGreaterThan(try XCTUnwrap(first.workspaceFree), 0)
        try await Task.sleep(for: .milliseconds(2100))
        let second = await sampler.sample()
        XCTAssertTrue((0...1).contains(try XCTUnwrap(second.cpu)))
        XCTAssertTrue((0...1).contains(try XCTUnwrap(second.memory)))
    }
    #endif
}
