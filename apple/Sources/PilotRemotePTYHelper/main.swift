import Darwin
import Dispatch

/// Native Ghostty remote-PTY helper bundled inside `Pilot.app/Contents/Helpers/`.
///
/// Replaces the legacy `/bin/sh` + `stty raw -echo` + `/usr/bin/nc -U` shell chain:
/// - Places the controlling Ghostty PTY in raw mode in-process (`cfmakeraw`).
/// - Connects to Pilot's private `0700` `AF_UNIX` socket and verifies same-UID
///   ownership via `getpeereid == getuid()`.
/// - Pumps bytes bidirectionally via non-blocking `DispatchSourceRead` /
///   `DispatchSourceWrite` using two reusable 64 KiB buffers (zero polling,
///   zero per-keystroke heap allocations, kernel-coupled backpressure).
private final class RemotePTYRelay: @unchecked Sendable {
    private static let bufferCapacity = 65_536

    private let socketFD: Int32
    private let queue = DispatchQueue(label: "app.blau.pilot.remote-pty-helper")

    private let stdinReadSource: DispatchSourceRead
    private let socketWriteSource: DispatchSourceWrite
    private let socketReadSource: DispatchSourceRead
    private let stdoutWriteSource: DispatchSourceWrite
    private let hupSource: DispatchSourceSignal
    private let termSource: DispatchSourceSignal

    private var stdinToSocketBuffer: [UInt8]
    private var stdinToSocketOffset = 0
    private var stdinToSocketLength = 0

    private var socketToStdoutBuffer: [UInt8]
    private var socketToStdoutOffset = 0
    private var socketToStdoutLength = 0

    private var stdinReadSuspended = true
    private var socketWriteSuspended = true
    private var socketReadSuspended = true
    private var stdoutWriteSuspended = true

    private var stdinEOF = false
    private var socketEOF = false
    private var finished = false

    init(socketFD: Int32) {
        self.socketFD = socketFD
        self.stdinToSocketBuffer = [UInt8](repeating: 0, count: Self.bufferCapacity)
        self.socketToStdoutBuffer = [UInt8](repeating: 0, count: Self.bufferCapacity)

        self.stdinReadSource = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: queue)
        self.socketWriteSource = DispatchSource.makeWriteSource(fileDescriptor: socketFD, queue: queue)
        self.socketReadSource = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: queue)
        self.stdoutWriteSource = DispatchSource.makeWriteSource(fileDescriptor: STDOUT_FILENO, queue: queue)
        self.hupSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: queue)
        self.termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
    }

    func start() {
        stdinReadSource.setEventHandler { [weak self] in self?.handleStdinReadable() }
        socketWriteSource.setEventHandler { [weak self] in self?.handleSocketWritable() }
        socketReadSource.setEventHandler { [weak self] in self?.handleSocketReadable() }
        stdoutWriteSource.setEventHandler { [weak self] in self?.handleStdoutWritable() }
        hupSource.setEventHandler { [weak self] in self?.shutdownAndExit(code: 0) }
        termSource.setEventHandler { [weak self] in self?.shutdownAndExit(code: 0) }

        hupSource.resume()
        termSource.resume()
        resumeStdinRead()
        resumeSocketRead()
    }

    // MARK: - STDIN (Ghostty PTY) -> Unix Socket

    private func handleStdinReadable() {
        guard !finished, !stdinEOF, stdinToSocketLength == 0 else { return }
        while true {
            let count = stdinToSocketBuffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(STDIN_FILENO, base, Self.bufferCapacity)
            }
            if count > 0 {
                stdinToSocketOffset = 0
                stdinToSocketLength = count
                if !drainStdinBufferToSocket() {
                    return
                }
            } else if count == 0 {
                stdinEOF = true
                suspendStdinRead()
                if stdinToSocketLength == 0 {
                    shutdownAndExit(code: 0)
                }
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                shutdownAndExit(code: 0)
                return
            }
        }
    }

    private func handleSocketWritable() {
        guard !finished else { return }
        _ = drainStdinBufferToSocket()
    }

    /// Returns `true` when the buffer is completely drained and reading can continue.
    private func drainStdinBufferToSocket() -> Bool {
        while stdinToSocketOffset < stdinToSocketLength {
            let remaining = stdinToSocketLength - stdinToSocketOffset
            let written = stdinToSocketBuffer.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(socketFD, base.advanced(by: stdinToSocketOffset), remaining)
            }
            if written > 0 {
                stdinToSocketOffset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                suspendStdinRead()
                resumeSocketWrite()
                return false
            } else {
                shutdownAndExit(code: 0)
                return false
            }
        }
        stdinToSocketOffset = 0
        stdinToSocketLength = 0
        suspendSocketWrite()
        if stdinEOF {
            shutdownAndExit(code: 0)
            return false
        }
        resumeStdinRead()
        return true
    }

    // MARK: - Unix Socket -> STDOUT (Ghostty PTY)

    private func handleSocketReadable() {
        guard !finished, !socketEOF, socketToStdoutLength == 0 else { return }
        while true {
            let count = socketToStdoutBuffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(socketFD, base, Self.bufferCapacity)
            }
            if count > 0 {
                socketToStdoutOffset = 0
                socketToStdoutLength = count
                if !drainSocketBufferToStdout() {
                    return
                }
            } else if count == 0 {
                socketEOF = true
                suspendSocketRead()
                if socketToStdoutLength == 0 {
                    shutdownAndExit(code: 0)
                }
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                shutdownAndExit(code: 0)
                return
            }
        }
    }

    private func handleStdoutWritable() {
        guard !finished else { return }
        _ = drainSocketBufferToStdout()
    }

    /// Returns `true` when the buffer is completely drained and socket reads can continue.
    private func drainSocketBufferToStdout() -> Bool {
        while socketToStdoutOffset < socketToStdoutLength {
            let remaining = socketToStdoutLength - socketToStdoutOffset
            let written = socketToStdoutBuffer.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(STDOUT_FILENO, base.advanced(by: socketToStdoutOffset), remaining)
            }
            if written > 0 {
                socketToStdoutOffset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                suspendSocketRead()
                resumeStdoutWrite()
                return false
            } else {
                shutdownAndExit(code: 0)
                return false
            }
        }
        socketToStdoutOffset = 0
        socketToStdoutLength = 0
        suspendStdoutWrite()
        if socketEOF {
            shutdownAndExit(code: 0)
            return false
        }
        resumeSocketRead()
        return true
    }

    // MARK: - Source Lifecycle

    private func resumeStdinRead() {
        guard stdinReadSuspended, !stdinEOF, !finished else { return }
        stdinReadSuspended = false
        stdinReadSource.resume()
    }

    private func suspendStdinRead() {
        guard !stdinReadSuspended else { return }
        stdinReadSuspended = true
        stdinReadSource.suspend()
    }

    private func resumeSocketWrite() {
        guard socketWriteSuspended, !finished else { return }
        socketWriteSuspended = false
        socketWriteSource.resume()
    }

    private func suspendSocketWrite() {
        guard !socketWriteSuspended else { return }
        socketWriteSuspended = true
        socketWriteSource.suspend()
    }

    private func resumeSocketRead() {
        guard socketReadSuspended, !socketEOF, !finished else { return }
        socketReadSuspended = false
        socketReadSource.resume()
    }

    private func suspendSocketRead() {
        guard !socketReadSuspended else { return }
        socketReadSuspended = true
        socketReadSource.suspend()
    }

    private func resumeStdoutWrite() {
        guard stdoutWriteSuspended, !finished else { return }
        stdoutWriteSuspended = false
        stdoutWriteSource.resume()
    }

    private func suspendStdoutWrite() {
        guard !stdoutWriteSuspended else { return }
        stdoutWriteSuspended = true
        stdoutWriteSource.suspend()
    }

    private func shutdownAndExit(code: Int32) {
        guard !finished else { return }
        finished = true
        _ = Darwin.shutdown(socketFD, SHUT_RDWR)
        _ = Darwin.close(socketFD)
        Darwin.exit(code)
    }
}

