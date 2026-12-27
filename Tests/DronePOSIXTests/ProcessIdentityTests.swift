import DronePOSIX
import DroneSupport
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif
import XCTest

final class ProcessIdentityTests: XCTestCase {
    func testPageSizeAndExplicitBzero() {
        let page = drone_page_size()
        XCTAssertGreaterThanOrEqual(page, 4096)
        XCTAssertEqual(page & (page - 1), 0)

        var secret = Array("env-secret-value".utf8)
        secret.withUnsafeMutableBytes { raw in
            drone_explicit_bzero(raw.baseAddress, raw.count)
        }
        XCTAssertTrue(secret.allSatisfy { $0 == 0 })
    }

    func testPortablePTYAndPipeProcess() throws {
        let env = DroneEnvironmentPolicy.sanitizedBaseEnvironment(requested: [:], includeTerm: true)
        let pty = try DronePortablePTY(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'pty-hello\\n'; exit 0"],
            workingDirectory: FileManager.default.temporaryDirectory.path,
            environment: env,
            columns: 80,
            rows: 24
        )
        defer { pty.closeAndReap() }
        var collected = Data()
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let chunk = pty.readChunk(timeoutMilliseconds: 200), !chunk.isEmpty {
                collected.append(chunk)
                if String(decoding: collected, as: UTF8.self).contains("pty-hello") { break }
            }
        }
        XCTAssertTrue(String(decoding: collected, as: UTF8.self).contains("pty-hello"))

        let pipe = try DronePortablePipeProcess(
            command: "cat",
            workingDirectory: FileManager.default.temporaryDirectory,
            environment: env
        )
        defer { pipe.closeAndReap() }
        try pipe.writeInput(Data("pipe-bytes\n".utf8))
        pipe.closeInput()
        var pipeCollected = Data()
        let pipeDeadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < pipeDeadline {
            let chunk = pipe.readOutput(timeoutMilliseconds: 200)
            pipeCollected.append(chunk.data)
            if chunk.eof || String(decoding: pipeCollected, as: UTF8.self).contains("pipe-bytes") { break }
        }
        XCTAssertEqual(String(decoding: pipeCollected, as: UTF8.self), "pipe-bytes\n")
    }

    #if os(Linux)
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
        XCTAssertNotEqual(birth.state, CChar(UInt8(ascii: "Z")))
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

    func testOrphanGroupReaperVerifiesBirthStartTicks() throws {
        // Spawn a child in its own process group, confirm mismatched start_ticks
        // does not kill it, then confirm matching identity kills the group cleanly.
        let env = DroneEnvironmentPolicy.sanitizedBaseEnvironment(requested: [:])
        let pty = try DronePortablePTY(
            executable: "/bin/sleep",
            arguments: ["30"],
            workingDirectory: FileManager.default.temporaryDirectory.path,
            environment: env
        )
        defer { pty.closeAndReap() }
        let entry = try XCTUnwrap(DronePortableProcessTable.entry(pty.childPID))
        XCTAssertEqual(entry.group, pty.childPID)
        let members = try XCTUnwrap(DronePortableProcessTable.liveMembers(ofGroup: entry.group))
        XCTAssertTrue(members.contains(pty.childPID))

        // Mismatched startTicks -> treated as already gone (PID reused), MUST NOT kill live process!
        let wrong = DronePortableProcessTable.Entry(
            pid: entry.pid,
            parent: entry.parent,
            group: entry.group,
            session: entry.session,
            uid: entry.uid,
            state: entry.state,
            startTicks: entry.startTicks + 999
        )
        XCTAssertTrue(DronePortableProcessTable.killOrphanedGroup(wrong, timeoutMilliseconds: 500))
        XCTAssertEqual(kill(pty.childPID, 0), 0)

        // Exact birth identity -> kills the group cleanly!
        XCTAssertTrue(DronePortableProcessTable.killOrphanedGroup(entry, timeoutMilliseconds: 2000))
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
    #endif
}
