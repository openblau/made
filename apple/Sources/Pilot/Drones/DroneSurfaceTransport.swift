import Darwin
import Foundation

/// Launch specification handed to `GhosttyMetalView` for remote Drone panes.
/// Uses Ghostty's `direct:` command prefix + `env_vars` so `PilotRemotePTYHelper`
/// launches directly without `/bin/sh`, `stty`, `/usr/bin/nc`, or `/usr/bin/login`.
struct GhosttyRemoteLaunchSpec: Equatable, Sendable {
    let command: String
    let environment: [(key: String, value: String)]

    static func == (lhs: GhosttyRemoteLaunchSpec, rhs: GhosttyRemoteLaunchSpec) -> Bool {
        lhs.command == rhs.command
            && lhs.environment.count == rhs.environment.count
            && zip(lhs.environment, rhs.environment).allSatisfy { $0.key == $1.key && $0.value == $1.value }
    }
}

/// Deduplicates redundant unchanged focus events (`ESC [ I` / `ESC [ O`) and
/// identical consecutive SGR mouse-motion reports (`ESC [ < cb ; col ; row M`
/// where bit 5 (`32`) indicates motion) before sending remote input over the wire.
struct DroneRemoteInputDeduplicator: Sendable {
    private var lastFocusByte: UInt8?
    private var lastMotionSequence: [UInt8]?

    mutating func reset() {
        lastFocusByte = nil
        lastMotionSequence = nil
    }

    mutating func filter(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        // Fast path: plain typing / bytes with no ESC.
        if !data.contains(0x1B) {
            lastMotionSequence = nil
            return data
        }

        let bytes = [UInt8](data)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x1B, i + 1 < bytes.count, bytes[i + 1] == 0x5B {
                // Focus-in (`ESC [ I`) / focus-out (`ESC [ O`).
                if i + 2 < bytes.count, bytes[i + 2] == 0x49 || bytes[i + 2] == 0x4F {
                    let focusByte = bytes[i + 2]
                    if lastFocusByte != focusByte {
                        lastFocusByte = focusByte
                        out.append(contentsOf: bytes[i ..< (i + 3)])
                    }
                    i += 3
                    continue
                }
                // SGR mouse event (`ESC [ < cb ; col ; row M|m`).
                if i + 2 < bytes.count, bytes[i + 2] == 0x3C,
                   let parsed = Self.parseSGRMouse(bytes, startingAt: i) {
                    if parsed.isMotion {
                        let sequence = Array(bytes[i ..< parsed.endIndex])
                        if lastMotionSequence != sequence {
                            lastMotionSequence = sequence
                            out.append(contentsOf: sequence)
                        }
                    } else {
                        lastMotionSequence = nil
                        out.append(contentsOf: bytes[i ..< parsed.endIndex])
                    }
                    i = parsed.endIndex
                    continue
                }
            }
            lastMotionSequence = nil
            out.append(bytes[i])
            i += 1
        }
        return Data(out)
    }

    private static func parseSGRMouse(
        _ bytes: [UInt8],
        startingAt start: Int
    ) -> (endIndex: Int, isMotion: Bool)? {
        // Minimum length: `ESC [ < 0 ; 1 ; 1 M` (10 bytes).
        var index = start + 3
        let limit = min(bytes.count, start + 32)
        var numbers: [Int] = []
        var current = 0
        var hasDigits = false

        while index < limit {
            let b = bytes[index]
            if b >= 0x30 && b <= 0x39 {
                current = current * 10 + Int(b - 0x30)
                if current > 100_000 { return nil }
                hasDigits = true
            } else if b == 0x3B { // ';'
                guard hasDigits, numbers.count < 2 else { return nil }
                numbers.append(current)
                current = 0
                hasDigits = false
            } else if b == 0x4D || b == 0x6D { // 'M' or 'm'
                guard hasDigits, numbers.count == 2 else { return nil }
                let buttonCode = numbers[0]
                // SGR motion flag is bit 5 (32) with final 'M' (press/motion).
                // Never suppress wheel events (bit 6 = 64) or release ('m').
                let isMotion = b == 0x4D && (buttonCode & 32) != 0 && (buttonCode & 64) == 0
                return (index + 1, isMotion)
            } else {
                return nil
            }
            index += 1
        }
        return nil
    }
}

