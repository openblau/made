import Darwin
import Foundation

/// A private local byte stream used by Pilot terminal surfaces, command routing and project transfers.
///
/// The socket sits in a new 0700 directory, admits one connection from this
/// user, and is unlinked as soon as that connection arrives.
final class DroneSocketBridge: @unchecked Sendable {
    enum Failure: Error { case unavailable }

    static let maximumPendingOutputBytes = 8 * 1_048_576
    private let acceptQueue = DispatchQueue(label: "app.blau.pilot.drone-socket.accept")
    private var acceptSource: DispatchSourceRead?
    private var inputBuffer = [UInt8]()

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
        var template = Array("/tmp/pilot-drone.XXXXXX".utf8CString)
        guard let created = mkdtemp(&template) else { throw Failure.unavailable }
        directory = String(cString: created)
        path = directory + "/s"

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
        guard bound == 0, chmod(path, 0o600) == 0, fcntl(listener, F_SETFL, O_NONBLOCK) == 0, listen(listener, 1) == 0 else {
            Darwin.close(listener)
            unlink(path)
            rmdir(directory)
            throw Failure.unavailable
        }
        accepted.enter()
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: acceptQueue)
        acceptSource = source
        source.setEventHandler { [weak self] in self?.acceptConnection(from: listener) }
        source.setCancelHandler { [path, directory, accepted] in
            Darwin.close(listener)
            unlink(path)
            rmdir(directory)
            accepted.leave()
        }
        source.resume()
        acceptQueue.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, lock.withLock({ connection < 0 }) else { return }
            close()
        }
    }

    /// Takes over a socket whose other end a local program already holds.
    init(
        connected descriptor: Int32,
        outputSanitizer: DroneTerminalOutputSanitizer? = nil
    ) {
        self.outputSanitizer = outputSanitizer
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
    func write(_ data: Data, completion: @escaping @Sendable (Bool) -> Void = { _ in }) {
        guard !data.isEmpty else { completion(!isClosed); return }
        let overflowed: Bool? = lock.withLock {
            guard !closed else { return nil }
            pendingOutputBytes += data.count
            return pendingOutputBytes > Self.maximumPendingOutputBytes
        }
        guard let overflowed else { completion(false); return }
        guard !overflowed else { close(); completion(false); return }
        outputQueue.async { [self] in
            accepted.wait()
            let payload = outputSanitizer?.sanitize(data) ?? data
            let written = payload.isEmpty ? !isClosed : send(payload)
            lock.withLock { pendingOutputBytes -= data.count }
            if !written { close() }
            completion(written)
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
                accepted.wait()
                let descriptor = lock.withLock { closed ? -1 : connection }
                let length = max(1, min(maximumBytes, DroneLimits.maxInputBytes))
                if inputBuffer.count < length { inputBuffer = Array(repeating: 0, count: length) }
                var count = -1
                if descriptor >= 0 {
                    repeat { count = Darwin.read(descriptor, &inputBuffer, length) } while count < 0 && errno == EINTR
                }
                guard count > 0 else {
                    close()
                    return continuation.resume(returning: nil)
                }
                continuation.resume(returning: Data(inputBuffer[0..<count]))
            }
        }
    }

    func close() {
        let descriptor: Int32? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            acceptSource?.cancel()
            return connection
        }
        guard let descriptor, descriptor >= 0 else { return }
        // Wake both queues, then release the descriptor after their last use.
        shutdown(descriptor, SHUT_RDWR)
        outputQueue.async { [self] in inputQueue.async { Darwin.close(descriptor) } }
    }

    private func acceptConnection(from listener: Int32) {
        let descriptor = accept(listener, nil, nil)
        guard descriptor >= 0 else {
            if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { close() }
            return
        }
        var user = uid_t.max, group = gid_t.max
        var on: Int32 = 1
        guard getpeereid(descriptor, &user, &group) == 0, user == getuid(),
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0, fcntl(descriptor, F_SETFL, 0) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(descriptor)
            return
        }
        let adopted = lock.withLock {
            guard !closed, connection < 0 else { return false }
            connection = descriptor
            acceptSource?.cancel()
            return true
        }
        if !adopted { Darwin.close(descriptor) }
    }

    deinit {
        acceptSource?.cancel()
        if !closed, connection >= 0 { Darwin.close(connection) }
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
