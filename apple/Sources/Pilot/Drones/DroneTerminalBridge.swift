import Darwin
import Foundation

/// Bidirectional Unix-domain socket bridge used by non-terminal pipe consumers
/// (`DronePipe`, `CommandRoute`, `AgentChatDroneRun`, `DroneProjectSync`).
///
/// Upgraded from 100ms `poll()` accept polling to event-driven `DispatchSourceRead`
/// accept with a reusable read buffer (zero per-read 64 KiB heap allocations)
/// while preserving `0700` `mkdtemp`, `FD_CLOEXEC`, `SO_NOSIGPIPE`,
/// `getpeereid == getuid()`, single-connection admission, and immediate
/// `unlink`/`rmdir` cleanup.
final class DroneSocketBridge: @unchecked Sendable {
    enum Failure: Error { case unavailable }

    static let maximumPendingOutputBytes = 8 * 1_048_576
    private static let connectTimeout: DispatchTimeInterval = .seconds(30)

    /// Legacy shell command retained only for compatibility with existing
    /// standalone pipe tests; remote Ghostty panes use `DroneSurfaceTransport`
    /// and signed `PilotRemotePTYHelper` directly.
    let command: String
    /// The socket path, for a local program connecting over `AF_UNIX`.
    let path: String
    private let directory: String
    private let acceptQueue = DispatchQueue(label: "app.blau.pilot.drone-socket.accept")
    private let inputQueue = DispatchQueue(label: "app.blau.pilot.drone-terminal.input")
    private let outputQueue = DispatchQueue(label: "app.blau.pilot.drone-terminal.output")
    private let lock = NSLock()
    private let accepted = DispatchGroup()
    private var listenerFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var acceptTimer: DispatchSourceTimer?
    private var acceptedLeft = false
    private var cleanedDirectory = false
    private var connection: Int32 = -1
    private var closed = false
    private var pendingOutputBytes = 0
    /// Reusable read buffer owned exclusively on `inputQueue`.
    private var readBuffer: [UInt8] = []
    /// Accessed exclusively on `outputQueue` so optional output sanitization
    /// stays off `@MainActor` while non-terminal pipe bridges pass raw bytes.
    private var outputSanitizer: DroneTerminalOutputSanitizer?

