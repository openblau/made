#if os(macOS)
import Darwin
import Foundation

/// Native macOS raw-PTY process host using async-signal-safe `posix_spawn`
/// (zero `fork()` in `droned`), `POSIX_SPAWN_SETSID` + controlling TTY setup,
/// macOS TCC responsibility disclaiming, coalesced non-blocking `Darwin.read`
/// up to `DroneLimits.maxOutputChunkBytes` (64 KiB), non-blocking
/// `DispatchSourceWrite` with a bounded outbound queue, `kqueue`
/// `EVFILT_PROC`/`NOTE_EXIT` exit monitoring, idle buffer compaction, and
/// parallel `SIGHUP -> SIGKILL` process-group reaping.
final class DronePTY: @unchecked Sendable {
    static let defaultMaxQueuedWriteBytes = 512 * 1_024
    static let outputCoalesceWindow: Duration = .milliseconds(10)
    private static let outputCoalesceWindowNanos: Int64 = 10_000_000
    private static let maxCoalescedChunksPerTurn = 4
    private static let streamHighWaterBytes = 512 * 1_024
    private static let streamLowWaterBytes = 256 * 1_024
    private static let streamHighWaterChunks = 16
    private static let streamLowWaterChunks = 8
    private static let cttyBootstrapScript =
        #"exec <>"$1" >&0 2>&0; shift; name=$1; shift; exec -a "$name" -- "$@""#

    let portDiscoveryRoot: DronePortDiscovery.ProcessIdentity?
    let childPID: pid_t
    var processGroupID: pid_t { childPID }

    /// Ordered coalesced output stream for streaming mode (`init` without callbacks).
    let outputStream: AsyncStream<Data>

    private let master: Int32
    private let queue: DispatchQueue
    private let lock = NSLock()
    private let readSource: DispatchSourceRead
    private let writeSource: DispatchSourceWrite
    private let processSource: DispatchSourceProcess
    private let maxQueuedWriteBytes: Int
    private let callbackGated: Bool
    private let onOutputCallback: (@Sendable (DronePTY, Data) -> Void)?
    private let onExitCallback: (@Sendable () -> Void)?
    private let streamContinuation: AsyncStream<Data>.Continuation?

    private var readBuffer: [UInt8] = []
    private var coalesceBuffer = Data()
    private var lastEmitInstant: ContinuousClock.Instant?
    private var coalesceFlushWorkItem: DispatchWorkItem?
    private var readSourceSuspended = true
    private var clientPaused = false
    private var streamThrottled = false
    private var inFlightStreamBytes = 0
    private var inFlightStreamChunks = 0
    private var writeSourceSuspended = true
    private var activeMasterSources = 2
    private var masterClosed = false
    private var closed = false
    private var chunkInFlight = false
    private var outputFinished = false
    private var childReaped = false
    private var decodedExitCode: Int32?
    private var decodedTerminationSignal: Int32?
    private var exitWaiters: [UUID: CheckedContinuation<Int32?, Never>] = [:]
    private var postExitDrainScheduled = false

    private var writeQueue: [Data] = []
    private var writeQueueHead = 0
    private var writeQueueHeadOffset = 0
    private var queuedWriteBytes = 0

    /// Primary high-throughput streaming initializer: delivers coalesced chunks
    /// (up to 64 KiB each) in strict read order via `outputStream` with zero
    /// per-read `Task` allocations and zero `DispatchSourceRead` suspend/resume churn.
    convenience init(
        executable: String,
        arguments: [String],
        workingDirectory: String? = nil,
        argv0: String? = nil,
        environment: [String: String],
        columns: UInt16,
        rows: UInt16,
        pixelWidth: UInt16 = 0,
        pixelHeight: UInt16 = 0,
        standardInputFD: Int32? = nil,
        maxQueuedWriteBytes: Int = DronePTY.defaultMaxQueuedWriteBytes
    ) throws {
        var capturedContinuation: AsyncStream<Data>.Continuation?
        let stream = AsyncStream<Data> { continuation in
            capturedContinuation = continuation
        }
        try self.init(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            argv0: argv0,
            environment: environment,
            columns: columns,
            rows: rows,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            maxQueuedWriteBytes: maxQueuedWriteBytes,
            standardInputFD: standardInputFD,
            callbackGated: false,
            outputStream: stream,
            streamContinuation: capturedContinuation,
            onOutput: nil,
            onExit: nil
        )
    }

