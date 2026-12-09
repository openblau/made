@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import os

/// One hold-to-talk session. Fast, provisional windows drive the display; a
/// separate decode of the complete 16 kHz recording supplies the text sent to
/// Pilot without re-resampling, writing temp files, or `fsync`ing short holds.
actor ParakeetTranscriptionSession {
    // In FluidAudio 0.17.7, chunk + right context controls when updates arrive.
    // hypothesisChunkSeconds alone does not enable a second, faster decode loop.
    static let previewConfiguration = SlidingWindowAsrConfig(
        chunkSeconds: 1,
        hypothesisChunkSeconds: 1,
        leftContextSeconds: 12,
        rightContextSeconds: 0.25,
        minContextForConfirmation: 3,
        confirmationThreshold: 0.8
    )

    private static let targetSampleRate: Double = 16_000
    /// Keep holds up to 60 seconds (~3.84 MB at 16 kHz Float32) in memory for
    /// zero-disk final decoding; longer holds spill to a 16 kHz `.caf` file so
    /// memory stays bounded.
    private static let maxInMemorySamples = 60 * 16_000
    private static let initialSampleReserve = 4 * 16_000
    private static let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000,
        channels: 1,
        interleaved: false
    )!

    private let models: AsrModels
    private let reusableFinalDecoder: AsrManager?
    private let preview = SlidingWindowAsrManager(config: previewConfiguration)
    private let recordingURL: URL
    private var recordingFile: AVAudioFile?
    private var spilledToDisk = false
    private var samples: [Float] = []
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var totalTargetSamples = 0

    private var recordedDuration: TimeInterval {
        Double(totalTargetSamples) / Self.targetSampleRate
    }

    init(
        models: AsrModels,
        finalDecoder: AsrManager? = nil,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) {
        self.models = models
        self.reusableFinalDecoder = finalDecoder
        recordingURL = temporaryDirectory.appendingPathComponent("walkie-\(UUID().uuidString).caf")
    }

    deinit {
        if spilledToDisk {
            try? FileManager.default.removeItem(at: recordingURL)
        }
    }

    func start() async throws {
        try await preview.loadModels(models)
        try await preview.startStreaming()
    }

    var transcriptionUpdates: AsyncStream<SlidingWindowTranscriptionUpdate> {
        get async { await preview.transcriptionUpdates }
    }

    var currentText: String {
        get async {
            let confirmed = await preview.confirmedTranscript
            let partial = await preview.volatileTranscript
            if confirmed.isEmpty {
                return partial.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if partial.isEmpty {
                return confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return "\(confirmed) \(partial)".trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func append(_ audio: TranscriptionAudioBuffer) async throws {
        let buffer = audio.pcm
        guard buffer.frameLength > 0 else {
            audio.recycle()
            return
        }

        if Self.isTargetFormat(buffer.format) {
            try recordTargetBuffer(buffer)
            // `preview` retains the buffer asynchronously, so do not recycle it.
            await preview.streamAudio(buffer)
            return
        }

        defer { audio.recycle() }
        guard let resampled = try resampleToTargetBuffer(buffer),
              resampled.frameLength > 0 else { return }
        try recordTargetBuffer(resampled)
        // Passing a 16 kHz mono Float32 buffer hits FluidAudio's fast path in
        // `SlidingWindowAsrManager` without constructing another converter.
        await preview.streamAudio(resampled)
    }

    /// Called only after capture stops and all queued buffers have been appended.
    func finish() async throws -> String {
        flushConverterTail()
        converter = nil
        converterInputFormat = nil
        recordingFile = nil
        defer { cleanupTemporaryRecording() }

        // Cancel preview immediately without calling `preview.finish()` (which
        // runs a discarded CoreML `flushRemaining()` pass) and without calling
        // `preview.cleanup()` (which wipes FluidAudio's global ANE buffer cache).
        await preview.cancel()
        guard recordedDuration >= ASRConstants.minimumAudioDurationSeconds else {
            samples.removeAll(keepingCapacity: false)
            return ""
        }

        let decoder: AsrManager
        if let reusableFinalDecoder {
            decoder = reusableFinalDecoder
        } else {
            decoder = AsrManager(models: models)
        }
        var state = TdtDecoderState.make(decoderLayers: models.version.decoderLayers)

        if !spilledToDisk {
            let audioSamples = samples
            samples.removeAll(keepingCapacity: false)
            let result = try await decoder.transcribe(audioSamples, decoderState: &state)
            return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let result = try await decoder.transcribeDiskBacked(recordingURL, decoderState: &state)
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cancel() async {
        await preview.cancel()
        converter = nil
        converterInputFormat = nil
        recordingFile = nil
        samples.removeAll(keepingCapacity: false)
        cleanupTemporaryRecording()
    }

    private func cleanupTemporaryRecording() {
        guard spilledToDisk else { return }
        try? FileManager.default.removeItem(at: recordingURL)
        spilledToDisk = false
    }

    private func recordTargetBuffer(_ buffer: AVAudioPCMBuffer) throws {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let channelData = buffer.floatChannelData else { return }
        totalTargetSamples += frameCount

        if spilledToDisk {
            try recordingFile?.write(from: buffer)
            return
        }

        if samples.count + frameCount <= Self.maxInMemorySamples {
            if samples.isEmpty {
                samples.reserveCapacity(max(Self.initialSampleReserve, frameCount))
            }
            samples.append(contentsOf: UnsafeBufferPointer(start: channelData[0], count: frameCount))
            return
        }

        try spillToDisk(trailingBuffer: buffer)
    }

    private func spillToDisk(trailingBuffer: AVAudioPCMBuffer) throws {
        let file = try AVAudioFile(
            forWriting: recordingURL,
            settings: Self.targetFormat.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        if !samples.isEmpty {
            let chunkFrames = 16_384
            var offset = 0
            while offset < samples.count {
                let count = min(chunkFrames, samples.count - offset)
                guard let chunkBuffer = AVAudioPCMBuffer(
                    pcmFormat: Self.targetFormat,
                    frameCapacity: AVAudioFrameCount(count)
                ), let destination = chunkBuffer.floatChannelData?[0] else {
                    throw ParakeetSessionAudioError.bufferAllocationFailed
                }
                chunkBuffer.frameLength = AVAudioFrameCount(count)
                samples.withUnsafeBufferPointer { source in
                    guard let base = source.baseAddress else { return }
                    memcpy(destination, base.advanced(by: offset), count * MemoryLayout<Float>.stride)
                }
                try file.write(from: chunkBuffer)
                offset += count
            }
            samples.removeAll(keepingCapacity: false)
        }
        try file.write(from: trailingBuffer)
        recordingFile = file
        spilledToDisk = true
    }

    private func resampleToTargetBuffer(_ buffer: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer? {
        let inputFormat = buffer.format
        if inputFormat.channelCount > 2 {
            let fallback = try AudioConverter(targetFormat: Self.targetFormat).resampleBuffer(buffer)
            return try Self.makeTargetBuffer(from: fallback)
        }

        let activeConverter: AVAudioConverter
        if let existing = converter, converterInputFormat == inputFormat {
            activeConverter = existing
        } else {
            guard let created = AVAudioConverter(from: inputFormat, to: Self.targetFormat) else {
                throw ParakeetSessionAudioError.unsupportedInputFormat
            }
            converter = created
            converterInputFormat = inputFormat
            activeConverter = created
        }

        let ratio = Self.targetSampleRate / inputFormat.sampleRate
        let estimatedFrames = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up))
        let capacity = max(64, estimatedFrames + 64)
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: Self.targetFormat,
            frameCapacity: capacity
        ) else {
            throw ParakeetSessionAudioError.bufferAllocationFailed
        }

        let provided = OSAllocatedUnfairLock(initialState: false)
        nonisolated(unsafe) let inputBuffer = buffer
        let inputBlock: AVAudioConverterInputBlock = { _, status in
            let alreadyProvided = provided.withLock { flag -> Bool in
                if flag { return true }
                flag = true
                return false
            }
            if alreadyProvided {
                status.pointee = .noDataNow
                return nil
            }
            status.pointee = .haveData
            return inputBuffer
        }

        var conversionError: NSError?
        let status = activeConverter.convert(
            to: outputBuffer,
            error: &conversionError,
            withInputFrom: inputBlock
        )
        if status == .error {
            throw conversionError ?? ParakeetSessionAudioError.conversionFailed
        }
        return outputBuffer
    }

    private func flushConverterTail() {
        guard let converter else { return }
        guard let tailBuffer = AVAudioPCMBuffer(
            pcmFormat: Self.targetFormat,
            frameCapacity: 512
        ) else { return }

        var conversionError: NSError?
        let status = converter.convert(to: tailBuffer, error: &conversionError) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        if status != .error, tailBuffer.frameLength > 0 {
            try? recordTargetBuffer(tailBuffer)
        }
    }

    private static func makeTargetBuffer(from samples: [Float]) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: AVAudioFrameCount(max(1, samples.count))
        ), let destination = buffer.floatChannelData?[0] else {
            throw ParakeetSessionAudioError.bufferAllocationFailed
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if !samples.isEmpty {
            samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                memcpy(destination, base, samples.count * MemoryLayout<Float>.stride)
            }
        }
        return buffer
    }

    private static func isTargetFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate == targetSampleRate
            && format.channelCount == 1
            && format.commonFormat == .pcmFormatFloat32
            && !format.isInterleaved
    }
}

private enum ParakeetSessionAudioError: LocalizedError {
    case unsupportedInputFormat
    case bufferAllocationFailed
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedInputFormat:
            "Unsupported microphone audio format."
        case .bufferAllocationFailed:
            "Could not allocate an audio buffer for transcription."
        case .conversionFailed:
            "Could not resample microphone audio for transcription."
        }
    }
}

