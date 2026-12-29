import AVFoundation
import CoreMedia
import Darwin
import Foundation
import OSLog
import Synchronization

/// How one screenrecord invocation ended.
enum AndroidStreamExit: Sendable {
    /// EOF / clean exit: the 180 s cap, device disconnect, or `stop()`.
    case ended
    /// The parser hit an allocation bound or the stream produced garbage —
    /// treated like a death, but the reason is worth logging distinctly.
    case poisoned(String)
}

/// One `adb exec-out screenrecord` invocation: owns the child Process, drains
/// its stdout directly through `H264AnnexBAssembler` on a dedicated reader
/// thread (zero per-`read(2)` queue-sync overhead), builds AVCC
/// `CMSampleBuffer`s, enqueues them into the display layer (with backpressure),
/// and tees every sample to the recorder callback. The restart loop lives in
/// `AndroidDeviceSession`; this type never respawns itself.
///
/// `@unchecked Sendable`: lifecycle state (`process`, handles, `stderrTail`,
/// `exitReported`) is confined to `stateQueue`; all H.264 parser and sample
/// builder state lives exclusively on the dedicated reader thread; `stopFlag`
/// is an atomic visibility signal between them.
final class AndroidScreenStream: @unchecked Sendable {
    struct Configuration {
        var adbURL: URL
        var serial: String
        var size: CGSize?
        /// Deliberately high: screenrecord's pipeline flushes on byte count,
        /// so a higher bitrate measurably reduces frame batching (emulator
        /// probe: p90 inter-frame gap 72 ms at 20 Mbps vs 114 ms at 8 Mbps).
        /// USB bandwidth is far above this and decode is trivial.
        var bitRate: Int = 16_000_000
        var timeLimitZero: Bool
        /// Shared per-connection clock anchor so sample PTS stays monotonic
        /// across stream restarts — what lets a recording span respawns.
        var epoch: ContinuousClock.Instant
    }

    private struct UncheckedRenderer: @unchecked Sendable {
        let value: AVSampleBufferVideoRenderer
    }

    private let renderer: UncheckedRenderer
    private let onFormat: @Sendable (CMVideoFormatDescription, CGSize) -> Void
    private let onDimensionsChanged: (@Sendable (H264AnnexBAssembler.VideoDimensions) -> Void)?
    private let onSample: @Sendable (CMSampleBuffer, Bool) -> Void
    /// Fired when the display path needs a sync frame it cannot get from the
    /// stream soon (screenrecord's keyframe interval is ~10 s): the session
    /// restarts the stream, whose fresh SPS/PPS+IDR arrives in well under a
    /// second — a short freeze instead of a ten-second one.
    private let onNeedsSync: @Sendable () -> Void
    private let onExit: @Sendable (AndroidStreamExit, Duration, String) -> Void

    private let stateQueue = DispatchQueue(label: "app.blau.pilot.android.stream", qos: .userInteractive)
    private let logger = Logger(subsystem: "app.blau.pilot.android", category: "stream")
    /// Lock-free stop/exit signal read by the dedicated reader thread on every
    /// chunk and poll wakeup instead of crossing `stateQueue.sync`.
    private let stopFlag = Atomic<Bool>(false)

    private var process: Process?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var stopped = false
    private var exitReported = false
    private var startedAt: ContinuousClock.Instant?
    /// Bounded stderr tail for failure diagnostics; never parsed for control.
    private var stderrTail = Data()
    private static let stderrTailLimit = 4 * 1_024
    /// How often an idle stdout reader checks whether the stream has exited.
    private static let readerPollMilliseconds: Int32 = 250
    /// How long the pipe must stay quiet before a buffered trailing NAL unit
    /// is flushed as a settled frame (~1 frame at 60 Hz instead of stalling
    /// 100 ms on every screen settle).
    static let idleFlushMilliseconds: Int32 = 16

    @MainActor
    init(
        layer: AVSampleBufferDisplayLayer,
        onFormat: @escaping @Sendable (CMVideoFormatDescription, CGSize) -> Void,
        onDimensionsChanged: (@Sendable (H264AnnexBAssembler.VideoDimensions) -> Void)? = nil,
        onSample: @escaping @Sendable (CMSampleBuffer, Bool) -> Void,
        onNeedsSync: @escaping @Sendable () -> Void,
        onExit: @escaping @Sendable (AndroidStreamExit, Duration, String) -> Void
    ) {
        self.renderer = UncheckedRenderer(value: layer.sampleBufferRenderer)
        self.onFormat = onFormat
        self.onDimensionsChanged = onDimensionsChanged
        self.onSample = onSample
        self.onNeedsSync = onNeedsSync
        self.onExit = onExit
    }

