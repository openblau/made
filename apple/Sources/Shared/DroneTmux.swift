#if os(macOS)
import Darwin
import Foundation

struct DroneTmux: Sendable {
    struct Result: Sendable {
        let status: Int32
        let standardOutput: Data
        let standardError: Data
    }

    let executable: String
    let socketName: String

    static func locate() -> String? {
        [
            "/opt/homebrew/bin/tmux",
            "/usr/local/bin/tmux",
            "/usr/bin/tmux",
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func attachArguments(sessionName: String) -> [String] {
        baseArguments + ["attach-session", "-t", sessionName]
    }

    func create(
        sessionName: String,
        directory: String,
        columns: UInt16,
        rows: UInt16,
        environment: [String: String]
    ) throws {
        // Chain session creation and hardened modern terminal options into a
        // single tmux command invocation (1 subprocess instead of 8).
        _ = try requireSuccess(
            Self.createSubcommandArguments(
                sessionName: sessionName,
                directory: directory,
                columns: columns,
                rows: rows
            ),
            environment: environment
        )
    }

    static func createSubcommandArguments(
        sessionName: String,
        directory: String,
        columns: UInt16,
        rows: UInt16
    ) -> [String] {
        [
            "new-session", "-d", "-s", sessionName, "-c", directory,
            "-x", String(columns), "-y", String(rows),
            ";", "set-option", "-s", "escape-time", "0",
            ";", "set-option", "-s", "focus-events", "on",
            ";", "set-option", "-s", "extended-keys", "on",
            ";", "set-option", "-as", "terminal-features", "*:hyperlinks",
            ";", "set-option", "-t", sessionName, "allow-passthrough", "on",
            ";", "set-option", "-t", sessionName, "status", "off",
            ";", "set-option", "-t", sessionName, "mouse", "on",
        ]
    }

    func hasSession(_ sessionName: String, environment: [String: String]) -> Bool {
        guard let result = try? run(
            ["has-session", "-t", sessionName],
            environment: environment,
            outputLimit: 1_024
        ) else { return false }
        return result.status == 0
    }

    func killSession(_ sessionName: String, environment: [String: String]) throws {
        _ = try requireSuccess(["kill-session", "-t", sessionName], environment: environment)
    }

    func resize(
        sessionName: String,
        columns: UInt16,
        rows: UInt16,
        environment: [String: String]
    ) throws {
        _ = try requireSuccess([
            "resize-window", "-t", sessionName, "-x", String(columns), "-y", String(rows),
        ], environment: environment)
    }

    func sendLiteral(
        _ text: String,
        sessionName: String,
        environment: [String: String]
    ) throws {
        _ = try requireSuccess([
            "send-keys", "-l", "-t", sessionName, "--", text,
        ], environment: environment)
    }

    func sendEnter(sessionName: String, environment: [String: String]) throws {
        _ = try requireSuccess([
            "send-keys", "-t", sessionName, "Enter",
        ], environment: environment)
    }

    func sendLiteralAndEnter(
        _ text: String,
        sessionName: String,
        environment: [String: String]
    ) throws {
        _ = try requireSuccess([
            "send-keys", "-l", "-t", sessionName, "--", text,
            ";", "send-keys", "-t", sessionName, "Enter",
        ], environment: environment)
    }

    func activity(
        sessionName: String,
        environment: [String: String]
    ) throws -> (command: String, shellPID: Int32) {
        let result = try requireSuccess([
            "display-message", "-p", "-t", sessionName,
            "#{pane_current_command}\t#{pane_pid}",
        ], environment: environment)
        let fields = String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 2,
              let shellPID = Int32(fields[1]), shellPID > 0,
              !fields[0].isEmpty, fields[0].utf8.count <= 256
        else { throw DroneTerminalError.processFailed }
        return (String(fields[0]), shellPID)
    }

    func workingDirectory(sessionName: String, environment: [String: String]) throws -> String {
        let result = try requireSuccess([
            "display-message", "-p", "-t", sessionName, "#{pane_current_path}",
        ], environment: environment)
        let path = String(decoding: result.standardOutput, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, path.utf8.count <= 4 * 1_024, !path.utf8.contains(0) else {
            throw DroneTerminalError.processFailed
        }
        return path
    }

    func captureVisibleOutput(
        sessionName: String,
        environment: [String: String]
    ) throws -> Data {
        try capturePane(
            sessionName: sessionName,
            preserveEscapeSequences: true,
            joinWrappedLines: true,
            startLine: nil,
            environment: environment
        )
    }

    func capturePane(
        sessionName: String,
        preserveEscapeSequences: Bool,
        joinWrappedLines: Bool,
        startLine: Int?,
        environment: [String: String]
    ) throws -> Data {
        var args = ["capture-pane", "-p"]
        if preserveEscapeSequences { args.append("-e") }
        if joinWrappedLines { args.append("-J") }
        if let startLine, startLine > 0 {
            args.append(contentsOf: ["-S", "-\(startLine)"])
        }
        args.append(contentsOf: ["-t", sessionName])
        let result = try requireSuccess(
            args,
            environment: environment,
            outputLimit: 1_048_576
        )
        return result.standardOutput
    }

    /// Sends an allowlisted tmux key name (`Enter`, `Tab`, `C-c`, etc.) without
    /// ever permitting tmux command separator injection.
    func sendSafeNamedKey(
        _ tmuxKeyName: String,
        sessionName: String,
        environment: [String: String]
    ) throws {
        guard !tmuxKeyName.isEmpty,
              tmuxKeyName.utf8.count <= 16,
              tmuxKeyName.allSatisfy({
                  $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "\\" || $0 == "]" || $0 == "^")
              })
        else { throw DroneTerminalError.malformedInput }
        _ = try requireSuccess([
            "send-keys", "-t", sessionName, "--", tmuxKeyName,
        ], environment: environment)
    }

    var baseArguments: [String] { ["-f", "/dev/null", "-L", socketName] }

    private func requireSuccess(
        _ arguments: [String],
        environment: [String: String],
        outputLimit: Int = 8 * 1_024
    ) throws -> Result {
        let result = try run(arguments, environment: environment, outputLimit: outputLimit)
        guard result.status == 0 else { throw DroneTerminalError.processFailed }
        return result
    }

    /// Executes `tmux` with non-blocking POSIX pipes and `kqueue` (`EVFILT_READ`
    /// + `EVFILT_PROC`/`NOTE_EXIT`): zero disk temp files and zero sleep polling.
    private func run(
        _ arguments: [String],
        environment: [String: String],
        outputLimit: Int
    ) throws -> Result {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&outPipe) == 0 else { throw DroneTerminalError.processFailed }
        guard Darwin.pipe(&errPipe) == 0 else {
            _ = Darwin.close(outPipe[0])
            _ = Darwin.close(outPipe[1])
            throw DroneTerminalError.processFailed
        }
        var outRead = outPipe[0]
        var outWrite = outPipe[1]
        var errRead = errPipe[0]
        var errWrite = errPipe[1]
        defer {
            if outRead >= 0 { _ = Darwin.close(outRead) }
            if outWrite >= 0 { _ = Darwin.close(outWrite) }
            if errRead >= 0 { _ = Darwin.close(errRead) }
            if errWrite >= 0 { _ = Darwin.close(errWrite) }
        }
        for fd in [outRead, errRead] {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                throw DroneTerminalError.processFailed
            }
        }
        for fd in [outRead, outWrite, errRead, errWrite] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        let pid = try spawnTmux(
            arguments: baseArguments + arguments,
            environment: environment,
            stdoutFD: outWrite,
            stderrFD: errWrite
        )
        _ = Darwin.close(outWrite)
        outWrite = -1
        _ = Darwin.close(errWrite)
        errWrite = -1

        var reaped = false
        var rawStatus: Int32 = 0
        defer {
            if !reaped {
                _ = Darwin.kill(pid, SIGKILL)
                while Darwin.waitpid(pid, &rawStatus, 0) < 0, errno == EINTR {}
            }
        }

        let kq = Darwin.kqueue()
        guard kq >= 0 else { throw DroneTerminalError.processFailed }
        defer { _ = Darwin.close(kq) }
        _ = fcntl(kq, F_SETFD, FD_CLOEXEC)

        var registrations: [Darwin.kevent] = [
            .init(
                ident: UInt(outRead),
                filter: Int16(EVFILT_READ),
                flags: UInt16(EV_ADD),
                fflags: 0,
                data: 0,
                udata: nil
            ),
            .init(
                ident: UInt(errRead),
                filter: Int16(EVFILT_READ),
                flags: UInt16(EV_ADD),
                fflags: 0,
                data: 0,
                udata: nil
            ),
            .init(
                ident: UInt(pid),
                filter: Int16(EVFILT_PROC),
                flags: UInt16(EV_ADD | EV_ONESHOT),
                fflags: UInt32(NOTE_EXIT),
                data: 0,
                udata: nil
            ),
        ]
        _ = kevent(kq, &registrations, Int32(registrations.count), nil, 0, nil)

        let stderrLimit = 8 * 1_024
        var stdoutData = Data()
        var stderrData = Data()
        var stdoutEOF = false
        var stderrEOF = false
        var scratch = [UInt8](repeating: 0, count: 8 * 1_024)
        var events: [Darwin.kevent] = Array(repeating: .init(), count: 4)
        let deadline = ContinuousClock.now + .seconds(3)

        func drainPipe(_ fd: Int32, into data: inout Data, limit: Int, enforceLimit: Bool) throws -> Bool {
            while true {
                let bytesRead = Darwin.read(fd, &scratch, scratch.count)
                if bytesRead > 0 {
                    if data.count < limit + (enforceLimit ? 1 : 0) {
                        let remaining = limit + (enforceLimit ? 1 : 0) - data.count
                        let toAppend = min(bytesRead, remaining)
                        scratch.withUnsafeBytes { raw in
                            if let base = raw.baseAddress {
                                data.append(base.assumingMemoryBound(to: UInt8.self), count: toAppend)
                            }
                        }
                    }
                    if enforceLimit && data.count > limit {
                        throw DroneTerminalError.resourceLimit
                    }
                } else if bytesRead == 0 {
                    return true
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    return false
                } else {
                    return true
                }
            }
        }

        while true {
            if !stdoutEOF {
                stdoutEOF = try drainPipe(outRead, into: &stdoutData, limit: outputLimit, enforceLimit: true)
                if stdoutEOF {
                    _ = Darwin.close(outRead)
                    outRead = -1
                }
            }
            if !stderrEOF {
                stderrEOF = try drainPipe(errRead, into: &stderrData, limit: stderrLimit, enforceLimit: false)
                if stderrEOF {
                    _ = Darwin.close(errRead)
                    errRead = -1
                }
            }
            if !reaped {
                let waited = Darwin.waitpid(pid, &rawStatus, WNOHANG)
                if waited == pid {
                    reaped = true
                }
            }
            if reaped {
                // Drain any remaining buffered pipe bytes after child exit without blocking.
                if !stdoutEOF {
                    _ = try drainPipe(outRead, into: &stdoutData, limit: outputLimit, enforceLimit: true)
                }
                if !stderrEOF {
                    _ = try drainPipe(errRead, into: &stderrData, limit: stderrLimit, enforceLimit: false)
                }
                break
            }
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else {
                _ = Darwin.kill(pid, SIGTERM)
                throw DroneTerminalError.processFailed
            }
            let components = remaining.components
            var timeout = timespec(
                tv_sec: Int(components.seconds),
                tv_nsec: Int(components.attoseconds / 1_000_000_000)
            )
            _ = kevent(kq, nil, 0, &events, Int32(events.count), &timeout)
        }

        let exitSignal = rawStatus & 0x7F
        let exitStatus: Int32 = exitSignal == 0 ? ((rawStatus >> 8) & 0xFF) : -exitSignal
        return Result(
            status: exitStatus,
            standardOutput: stdoutData,
            standardError: stderrData
        )
    }

