@preconcurrency import AVFoundation
import Foundation
import os
import Speech

/// Configures Walkie's recording `AVAudioSession` with `.mixWithOthers` so iOS
/// avoids the ~800 ms media-interruption stall during `setActive(true)` when
/// push-to-talk begins (#560).
enum WalkieRecordingAudioSession {
    #if canImport(AVFAudio) && os(iOS)
    static let recordingCategory: AVAudioSession.Category = .playAndRecord
    static let recordingMode: AVAudioSession.Mode = .spokenAudio
    static let recordingOptions: AVAudioSession.CategoryOptions = [
        .allowBluetoothHFP,
        .defaultToSpeaker,
        .mixWithOthers,
    ]

    static func configureForRecording(activate: Bool = true) {
        WalkieAudioSessionQueue.runAsync {
            let session = AVAudioSession.sharedInstance()
            if session.category != recordingCategory
                || session.mode != recordingMode
                || !session.categoryOptions.contains(.mixWithOthers)
                || !session.categoryOptions.contains(.allowBluetoothHFP)
                || !session.categoryOptions.contains(.defaultToSpeaker) {
                try? session.setCategory(
                    recordingCategory,
                    mode: recordingMode,
                    options: recordingOptions
                )
            }
            if activate {
                try? session.setActive(true)
            }
        }
    }
    #endif
}

/// Accumulates finalized and volatile segments emitted by `SpeechTranscriber`
/// into a single clean, space-normalized transcript for UI display and delivery.
struct SpeechTranscriptAssembler: Sendable, Equatable {
    private(set) var confirmedSegments: [String] = []
    private(set) var volatileText: String = ""

    var confirmedText: String {
        confirmedSegments.joined(separator: " ")
    }

    var combinedText: String {
        [confirmedText, volatileText]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func apply(text: String, isFinal: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            if !trimmed.isEmpty {
                confirmedSegments.append(trimmed)
            }
            volatileText = ""
        } else {
            volatileText = trimmed
        }
    }

    mutating func reset() {
        confirmedSegments.removeAll(keepingCapacity: true)
        volatileText = ""
    }
}