/// Bounded free-list of pre-allocated `AVAudioPCMBuffer` instances so CoreAudio's
/// real-time capture callback copies tap audio without heap allocations.
final class TranscriptionAudioBufferPool: @unchecked Sendable {
    private let format: AVAudioFormat
    private let defaultCapacity: AVAudioFrameCount
    private let maxCount: Int
    private let storage: OSAllocatedUnfairLock<[AVAudioPCMBuffer]>

    init(format: AVAudioFormat, frameCapacity: AVAudioFrameCount, prewarmCount: Int = 8, maxCount: Int = 16) {
        self.format = format
        self.defaultCapacity = max(1, frameCapacity)
        self.maxCount = max(1, maxCount)
        var initial: [AVAudioPCMBuffer] = []
        initial.reserveCapacity(self.maxCount)
        for _ in 0..<min(prewarmCount, self.maxCount) {
            if let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: self.defaultCapacity) {
                initial.append(buffer)
            }
        }
        storage = OSAllocatedUnfairLock(initialState: initial)
    }

    func checkoutCopy(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let requiredFrames = buffer.frameLength
        guard requiredFrames > 0 else { return nil }
        let recycled: AVAudioPCMBuffer? = storage.withLock { freeList in
            guard let index = freeList.lastIndex(where: { $0.frameCapacity >= requiredFrames }) else {
                return nil
            }
            return freeList.remove(at: index)
        }
        let target: AVAudioPCMBuffer
        if let recycled, recycled.format == buffer.format {
            target = recycled
        } else {
            guard let allocated = AVAudioPCMBuffer(
                pcmFormat: buffer.format,
                frameCapacity: max(defaultCapacity, requiredFrames)
            ) else { return nil }
            target = allocated
        }
        target.frameLength = requiredFrames
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let destination = UnsafeMutableAudioBufferListPointer(target.mutableAudioBufferList)
        for (input, output) in zip(source, destination) {
            guard let from = input.mData, let to = output.mData else { return nil }
            memcpy(to, from, Int(input.mDataByteSize))
        }
        return target
    }

    func release(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format == format else { return }
        buffer.frameLength = 0
        storage.withLock { freeList in
            if freeList.count < maxCount {
                freeList.append(buffer)
            }
        }
    }
}

/// The tap creates an independent copy and never mutates it after enqueueing.
/// The session reads/writes it before handing it to FluidAudio for decoding and
/// returns pooled buffers once resampled.
struct TranscriptionAudioBuffer: @unchecked Sendable {
    let pcm: AVAudioPCMBuffer
    private let pool: TranscriptionAudioBufferPool?

    init(pcm: AVAudioPCMBuffer, pool: TranscriptionAudioBufferPool? = nil) {
        self.pcm = pcm
        self.pool = pool
    }

    func recycle() {
        pool?.release(pcm)
    }
}