/// Lock-protected off-`@MainActor` relay allowing `DroneTerminalViewController`'s
/// background input task to forward keystrokes directly to the attached
/// `DroneTerminalSession` without hopping to `@MainActor` or sleeping per keystroke.
final class DroneTerminalInputRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var activeSession: DroneTerminalSession?
    private var acceptsInput = false

    func bind(session: DroneTerminalSession?, acceptsInput: Bool) {
        lock.withLock {
            self.activeSession = session
            self.acceptsInput = acceptsInput
        }
    }

    func setAcceptsInput(_ acceptsInput: Bool) {
        lock.withLock {
            self.acceptsInput = acceptsInput
        }
    }

    func clear() {
        lock.withLock {
            activeSession = nil
            acceptsInput = false
        }
    }

    func sendBytes(_ data: Data) async -> Bool {
        let target: DroneTerminalSession? = lock.withLock {
            guard acceptsInput else { return nil }
            return activeSession
        }
        guard let target else { return false }
        return await target.send(.bytes(data))
    }
}

/// Native Ghostty surface transport backed by `PilotRemotePTYHelper` over a
/// private `0700` `AF_UNIX` socket with:
/// - Event-driven `DispatchSourceRead` accept (zero 100ms `poll()` loop).
/// - Reusable 64 KiB read buffer (zero per-keystroke heap allocations).
/// - Non-blocking `DispatchSourceWrite` outbound queue coupled to `.acknowledge`
///   drain callbacks (high/low watermarks exerting upstream backpressure instead
///   of fatal 8 MiB `"Display disconnected"` drops).
final class DroneSurfaceTransport: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case helperUnavailable
        case socketUnavailable
    }

    static let socketEnvironmentKey = "PILOT_REMOTE_PTY_SOCKET"
    static let defaultHighWaterBytes = 256 * 1_024
    static let defaultLowWaterBytes = 128 * 1_024
    /// Generous safety ceiling only hit if an upstream peer ignores withheld ACKs.
    static let maximumSafetyPendingBytes = 64 * 1_048_576
    private static let readBufferSize = DroneLimits.maxInputBytes
    private static let connectTimeout: DispatchTimeInterval = .seconds(30)

    let launchSpec: GhosttyRemoteLaunchSpec
    let path: String
    let inputStream: AsyncStream<Data>

    private let directory: String
    private let helperSymlinkPath: String?
    private let highWaterBytes: Int
    private let lowWaterBytes: Int
    private let ioQueue: DispatchQueue
    private let stateLock = NSLock()

    private var listenerFD: Int32 = -1
    private var connectionFD: Int32 = -1
    private var connectionFDHandle: SharedSocketFD?
    private var acceptSource: DispatchSourceRead?
    private var connectTimer: DispatchSourceTimer?
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeSourceSuspended = true
    private var closed = false
    private var ioClosed = false
    private var publishedQueuedBytes = 0
    private var cleanedDirectory = false

    private var outputSanitizer: DroneTerminalOutputSanitizer?
    private var onDrainCallback: (@Sendable (DroneTerminalCursor) -> Void)?
    private let inputContinuation: AsyncStream<Data>.Continuation
    private var readBuffer: [UInt8] = []

    private struct PendingWrite {
        let data: Data
        var offset: Int
        let cursor: DroneTerminalCursor?
    }
    private var writeQueue: [PendingWrite] = []
    private var writeQueueHead = 0
    private var queuedBytes = 0
    private var backpressured = false
    private var deferredDrainCursor: DroneTerminalCursor?
    private var finishAfterDrain = false
    private var drainWaiters: [CheckedContinuation<Bool, Never>] = []

    /// Resolves the bundled signed `PilotRemotePTYHelper` executable inside `Pilot.app`.
    static func resolveHelperURL(bundle: Bundle = .main) -> URL? {
        let candidates: [URL] = [
            bundle.bundleURL.appendingPathComponent("Contents/Helpers/PilotRemotePTYHelper"),
            bundle.executableURL?
                .deletingLastPathComponent()
                .appendingPathComponent("../Helpers/PilotRemotePTYHelper")
                .standardizedFileURL,
        ].compactMap { $0 }
        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }

    init(
        helperURL: URL? = nil,
        outputSanitizer: DroneTerminalOutputSanitizer? = nil,
        highWaterBytes: Int = DroneSurfaceTransport.defaultHighWaterBytes,
        lowWaterBytes: Int = DroneSurfaceTransport.defaultLowWaterBytes
    ) throws {
        guard let resolvedHelper = helperURL ?? Self.resolveHelperURL(),
              FileManager.default.isExecutableFile(atPath: resolvedHelper.path)
        else { throw Failure.helperUnavailable }

        self.outputSanitizer = outputSanitizer
        self.highWaterBytes = max(16 * 1_024, highWaterBytes)
        self.lowWaterBytes = max(4 * 1_024, min(lowWaterBytes, self.highWaterBytes / 2))
        self.ioQueue = DispatchQueue(
            label: "app.blau.pilot.drone-surface-transport.\(UUID().uuidString.prefix(8))",
            qos: .userInitiated
        )

        var template = Array((NSTemporaryDirectory() + "pilot-drone.XXXXXX").utf8CString)
        guard let created = mkdtemp(&template) else { throw Failure.socketUnavailable }
        let dir = String(cString: created)
        let socketPath = dir + "/s"

        // Ghostty's `direct:` command prefix splits on whitespace, so avoid spaces
        // in the executable path via a private symlink inside our `0700` temp dir
        // only if the app bundle itself lives in a folder containing spaces.
        let helperPath = resolvedHelper.path
        let launchExecutablePath: String
        let symlinkPath: String?
        if helperPath.contains(where: \.isWhitespace), !dir.contains(where: \.isWhitespace) {
            let link = dir + "/h"
            guard symlink(helperPath, link) == 0 else {
                rmdir(dir)
                throw Failure.socketUnavailable
            }
            launchExecutablePath = link
            symlinkPath = link
        } else {
            launchExecutablePath = helperPath
            symlinkPath = nil
        }

        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard listener >= 0, pathBytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            if listener >= 0 { _ = Darwin.close(listener) }
            if let symlinkPath { unlink(symlinkPath) }
            rmdir(dir)
            throw Failure.socketUnavailable
        }
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            pathBytes.withUnsafeBytes { target.copyMemory(from: $0) }
        }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(listener, F_GETFL)
        guard flags >= 0, fcntl(listener, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            _ = Darwin.close(listener)
            if let symlinkPath { unlink(symlinkPath) }
            rmdir(dir)
            throw Failure.socketUnavailable
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 1) == 0 else {
            _ = Darwin.close(listener)
            unlink(socketPath)
            if let symlinkPath { unlink(symlinkPath) }
            rmdir(dir)
            throw Failure.socketUnavailable
        }

        var continuation: AsyncStream<Data>.Continuation!
        self.inputStream = AsyncStream<Data> { continuation = $0 }
        self.inputContinuation = continuation
        self.directory = dir
        self.path = socketPath
        self.helperSymlinkPath = symlinkPath
        self.listenerFD = listener
        self.launchSpec = GhosttyRemoteLaunchSpec(
            command: "direct:\(launchExecutablePath)",
            environment: [(Self.socketEnvironmentKey, socketPath)]
        )

        startAccepting(listener: listener)
    }

    deinit {
        connectTimer?.cancel()
        acceptSource?.cancel()
        readSource?.cancel()
        if let writeSource {
            writeSource.cancel()
            if writeSourceSuspended {
                writeSource.resume()
            }
        }
        if !cleanedDirectory {
            unlink(path)
            if let helperSymlinkPath { unlink(helperSymlinkPath) }
            rmdir(directory)
        }
        for waiter in drainWaiters {
            waiter.resume(returning: false)
        }
        inputContinuation.finish()
    }

    var isClosed: Bool { stateLock.withLock { closed } }

    var pendingOutputByteCount: Int {
        stateLock.withLock { publishedQueuedBytes }
    }

    var isBackpressured: Bool {
        stateLock.withLock { backpressured }
    }

    func setDrainHandler(_ handler: (@Sendable (DroneTerminalCursor) -> Void)?) {
        stateLock.withLock { onDrainCallback = handler }
        if handler != nil {
            ioQueue.async { [weak self] in
                self?.flushDrainCursorIfEligibleOnIOQueue()
            }
        }
    }

    func resetOutputSanitizer() {
        ioQueue.async { [self] in
            outputSanitizer?.reset()
        }
    }

    /// Enqueues remote output with its uncompressed wire cursor. Upstream
    /// `.acknowledge` credits are released only as bytes drain into the Unix
    /// socket and queued bytes remain below the low-water mark.
    func enqueueOutput(_ data: Data, cursor: DroneTerminalCursor? = nil) {
        guard !isClosed else { return }
        ioQueue.async { [self] in
            enqueueOutputOnIOQueue(data, cursor: cursor)
        }
    }

    /// Convenience write for callers without an explicit cursor (e.g. legacy v1
    /// `surfacePrologue` or standalone tests).
    func write(_ data: Data) {
        enqueueOutput(data, cursor: nil)
    }

    /// Writes `data` and suspends until all bytes have drained to the helper socket
    /// (or the transport closes).
    func writeAll(_ data: Data) async -> Bool {
        guard !isClosed else { return false }
        return await withCheckedContinuation { continuation in
            ioQueue.async { [self] in
                guard !ioClosed, !isClosed else {
                    continuation.resume(returning: false)
                    return
                }
                if !data.isEmpty {
                    enqueueOutputOnIOQueue(data, cursor: nil)
                }
                if !ioClosed, !isClosed, writeQueueHead >= writeQueue.count, connectionFD >= 0 {
                    continuation.resume(returning: true)
                    return
                }
                if ioClosed || isClosed {
                    continuation.resume(returning: false)
                    return
                }
                drainWaiters.append(continuation)
            }
        }
    }

    func finishWriting() async {
        _ = await writeAll(Data())
        close()
    }

    func close() {
        let shouldDispatch: Bool = stateLock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
        guard shouldDispatch else { return }
        ioQueue.async { [weak self] in
            self?.teardownOnIOQueue()
        }
    }

    // MARK: - Event-Driven Accept & Bidirectional I/O (`ioQueue`)

    private func startAccepting(listener: Int32) {
        let listenerHandle = SharedSocketFD(fd: listener, initialRefCount: 1)
        let socketPath = path
        let symlinkPath = helperSymlinkPath
        let dir = directory
        let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.handleAcceptReadableOnIOQueue()
        }
        source.setCancelHandler { [weak self] in
            listenerHandle.release()
            self?.listenerFD = -1
            unlink(socketPath)
            if let symlinkPath { unlink(symlinkPath) }
            rmdir(dir)
            self?.cleanedDirectory = true
        }

        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        timer.schedule(deadline: .now() + Self.connectTimeout)
        timer.setEventHandler { [weak self] in
            self?.close()
        }

        acceptSource = source
        connectTimer = timer
        source.resume()
        timer.resume()
    }

    private func handleAcceptReadableOnIOQueue() {
        guard !ioClosed, !isClosed, listenerFD >= 0 else { return }
        while true {
            let fd = Darwin.accept(listenerFD, nil, nil)
            if fd < 0 {
                if errno == EINTR { continue }
                return
            }
            var peerUID = uid_t.max
            var peerGID = gid_t.max
            var noSigPipe: Int32 = 1
            let flags = fcntl(fd, F_GETFL)
            guard getpeereid(fd, &peerUID, &peerGID) == 0,
                  peerUID == getuid(),
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  flags >= 0,
                  fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
                _ = Darwin.close(fd)
                continue
            }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            adoptAcceptedSocketOnIOQueue(fd)
            return
        }
    }

    private func adoptAcceptedSocketOnIOQueue(_ fd: Int32) {
        connectTimer?.cancel()
        connectTimer = nil
        acceptSource?.cancel()
        acceptSource = nil
        cleanupSocketDirectoryOnIOQueue()

        let fdHandle = SharedSocketFD(fd: fd, initialRefCount: 2)
        connectionFD = fd
        connectionFDHandle = fdHandle

        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        let writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: ioQueue)
        reader.setEventHandler { [weak self] in
            self?.handleConnectionReadableOnIOQueue()
        }
        writer.setEventHandler { [weak self] in
            self?.drainWriteQueueOnIOQueue()
        }
        reader.setCancelHandler {
            fdHandle.release()
        }
        writer.setCancelHandler {
            fdHandle.release()
        }
        readSource = reader
        writeSource = writer
        writeSourceSuspended = true
        reader.resume()

        // Flush any output that arrived before the helper connected.
        drainWriteQueueOnIOQueue()
        if writeQueueHead >= writeQueue.count {
            resolveDrainWaitersOnIOQueue(success: true)
        }
    }

    private func handleConnectionReadableOnIOQueue() {
        guard !ioClosed, !isClosed, connectionFD >= 0 else { return }
        if readBuffer.count < Self.readBufferSize {
            readBuffer = [UInt8](repeating: 0, count: Self.readBufferSize)
        }
        while !ioClosed && !isClosed {
            let count = readBuffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(connectionFD, base, Self.readBufferSize)
            }
            if count > 0 {
                let chunk = readBuffer.withUnsafeBytes { raw -> Data in
                    guard let base = raw.baseAddress else { return Data() }
                    return Data(bytes: base, count: count)
                }
                inputContinuation.yield(chunk)
            } else if count == 0 {
                teardownOnIOQueue()
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                teardownOnIOQueue()
                return
            }
        }
    }

    private func enqueueOutputOnIOQueue(_ data: Data, cursor: DroneTerminalCursor?) {
        guard !ioClosed, !isClosed else { return }
        let payload = outputSanitizer?.sanitize(data) ?? data
        if payload.isEmpty {
            if let cursor {
                recordDrainedCursorOnIOQueue(cursor)
                flushDrainCursorIfEligibleOnIOQueue()
            }
            return
        }

        let projected = queuedBytes + payload.count
        guard projected <= Self.maximumSafetyPendingBytes else {
            teardownOnIOQueue()
            return
        }
        writeQueue.append(PendingWrite(data: payload, offset: 0, cursor: cursor))
        queuedBytes = projected
        updateBackpressureStateOnIOQueue()
        if connectionFD >= 0 {
            drainWriteQueueOnIOQueue()
        }
    }

    private func drainWriteQueueOnIOQueue() {
        guard !ioClosed, !isClosed, connectionFD >= 0 else { return }
        while writeQueueHead < writeQueue.count {
            var current = writeQueue[writeQueueHead]
            let remaining = current.data.count - current.offset
            if remaining <= 0 {
                if let cursor = current.cursor {
                    recordDrainedCursorOnIOQueue(cursor)
                }
                advanceWriteQueueHeadOnIOQueue()
                continue
            }
            let written = current.data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.write(connectionFD, base.advanced(by: current.offset), remaining)
            }
            if written > 0 {
                current.offset += written
                queuedBytes = max(0, queuedBytes - written)
                if current.offset >= current.data.count {
                    if let cursor = current.cursor {
                        recordDrainedCursorOnIOQueue(cursor)
                    }
                    advanceWriteQueueHeadOnIOQueue()
                } else {
                    writeQueue[writeQueueHead] = current
                }
            } else if written < 0 && errno == EINTR {
                continue
            } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if writeSourceSuspended, let writeSource {
                    writeSourceSuspended = false
                    writeSource.resume()
                }
                updateBackpressureStateOnIOQueue()
                flushDrainCursorIfEligibleOnIOQueue()
                return
            } else {
                teardownOnIOQueue()
                return
            }
        }

        if !writeSourceSuspended, let writeSource {
            writeSourceSuspended = true
            writeSource.suspend()
        }
        updateBackpressureStateOnIOQueue()
        flushDrainCursorIfEligibleOnIOQueue()
        resolveDrainWaitersOnIOQueue(success: true)
        if finishAfterDrain {
            teardownOnIOQueue()
        }
    }

    private func advanceWriteQueueHeadOnIOQueue() {
        writeQueueHead += 1
        if writeQueueHead >= writeQueue.count {
            writeQueue.removeAll(keepingCapacity: false)
            writeQueueHead = 0
        } else if writeQueueHead >= 32 && writeQueueHead * 2 >= writeQueue.count {
            writeQueue.removeFirst(writeQueueHead)
            writeQueueHead = 0
        }
    }

    private func recordDrainedCursorOnIOQueue(_ cursor: DroneTerminalCursor) {
        if let existing = deferredDrainCursor {
            if cursor.sequence >= existing.sequence {
                deferredDrainCursor = cursor
            }
        } else {
            deferredDrainCursor = cursor
        }
    }

    private func updateBackpressureStateOnIOQueue() {
        let nextBackpressured: Bool
        if queuedBytes >= highWaterBytes {
            nextBackpressured = true
        } else if queuedBytes <= lowWaterBytes {
            nextBackpressured = false
        } else {
            nextBackpressured = stateLock.withLock { backpressured }
        }
        let currentQueued = queuedBytes
        stateLock.withLock {
            self.backpressured = nextBackpressured
            self.publishedQueuedBytes = currentQueued
        }
    }

    private func flushDrainCursorIfEligibleOnIOQueue() {
        let currentlyBackpressured = stateLock.withLock { backpressured }
        guard !currentlyBackpressured, let cursor = deferredDrainCursor else { return }
        guard let callback = stateLock.withLock({ onDrainCallback }) else { return }
        deferredDrainCursor = nil
        callback(cursor)
    }

    private func resolveDrainWaitersOnIOQueue(success: Bool) {
        guard !drainWaiters.isEmpty else { return }
        let waiters = drainWaiters
        drainWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume(returning: success)
        }
    }

    private func teardownOnIOQueue() {
        guard !ioClosed else { return }
        ioClosed = true
        queuedBytes = 0
        stateLock.withLock {
            closed = true
            publishedQueuedBytes = 0
            backpressured = false
        }
        connectTimer?.cancel()
        connectTimer = nil
        acceptSource?.cancel()
        acceptSource = nil
        cleanupSocketDirectoryOnIOQueue()

        writeQueue.removeAll(keepingCapacity: false)
        writeQueueHead = 0
        deferredDrainCursor = nil
        readBuffer.removeAll(keepingCapacity: false)

        if connectionFD >= 0 {
            _ = Darwin.shutdown(connectionFD, SHUT_RDWR)
            connectionFD = -1
        }
        connectionFDHandle = nil
        readSource?.cancel()
        readSource = nil
        if let writeSource {
            writeSource.cancel()
            if writeSourceSuspended {
                writeSourceSuspended = false
                writeSource.resume()
            }
            self.writeSource = nil
        }

        resolveDrainWaitersOnIOQueue(success: false)
        inputContinuation.finish()
    }

    private func cleanupSocketDirectoryOnIOQueue() {
        guard !cleanedDirectory else { return }
        cleanedDirectory = true
        unlink(path)
        if let helperSymlinkPath { unlink(helperSymlinkPath) }
        rmdir(directory)
    }
}

private final class SharedSocketFD: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    private var remaining: Int

    init(fd: Int32, initialRefCount: Int) {
        self.fd = fd
        self.remaining = initialRefCount
    }

    func release() {
        let toClose: Int32 = lock.withLock {
            remaining -= 1
            guard remaining <= 0, fd >= 0 else { return -1 }
            let value = fd
            fd = -1
            return value
        }
        if toClose >= 0 {
            _ = Darwin.close(toClose)
        }
    }
}