/// Manages Apple's on-device `SpeechAnalyzer` / `SpeechTranscriber` asset
/// availability, reservation, installation, and live streaming sessions.
enum AppleSpeechEngine {
    /// Resolves the best supported locale for `SpeechTranscriber`, preferring
    /// the device's current locale and falling back to US English.
    static func resolveSupportedLocale(preferred: Locale = .current) async -> Locale? {
        guard SpeechTranscriber.isAvailable else { return nil }
        if let matched = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) {
            return matched
        }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US"))
    }

    static func inspectAssets(cache: SpeechModelCache) async -> SpeechModelCache.AssetSnapshot {
        let legacyBytes = cache.legacyStoredBytes
        guard let locale = await resolveSupportedLocale() else {
            return SpeechModelCache.AssetSnapshot(
                installedEntry: nil,
                targetLocaleIdentifier: nil,
                isAvailable: false,
                legacyBytes: legacyBytes
            )
        }
        let transcriber = makeTranscriber(locale: locale)
        let status = await AssetInventory.status(forModules: [transcriber])
        let entry = SpeechModelCache.Entry(localeIdentifier: locale.identifier)
        return SpeechModelCache.AssetSnapshot(
            installedEntry: status == .installed ? entry : nil,
            targetLocaleIdentifier: locale.identifier,
            isAvailable: status != .unsupported,
            legacyBytes: legacyBytes
        )
    }

    static func prepareModel(
        preparation: TranscriptionModelPreparation,
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws -> SpeechModelCache.Entry {
        let localeIdentifier: String
        switch preparation {
        case .loadCached(let entry):
            localeIdentifier = entry.localeIdentifier
        case .download(let identifier):
            localeIdentifier = identifier
        }

        guard SpeechTranscriber.isAvailable else {
            throw TranscriptionModelPreparationError.speechUnavailable
        }
        let preferred = Locale(identifier: localeIdentifier)
        let matchedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: preferred)
        let resolvedLocale: Locale?
        if let matchedLocale {
            resolvedLocale = matchedLocale
        } else {
            resolvedLocale = await resolveSupportedLocale()
        }
        guard let locale = resolvedLocale else {
            throw TranscriptionModelPreparationError.speechUnavailable
        }

        let transcriber = makeTranscriber(locale: locale)
        try Task.checkCancellation()

        await reserveLocaleIfNeeded(locale)
        try Task.checkCancellation()

        let status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .installed:
            break
        case .unsupported:
            throw TranscriptionModelPreparationError.speechUnavailable
        case .supported, .downloading:
            guard case .download = preparation else {
                throw AppleSpeechSessionError.assetNotInstalled
            }
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                let requestProgress = request.progress
                let observation = requestProgress.observe(\.fractionCompleted, options: [.initial, .new]) { observed, _ in
                    progress(observed)
                }
                defer { observation.invalidate() }
                try await withTaskCancellationHandler {
                    try await request.downloadAndInstall()
                } onCancel: {
                    requestProgress.cancel()
                }
            }
        @unknown default:
            throw TranscriptionModelPreparationError.speechUnavailable
        }

        try Task.checkCancellation()
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            throw AppleSpeechSessionError.assetNotInstalled
        }

        // Pre-warm the analyzer pipeline with lingering retention so the first
        // push-to-talk hold starts with minimal latency.
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
        )
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        try? await analyzer.prepareToAnalyze(in: format)

        return SpeechModelCache.Entry(localeIdentifier: locale.identifier)
    }

    static func releaseReservedLocale(identifier: String?) async {
        guard let identifier else { return }
        let locale = Locale(identifier: identifier)
        _ = await AssetInventory.release(reservedLocale: locale)
    }

    static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: []
        )
    }

    private static func reserveLocaleIfNeeded(_ locale: Locale) async {
        let reserved = await AssetInventory.reservedLocales
        if reserved.contains(where: { $0.identifier == locale.identifier }) {
            return
        }
        // Release the oldest reserved locale if we are at Apple's reservation limit.
        if reserved.count >= AssetInventory.maximumReservedLocales, let oldest = reserved.first {
            _ = await AssetInventory.release(reservedLocale: oldest)
        }
        _ = try? await AssetInventory.reserve(locale: locale)
    }
}

