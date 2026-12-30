@preconcurrency import AVFoundation
import Foundation
import Observation
import os

#if canImport(AVFAudio)
import AVFAudio
#endif

/// Serializes process-wide `AVAudioSession` category/activation IPC off
/// `@MainActor` so volume-button monitoring (`.ambient`) and recording
/// (`.playAndRecord`) never block UI frames or race each other.
enum WalkieAudioSessionQueue {
    private static let queue = DispatchQueue(
        label: "app.blau.walkie.audio-session",
        qos: .userInitiated
    )

    static func runAsync(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    static func drain() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
        }
    }
}

struct TranscriptionLoadedModel: Sendable, Equatable {
    let cacheEntry: SpeechModelCache.Entry

    var locale: Locale { cacheEntry.locale }
}

struct TranscriptionStreamUpdate: Sendable {
    let isRecording: Bool
    let confirmedText: String
    let partialText: String
}

struct TranscriptionStreamHandle: @unchecked Sendable {
    let run: @Sendable () async throws -> Void
    let stop: @Sendable () async -> Void
    /// Called after recording and its streaming recognizer have both stopped.
    let finalize: @Sendable () async throws -> String?

    init(
        run: @escaping @Sendable () async throws -> Void,
        stop: @escaping @Sendable () async -> Void,
        finalize: @escaping @Sendable () async throws -> String? = { nil }
    ) {
        self.run = run
        self.stop = stop
        self.finalize = finalize
    }
}

private final class TranscriptionStreamUpdates: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: TranscriptionStreamUpdate?

    func store(_ update: TranscriptionStreamUpdate) {
        lock.withLock { latest = update }
    }

    var current: TranscriptionStreamUpdate? {
        lock.withLock { latest }
    }
}

private final class TranscriptionReadiness: @unchecked Sendable {
    enum Outcome: Sendable, Equatable {
        case ready
        case endedBeforeReady
        case failed(String)
        case cancelled
    }

    private let lock = NSLock()
    private var outcome: Outcome?
    private var continuation: CheckedContinuation<Outcome, Never>?

    func wait() async -> Outcome {
        await withCheckedContinuation { continuation in
            let resolved = lock.withLock { () -> Outcome? in
                if let outcome { return outcome }
                self.continuation = continuation
                return nil
            }
            if let resolved { continuation.resume(returning: resolved) }
        }
    }

    func resolve(_ outcome: Outcome) {
        let continuation = lock.withLock { () -> CheckedContinuation<Outcome, Never>? in
            guard self.outcome == nil else { return nil }
            self.outcome = outcome
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: outcome)
    }

    var currentOutcome: Outcome? {
        lock.withLock { outcome }
    }
}

private final class TranscriptionStopRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var operation: (@Sendable () async -> Void)?
    private var completion: TranscriptionStopCompletion?

    func install(_ operation: @escaping @Sendable () async -> Void) {
        lock.withLock { self.operation = operation }
    }

    func stop() async {
        let request = lock.withLock { () -> (
            operation: (@Sendable () async -> Void)?,
            completion: TranscriptionStopCompletion?
        ) in
            if let completion { return (nil, completion) }
            guard let operation else { return (nil, nil) }
            let completion = TranscriptionStopCompletion()
            self.operation = nil
            self.completion = completion
            return (operation, completion)
        }

        if let operation = request.operation {
            await operation()
            request.completion?.resolve()
        } else {
            await request.completion?.wait()
        }
    }
}

private final class TranscriptionStopCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var isComplete = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeImmediately = lock.withLock { () -> Bool in
                guard !isComplete else { return true }
                waiters.append(continuation)
                return false
            }
            if resumeImmediately { continuation.resume() }
        }
    }

    func resolve() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            guard !isComplete else { return [] }
            isComplete = true
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in pending { waiter.resume() }
    }
}

private enum TranscriptionServiceError: LocalizedError {
    case incompleteAsset

    var errorDescription: String? {
        "Apple's on-device speech model is not installed yet. Download it and retry."
    }
}

