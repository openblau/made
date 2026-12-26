#if os(Linux)
import DronePOSIX
import Foundation
import Glibc
import XCTest

final class ProcessIdentityTests: XCTestCase {
    func testSupervisedJobReportsExitAndEnforcesItsOwnDeadline() {
        func run(_ arguments: [String], timeout: Int32) -> drone_job_usage {
            let strings = arguments.map { strdup($0) } + [nil]
            defer { strings.forEach { free($0) } }
            var usage = drone_job_usage()
            XCTAssertEqual(strings.withUnsafeBufferPointer { drone_run_job($0.baseAddress, timeout, &usage) }, 0)
            return usage
        }
        let completed = run(["/bin/sh", "-c", "exit 7"], timeout: 3000)
        XCTAssertEqual(completed.exit_code, 7)
        XCTAssertGreaterThan(completed.peak_bytes, 0)
        XCTAssertEqual(run(["/bin/sleep", "20"], timeout: 100).exit_code, 124)
        XCTAssertEqual(run(["/bin/true"], timeout: 3000).exit_code, 0)
    }

    func testBirthIdentityPinsTheChildUntilExit() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["10"]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        var birth = drone_process_identity()
        XCTAssertEqual(drone_read_process_identity(child.processIdentifier, &birth), 0)
        XCTAssertEqual(birth.uid, getuid())
        XCTAssertEqual(birth.parent, getpid())
        let fd = drone_open_process(&birth)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { _ = close(fd) }
        var wrong = birth
        wrong.start_ticks += 1
        XCTAssertEqual(drone_open_process(&wrong), -1)
        XCTAssertEqual(drone_process_exited(fd, 0), 0)
        XCTAssertEqual(drone_signal_process(fd, SIGTERM), 0)
        XCTAssertEqual(drone_process_exited(fd, 3000), 1)
    }

    func testSocketPeerAndBrokenPipe() throws {
        var pair = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &pair), 0)
        guard pair[0] >= 0 else { return }
        defer { _ = close(pair[0]) }
        XCTAssertEqual(drone_verify_socket_peer(pair[0]), 0)
        _ = close(pair[1])
        var byte: UInt8 = 1
        XCTAssertEqual(drone_socket_send(pair[0], &byte, 1), -1)
        XCTAssertEqual(errno, EPIPE)
    }
}
#endif