    /// Backwards-compatible callback initializer with coalesced reads and
    /// explicit single-chunk delivery gating (`completeOutputDelivery`).
    convenience init(
        executable: String,
        arguments: [String],
        workingDirectory: String? = nil,
        argv0: String? = nil,
        environment: [String: String],
        columns: UInt16,
        rows: UInt16,
        onOutput: @escaping @Sendable (DronePTY, Data) -> Void,
        onExit: @escaping @Sendable () -> Void
    ) throws {
        let emptyStream = AsyncStream<Data> { $0.finish() }
        try self.init(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            argv0: argv0,
            environment: environment,
            columns: columns,
            rows: rows,
            maxQueuedWriteBytes: DronePTY.defaultMaxQueuedWriteBytes,
            standardInputFD: nil,
            callbackGated: true,
            outputStream: emptyStream,
            streamContinuation: nil,
            onOutput: onOutput,
            onExit: onExit
        )
    }

    private init(
        executable: String,
        arguments: [String],
        workingDirectory: String?,
        argv0: String?,
        environment: [String: String],
        columns: UInt16,
        rows: UInt16,
        pixelWidth: UInt16 = 0,
        pixelHeight: UInt16 = 0,
        maxQueuedWriteBytes: Int,
        standardInputFD: Int32?,
        callbackGated: Bool,
        outputStream: AsyncStream<Data>,
        streamContinuation: AsyncStream<Data>.Continuation?,
        onOutput: (@Sendable (DronePTY, Data) -> Void)?,
        onExit: (@Sendable () -> Void)?
    ) throws {
        guard !executable.isEmpty,
              !executable.utf8.contains(0),
              FileManager.default.isExecutableFile(atPath: executable)
        else { throw DroneTerminalError.processFailed }

        self.outputStream = outputStream
        self.streamContinuation = streamContinuation
        self.callbackGated = callbackGated
        self.onOutputCallback = onOutput
        self.onExitCallback = onExit
        self.maxQueuedWriteBytes = max(DroneLimits.maxInputBytes, maxQueuedWriteBytes)

        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var slaveNameBuffer = [CChar](repeating: 0, count: 256)
        var window = winsize(ws_row: rows, ws_col: columns, ws_xpixel: pixelWidth, ws_ypixel: pixelHeight)
        guard openpty(&masterFD, &slaveFD, &slaveNameBuffer, nil, &window) == 0,
              masterFD >= 0, slaveFD >= 0
        else {
            if masterFD >= 0 { _ = Darwin.close(masterFD) }
            if slaveFD >= 0 { _ = Darwin.close(slaveFD) }
            throw DroneTerminalError.processFailed
        }
        _ = fcntl(masterFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(slaveFD, F_SETFD, FD_CLOEXEC)
        // Enable UTF-8 erase handling on the newly allocated PTY line discipline.
        var term = termios()
        if tcgetattr(slaveFD, &term) == 0 {
            term.c_iflag |= tcflag_t(IUTF8)
            _ = tcsetattr(slaveFD, TCSANOW, &term)
        }
        let flags = fcntl(masterFD, F_GETFL)
        guard flags >= 0, fcntl(masterFD, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            _ = Darwin.close(slaveFD)
            _ = Darwin.close(masterFD)
            throw DroneTerminalError.processFailed
        }
        let slavePath = slaveNameBuffer.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
        guard slavePath.hasPrefix("/dev/ttys"), !slavePath.utf8.contains(0) else {
            _ = Darwin.close(slaveFD)
            _ = Darwin.close(masterFD)
            throw DroneTerminalError.processFailed
        }

        let spawnedPID: pid_t
        do {
            spawnedPID = try Self.spawnChild(
                executable: executable,
                arguments: arguments,
                workingDirectory: workingDirectory,
                argv0: argv0 ?? executable,
                standardInputFD: standardInputFD,
                slaveFD: slaveFD,
                slavePath: slavePath,
                environment: environment
            )
        } catch {
            _ = Darwin.close(slaveFD)
            _ = Darwin.close(masterFD)
            throw error
        }
        _ = Darwin.close(slaveFD)

        master = masterFD
        childPID = spawnedPID
        portDiscoveryRoot = DronePortDiscovery.identify(spawnedPID)
        queue = DispatchQueue(label: "app.blau.drone.pty.\(spawnedPID)")
        readSource = DispatchSource.makeReadSource(fileDescriptor: masterFD, queue: queue)
        writeSource = DispatchSource.makeWriteSource(fileDescriptor: masterFD, queue: queue)
        processSource = DispatchSource.makeProcessSource(
            identifier: spawnedPID,
            eventMask: .exit,
            queue: queue
        )

        readSource.setCancelHandler { [weak self] in
            self?.releaseMasterSourceReference()
        }
        writeSource.setCancelHandler { [weak self] in
            self?.releaseMasterSourceReference()
        }
        readSource.setEventHandler { [weak self] in
            self?.handleReadableEvent()
        }
        writeSource.setEventHandler { [weak self] in
            self?.handleWritableEvent()
        }
        processSource.setEventHandler { [weak self] in
            self?.handleProcessExitEvent()
        }

        processSource.resume()
        readSource.resume()
        lock.withLock {
            readSourceSuspended = false
        }
    }

    deinit {
        _ = beginClose()
    }

    var exitCode: Int32? {
        lock.withLock { decodedExitCode }
    }

    var terminationSignal: Int32? {
        lock.withLock { decodedTerminationSignal }
    }

    var queuedWriteByteCount: Int {
        lock.withLock { queuedWriteBytes }
    }

    var readBufferCapacity: Int {
        lock.withLock { readBuffer.capacity }
    }

    /// Executes a short non-blocking operation with the master FD while ensuring
    /// the FD cannot be closed concurrently.
    func withMasterDescriptor<T>(_ body: (Int32) -> T) -> T? {
        lock.withLock {
            guard !closed, !masterClosed else { return nil }
            return body(master)
        }
    }

    /// Non-blocking write with immediate fast-path syscall and bounded outbound
    /// queue drained via `DispatchSourceWrite`. Never calls `poll()` or blocks.
    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try lock.withLock {
            guard !closed, !masterClosed else { throw DroneTerminalError.invalidState }
            guard queuedWriteBytes + data.count <= maxQueuedWriteBytes else {
                throw DroneTerminalError.resourceLimit
            }
            if writeQueueHead >= writeQueue.count {
                let immediate = try attemptImmediateWriteLocked(data)
                if immediate >= data.count { return }
                let remainder = immediate == 0 ? data : Data(data.dropFirst(immediate))
                writeQueue.append(remainder)
                queuedWriteBytes += remainder.count
            } else {
                writeQueue.append(data)
                queuedWriteBytes += data.count
            }
            if writeSourceSuspended {
                writeSourceSuspended = false
                writeSource.resume()
            }
        }
    }