private final class LazyTranscriptionNetworkObserver: Sendable {
    private let observer = OSAllocatedUnfairLock<TranscriptionNetworkObserver?>(initialState: nil)

    var status: TranscriptionNetworkStatus {
        let active = observer.withLock { current -> TranscriptionNetworkObserver in
            if let current { return current }
            let created = TranscriptionNetworkObserver()
            current = created
            return created
        }
        return active.status
    }
}

@Observable
@MainActor
final class TranscriptionService: @unchecked Sendable {
    typealias AssetInspector = @Sendable () async -> SpeechModelCache.AssetSnapshot
    typealias ModelLoader = @Sendable (
        TranscriptionModelPreparation,
        @escaping @Sendable (Progress) -> Void
    ) async throws -> TranscriptionLoadedModel
    typealias StreamFactory = @MainActor @Sendable (
        TranscriptionLoadedModel,
        @escaping @Sendable (TranscriptionStreamUpdate) -> Void
    ) throws -> TranscriptionStreamHandle
    typealias AssetRemover = @Sendable (String?) async throws -> Void

    var partialText: String = ""
    var finalText: String = ""
    var isTranscribing: Bool = false
    var isModelLoaded: Bool = false
    var isModelLoading: Bool = false
    var modelLoadingProgress: String = ""
    var modelLoadingFraction: Double?
    /// Whether the load in flight prepares an already-installed system asset
    /// rather than downloading one.
    var isLoadingFromCache = false
    var modelErrorMessage: String?

    /// Memoized by `refreshCachedModelState()` so hardware volume-hold checks
    /// stay synchronous and never block gesture handling.
    private(set) var hasCachedModel = false
    private(set) var hasStoredModel = false
    private(set) var cachedModelSize = "Not installed"
    private(set) var localeDisplayName = Locale.current.localizedString(forIdentifier: Locale.current.identifier)
        ?? Locale.current.identifier
    private(set) var legacyCacheBytes: Int64 = 0