    func start(configuration: Configuration) {
        stateQueue.async { [self] in
            guard process == nil, !stopped else { return }
            startedAt = ContinuousClock.now

            let child = AdbBridge.makeScreenStreamProcess(
                adbURL: configuration.adbURL,
                serial: configuration.serial,
                size: configuration.size,
                bitRate: configuration.bitRate,
                timeLimitZero: configuration.timeLimitZero
            )
            let stdout = Pipe()
            let stderr = Pipe()
            child.standardOutput = stdout
            child.standardError = stderr
            child.terminationHandler = { [weak self] _ in
                self?.handleTermination()
            }

            stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard !chunk.isEmpty else {
                    // EOF: a readability source is level-triggered and would
                    // fire forever; detach it here.
                    handle.readabilityHandler = nil
                    return
                }
                guard let self else {
                    handle.readabilityHandler = nil
                    return
                }
                self.stateQueue.async {
                    // Keep the LAST bytes — the fatal message arrives right
                    // before exit, after any startup chatter.
                    self.stderrTail.append(chunk)
                    if self.stderrTail.count > Self.stderrTailLimit {
                        self.stderrTail.removeFirst(self.stderrTail.count - Self.stderrTailLimit)
                    }
                }
            }

            do {
                try child.run()
            } catch {
                stderr.fileHandleForReading.readabilityHandler = nil
                reportExit(.poisoned("Couldn't launch adb: \(error.localizedDescription)"))
                return
            }
            process = child
            stdoutHandle = stdout.fileHandleForReading
            stderrHandle = stderr.fileHandleForReading

            // Blocking pipe reads live on a dedicated thread, never on the
            // width-limited Swift cooperative pool (the ProcessRunner/GCD
            // convention).
            //
            // The read is read(2), not `FileHandle.read(upToCount:)`: on a
            // pipe that call blocks until the full count or EOF, so frames
            // waited for 64 KB to pile up. A static screen (an idle emulator
            // sends one ~34 KB keyframe, then nothing) never got there and
            // the pane sat on "Connecting…"; low-motion frames arrived in
            // bursts. read(2) hands over whatever the pipe holds.
            //
            // The thread owns a duplicate descriptor, so the handle closing
            // in reportExit can never hand it a reused descriptor number. It
            // owns `H264AnnexBAssembler` and sample assembly exclusively,
            // avoiding any `stateQueue.sync` hop per read.
            //
            // F_DUPFD_CLOEXEC, not dup(2): a plain dup clears close-on-exec,
            // so any child spawned without Foundation's descriptor scrub (a
            // raw posix_spawn or fork) would inherit the read end and keep
            // the pipe open after this stream lets go of it.
            let descriptor = fcntl(stdout.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 0)
            guard descriptor >= 0 else {
                // Without a reader nobody drains the child; stop it and say
                // why instead of reporting a zero-length clean exit.
                poisonOnStateQueue("Couldn't read the video stream (\(String(cString: strerror(errno)))).")
                return
            }
            startReaderThread(descriptor: descriptor, epoch: configuration.epoch)
        }
    }

    /// Test seam: drive the real reader thread and idle-flush pipeline from a
    /// caller-provided pipe descriptor without launching `adb`.
    func startForTesting(readingFrom descriptor: Int32, epoch: ContinuousClock.Instant = .now) {
        let duplicated = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard duplicated >= 0 else { return }
        stateQueue.async { [self] in
            guard !stopped else {
                close(duplicated)
                return
            }
            startedAt = ContinuousClock.now
            startReaderThread(descriptor: duplicated, epoch: epoch)
        }
    }

    /// Terminate the child. The exit callback still fires (generation-checked
    /// by the session), reporting `.ended`.
    func stop() {
        stopFlag.store(true, ordering: .releasing)
        stateQueue.async { [self] in
            stopped = true
            if let process, process.isRunning {
                process.terminate()
                let pid = process.processIdentifier
                stateQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
                    if let current = self?.process, current.processIdentifier == pid, current.isRunning {
                        Darwin.kill(pid, SIGKILL)
                    }
                }
            }
        }
    }

    // MARK: - Dedicated reader thread (owns parser & sample assembly)

    private func startReaderThread(descriptor: Int32, epoch: ContinuousClock.Instant) {
        let renderer = self.renderer
        let onFormat = self.onFormat
        let onDimensionsChanged = self.onDimensionsChanged
        let onSample = self.onSample
        let onNeedsSync = self.onNeedsSync
        let logger = self.logger

        let reader = Thread { [weak self] in
            defer { close(descriptor) }
            var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
            var readiness = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            var pipeline = ReaderPipeline(
                epoch: epoch,
                renderer: renderer,
                onFormat: onFormat,
                onDimensionsChanged: onDimensionsChanged,
                onSample: onSample,
                onNeedsSync: onNeedsSync,
                logger: logger
            )
            var tailPending = false
            while true {
                guard let self, !self.stopFlag.load(ordering: .acquiring) else { return }
                let timeout = tailPending ? Self.idleFlushMilliseconds : Self.readerPollMilliseconds
                let ready = poll(&readiness, 1, timeout)
                if ready < 0, errno == EINTR { continue }
                guard ready >= 0 else { break }
                guard !self.stopFlag.load(ordering: .acquiring) else { return }
                if ready == 0 {
                    if tailPending {
                        tailPending = false
                        if let reason = pipeline.flushIdleTail() {
                            self.poisonFromReader(reason)
                            return
                        }
                    }
                    continue
                }
                let bytesRead = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(descriptor, bytes.baseAddress, bytes.count)
                }
                if bytesRead < 0, errno == EINTR { continue }
                guard bytesRead > 0 else { break }
                guard !self.stopFlag.load(ordering: .acquiring) else { return }
                let poisonReason = buffer.withUnsafeBytes { raw in
                    pipeline.consume(UnsafeRawBufferPointer(rebasing: raw.prefix(bytesRead)))
                }
                if let poisonReason {
                    self.poisonFromReader(poisonReason)
                    return
                }
                tailPending = pipeline.hasBufferedTail
            }
            guard let self else { return }
            if !self.stopFlag.load(ordering: .acquiring) {
                pipeline.flushEOF()
            }
            self.stateQueue.async { self.reportExit(.ended) }
        }
        reader.name = "app.blau.pilot.android.stream-reader"
        reader.qualityOfService = .userInitiated
        reader.start()
    }

    private func poisonFromReader(_ reason: String) {
        stopFlag.store(true, ordering: .releasing)
        stateQueue.async { [self] in
            poisonOnStateQueue(reason)
        }
    }

    /// Whether a chunk opens with an Annex-B start code (00 00 01 or
    /// 00 00 00 01), counting a chunk of only zeros as a split start code.
    static func beginsWithStartCode(_ chunk: Data) -> Bool {
        chunk.withUnsafeBytes(beginsWithStartCode)
    }

    static func beginsWithStartCode(_ chunk: UnsafeRawBufferPointer) -> Bool {
        let count = chunk.count
        guard count > 0, let base = chunk.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            return true
        }
        if count >= 3, base[0] == 0, base[1] == 0, base[2] == 1 { return true }
        if count >= 4, base[0] == 0, base[1] == 0, base[2] == 0, base[3] == 1 { return true }
        if count < 4 {
            for index in 0..<count where base[index] != 0 { return false }
            return true
        }
        return false
    }

    /// The idle-flush resync rule, kept pure so tests drive it against the
    /// real assembler. Annex-B has no NAL length field, so a quiet spell can
    /// only guess that the buffered tail is a whole NAL unit; the next chunk
    /// confirms it (opens with a start code) or refutes it (anything else is
    /// the rest of the unit that was cut short, and the stream must resync).
    struct IdleTailResync {
        private(set) var tailFlushed = false

        /// The quiet-spell flush: emit the assembler's buffered tail and arm
        /// the check. Arms on consumed BYTES, not on emitted events: a tail
        /// that is a dropped NAL type (SEI, AUD) or a lone parameter set
        /// yields no event, yet its continuation must still resync rather
        /// than be parsed as a NAL unit of whatever type its first byte
        /// happens to encode.
        mutating func flushIdleTail(of assembler: inout H264AnnexBAssembler) throws -> [H264AnnexBAssembler.Event] {
            let flushedBytes = assembler.hasBufferedTail
            let events = try assembler.flushTrailing()
            if flushedBytes || !events.isEmpty { tailFlushed = true }
            return events
        }

        /// Call before feeding each chunk; disarms itself. True: the
        /// idle-flushed tail was cut short — reset the assembler and request
        /// a sync frame.
        mutating func shouldResync(beforeFeeding chunk: Data) -> Bool {
            chunk.withUnsafeBytes { shouldResync(beforeFeeding: $0) }
        }

        mutating func shouldResync(beforeFeeding chunk: UnsafeRawBufferPointer) -> Bool {
            guard tailFlushed else { return false }
            tailFlushed = false
            return !AndroidScreenStream.beginsWithStartCode(chunk)
        }
    }

    // MARK: - Lifecycle (stateQueue)

    private func handleTermination() {
        // EOF on stdout is the primary exit signal (it fires after the pipe
        // drains); termination is the backstop for a child that dies without
        // ever producing output, where the reader may block forever.
        stateQueue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            self?.reportExit(.ended)
        }
    }

    private func poisonOnStateQueue(_ reason: String) {
        logger.error("stream poisoned: \(reason, privacy: .public)")
        stopFlag.store(true, ordering: .releasing)
        stopped = true
        if let process, process.isRunning {
            process.terminate()
        }
        reportExit(.poisoned(reason))
    }

    private func reportExit(_ exit: AndroidStreamExit) {
        guard !exitReported else { return }
        exitReported = true
        stopFlag.store(true, ordering: .releasing)
        // Detach the stderr source and close stdout. The stdout reader reads
        // its own descriptor and notices `stopFlag` on its next poll, so
        // a wedged child never leaks the thread.
        stderrHandle?.readabilityHandler = nil
        stderrHandle = nil
        try? stdoutHandle?.close()
        stdoutHandle = nil
        let runtime = startedAt.map { $0.duration(to: .now) } ?? .zero
        let diagnostics = String(decoding: stderrTail, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        onExit(exit, runtime, diagnostics)
    }

    // MARK: - Reader-thread-exclusive parser & decoder pipeline

    private struct ReaderPipeline {
        let epoch: ContinuousClock.Instant
        let renderer: UncheckedRenderer
        let onFormat: @Sendable (CMVideoFormatDescription, CGSize) -> Void
        let onDimensionsChanged: (@Sendable (H264AnnexBAssembler.VideoDimensions) -> Void)?
        let onSample: @Sendable (CMSampleBuffer, Bool) -> Void
        let onNeedsSync: @Sendable () -> Void
        let logger: Logger

        var assembler = H264AnnexBAssembler()
        var idleTail = IdleTailResync()
        var formatDescription: CMVideoFormatDescription?
        var awaitingIDR = false
        /// Set after a backpressure drop or renderer flush: the decoder is missing
        /// references, so non-IDR frames are skipped until the next sync frame.
        var awaitingDisplayIDR = false

        var hasBufferedTail: Bool { assembler.hasBufferedTail }

        mutating func consume(_ chunk: UnsafeRawBufferPointer) -> String? {
            if idleTail.shouldResync(beforeFeeding: chunk) {
                // The quiet spell fell inside a NAL unit, so the frame just
                // shown was cut short. Drop the rest of it (a fresh assembler
                // skips to the next start code) and resync on a keyframe.
                logger.info("idle-flushed frame was incomplete; resyncing")
                assembler = H264AnnexBAssembler()
                requestSyncFrame()
            }
            do {
                let events = try assembler.feed(chunk)
                if let changedDimensions = assembler.consumeDimensionChange() {
                    onDimensionsChanged?(changedDimensions)
                }
                return handle(events: events)
            } catch {
                return "The device sent an invalid video stream (\(error))."
            }
        }

        /// The assembler emits a NAL unit only when the next start code arrives,
        /// so the newest frame always waited for the following one. screenrecord
        /// sends nothing while the screen is still, which left the settled frame
        /// after every change (and the first keyframe of a static screen, so a
        /// blank pane) undisplayed. When the pipe goes quiet, the buffered tail is
        /// the end of the last frame: emit it.
        mutating func flushIdleTail() -> String? {
            do {
                let events = try idleTail.flushIdleTail(of: &assembler)
                if let changedDimensions = assembler.consumeDimensionChange() {
                    onDimensionsChanged?(changedDimensions)
                }
                guard !events.isEmpty else { return nil }
                return handle(events: events)
            } catch {
                return "The device sent an invalid video stream (\(error))."
            }
        }

        mutating func flushEOF() {
            if let events = try? assembler.flushTrailing() {
                if let changedDimensions = assembler.consumeDimensionChange() {
                    onDimensionsChanged?(changedDimensions)
                }
                _ = handle(events: events)
            }
        }

        private mutating func handle(events: [H264AnnexBAssembler.Event]) -> String? {
            for event in events {
                switch event {
                case .parameterSets(let sps, let pps):
                    guard let format = AndroidScreenStream.makeFormatDescription(sps: sps, pps: pps) else {
                        return "The device sent unparseable video parameters."
                    }
                    let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                    guard (16...8_192).contains(dimensions.width), (16...8_192).contains(dimensions.height) else {
                        return "The device reported an implausible video size."
                    }
                    formatDescription = format
                    // After a configuration change, drop VCL data until the paired
                    // IDR so the decoder never references frames it didn't decode.
                    awaitingIDR = true
                    onFormat(format, CGSize(width: Int(dimensions.width), height: Int(dimensions.height)))
                case .accessUnit(let data, let isIDR):
                    guard let formatDescription else { continue }
                    if awaitingIDR {
                        guard isIDR else { continue }
                        awaitingIDR = false
                    }
                    guard let sample = makeSampleBuffer(data: data, isIDR: isIDR, format: formatDescription) else {
                        continue
                    }
                    enqueue(sample, isIDR: isIDR)
                    onSample(sample, isIDR)
                }
            }
            return nil
        }

        private mutating func enqueue(_ sample: CMSampleBuffer, isIDR: Bool) {
            let renderer = self.renderer.value
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
                requestSyncFrame()
            }
            // After any drop or flush the decoder is missing references; feeding
            // it non-IDR frames would decode against frames it never saw. Wait
            // for the next sync frame.
            if awaitingDisplayIDR {
                guard isIDR else { return }
                awaitingDisplayIDR = false
            }
            // Backpressure: never queue unboundedly against a stalled renderer.
            // Non-IDR frames are droppable; an IDR is the recovery point, so make
            // room for it instead.
            if !renderer.isReadyForMoreMediaData {
                guard isIDR else {
                    requestSyncFrame()
                    return
                }
                renderer.flush()
            }
            renderer.enqueue(sample)
        }

        /// Gate the display on the next sync frame AND ask the session for one:
        /// waiting passively would freeze the mirror for up to screenrecord's
        /// ~10 s keyframe interval, while a stream restart delivers an IDR fast.
        private mutating func requestSyncFrame() {
            guard !awaitingDisplayIDR else { return }
            awaitingDisplayIDR = true
            onNeedsSync()
        }

        private func makeSampleBuffer(data: Data, isIDR: Bool, format: CMVideoFormatDescription) -> CMSampleBuffer? {
            // PTS = host arrival time against the per-connection epoch: monotonic
            // across restarts (recorder continuity), and screenrecord emits no
            // B-frames so decode order == display order.
            let elapsed = epoch.duration(to: .now)
            let nanoseconds = elapsed.components.seconds * 1_000_000_000
                + elapsed.components.attoseconds / 1_000_000_000
            let timing = CMSampleTimingInfo(
                duration: .invalid,
                presentationTimeStamp: CMTime(value: nanoseconds, timescale: 1_000_000_000),
                decodeTimeStamp: .invalid
            )
            return try? EncodedVideoSample.make(
                payload: data,
                format: format,
                timing: timing,
                attachments: .displayImmediately(isSync: isIDR)
            )
        }
    }

    private static func makeFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        sps.withUnsafeBytes { spsRawBuffer -> CMVideoFormatDescription? in
            pps.withUnsafeBytes { ppsRawBuffer -> CMVideoFormatDescription? in
                guard let spsBase = spsRawBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return nil
                }
                let pointers = [spsBase, ppsBase]
                let sizes = [sps.count, pps.count]
                var formatDescription: CMVideoFormatDescription?
                let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDescription
                )
                return status == noErr ? formatDescription : nil
            }
        }
    }
}