    func resize(columns: UInt16, rows: UInt16, pixelWidth: UInt16 = 0, pixelHeight: UInt16 = 0) throws {
        var window = winsize(ws_row: rows, ws_col: columns, ws_xpixel: pixelWidth, ws_ypixel: pixelHeight)
        let result: Int32? = withMasterDescriptor { fd in
            ioctl(fd, TIOCSWINSZ, &window)
        }
        guard result == 0 else {
            throw DroneTerminalError.processFailed
        }
    }

    func pauseReading() {
        lock.withLock {
            guard !closed else { return }
            clientPaused = true
            if !readSourceSuspended {
                readSourceSuspended = true
                readSource.suspend()
            }
        }
    }

    func resumeReading() {
        lock.withLock {
            guard !closed, !outputFinished else { return }
            clientPaused = false
            if callbackGated && chunkInFlight { return }
            if streamThrottled { return }
            if readSourceSuspended {
                readSourceSuspended = false
                readSource.resume()
            }
        }
    }

    /// Called by streaming consumers after processing a chunk from `outputStream`
    /// to release stream-watermark backpressure without per-read suspend/resume churn.
    func didConsumeOutput(bytes: Int) {
        lock.withLock {
            inFlightStreamBytes = max(0, inFlightStreamBytes - max(0, bytes))
            inFlightStreamChunks = max(0, inFlightStreamChunks - 1)
            if streamThrottled,
               inFlightStreamBytes <= Self.streamLowWaterBytes,
               inFlightStreamChunks <= Self.streamLowWaterChunks {
                streamThrottled = false
                if !closed, !outputFinished, !clientPaused, readSourceSuspended {
                    readSourceSuspended = false
                    readSource.resume()
                }
            }
        }
    }

