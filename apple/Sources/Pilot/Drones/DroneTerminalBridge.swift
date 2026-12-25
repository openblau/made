import Darwin
import Foundation

/// Connects a Ghostty surface to a Drone terminal. Ghostty can only render a
/// local child process, so its child is `nc` on a private Unix socket and this
/// type owns the other end. Bytes pass through unchanged in both directions.
///
/// The socket sits in a new 0700 directory, admits one connection from this
/// user, and is unlinked as soon as that connection arrives.
final class DroneTerminalBridge: @unchecked Sendable {
    enum Failure: Error { case unavailable }

    static let maximumPendingOutputBytes = 8 * 1_048_576
    private static let connectTimeout: Duration = .seconds(30)

    /// What Ghostty runs in place of a shell. `raw` hands every key to the
    /// Drone's own terminal instead of the local line discipline.
    let command: String
    /// The socket, for a program other than a Ghostty surface.
    let path: String
    private let directory: String
    private let inputQueue = DispatchQueue(label: "app.blau.pilot.drone-terminal.input")
    private let outputQueue = DispatchQueue(label: "app.blau.pilot.drone-terminal.output")
    private let lock = NSLock()
    private let accepted = DispatchGroup()
    private var connection: Int32 = -1
    private var closed = false
    private var pendingOutputBytes = 0
    /// Accessed exclusively on `outputQueue` so terminal output sanitization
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
        accepted.enter()
        inputQueue.async { [self] in
            acceptConnection(from: listener)
            Darwin.close(listener)
            unlink(path)
            rmdir(directory)
            accepted.leave()
        }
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
        connection = descriptor
        var on: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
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

    /// Queues output in call order. A surface that stops reading closes the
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

    /// The next keystrokes from the surface, or nil once it is gone. Reading
    /// only on demand leaves a large paste in the socket until it can be sent.
    func readInput(maximumBytes: Int = DroneLimits.maxInputBytes) async -> Data? {
        await withCheckedContinuation { continuation in
            inputQueue.async { [self] in
                let descriptor = lock.withLock { closed ? -1 : connection }
                var buffer = [UInt8](repeating: 0, count: maximumBytes)
                var count = -1
                if descriptor >= 0 {
                    repeat { count = Darwin.read(descriptor, &buffer, buffer.count) } while count < 0 && errno == EINTR
                }
                guard count > 0 else {
                    close()
                    return continuation.resume(returning: nil)
                }
                continuation.resume(returning: Data(buffer[0..<count]))
            }
        }
    }

    func close() {
        let descriptor: Int32? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            return connection
        }
        guard let descriptor, descriptor >= 0 else { return }
        // Wake both queues, then release the descriptor after their last use.
        shutdown(descriptor, SHUT_RDWR)
        outputQueue.async { [self] in inputQueue.async { Darwin.close(descriptor) } }
    }

    private func acceptConnection(from listener: Int32) {
        let deadline = ContinuousClock.now + Self.connectTimeout
        while !isClosed, ContinuousClock.now < deadline {
            var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&waiting, 1, 100) > 0 else { continue }
            let descriptor = accept(listener, nil, nil)
            guard descriptor >= 0 else { continue }
            var user = uid_t.max
            var group = gid_t.max
            var on: Int32 = 1
            guard getpeereid(descriptor, &user, &group) == 0, user == getuid(),
                  setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(descriptor)
                continue
            }
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            let adopted = lock.withLock {
                guard !closed else { return false }
                connection = descriptor
                return true
            }
            if !adopted { Darwin.close(descriptor) }
            return
        }
        close()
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