private func resolveSocketPath() -> String? {
    if let envPtr = getenv("PILOT_REMOTE_PTY_SOCKET") {
        let value = String(cString: envPtr)
        if !value.isEmpty { return value }
    }
    if CommandLine.arguments.count >= 2 {
        let arg = CommandLine.arguments[1]
        if !arg.isEmpty { return arg }
    }
    return nil
}

private func configureRawTerminalIfTTY() {
    var term = termios()
    if tcgetattr(STDIN_FILENO, &term) == 0 {
        cfmakeraw(&term)
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &term)
    }
}

private func setNonBlocking(_ descriptor: Int32) -> Bool {
    let flags = fcntl(descriptor, F_GETFL)
    guard flags >= 0 else { return false }
    return fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0
}

private func connectPrivateUnixSocket(path: String) -> Int32? {
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(path.utf8CString)
    guard pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { target in
        pathBytes.withUnsafeBytes { target.copyMemory(from: $0) }
    }

    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    var connectResult: Int32 = -1
    repeat {
        connectResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    } while connectResult < 0 && errno == EINTR

    guard connectResult == 0 else {
        _ = Darwin.close(fd)
        return nil
    }

    var peerUID = uid_t.max
    var peerGID = gid_t.max
    guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == getuid() else {
        _ = Darwin.close(fd)
        return nil
    }
    return fd
}

Darwin.signal(SIGPIPE, SIG_IGN)
Darwin.signal(SIGHUP, SIG_IGN)
Darwin.signal(SIGTERM, SIG_IGN)

guard let socketPath = resolveSocketPath() else {
    Darwin.exit(64)
}

configureRawTerminalIfTTY()

guard let socketFD = connectPrivateUnixSocket(path: socketPath) else {
    Darwin.exit(69)
}

guard setNonBlocking(STDIN_FILENO),
      setNonBlocking(STDOUT_FILENO),
      setNonBlocking(socketFD) else {
    _ = Darwin.close(socketFD)
    Darwin.exit(71)
}

private let relay = RemotePTYRelay(socketFD: socketFD)
relay.start()
dispatchMain()