    /// Used by callback-gated consumers once `onOutput` finishes processing a chunk.
    func completeOutputDelivery(resumeReading shouldResume: Bool) {
        lock.withLock {
            chunkInFlight = false
            if shouldResume {
                clientPaused = false
                if !closed, !outputFinished, readSourceSuspended {
                    readSourceSuspended = false
                    readSource.resume()
                }
            }
        }
    }

    /// Releases the 64 KiB read scratch buffer while a session is dormant so
    /// 50+ idle PTYs do not hold megabytes of idle scratch arrays.
    func releaseIdleBuffers() {
        queue.async { [weak self] in
            guard let self else { return }
            if self.coalesceBuffer.isEmpty {
                self.coalesceBuffer.removeAll(keepingCapacity: false)
            }
            self.lock.withLock {
                self.readBuffer.removeAll(keepingCapacity: false)
            }
        }
    }

    /// Event-driven wait for child process exit (`kqueue` `EVFILT_PROC`/`NOTE_EXIT`).
    func waitForExit() async -> Int32? {
        let settled: (done: Bool, code: Int32?) = lock.withLock {
            childReaped ? (true, decodedExitCode) : (false, nil)
        }
        if settled.done {
            return settled.code
        }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Int32?, Never>) in
                let immediate: (done: Bool, code: Int32?) = lock.withLock {
                    if childReaped || Task.isCancelled {
                        return (true, decodedExitCode)
                    }
                    exitWaiters[token] = continuation
                    return (false, nil)
                }
                if immediate.done {
                    continuation.resume(returning: immediate.code)
                }
            }
        } onCancel: {
            let continuation = self.lock.withLock { self.exitWaiters.removeValue(forKey: token) }
            continuation?.resume(returning: nil)
        }
    }

    /// Non-blocking close: cancels dispatch sources, finishes the stream, sends
    /// `SIGHUP` to the process group, and offloads `SIGHUP -> SIGKILL` group
    /// reaping onto `DroneProcessWorkerPool.io` so callers return in <1ms.
    func close() {
        guard let target = beginClose() else { return }
        _ = Darwin.kill(-target.groupID, SIGHUP)
        _ = Darwin.kill(target.leaderPID, SIGHUP)
        DroneProcessWorkerPool.io.submit {
            DroneProcessGroupReaper.reapInParallel([target])
        }
    }

    /// Closes this PTY and awaits bounded `SIGHUP -> SIGKILL` process-group reaping off-actor.
    func closeAndReap(
        gracePeriod: TimeInterval = 0.55,
        killWaitTimeout: TimeInterval = 0.55
    ) async {
        guard let target = beginClose() else { return }
        await DroneProcessWorkerPool.io.runAsync {
            DroneProcessGroupReaper.reapInParallel(
                [target],
                gracePeriod: gracePeriod,
                killWaitTimeout: killWaitTimeout
            )
        }
    }

    /// Closes and reaps an entire batch of PTYs in parallel within ONE shared
    /// `SIGHUP -> SIGKILL` window (<= 1.5s total across all sessions, including
    /// `SIGHUP`-ignoring / `nohup` grandchildren).
    static func closeAllInParallel(
        _ ptys: [DronePTY],
        gracePeriod: TimeInterval = 0.55,
        killWaitTimeout: TimeInterval = 0.55
    ) async {
        let targets = ptys.compactMap { $0.beginClose() }
        guard !targets.isEmpty else { return }
        await DroneProcessWorkerPool.io.runAsync {
            DroneProcessGroupReaper.reapInParallel(
                targets,
                gracePeriod: gracePeriod,
                killWaitTimeout: killWaitTimeout
            )
        }
    }

    // MARK: - Internal Teardown & I/O

    private func beginClose() -> DroneProcessGroupReaper.Target? {
        let (shouldReap, waiters, continuation): (
            Bool,
            [CheckedContinuation<Int32?, Never>],
            AsyncStream<Data>.Continuation?
        ) = lock.withLock {
            guard !closed else { return (false, [], nil) }
            closed = true
            outputFinished = true
            writeQueue.removeAll(keepingCapacity: false)
            writeQueueHead = 0
            writeQueueHeadOffset = 0
            queuedWriteBytes = 0
            readBuffer.removeAll(keepingCapacity: false)
            coalesceFlushWorkItem?.cancel()
            coalesceFlushWorkItem = nil

            readSource.cancel()
            if readSourceSuspended {
                readSourceSuspended = false
                readSource.resume()
            }
            writeSource.cancel()
            if writeSourceSuspended {
                writeSourceSuspended = false
                writeSource.resume()
            }
            processSource.cancel()

            let pending = Array(exitWaiters.values)
            exitWaiters.removeAll()
            return (!childReaped, pending, streamContinuation)
        }
        continuation?.finish()
        for waiter in waiters {
            waiter.resume(returning: exitCode)
        }
        guard shouldReap else { return nil }
        return DroneProcessGroupReaper.Target(
            leaderPID: childPID,
            groupID: childPID,
            markReaped: { [weak self] rawStatus in
                self?.recordReapedStatus(rawStatus)
            }
        )
    }

    private func releaseMasterSourceReference() {
        let fdToClose: Int32? = lock.withLock {
            activeMasterSources -= 1
            guard activeMasterSources == 0, !masterClosed else { return nil }
            masterClosed = true
            return master
        }
        if let fdToClose {
            _ = Darwin.close(fdToClose)
        }
    }

    private func attemptImmediateWriteLocked(_ data: Data) throws -> Int {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return data.count }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(master, base.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    return offset
                } else {
                    throw DroneTerminalError.processFailed
                }
            }
            return offset
        }
    }

    private func handleWritableEvent() {
        lock.withLock {
            guard !closed, !masterClosed else { return }
            while writeQueueHead < writeQueue.count {
                let chunk = writeQueue[writeQueueHead]
                let remaining = chunk.count - writeQueueHeadOffset
                if remaining <= 0 {
                    advanceWriteQueueHeadLocked()
                    continue
                }
                let written = chunk.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.write(master, base.advanced(by: writeQueueHeadOffset), remaining)
                }
                if written > 0 {
                    writeQueueHeadOffset += written
                    queuedWriteBytes -= written
                    if writeQueueHeadOffset >= chunk.count {
                        advanceWriteQueueHeadLocked()
                    }
                } else if written < 0 && errno == EINTR {
                    continue
                } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    return
                } else {
                    writeQueue.removeAll(keepingCapacity: false)
                    writeQueueHead = 0
                    writeQueueHeadOffset = 0
                    queuedWriteBytes = 0
                    break
                }
            }
            if writeQueueHead >= writeQueue.count, !writeSourceSuspended {
                writeSourceSuspended = true
                writeSource.suspend()
            }
        }
    }

    private func advanceWriteQueueHeadLocked() {
        writeQueueHead += 1
        writeQueueHeadOffset = 0
        if writeQueueHead >= writeQueue.count {
            writeQueue.removeAll(keepingCapacity: false)
            writeQueueHead = 0
        } else if writeQueueHead >= 32 && writeQueueHead * 2 >= writeQueue.count {
            writeQueue.removeFirst(writeQueueHead)
            writeQueueHead = 0
        }
    }

    private func handleReadableEvent() {
        if callbackGated {
            handleCallbackGatedRead()
            return
        }
        let maxChunk = DroneLimits.maxOutputChunkBytes
        var emittedChunks = 0
        while emittedChunks < Self.maxCoalescedChunksPerTurn {
            let state: (canRead: Bool, fd: Int32) = lock.withLock {
                guard !closed, !masterClosed, !outputFinished, !readSourceSuspended else {
                    return (false, -1)
                }
                if readBuffer.count < maxChunk {
                    readBuffer = [UInt8](repeating: 0, count: maxChunk)
                }
                return (true, master)
            }
            guard state.canRead else { return }

            let (chunk, hitEOF, hitEAGAIN) = drainCoalescedChunk(fd: state.fd, maxChunk: maxChunk)
            if !chunk.isEmpty {
                let outcome = ingestCoalescedBytesOnQueue(chunk, maxChunk: maxChunk, forceFlush: hitEOF)
                emittedChunks += outcome.emitted
                if outcome.throttled && !hitEOF {
                    return
                }
            }
            if hitEOF {
                _ = flushCoalesceBufferOnQueue()
                finishOutputStreamAndNotifyExit()
                return
            }
            if hitEAGAIN {
                return
            }
        }
    }

    /// 10 ms leading-edge output coalescing: the first output after >=10 ms idle
    /// flushes immediately (0 ms typing echo delay), while bursts within the 10 ms
    /// window coalesce up to 64 KiB before flushing.
    private func ingestCoalescedBytesOnQueue(
        _ chunk: Data,
        maxChunk: Int,
        forceFlush: Bool
    ) -> (emitted: Int, throttled: Bool) {
        let now = ContinuousClock.now
        let isLeadingEdge = coalesceBuffer.isEmpty
            && (forceFlush || chunk.count >= maxChunk || lastEmitInstant == nil
                || lastEmitInstant!.duration(to: now) >= Self.outputCoalesceWindow)
        if isLeadingEdge {
            let throttled = emitStreamChunkOnQueue(chunk, at: now)
            return (1, throttled)
        }
        coalesceBuffer.append(chunk)
        var emitted = 0
        var throttled = false
        while coalesceBuffer.count >= maxChunk {
            let piece: Data
            if coalesceBuffer.count == maxChunk {
                piece = coalesceBuffer
                coalesceBuffer = Data()
            } else {
                let split = coalesceBuffer.startIndex + maxChunk
                piece = Data(coalesceBuffer[coalesceBuffer.startIndex ..< split])
                coalesceBuffer = Data(coalesceBuffer[split ..< coalesceBuffer.endIndex])
            }
            throttled = emitStreamChunkOnQueue(piece, at: now)
            emitted += 1
            if throttled && !forceFlush { break }
        }
        if coalesceBuffer.isEmpty {
            cancelCoalesceTimerLocked()
        } else if forceFlush {
            if emitStreamChunkOnQueue(takeCoalesceBuffer(), at: now) { throttled = true }
            emitted += 1
        } else {
            armCoalesceTimerOnQueue(now: now)
        }
        return (emitted, throttled)
    }

    private func emitStreamChunkOnQueue(_ chunk: Data, at now: ContinuousClock.Instant) -> Bool {
        guard !chunk.isEmpty else { return false }
        lastEmitInstant = now
        let throttled: Bool = lock.withLock {
            guard !closed, !outputFinished else { return true }
            inFlightStreamBytes += chunk.count
            inFlightStreamChunks += 1
            if inFlightStreamBytes >= Self.streamHighWaterBytes
                || inFlightStreamChunks >= Self.streamHighWaterChunks {
                streamThrottled = true
                if !closed && !readSourceSuspended {
                    readSourceSuspended = true
                    readSource.suspend()
                }
                return true
            }
            return false
        }
        streamContinuation?.yield(chunk)
        return throttled
    }

    private func takeCoalesceBuffer() -> Data {
        cancelCoalesceTimerLocked()
        let data = coalesceBuffer
        coalesceBuffer = Data()
        return data
    }

    private func cancelCoalesceTimerLocked() {
        lock.withLock {
            coalesceFlushWorkItem?.cancel()
            coalesceFlushWorkItem = nil
        }
    }

    private func armCoalesceTimerOnQueue(now: ContinuousClock.Instant) {
        let alreadyArmed = lock.withLock { coalesceFlushWorkItem != nil }
        guard !alreadyArmed else { return }
        let elapsed = lastEmitInstant.map { $0.duration(to: now) } ?? .zero
        let elapsedNanos = elapsed.components.seconds * 1_000_000_000 + elapsed.components.attoseconds / 1_000_000_000
        let remainingNanos = max(1_000_000, Self.outputCoalesceWindowNanos - elapsedNanos)
        let work = DispatchWorkItem { [weak self] in
            self?.handleCoalesceTimerOnQueue()
        }
        let scheduled: Bool = lock.withLock {
            guard !closed, !outputFinished, coalesceFlushWorkItem == nil else { return false }
            coalesceFlushWorkItem = work
            return true
        }
        guard scheduled else { return }
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: remainingNanos)), execute: work)
    }

    private func handleCoalesceTimerOnQueue() {
        lock.withLock { coalesceFlushWorkItem = nil }
        _ = flushCoalesceBufferOnQueue()
    }

    private func flushCoalesceBufferOnQueue() -> Bool {
        cancelCoalesceTimerLocked()
        guard !coalesceBuffer.isEmpty else { return false }
        let data = coalesceBuffer
        coalesceBuffer = Data()
        return emitStreamChunkOnQueue(data, at: .now)
    }

    private func handleCallbackGatedRead() {
        let maxChunk = DroneLimits.maxOutputChunkBytes
        let fd: Int32? = lock.withLock {
            guard !closed, !masterClosed, !outputFinished, !readSourceSuspended else { return nil }
            readSourceSuspended = true
            readSource.suspend()
            guard !chunkInFlight else { return nil }
            chunkInFlight = true
            if readBuffer.count < maxChunk {
                readBuffer = [UInt8](repeating: 0, count: maxChunk)
            }
            return master
        }
        guard let fd else { return }

        let (chunk, hitEOF, _) = drainCoalescedChunk(fd: fd, maxChunk: maxChunk)
        if !chunk.isEmpty {
            onOutputCallback?(self, chunk)
        } else if hitEOF {
            finishOutputStreamAndNotifyExit()
        } else {
            completeOutputDelivery(resumeReading: true)
        }
    }

    /// Drains immediately available non-blocking `Darwin.read` bytes up to
    /// `maxChunk` (64 KiB) without spinning on `sched_yield()`.
    private func drainCoalescedChunk(fd: Int32, maxChunk: Int) -> (data: Data, hitEOF: Bool, hitEAGAIN: Bool) {
        var total = 0
        var hitEOF = false
        var hitEAGAIN = false
        readBuffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while total < maxChunk {
                let n = Darwin.read(fd, base.advanced(by: total), maxChunk - total)
                if n > 0 {
                    total += n
                } else if n == 0 {
                    hitEOF = true
                    break
                } else if errno == EINTR {
                    continue
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    hitEAGAIN = true
                    break
                } else {
                    hitEOF = true
                    break
                }
            }
        }
        guard total > 0 else { return (Data(), hitEOF, hitEAGAIN) }
        let data = readBuffer.withUnsafeBytes { raw -> Data in
            guard let base = raw.baseAddress else { return Data() }
            return Data(bytes: base, count: total)
        }
        return (data, hitEOF, hitEAGAIN)
    }

    private func handleProcessExitEvent() {
        reapLeaderNonBlocking()
        let shouldScheduleDrain = lock.withLock { () -> Bool in
            guard !closed, !outputFinished, !postExitDrainScheduled else { return false }
            postExitDrainScheduled = true
            return true
        }
        guard shouldScheduleDrain else { return }
        // Drain any remaining buffered bytes on the PTY master, then finalize EOF
        // even if a background grandchild inherited the slave FD.
        queue.asyncAfter(deadline: .now() + .milliseconds(35)) { [weak self] in
            guard let self else { return }
            self.drainRemainingBeforeForcedEOF()
            self.finishOutputStreamAndNotifyExit()
        }
    }

    private func drainRemainingBeforeForcedEOF() {
        guard !callbackGated else { return }
        let maxChunk = DroneLimits.maxOutputChunkBytes
        _ = flushCoalesceBufferOnQueue()
        for _ in 0 ..< 8 {
            let fd: Int32? = lock.withLock {
                guard !closed, !masterClosed, !outputFinished else { return nil }
                if readBuffer.count < maxChunk {
                    readBuffer = [UInt8](repeating: 0, count: maxChunk)
                }
                return master
            }
            guard let fd else { return }
            let (chunk, hitEOF, hitEAGAIN) = drainCoalescedChunk(fd: fd, maxChunk: maxChunk)
            if !chunk.isEmpty { streamContinuation?.yield(chunk) }
            if hitEOF || hitEAGAIN || chunk.isEmpty { return }
        }
    }

    private func finishOutputStreamAndNotifyExit() {
        _ = flushCoalesceBufferOnQueue()
        reapLeaderNonBlocking()
        let (shouldNotify, callback, continuation): (
            Bool,
            (@Sendable () -> Void)?,
            AsyncStream<Data>.Continuation?
        ) = lock.withLock {
            guard !outputFinished else { return (false, nil, nil) }
            outputFinished = true
            coalesceFlushWorkItem?.cancel()
            coalesceFlushWorkItem = nil
            readBuffer.removeAll(keepingCapacity: false)
            if !closed && !readSourceSuspended {
                readSourceSuspended = true
                readSource.suspend()
            }
            return (true, onExitCallback, streamContinuation)
        }
        guard shouldNotify else { return }
        continuation?.finish()
        callback?()
    }

    private func reapLeaderNonBlocking() {
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = Darwin.waitpid(childPID, &status, WNOHANG)
        } while result < 0 && errno == EINTR
        if result == childPID {
            recordReapedStatus(status)
        } else if result < 0 && errno == ECHILD {
            let waiters: [CheckedContinuation<Int32?, Never>] = lock.withLock {
                childReaped = true
                let list = Array(exitWaiters.values)
                exitWaiters.removeAll()
                return list
            }
            for waiter in waiters { waiter.resume(returning: exitCode) }
        }
    }

    private func recordReapedStatus(_ rawStatus: Int32) {
        let signal = rawStatus & 0x7F
        let code: Int32? = signal == 0 ? ((rawStatus >> 8) & 0xFF) : nil
        let sig: Int32? = signal == 0 ? nil : signal
        let waiters: [CheckedContinuation<Int32?, Never>] = lock.withLock {
            childReaped = true
            if decodedExitCode == nil { decodedExitCode = code }
            if decodedTerminationSignal == nil { decodedTerminationSignal = sig }
            let list = Array(exitWaiters.values)
            exitWaiters.removeAll()
            return list
        }
        for waiter in waiters {
            waiter.resume(returning: code)
        }
    }

    // MARK: - Async-Signal-Safe posix_spawn

    private static func spawnChild(
        executable: String,
        arguments: [String],
        workingDirectory: String?,
        argv0: String,
        standardInputFD: Int32?,
        slaveFD: Int32,
        slavePath: String,
        environment: [String: String]
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            throw DroneTerminalError.processFailed
        }
        defer { posix_spawnattr_destroy(&attributes) }

        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        var defaults = sigset_t()
        sigfillset(&defaults)
        sigdelset(&defaults, SIGKILL)
        sigdelset(&defaults, SIGSTOP)

        let flags = Int16(
            POSIX_SPAWN_SETSID
                | POSIX_SPAWN_CLOEXEC_DEFAULT
                | POSIX_SPAWN_SETSIGMASK
                | POSIX_SPAWN_SETSIGDEF
        )
        guard posix_spawnattr_setsigmask(&attributes, &unblocked) == 0,
              posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setflags(&attributes, flags) == 0
        else { throw DroneTerminalError.processFailed }
        DroneProcessSpawnSecurity.applyTCCDisclaim(to: &attributes)

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw DroneTerminalError.processFailed
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        guard posix_spawn_file_actions_adddup2(&fileActions, slaveFD, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, slaveFD, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, slaveFD, STDERR_FILENO) == 0
        else { throw DroneTerminalError.processFailed }
        if let workingDirectory, !workingDirectory.isEmpty {
            guard posix_spawn_file_actions_addchdir(&fileActions, workingDirectory) == 0 else {
                throw DroneTerminalError.processFailed
            }
        }

        // Open `slavePath` inside the new session (`POSIX_SPAWN_SETSID`) so Darwin
        // assigns it as the controlling terminal (`TIOCSCTTY`), then immediately
        // `exec` the target executable with exact `argv0` and verbatim arguments.
        var bootstrap = cttyBootstrapScript
        if let standardInputFD {
            guard posix_spawn_file_actions_adddup2(&fileActions, standardInputFD, 3) == 0 else { throw DroneTerminalError.processFailed }
            bootstrap = #"exec <>"$1" >&0 2>&0; exec 0<&3 3<&-; shift; name=$1; shift; exec -a "$name" -- "$@""#
        }
        let helperArgv = ["/bin/sh", "-c", bootstrap, "_", slavePath, argv0, executable] + arguments
        let argvC = helperArgv.map { strdup($0) }
        let envC = environment.map { strdup("\($0.key)=\($0.value)") }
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
        let rc = posix_spawn(&pid, "/bin/sh", &fileActions, &attributes, &argv, &envp)
        guard rc == 0, pid > 0 else {
            throw DroneTerminalError.processFailed
        }
        return pid
    }
}
#endif
