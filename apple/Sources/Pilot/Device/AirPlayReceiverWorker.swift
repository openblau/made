import Darwin
import Foundation

enum AirPlayReceiverStatus: Equatable, Sendable {
    case starting, waiting, pairing(String), streaming, stopped, failed(String)
}

/// Owns one child and one pipe. All blocking/decoding work stays on a dedicated
/// queue. The UI reads a single locked snapshot; frame traffic cannot flood it
/// with tasks. Stop is a flag, never a synchronous wait or library thread join.
final class AirPlayReceiverWorker: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var status: AirPlayReceiverStatus = .starting
    private var lastPublished: AirPlayReceiverStatus = .starting
    private var finished = false
    private var onStatusChange: (@Sendable (AirPlayReceiverStatus) -> Void)?

    var snapshot: AirPlayReceiverStatus { lock.withLock { status } }
    var isFinished: Bool { lock.withLock { finished } }
    func cancel() { lock.withLock { cancelled = true } }
    private var isCancelled: Bool { lock.withLock { cancelled } }
    private func publish(_ value: AirPlayReceiverStatus) {
        guard value != lastPublished else { return }
        lastPublished = value
        let callback: (@Sendable (AirPlayReceiverStatus) -> Void)? = lock.withLock {
            status = value
            return onStatusChange
        }
        callback?(value)
    }

    func start(
        executable: URL,
        name: String,
        renderer: AirPlayVideoRenderer,
        onStatusChange: (@Sendable (AirPlayReceiverStatus) -> Void)? = nil
    ) {
        lock.withLock { self.onStatusChange = onStatusChange }
        run(
            executable: executable,
            arguments: ["--receive", name],
            consumeSlice: { try renderer.consume($0) },
            cleanup: renderer.reset
        )
    }

    /// Injectable command and consumer also exercise real pipe/child failures in tests.
    func run(
        executable: URL, arguments: [String],
        consume: @escaping @Sendable (Data) throws -> Bool,
        cleanup: @escaping @Sendable () -> Void = {}
    ) {
        run(
            executable: executable,
            arguments: arguments,
            consumeSlice: { try consume(Data($0)) },
            cleanup: cleanup
        )
    }

    private func run(
        executable: URL, arguments: [String],
        consumeSlice: @escaping @Sendable (UnsafeRawBufferPointer) throws -> Bool,
        cleanup: @escaping @Sendable () -> Void = {}
    ) {
        DispatchQueue(label: "app.blau.airplay.receiver", qos: .userInitiated).async { [self] in
            defer {
                cleanup()
                lock.withLock { finished = true }
            }
            do {
                try receive(executable: executable, arguments: arguments, consumeSlice: consumeSlice)
            } catch {
                if !isCancelled { publish(.failed("Wireless receiver failed. Try again.")) }
            }
            if isCancelled { publish(.stopped) }
        }
    }

    private func receive(
        executable: URL,
        arguments: [String],
        consumeSlice: @Sendable (UnsafeRawBufferPointer) throws -> Bool
    ) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cockpit-airplay-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        var launched = false
        defer {
            if !launched { try? FileManager.default.removeItem(at: directory) }
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments + [directory.appendingPathComponent("pairing.pem").path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        defer {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        guard !isCancelled else { return }
        try process.run()
        launched = true
        try pipe.fileHandleForWriting.close()
        defer {
            Self.terminateProcess(process) {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) == 0 else {
            throw AirPlayPacketDecoder.Failure.invalidPacket
        }
        var decoder = AirPlayPacketDecoder()
        let started = ProcessInfo.processInfo.systemUptime
        var watchdog = AirPlayWatchdog(started: started, lastHeartbeat: started)
        var scratch = [UInt8](repeating: 0, count: 65_536)
        while !isCancelled {
            let now = ProcessInfo.processInfo.systemUptime
            if let message = watchdog.failure(at: now) { publish(.failed(message)); return }
            let bytesRead = Darwin.read(descriptor, &scratch, scratch.count)
            if bytesRead > 0 {
                var shouldStop = false
                let packetCount = try scratch.withUnsafeBytes { raw in
                    try decoder.append(UnsafeRawBufferPointer(rebasing: raw.prefix(bytesRead))) { kind, payload in
                        switch kind {
                        case .discoveryFailure:
                            publish(.failed(AirPlayDiscoveryFailure.message(for: payload)))
                            shouldStop = true
                            return false
                        case .ready:
                            guard !watchdog.ready else { throw AirPlayPacketDecoder.Failure.invalidPacket }
                            watchdog.ready = true
                            watchdog.lastHeartbeat = now
                            publish(.waiting)
                        case .heartbeat:
                            watchdog.lastHeartbeat = now
                        case .peerActivity:
                            watchdog.lastPeerActivity = now
                        case .pin:
                            watchdog.pairingSince = watchdog.pairingSince ?? now
                            publish(.pairing(String(decoding: payload, as: UTF8.self)))
                        case .video:
                            guard watchdog.ready else { throw AirPlayPacketDecoder.Failure.invalidPacket }
                            watchdog.lastPeerActivity = now
                            if try consumeSlice(payload) {
                                watchdog.pairingSince = nil
                                publish(.streaming)
                            }
                        case .stopped:
                            publish(.stopped)
                            shouldStop = true
                            return false
                        }
                        return true
                    }
                }
                if shouldStop { return }
                if packetCount > 0 { watchdog.partialMessageSince = nil }
                watchdog.partialMessageSince = decoder.hasBufferedBytes ? (watchdog.partialMessageSince ?? now) : nil
            } else if bytesRead == 0 {
                try decoder.finish()
                publish(.failed("Wireless receiver closed. Connect again."))
                return
            } else if errno != EAGAIN && errno != EINTR {
                throw AirPlayPacketDecoder.Failure.invalidPacket
            } else {
                // Check child exit separately: descendants can inherit its pipe.
                guard process.isRunning else {
                    publish(.failed("Wireless receiver exited. Try again."))
                    return
                }
                var pollDescriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                _ = poll(&pollDescriptor, 1, 50)
            }
        }
    }

    /// Terminate `process` asynchronously without blocking the caller or
    /// busy-waiting. Sends SIGTERM, watches for kernel exit notification via
    /// `DispatchSource.makeProcessSource`, and escalates to SIGKILL only if the
    /// child is still running after `gracePeriod`.
    static func terminateProcess(
        _ process: Process,
        gracePeriod: DispatchTimeInterval = .milliseconds(500),
        queue: DispatchQueue = DispatchQueue.global(qos: .utility),
        onExit: (@Sendable () -> Void)? = nil
    ) {
        guard process.isRunning else {
            onExit?()
            return
        }
        let pid = process.processIdentifier
        guard pid > 0 else {
            onExit?()
            return
        }
        ProcessTerminator(process: process, pid: pid, onExit: onExit)
            .start(gracePeriod: gracePeriod, queue: queue)
    }
}

/// Event-driven SIGTERM → bounded SIGKILL escalation for one helper child.
/// Owns its `DispatchSource`s and clears every reference upon completion.
private final class ProcessTerminator: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private let pid: pid_t
    private var onExit: (@Sendable () -> Void)?
    private var exitSource: (any DispatchSourceProcess)?
    private var deadlineTimer: (any DispatchSourceTimer)?
    private var completed = false

    init(process: Process, pid: pid_t, onExit: (@Sendable () -> Void)?) {
        self.process = process
        self.pid = pid
        self.onExit = onExit
    }

    func start(gracePeriod: DispatchTimeInterval, queue: DispatchQueue) {
        let exitSource = DispatchSource.makeProcessSource(
            identifier: pid,
            eventMask: .exit,
            queue: queue
        )
        let deadlineTimer = DispatchSource.makeTimerSource(queue: queue)

        exitSource.setEventHandler { [self] in
            finish()
        }
        deadlineTimer.schedule(deadline: .now() + gracePeriod)
        deadlineTimer.setEventHandler { [self] in
            escalateAndFinish()
        }

        let targetProcess: Process? = lock.withLock {
            self.exitSource = exitSource
            self.deadlineTimer = deadlineTimer
            return process
        }

        // Arm both kernel exit notification and bounded SIGKILL deadline before
        // sending SIGTERM so a fast exit cannot race past source registration.
        exitSource.resume()
        deadlineTimer.resume()
        targetProcess?.terminate()

        let alreadyGone = (targetProcess?.isRunning == false)
            || (Darwin.kill(pid, 0) != 0 && errno == ESRCH)
        if alreadyGone {
            finish()
        }
    }

    private func escalateAndFinish() {
        let shouldKill: Bool = lock.withLock {
            guard !completed, let process else { return false }
            return process.isRunning && process.processIdentifier == pid
        }
        if shouldKill {
            Darwin.kill(pid, SIGKILL)
        }
        finish()
    }

    private func finish() {
        let resources: (
            exitSource: (any DispatchSourceProcess)?,
            deadlineTimer: (any DispatchSourceTimer)?,
            callback: (@Sendable () -> Void)?
        )? = lock.withLock {
            guard !completed else { return nil }
            completed = true
            let exit = exitSource
            let timer = deadlineTimer
            let callback = onExit
            exitSource = nil
            deadlineTimer = nil
            onExit = nil
            process = nil
            return (exit, timer, callback)
        }
        guard let resources else { return }
        resources.deadlineTimer?.cancel()
        resources.exitSource?.cancel()
        resources.callback?()
    }
}