    init(outputSanitizer: DroneTerminalOutputSanitizer? = nil) throws {
        self.outputSanitizer = outputSanitizer
        var template = Array((NSTemporaryDirectory() + "pilot-drone.XXXXXX").utf8CString)
        guard let created = mkdtemp(&template) else { throw Failure.unavailable }
        directory = String(cString: created)
        path = directory + "/s"
        command = "/bin/sh -c 'stty raw -echo; exec /usr/bin/nc -U \"$0\"' " + DroneShellCommand.quoted(path)

        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard listener >= 0, bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            if listener >= 0 { Darwin.close(listener) }
            rmdir(directory)
            throw Failure.unavailable
        }
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            bytes.withUnsafeBytes { target.copyMemory(from: $0) }
        }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(listener, F_GETFL)
        guard flags >= 0, fcntl(listener, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            Darwin.close(listener)
            rmdir(directory)
            throw Failure.unavailable
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 1) == 0 else {
            Darwin.close(listener)
            unlink(path)
            rmdir(directory)
            throw Failure.unavailable
        }
        listenerFD = listener
        accepted.enter()
        startAcceptSource(listener: listener)
    }

    /// Takes over a socket whose other end a local program already holds.
    init(
        connected descriptor: Int32,
        outputSanitizer: DroneTerminalOutputSanitizer? = nil
    ) {
        self.outputSanitizer = outputSanitizer
        command = ""
        path = ""
        directory = ""
        cleanedDirectory = true
        acceptedLeft = true
        connection = descriptor
        var on: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
    }

    deinit {
        acceptTimer?.cancel()
        acceptSource?.cancel()
        if !cleanedDirectory {
            if !path.isEmpty { unlink(path) }
            if !directory.isEmpty { rmdir(directory) }
        }
        if !acceptedLeft {
            accepted.leave()
        }
        if connection >= 0 {
            _ = Darwin.close(connection)
        }
    }

    var isClosed: Bool { lock.withLock { closed } }

    /// Whether the local program has ended, without reading what it sent.
    var isPeerGone: Bool {
        lock.withLock {
            guard !closed else { return true }
            var state = pollfd(fd: connection, events: Int16(POLLIN), revents: 0)
            return connection >= 0 && poll(&state, 1, 0) > 0 && state.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0
        }
    }

    /// Resets the optional streaming output sanitizer between session binds.
    func resetOutputSanitizer() {
        outputQueue.async { [self] in
            outputSanitizer?.reset()
        }
    }

    /// Queues output in call order. A consumer that stops reading closes the
    /// bridge instead of letting output accumulate without bound.
    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        let overflowed: Bool? = lock.withLock {
            guard !closed else { return nil }
            pendingOutputBytes += data.count
            return pendingOutputBytes > Self.maximumPendingOutputBytes
        }
        guard let overflowed else { return }
        guard !overflowed else { return close() }
        outputQueue.async { [self] in
            accepted.wait()
            let payload = outputSanitizer?.sanitize(data) ?? data
            let written = payload.isEmpty ? !isClosed : send(payload)
            lock.withLock { pendingOutputBytes -= data.count }
            if !written { close() }
        }
    }

    /// Writes all of `data`, waiting while the program is busy, and returns
    /// whether it was there to take it.
    func writeAll(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            outputQueue.async { [self] in
                accepted.wait()
                let payload = outputSanitizer?.sanitize(data) ?? data
                let written = payload.isEmpty ? !isClosed : send(payload)
                if !written { close() }
                continuation.resume(returning: written)
            }
        }
    }

    /// Closes once everything written so far has been sent.
    func finishWriting() async {
        _ = await writeAll(Data())
        close()
    }

    /// The next bytes from the peer, or nil once it is gone. Reuses a single
    /// buffer on `inputQueue` instead of allocating 64 KiB per read.
    func readInput(maximumBytes: Int = DroneLimits.maxInputBytes) async -> Data? {
        await withCheckedContinuation { continuation in
            inputQueue.async { [self] in
                accepted.wait()
                let descriptor = lock.withLock { closed ? -1 : connection }
                let targetCapacity = max(1, maximumBytes)
                if readBuffer.count < targetCapacity {
                    readBuffer = [UInt8](repeating: 0, count: targetCapacity)
                }
                var count = -1
                if descriptor >= 0 {
                    repeat {
                        count = readBuffer.withUnsafeMutableBytes { raw -> Int in
                            guard let base = raw.baseAddress else { return -1 }
                            return Darwin.read(descriptor, base, targetCapacity)
                        }
                    } while count < 0 && errno == EINTR
                }
                guard count > 0 else {
                    close()
                    return continuation.resume(returning: nil)
                }
                let data = readBuffer.withUnsafeBytes { raw -> Data in
                    guard let base = raw.baseAddress else { return Data() }
                    return Data(bytes: base, count: count)
                }
                continuation.resume(returning: data)
            }
        }
    }

    func close() {
        let descriptor: Int32? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            let fd = connection
            connection = -1
            return fd
        }
        acceptQueue.async { [weak self] in
            self?.finishAcceptLocked()
        }
        guard let descriptor, descriptor >= 0 else { return }
        // Wake both queues, then release the descriptor after their last use.
        shutdown(descriptor, SHUT_RDWR)
        let inputQueue = self.inputQueue
        outputQueue.async { [weak self] in
            inputQueue.async { [weak self] in
                self?.readBuffer.removeAll(keepingCapacity: false)
                Darwin.close(descriptor)
            }
        }
    }

    private func startAcceptSource(listener: Int32) {
        let socketPath = path
        let dir = directory
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.handleAcceptReadable()
        }
        source.setCancelHandler { [weak self] in
            Darwin.close(listener)
            self?.listenerFD = -1
            if !socketPath.isEmpty { unlink(socketPath) }
            if !dir.isEmpty { rmdir(dir) }
            self?.cleanedDirectory = true
        }

        let timer = DispatchSource.makeTimerSource(queue: acceptQueue)
        timer.schedule(deadline: .now() + Self.connectTimeout)
        timer.setEventHandler { [weak self] in
            self?.close()
        }

        acceptSource = source
        acceptTimer = timer
        source.resume()
        timer.resume()
    }

    private func handleAcceptReadable() {
        guard listenerFD >= 0, !isClosed else {
            finishAcceptLocked()
            return
        }
        while !isClosed {
            let descriptor = Darwin.accept(listenerFD, nil, nil)
            if descriptor < 0 {
                if errno == EINTR { continue }
                return
            }
            var user = uid_t.max
            var group = gid_t.max
            var on: Int32 = 1
            guard getpeereid(descriptor, &user, &group) == 0,
                  user == getuid(),
                  setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(descriptor)
                continue
            }
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            // Ensure accepted socket is blocking for synchronous `read`/`write` on `inputQueue`/`outputQueue`.
            let flags = fcntl(descriptor, F_GETFL)
            if flags >= 0, (flags & O_NONBLOCK) != 0 {
                _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK)
            }
            let adopted = lock.withLock {
                guard !closed else { return false }
                connection = descriptor
                return true
            }
            if !adopted {
                Darwin.close(descriptor)
            }
            finishAcceptLocked()
            return
        }
    }

    private func finishAcceptLocked() {
        acceptTimer?.cancel()
        acceptTimer = nil
        acceptSource?.cancel()
        acceptSource = nil
        cleanupDirectoryLocked()
        if !acceptedLeft {
            acceptedLeft = true
            accepted.leave()
        }
    }

    private func cleanupDirectoryLocked() {
        guard !cleanedDirectory else { return }
        cleanedDirectory = true
        if !path.isEmpty { unlink(path) }
        if !directory.isEmpty { rmdir(directory) }
    }

    private func send(_ data: Data) -> Bool {
        let descriptor = lock.withLock { closed ? -1 : connection }
        guard descriptor >= 0 else { return false }
        return data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(descriptor, raw.baseAddress! + offset, raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}

/// Source-compatibility alias for non-terminal pipe consumers and tests.
typealias DroneTerminalBridge = DroneSocketBridge