    var legacyCacheSizeText: String? {
        guard legacyCacheBytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: legacyCacheBytes, countStyle: .file)
    }

    @ObservationIgnored private var loadedModel: TranscriptionLoadedModel?
    @ObservationIgnored private var modelOperationTask: Task<TranscriptionLoadedModel, Error>?
    @ObservationIgnored private var modelCompletionTask: Task<Bool, Never>?
    @ObservationIgnored private var modelLoadGate = TranscriptionLoadGate()
    @ObservationIgnored private var modelLoadGeneration = 0
    @ObservationIgnored private var modelCancellationRequested = false
    @ObservationIgnored private var modelCancellationMessage: String?

    @ObservationIgnored private var streamStopRelay: TranscriptionStopRelay?
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var streamReadiness: TranscriptionReadiness?
    @ObservationIgnored private var streamUpdates: TranscriptionStreamUpdates?
    @ObservationIgnored private var streamFinalizer: (@Sendable () async throws -> String?)?
    @ObservationIgnored private var transcriptionGeneration = 0
    @ObservationIgnored private var streamStopCompletion: TranscriptionStopCompletion?
    @ObservationIgnored private var audioSessionGeneration: Int?

    @ObservationIgnored private var assetSnapshot: SpeechModelCache.AssetSnapshot?
    @ObservationIgnored private var cacheRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var cacheRefreshGeneration = 0
    @ObservationIgnored private var hasInitiatedCacheRefresh = false

    @ObservationIgnored private let modelCache: SpeechModelCache
    @ObservationIgnored private let assetInspector: AssetInspector
    @ObservationIgnored private let assetRemover: AssetRemover
    @ObservationIgnored private let networkStatusProvider: @Sendable () -> TranscriptionNetworkStatus
    @ObservationIgnored private let modelLoader: ModelLoader
    @ObservationIgnored private let permissionRequest: @Sendable () async -> Bool
    @ObservationIgnored private let streamFactory: StreamFactory
    @ObservationIgnored private let activateAudioSession: @MainActor @Sendable () -> Void
    @ObservationIgnored private let deactivateAudioSession: @MainActor @Sendable () -> Void

    init(deferInitialization: Bool = false) {
        let cache = SpeechModelCache()
        let networkObserver = LazyTranscriptionNetworkObserver()
        modelCache = cache
        assetInspector = {
            await AppleSpeechEngine.inspectAssets(cache: cache)
        }
        assetRemover = { localeIdentifier in
            await AppleSpeechEngine.releaseReservedLocale(identifier: localeIdentifier)
            try cache.removeLegacyParakeetCache()
        }
        networkStatusProvider = { networkObserver.status }
        modelLoader = { preparation, progress in
            let entry = try await AppleSpeechEngine.prepareModel(
                preparation: preparation,
                progress: progress
            )
            return TranscriptionLoadedModel(cacheEntry: entry)
        }
        permissionRequest = { await AVAudioApplication.requestRecordPermission() }
        streamFactory = Self.makeSpeechAnalyzerStream
        activateAudioSession = Self.activateRecordingAudioSession
        deactivateAudioSession = Self.deactivateRecordingAudioSession
        if !deferInitialization {
            refreshCachedModelState()
        }
    }

    init(
        testingCache: SpeechModelCache = SpeechModelCache(),
        assetInspector: AssetInspector? = nil,
        assetRemover: AssetRemover? = nil,
        networkStatus: TranscriptionNetworkStatus = .unmetered,
        modelLoader: @escaping ModelLoader,
        permissionRequest: @escaping @Sendable () async -> Bool,
        streamFactory: @escaping StreamFactory,
        activateAudioSession: @escaping @MainActor @Sendable () -> Void = {},
        deactivateAudioSession: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        modelCache = testingCache
        self.assetInspector = assetInspector ?? {
            SpeechModelCache.AssetSnapshot(
                installedEntry: SpeechModelCache.Entry(localeIdentifier: "en_US"),
                targetLocaleIdentifier: "en_US",
                isAvailable: true,
                legacyBytes: testingCache.legacyStoredBytes
            )
        }
        self.assetRemover = assetRemover ?? { _ in
            try testingCache.removeLegacyParakeetCache()
        }
        networkStatusProvider = { networkStatus }
        self.modelLoader = modelLoader
        self.permissionRequest = permissionRequest
        self.streamFactory = streamFactory
        self.activateAudioSession = activateAudioSession
        self.deactivateAudioSession = deactivateAudioSession
        refreshCachedModelState()
    }

    func refreshCachedModelStateIfNeeded() {
        guard !hasInitiatedCacheRefresh else { return }
        refreshCachedModelState()
    }

    func refreshCachedModelState() {
        hasInitiatedCacheRefresh = true
        cacheRefreshGeneration += 1
        let generation = cacheRefreshGeneration
        let inspect = assetInspector
        cacheRefreshTask = Task.detached(priority: .utility) { [weak self] in
            let snapshot = await inspect()
            await self?.finishCacheRefresh(snapshot: snapshot, generation: generation)
        }
    }

    private func finishCacheRefresh(
        snapshot: SpeechModelCache.AssetSnapshot,
        generation: Int
    ) {
        guard generation == cacheRefreshGeneration else { return }
        assetSnapshot = snapshot
        localeDisplayName = snapshot.localeDisplayName
        hasCachedModel = snapshot.installedEntry != nil
        #if DEBUG
        let legacyBytes = demoLegacyBytes ?? snapshot.legacyBytes
        let installed = demoInstalledOverride ?? (snapshot.installedEntry != nil)
        #else
        let legacyBytes = snapshot.legacyBytes
        let installed = snapshot.installedEntry != nil
        #endif
        legacyCacheBytes = legacyBytes
        applyAssetPresentation(installed: installed, isAvailable: snapshot.isAvailable, legacyBytes: legacyBytes)
    }

    private func applyAssetPresentation(installed: Bool, isAvailable: Bool, legacyBytes: Int64) {
        hasStoredModel = installed || legacyBytes > 0
        if installed {
            cachedModelSize = "Installed (On-Device)"
        } else if !isAvailable {
            cachedModelSize = "Unavailable on this device"
        } else {
            cachedModelSize = "Not installed"
        }
    }

    #if DEBUG
    @ObservationIgnored private var demoInstalledOverride: Bool?
    @ObservationIgnored private var demoLegacyBytes: Int64?

    func applyDemoStoredModel(installed: Bool = true, legacyBytes: Int64 = 0) {
        demoInstalledOverride = installed
        demoLegacyBytes = legacyBytes
        hasCachedModel = installed
        legacyCacheBytes = legacyBytes
        applyAssetPresentation(installed: installed, isAvailable: true, legacyBytes: legacyBytes)
    }
    #endif

    private func resolveAssetSnapshot() async -> SpeechModelCache.AssetSnapshot {
        if !hasInitiatedCacheRefresh {
            refreshCachedModelState()
        }
        if let task = cacheRefreshTask { await task.value }
        return assetSnapshot ?? SpeechModelCache.AssetSnapshot(
            installedEntry: nil,
            targetLocaleIdentifier: nil,
            isAvailable: false,
            legacyBytes: 0
        )
    }

    @discardableResult
    func loadModel(allowRestrictedNetwork: Bool = false) async -> Bool {
        guard !isModelLoaded else { return true }
        if let existing = modelCompletionTask {
            return await waitForModelLoad(existing, generation: modelLoadGeneration)
        }
        let snapshot = await resolveAssetSnapshot()
        guard !isModelLoaded else { return true }
        if let existing = modelCompletionTask {
            return await waitForModelLoad(existing, generation: modelLoadGeneration)
        }
        guard modelLoadGate.begin() else { return false }

        let preparation: TranscriptionModelPreparation
        do {
            preparation = try TranscriptionDownloadPolicy.preparation(
                cachedEntry: snapshot.installedEntry,
                targetLocaleIdentifier: snapshot.isAvailable ? snapshot.targetLocaleIdentifier : nil,
                network: networkStatusProvider(),
                allowRestrictedNetwork: allowRestrictedNetwork
            )
        } catch {
            modelLoadGate.finish()
            modelErrorMessage = error.localizedDescription
            return false
        }

        isModelLoading = true
        modelErrorMessage = nil
        modelLoadingProgress = preparation.isCached
            ? "Preparing on-device speech…"
            : "Downloading on-device speech model…"
        modelLoadingFraction = preparation.isCached ? nil : 0
        isLoadingFromCache = preparation.isCached
        modelLoadGeneration += 1
        modelCancellationRequested = false
        modelCancellationMessage = nil
        let generation = modelLoadGeneration

        let operation = Task { [weak self, modelLoader] in
            try await modelLoader(preparation) { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.updateModelProgress(
                        progress,
                        generation: generation,
                        allowRestrictedNetwork: allowRestrictedNetwork
                    )
                }
            }
        }
        modelOperationTask = operation

        let wasCachedPreparation = preparation.isCached
        let completion = Task { [weak self] in
            let result: Result<TranscriptionLoadedModel, Error>
            do {
                let loaded = try await operation.value
                result = .success(loaded)
            } catch {
                result = .failure(error)
            }
            guard let self else { return false }
            return self.finishModelLoad(
                result,
                generation: generation,
                wasCachedPreparation: wasCachedPreparation
            )
        }
        modelCompletionTask = completion
        return await waitForModelLoad(completion, generation: generation)
    }

    private func waitForModelLoad(_ task: Task<Bool, Never>, generation: Int) async -> Bool {
        await withTaskCancellationHandler {
            let succeeded = await task.value
            return !Task.isCancelled && succeeded
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.requestModelCancellation(
                    generation: generation,
                    message: "Speech model preparation was cancelled. You can retry when ready."
                )
            }
        }
    }

    private func finishModelLoad(
        _ result: Result<TranscriptionLoadedModel, Error>,
        generation: Int,
        wasCachedPreparation: Bool
    ) -> Bool {
        guard generation == modelLoadGeneration else { return false }
        var shouldRefreshCache = true
        defer {
            modelOperationTask = nil
            modelCompletionTask = nil
            modelLoadGate.finish()
            isModelLoading = false
            modelLoadingProgress = ""
            modelLoadingFraction = nil
            isLoadingFromCache = false
            modelCancellationRequested = false
            modelCancellationMessage = nil
            if shouldRefreshCache {
                refreshCachedModelState()
            }
        }

        if modelCancellationRequested {
            modelErrorMessage = modelCancellationMessage
                ?? "Speech model preparation was cancelled. You can retry when ready."
            return false
        }

        switch result {
        case .success(let loaded):
            loadedModel = loaded
            isModelLoaded = true
            hasCachedModel = true
            hasStoredModel = true
            cachedModelSize = "Installed (On-Device)"
            if wasCachedPreparation {
                shouldRefreshCache = false
            }
            return true
        case .failure(let error):
            if error is CancellationError {
                modelErrorMessage = modelCancellationMessage
                    ?? "Speech model preparation was cancelled. You can retry when ready."
            } else if let serviceError = error as? TranscriptionServiceError {
                modelErrorMessage = serviceError.localizedDescription
                hasCachedModel = false
            } else {
                modelErrorMessage = "Speech model preparation failed: \(error.localizedDescription)"
            }
            return false
        }
    }

    private func updateModelProgress(
        _ progress: Progress,
        generation: Int,
        allowRestrictedNetwork: Bool
    ) {
        guard generation == modelLoadGeneration, !modelCancellationRequested else { return }
        if !allowRestrictedNetwork,
           [.offline, .expensive, .constrained].contains(networkStatusProvider()) {
            requestModelCancellation(
                generation: generation,
                message: "The speech-model download stopped because the network became unavailable or restricted. Connect to Wi-Fi or choose Use Cellular to retry."
            )
            return
        }
        let fraction = progress.fractionCompleted
        modelLoadingFraction = fraction.isFinite ? min(max(fraction, 0), 1) : nil
        modelLoadingProgress = fraction.isFinite && fraction > 0
            ? "Downloading speech model… \(Int(fraction * 100))%"
            : "Downloading on-device speech model…"
    }

    func cancelModelLoad(message: String = "Speech model download was cancelled.") {
        requestModelCancellation(generation: modelLoadGeneration, message: message)
    }

    private func requestModelCancellation(generation: Int, message: String) {
        guard generation == modelLoadGeneration,
              modelCompletionTask != nil,
              !modelCancellationRequested else { return }
        modelCancellationRequested = true
        modelCancellationMessage = message
        modelLoadingProgress = "Cancelling speech-model load…"
        modelLoadingFraction = nil
        modelOperationTask?.cancel()
    }

    @discardableResult
    func start(allowRestrictedNetwork: Bool = false) async -> Bool {
        guard streamStopCompletion == nil else { return false }
        guard !isTranscribing else { return true }
        guard streamTask == nil else { return false }
        transcriptionGeneration += 1
        let generation = transcriptionGeneration

        // Clear the previous cycle's transcript up front so a failed start can
        // never leak stale words into the next release.
        partialText = ""
        finalText = ""
        modelErrorMessage = nil

        if !isModelLoaded {
            guard await loadModel(allowRestrictedNetwork: allowRestrictedNetwork) else { return false }
        }
        guard generation == transcriptionGeneration,
              !Task.isCancelled,
              let loadedModel else { return false }

        guard await permissionRequest() else {
            guard generation == transcriptionGeneration else { return false }
            modelErrorMessage = "Microphone access was not granted. Enable microphone access in Settings and retry."
            return false
        }
        guard generation == transcriptionGeneration, !Task.isCancelled else { return false }

        activateAudioSession()
        audioSessionGeneration = generation

        let readiness = TranscriptionReadiness()
        let stopRelay = TranscriptionStopRelay()
        let updates = TranscriptionStreamUpdates()
        let update: @Sendable (TranscriptionStreamUpdate) -> Void = { [weak self] update in
            updates.store(update)
            if update.isRecording { readiness.resolve(.ready) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard generation == self.transcriptionGeneration else {
                    if update.isRecording { await stopRelay.stop() }
                    return
                }
                if let latest = updates.current {
                    if self.finalText != latest.confirmedText {
                        self.finalText = latest.confirmedText
                    }
                    if self.partialText != latest.partialText {
                        self.partialText = latest.partialText
                    }
                }
            }
        }

        let handle: TranscriptionStreamHandle
        do {
            handle = try streamFactory(loadedModel, update)
        } catch {
            modelErrorMessage = "Could not prepare transcription: \(error.localizedDescription)"
            deactivateAudioSessionIfOwned(by: generation)
            return false
        }
        stopRelay.install(handle.stop)
        streamStopRelay = stopRelay
        streamReadiness = readiness
        streamUpdates = updates
        streamFinalizer = handle.finalize

        let task = Task { [weak self] in
            do {
                try await handle.run()
                readiness.resolve(.endedBeforeReady)
                self?.streamDidEnd(generation: generation, readiness: readiness, error: nil)
            } catch is CancellationError {
                readiness.resolve(.cancelled)
                self?.streamDidEnd(generation: generation, readiness: readiness, error: nil)
            } catch {
                readiness.resolve(.failed(error.localizedDescription))
                self?.streamDidEnd(generation: generation, readiness: readiness, error: error)
            }
        }
        streamTask = task

        let outcome = await withTaskCancellationHandler {
            await readiness.wait()
        } onCancel: {
            Task { @MainActor [weak self] in
                await self?.stopStreamIfCurrent(generation: generation)
            }
        }

        switch outcome {
        case .ready:
            guard generation == transcriptionGeneration,
                  streamReadiness === readiness,
                  streamTask != nil else { return false }
            isTranscribing = true
            return true
        case .endedBeforeReady:
            if generation == transcriptionGeneration, modelErrorMessage == nil {
                modelErrorMessage = "Could not start transcription because microphone recording did not become ready."
            }
            return false
        case .failed(let message):
            if generation == transcriptionGeneration {
                modelErrorMessage = "Could not start transcription: \(message)"
            }
            return false
        case .cancelled:
            return false
        }
    }

    private func streamDidEnd(
        generation: Int,
        readiness: TranscriptionReadiness,
        error: Error?
    ) {
        guard generation == transcriptionGeneration, streamReadiness === readiness else { return }
        let wasReady = readiness.currentOutcome == .ready
        transcriptionGeneration += 1
        finalText = ""
        partialText = ""
        streamStopRelay = nil
        streamTask = nil
        streamReadiness = nil
        streamUpdates = nil
        streamFinalizer = nil
        isTranscribing = false
        deactivateAudioSessionIfOwned(by: generation)
        if let error {
            modelErrorMessage = wasReady
                ? "Transcription stopped: \(error.localizedDescription)"
                : "Could not start transcription: \(error.localizedDescription)"
        } else if wasReady {
            modelErrorMessage = "Transcription stopped unexpectedly."
        } else {
            modelErrorMessage = "Could not start transcription because microphone recording did not become ready."
        }
    }

    private func stopStreamIfCurrent(generation: Int) async {
        guard generation == transcriptionGeneration else { return }
        await stop()
    }

    func removeCachedModel() async {
        await stop()
        let localeIdentifier = loadedModel?.cacheEntry.localeIdentifier
            ?? assetSnapshot?.installedEntry?.localeIdentifier
        loadedModel = nil
        isModelLoaded = false
        cacheRefreshGeneration += 1
        cacheRefreshTask?.cancel()
        cacheRefreshTask = nil
        do {
            try await assetRemover(localeIdentifier)
            modelErrorMessage = nil
            finishCacheRefresh(
                snapshot: SpeechModelCache.AssetSnapshot(
                    installedEntry: nil,
                    targetLocaleIdentifier: assetSnapshot?.targetLocaleIdentifier,
                    isAvailable: assetSnapshot?.isAvailable ?? true,
                    legacyBytes: 0
                ),
                generation: cacheRefreshGeneration
            )
            // Re-inspect asynchronously in case iOS retains the system-shared
            // asset for another app on the device.
            refreshCachedModelState()
        } catch {
            modelErrorMessage = "Could not clean up speech storage: \(error.localizedDescription)"
            refreshCachedModelState()
        }
    }

    func removeLegacyParakeetCache() async {
        do {
            try modelCache.removeLegacyParakeetCache()
            legacyCacheBytes = 0
            refreshCachedModelState()
        } catch {
            modelErrorMessage = "Could not remove legacy speech files: \(error.localizedDescription)"
            refreshCachedModelState()
        }
    }

    func stop() async {
        if let streamStopCompletion {
            await streamStopCompletion.wait()
            return
        }
        let completion = TranscriptionStopCompletion()
        streamStopCompletion = completion
        let stoppedGeneration = transcriptionGeneration
        transcriptionGeneration += 1
        let stopGeneration = transcriptionGeneration
        isTranscribing = false

        if modelCompletionTask != nil {
            cancelModelLoad()
            if let completion = modelCompletionTask { _ = await completion.value }
        }

        let readiness = streamReadiness
        let stopRelay = streamStopRelay
        let task = streamTask
        let updates = streamUpdates
        let finalizer = streamFinalizer
        let wasReady = readiness?.currentOutcome == .ready
        streamReadiness = nil
        streamStopRelay = nil
        streamTask = nil
        streamUpdates = nil
        streamFinalizer = nil
        readiness?.resolve(.cancelled)
        task?.cancel()
        await stopRelay?.stop()
        if let task { await task.value }
        if wasReady {
            if let latest = updates?.current {
                finalText = latest.confirmedText
                partialText = latest.partialText
            }
            do {
                if let text = try await finalizer?() {
                    finalText = text
                    partialText = ""
                }
            } catch {
                finalText = ""
                partialText = ""
                modelErrorMessage = "Could not finish transcription: \(error.localizedDescription)"
            }
        }
        if stopGeneration == transcriptionGeneration {
            deactivateAudioSessionIfOwned(by: stoppedGeneration)
        }
        if streamStopCompletion === completion {
            streamStopCompletion = nil
        }
        completion.resolve()
    }

    private func deactivateAudioSessionIfOwned(by generation: Int) {
        guard audioSessionGeneration == generation else { return }
        audioSessionGeneration = nil
        deactivateAudioSession()
    }

    /// Returns the best-effort full transcript captured during the most
    /// recent `start()/stop()` cycle. Call after `stop()` returns.
    var combinedText: String {
        [finalText, partialText]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeSpeechAnalyzerStream(
        loaded: TranscriptionLoadedModel,
        update: @escaping @Sendable (TranscriptionStreamUpdate) -> Void
    ) throws -> TranscriptionStreamHandle {
        let microphone = SpeechAnalyzerMicrophone(locale: loaded.locale, update: update)
        return TranscriptionStreamHandle(
            run: { try await microphone.run() },
            stop: { await microphone.stop() },
            finalize: { try await microphone.finalize() }
        )
    }

    // MARK: - AVAudioSession (iOS only)

    private static func activateRecordingAudioSession() {
        #if canImport(AVFAudio) && os(iOS)
        WalkieAudioSessionQueue.runAsync {
            let session = AVAudioSession.sharedInstance()
            // Keep an output route while recording so Walkie's volume-button hold
            // detector still receives outputVolume auto-repeats, while `.spokenAudio`
            // engages iOS AGC and voice tuning instead of raw `.measurement` gain.
            try? session.setCategory(
                .playAndRecord,
                mode: .spokenAudio,
                options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers]
            )
            try? session.setActive(true)
        }
        #endif
    }

    private static func deactivateRecordingAudioSession() {
        #if canImport(AVFAudio) && os(iOS)
        WalkieAudioSessionQueue.runAsync {
            try? AVAudioSession.sharedInstance().setActive(
                false,
                options: .notifyOthersOnDeactivation
            )
        }
        #endif
    }
}