/// One hold-to-talk streaming session backed by Apple's `SpeechAnalyzer` and
/// `SpeechTranscriber`. Streams volatile words in real time on the Neural Engine
/// and finalizes quickly when the volume button is released.
actor SpeechAnalyzerSession {
    private static let maxBufferedInputs = 64

    private let locale: Locale
    private let transcriber: SpeechTranscriber
    private let analyzer: SpeechAnalyzer
    private let inputSequence: AsyncStream<AnalyzerInput>
    private let inputContinuation: AsyncStream<AnalyzerInput>.Continuation
    private let onUpdate: @Sendable (TranscriptionStreamUpdate) -> Void

    private var targetFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var assembler = SpeechTranscriptAssembler()
    private var resultsTask: Task<Void, Error>?
    private var hasStarted = false
    private var isFinished = false

    init(
        locale: Locale,
        onUpdate: @escaping @Sendable (TranscriptionStreamUpdate) -> Void
    ) {
        self.locale = locale
        let transcriber = AppleSpeechEngine.makeTranscriber(locale: locale)
        self.transcriber = transcriber
        self.analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .lingering)
        )
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.maxBufferedInputs)
        )
        self.inputSequence = stream
        self.inputContinuation = continuation
        self.onUpdate = onUpdate
    }

    func start(naturalInputFormat: AVAudioFormat) async throws {
        guard !hasStarted else { return }
        #if canImport(AVFAudio) && os(iOS)
        WalkieRecordingAudioSession.configureForRecording(activate: false)
        #endif
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: naturalInputFormat
        ) ?? naturalInputFormat
        targetFormat = format

        try await analyzer.prepareToAnalyze(in: format)

        let transcriber = self.transcriber
        resultsTask = Task { [weak self] in
            for try await result in transcriber.results {
                guard let self else { break }
                let text = String(result.text.characters)
                await self.receiveResult(text: text, isFinal: result.isFinal)
            }
        }

        try await analyzer.start(inputSequence: inputSequence)
        hasStarted = true
    }

    func append(_ audio: TranscriptionAudioBuffer) throws {
        guard hasStarted, !isFinished else {
            audio.recycle()
            return
        }
        let buffer = audio.pcm
        guard buffer.frameLength > 0 else {
            audio.recycle()
            return
        }

        guard let targetFormat else {
            audio.recycle()
            return
        }

        if Self.formatsMatch(buffer.format, targetFormat) {
            // SpeechAnalyzer retains the buffer asynchronously; do not recycle.
            inputContinuation.yield(AnalyzerInput(buffer: buffer))
            return
        }

        defer { audio.recycle() }
        if let converted = try convert(buffer, to: targetFormat), converted.frameLength > 0 {
            inputContinuation.yield(AnalyzerInput(buffer: converted))
        }
    }

    func finish() async throws -> String {
        guard !isFinished else { return assembler.combinedText }
        isFinished = true

        if hasStarted, let targetFormat {
            if let tail = flushConverterTail(to: targetFormat), tail.frameLength > 0 {
                inputContinuation.yield(AnalyzerInput(buffer: tail))
            }
        }
        converter = nil
        converterInputFormat = nil
        inputContinuation.finish()

        if hasStarted {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
            if let resultsTask {
                try await resultsTask.value
            }
        }
        resultsTask = nil
        return assembler.combinedText
    }

    func cancel() async {
        isFinished = true
        converter = nil
        converterInputFormat = nil
        inputContinuation.finish()
        if hasStarted {
            await analyzer.cancelAndFinishNow()
        }
        resultsTask?.cancel()
        _ = try? await resultsTask?.value
        resultsTask = nil
    }

    private func receiveResult(text: String, isFinal: Bool) {
        let previous = assembler
        assembler.apply(text: text, isFinal: isFinal)
        guard assembler != previous else { return }
        onUpdate(TranscriptionStreamUpdate(
            isRecording: false,
            confirmedText: assembler.confirmedText,
            partialText: assembler.volatileText
        ))
    }

    private func convert(
        _ buffer: AVAudioPCMBuffer,
        to destinationFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer? {
        let inputFormat = buffer.format
        let activeConverter: AVAudioConverter
        if let existing = converter, converterInputFormat == inputFormat {
            activeConverter = existing
        } else {
            guard let created = AVAudioConverter(from: inputFormat, to: destinationFormat) else {
                throw AppleSpeechSessionError.unsupportedInputFormat
            }
            converter = created
            converterInputFormat = inputFormat
            activeConverter = created
        }

        let ratio = destinationFormat.sampleRate / max(inputFormat.sampleRate, 1)
        let estimatedFrames = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up))
        let capacity = max(256, estimatedFrames + 64)
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: destinationFormat,
            frameCapacity: capacity
        ) else {
            throw AppleSpeechSessionError.bufferAllocationFailed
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
            throw conversionError ?? AppleSpeechSessionError.conversionFailed
        }
        return outputBuffer
    }

    private func flushConverterTail(to destinationFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let converter else { return nil }
        guard let tailBuffer = AVAudioPCMBuffer(
            pcmFormat: destinationFormat,
            frameCapacity: 512
        ) else { return nil }
        var conversionError: NSError?
        let status = converter.convert(to: tailBuffer, error: &conversionError) { _, outStatus in
            outStatus.pointee = .endOfStream
            return nil
        }
        guard status != .error, tailBuffer.frameLength > 0 else { return nil }
        return tailBuffer
    }

    private static func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }
}

private enum AppleSpeechSessionError: LocalizedError {
    case assetNotInstalled
    case unsupportedInputFormat
    case bufferAllocationFailed
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .assetNotInstalled:
            "Apple's on-device speech model is not installed yet. Download it and retry."
        case .unsupportedInputFormat:
            "Unsupported microphone audio format."
        case .bufferAllocationFailed:
            "Could not allocate an audio buffer for transcription."
        case .conversionFailed:
            "Could not convert microphone audio for transcription."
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
/// The session converts it for `SpeechAnalyzer` and recycles pooled buffers.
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