    private func spawnTmux(
        arguments: [String],
        environment: [String: String],
        stdoutFD: Int32,
        stderrFD: Int32
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw DroneTerminalError.processFailed }
        defer { posix_spawnattr_destroy(&attributes) }
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)
        guard posix_spawnattr_setsigmask(&attributes, &unblocked) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setflags(
                  &attributes,
                  Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
              ) == 0
        else { throw DroneTerminalError.processFailed }
        DroneProcessSpawnSecurity.applyTCCDisclaim(to: &attributes)

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw DroneTerminalError.processFailed
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        let nullFD = Darwin.open("/dev/null", O_RDWR | O_CLOEXEC)
        guard nullFD >= 0 else { throw DroneTerminalError.processFailed }
        defer { _ = Darwin.close(nullFD) }
        guard posix_spawn_file_actions_adddup2(&fileActions, nullFD, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, stdoutFD, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, stderrFD, STDERR_FILENO) == 0
        else { throw DroneTerminalError.processFailed }

        let argvStrings = [executable] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let argvC = argvStrings.map { strdup($0) }
        let envC = envStrings.map { strdup($0) }
        defer {
            for ptr in argvC { free(ptr) }
            for case let ptr? in envC {
                let len = strlen(ptr)
                if len > 0 { _ = memset_s(ptr, len, 0, len) }
                free(ptr)
            }
        }
        var argv = argvC + [nil]
        var envp = envC + [nil]
        var pid: pid_t = 0
        let spawnResult = executable.withCString { execPtr in
            posix_spawn(&pid, execPtr, &fileActions, &attributes, &argv, &envp)
        }
        guard spawnResult == 0 else { throw DroneTerminalError.processFailed }
        return pid
    }
}
#endif