/// Owns one live `AVAudioEngine` -> `SpeechAnalyzerSession` recording off
/// `@MainActor` so capture startup and real-time audio conversion stay off UI frames.
private actor SpeechAnalyzerMicrophone {
    private static let tapBufferSize: AVAudioFrameCount = 2048
    private static let maxBufferedTapChunks = 64

    private let update: @Sendable (TranscriptionStreamUpdate) -> Void
    private let session: SpeechAnalyzerSession
    private let engine = AVAudioEngine()
    private var input: AsyncThrowingStream<TranscriptionAudioBuffer, Error>.Continuation?
    private var forwardingTask: Task<Void, Error>?
    private var hasTap = false
    private var isStopped = false
    private var captureError: Error?

    init(
        locale: Locale,
        update: @escaping @Sendable (TranscriptionStreamUpdate) -> Void
    ) {
        self.session = SpeechAnalyzerSession(locale: locale, onUpdate: update)
        self.update = update
    }

    func run() async throws {
        do {
            try Task.checkCancellation()
            await WalkieAudioSessionQueue.drain()
            try Task.checkCancellation()
            guard !isStopped else { throw CancellationError() }

            let node = engine.inputNode
            let format = node.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw SpeechMicrophoneError.invalidInputFormat
            }

            try await session.start(naturalInputFormat: format)
            try Task.checkCancellation()
            guard !isStopped else { throw CancellationError() }

            let (buffers, continuation) = AsyncThrowingStream<TranscriptionAudioBuffer, Error>.makeStream(
                bufferingPolicy: .bufferingNewest(Self.maxBufferedTapChunks)
            )
            input = continuation
            forwardingTask = Task { [session] in
                for try await buffer in buffers {
                    try await session.append(buffer)
                }
            }

            let pool = TranscriptionAudioBufferPool(
                format: format,
                frameCapacity: Self.tapBufferSize,
                prewarmCount: 8,
                maxCount: 16
            )
            node.installTap(onBus: 0, bufferSize: Self.tapBufferSize, format: format) { buffer, _ in
                guard buffer.frameLength > 0 else { return }
                guard let copy = pool.checkoutCopy(of: buffer) else {
                    continuation.finish(throwing: SpeechMicrophoneError.bufferCopyFailed)
                    return
                }
                continuation.yield(TranscriptionAudioBuffer(pcm: copy, pool: pool))
            }
            hasTap = true
            engine.prepare()
            try engine.start()
            update(TranscriptionStreamUpdate(isRecording: true, confirmedText: "", partialText: ""))
            try await forwardingTask?.value
        } catch {
            captureError = error
            await stop()
            await session.cancel()
            throw error
        }
    }

    func stop() async {
        isStopped = true
        engine.stop()
        if hasTap {
            engine.inputNode.removeTap(onBus: 0)
            hasTap = false
        }
        input?.finish()
        input = nil
        _ = try? await forwardingTask?.value
        forwardingTask = nil
    }

    func finalize() async throws -> String {
        do {
            if let captureError { throw captureError }
            return try await session.finish()
        } catch {
            await session.cancel()
            throw error
        }
    }
}

private enum SpeechMicrophoneError: LocalizedError {
    case invalidInputFormat
    case bufferCopyFailed

    var errorDescription: String? {
        switch self {
        case .invalidInputFormat: "The microphone has no available audio input."
        case .bufferCopyFailed: "Could not retain the microphone audio for transcription."
        }
    }
}

/// Returns owned PCM storage so asynchronous transcription never reads reused tap memory.
nonisolated func copyTranscriptionBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
    guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
    copy.frameLength = buffer.frameLength
    let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
    let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
    for (input, output) in zip(source, destination) {
        guard let from = input.mData, let to = output.mData else { return nil }
        memcpy(to, from, Int(input.mDataByteSize))
    }
    return copy
}
