import Foundation
@preconcurrency import AVFoundation
import Testing
@testable import Walkie

@Suite("Transcription model lifecycle", .serialized)
@MainActor
struct TranscriptionLifecycleTests {
    @Test("first run blocks offline and restricted transfers until explicit override")
    func firstRunNetworkPolicy() throws {
        #expect(throws: TranscriptionModelPreparationError.offline) {
            try TranscriptionDownloadPolicy.preparation(
                cachedEntry: nil,
                targetLocaleIdentifier: "en_US",
                network: .offline,
                allowRestrictedNetwork: false
            )
        }
        #expect(throws: TranscriptionModelPreparationError.expensiveNetwork) {
            try TranscriptionDownloadPolicy.preparation(
                cachedEntry: nil,
                targetLocaleIdentifier: "en_US",
                network: .expensive,
                allowRestrictedNetwork: false
            )
        }
        #expect(throws: TranscriptionModelPreparationError.constrainedNetwork) {
            try TranscriptionDownloadPolicy.preparation(
                cachedEntry: nil,
                targetLocaleIdentifier: "en_US",
                network: .constrained,
                allowRestrictedNetwork: false
            )
        }
        #expect(throws: TranscriptionModelPreparationError.speechUnavailable) {
            try TranscriptionDownloadPolicy.preparation(
                cachedEntry: nil,
                targetLocaleIdentifier: nil,
                network: .unmetered,
                allowRestrictedNetwork: false
            )
        }
        #expect(try TranscriptionDownloadPolicy.preparation(
            cachedEntry: nil,
            targetLocaleIdentifier: "en_US",
            network: .expensive,
            allowRestrictedNetwork: true
        ) == .download(localeIdentifier: "en_US"))
    }

    @Test("an installed on-device speech asset loads while offline")
    func installedAssetDoesNotRequireNetwork() throws {
        let entry = SpeechModelCache.Entry(localeIdentifier: "en_US")
        #expect(try TranscriptionDownloadPolicy.preparation(
            cachedEntry: entry,
            targetLocaleIdentifier: "en_US",
            network: .offline,
            allowRestrictedNetwork: false
        ) == .loadCached(entry))
    }

    @Test("speech transcript assembler merges final segments and replaces volatile text")
    func transcriptAssemblerMergesFinalAndVolatile() {
        var assembler = SpeechTranscriptAssembler()
        assembler.apply(text: "git stash", isFinal: false)
        #expect(assembler.confirmedText.isEmpty)
        #expect(assembler.volatileText == "git stash")
        #expect(assembler.combinedText == "git stash")

        assembler.apply(text: "git status", isFinal: true)
        #expect(assembler.confirmedText == "git status")
        #expect(assembler.volatileText.isEmpty)
        #expect(assembler.combinedText == "git status")

        assembler.apply(text: "  --short  ", isFinal: false)
        #expect(assembler.combinedText == "git status --short")

        assembler.apply(text: "   ", isFinal: true)
        #expect(assembler.confirmedText == "git status")
        #expect(assembler.volatileText.isEmpty)

        assembler.apply(text: "--short", isFinal: true)
        #expect(assembler.combinedText == "git status --short")

        assembler.reset()
        #expect(assembler.combinedText.isEmpty)
    }

    @Test("legacy Parakeet cache is detected and removable without touching unrelated files")
    func legacyParakeetCacheCleanup() throws {
        let fixture = try LegacyCacheFixture(includeParakeetFiles: true)
        defer { fixture.remove() }
        let sibling = fixture.documents.appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: sibling)

        #expect(fixture.cache.legacyStoredBytes > 0)
        try fixture.cache.removeLegacyParakeetCache()
        #expect(fixture.cache.legacyStoredBytes == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.cache.legacyParakeetFolder.path))
        #expect(FileManager.default.fileExists(atPath: sibling.path))
    }

    @Test("cancelled downloads release the single-flight gate for an explicit retry")
    func duplicateLoadGate() {
        var gate = TranscriptionLoadGate()
        let first = gate.begin()
        let duplicate = gate.begin()
        #expect(first)
        #expect(!duplicate)
        gate.cancel()
        let retry = gate.begin()
        #expect(retry)
    }

    @Test("legacy Parakeet files surface in storage state and clear cleanly on removal")
    func legacyParakeetStorageState() async throws {
        let fixture = try LegacyCacheFixture(includeParakeetFiles: true)
        defer { fixture.remove() }
        let service = TranscriptionService(
            testingCache: fixture.cache,
            assetInspector: {
                SpeechModelCache.AssetSnapshot(
                    installedEntry: nil,
                    targetLocaleIdentifier: "en_US",
                    isAvailable: true,
                    legacyBytes: fixture.cache.legacyStoredBytes
                )
            },
            modelLoader: { _, _ in throw TestFailure.unexpectedDownload },
            permissionRequest: { false },
            streamFactory: { _, _ in throw TestFailure.unexpectedDownload }
        )
        await waitUntil { service.legacyCacheBytes > 0 }
        #expect(!service.hasCachedModel)
        #expect(service.hasStoredModel)
        #expect(service.legacyCacheSizeText != nil)

        await service.removeLegacyParakeetCache()
        await waitUntil { service.legacyCacheBytes == 0 && !service.hasStoredModel }
        #expect(service.legacyCacheSizeText == nil)
    }

    @Test("audio handed to the recognizer owns its samples after the tap is reused")
    func microphoneBufferOwnership() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let original = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        original.frameLength = 4
        for channel in 0..<2 {
            for frame in 0..<4 { original.floatChannelData![channel][frame] = Float(channel * 4 + frame) }
        }
        let copy = try #require(copyTranscriptionBuffer(original))
        original.floatChannelData![0][0] = 99
        original.floatChannelData![1][3] = 99
        #expect(copy.frameLength == 4)
        #expect(copy.format == format)
        #expect(copy.floatChannelData![0][0] == 0)
        #expect(copy.floatChannelData![1][3] == 7)
    }

    @Test("service model loading is single-flight for concurrent callers")
    func serviceModelLoadIsSingleFlight() async throws {
        let entry = SpeechModelCache.Entry(localeIdentifier: "en_US")
        let loader = ControlledModelLoader(entry: entry)
        let service = makeService(loader: loader)

        let first = Task { await service.loadModel() }
        let second = Task { await service.loadModel() }
        await loader.waitForLoadCount(1)
        #expect(await loader.loadCount == 1)
        await loader.releaseNext()

        #expect(await first.value)
        #expect(await second.value)
        #expect(service.isModelLoaded)
        #expect(!service.isModelLoading)
    }

    @Test("caller cancellation owns cleanup and blocks retry overlap")
    func serviceModelLoadCancellation() async throws {
        let entry = SpeechModelCache.Entry(localeIdentifier: "en_US")
        let loader = ControlledModelLoader(entry: entry)
        let service = makeService(loader: loader)

        let first = Task { await service.loadModel() }
        await loader.waitForLoadCount(1)
        first.cancel()
        await waitUntil { service.modelLoadingProgress.contains("Cancelling") }

        let overlappingRetry = Task { await service.loadModel() }
        await Task.yield()
        #expect(await loader.loadCount == 1)
        #expect(service.isModelLoading)

        await loader.releaseNext()
        #expect(!(await first.value))
        #expect(!(await overlappingRetry.value))
        #expect(!service.isModelLoading)
        #expect(!service.isModelLoaded)

        let retry = Task { await service.loadModel() }
        await loader.waitForLoadCount(2)
        #expect(await loader.loadCount == 2)
        await loader.releaseNext()
        #expect(await retry.value)
        #expect(service.isModelLoaded)
    }

    @Test("start returns only after the owned stream reports recording ready")
    func recordingReadinessAndStop() async throws {
        let stream = ControlledStream(behavior: .readyUntilStopped)
        let service = makeService(stream: stream)

        #expect(await service.start())
        #expect(service.isTranscribing)
        #expect(stream.runCount == 1)

        await service.stop()
        #expect(!service.isTranscribing)
        #expect(stream.stopCount == 1)
    }

    @Test("live hypotheses replace displayed text before release and cannot overwrite final text")
    func liveHypothesesUpdateDuringRecording() async throws {
        let updates = UpdateBox()
        let service = makeService(updates: updates, finalize: { "git status --short" })
        #expect(await service.start())
        let publish = try #require(updates.update)
        publish(TranscriptionStreamUpdate(isRecording: false, confirmedText: "", partialText: "git stash"))
        await waitUntil { service.combinedText == "git stash" }
        #expect(service.isTranscribing)
        publish(TranscriptionStreamUpdate(isRecording: false, confirmedText: "", partialText: "git status"))
        await waitUntil { service.combinedText == "git status" }
        #expect(service.isTranscribing)

        await service.stop()
        #expect(service.combinedText == "git status --short")
        publish(TranscriptionStreamUpdate(isRecording: false, confirmedText: "", partialText: "late preview"))
        await Task.yield()
        #expect(service.combinedText == "git status --short")
        #expect(!service.isTranscribing)
    }

    @Test("release retains transcript callbacks still waiting to update the UI")
    func releaseRetainsQueuedTranscript() async throws {
        let updates = UpdateBox()
        let service = makeService(updates: updates)

        #expect(await service.start())
        updates.update?(TranscriptionStreamUpdate(
            isRecording: true,
            confirmedText: "run the",
            partialText: "tests"
        ))
        // Deliberately do not yield to the callback's main-actor task.
        await service.stop()
        #expect(service.combinedText == "run the tests")
    }

    @Test("release decodes short recordings even before a streaming transcript exists")
    func releaseFinalizesShortRecording() async throws {
        let stream = ControlledStream(behavior: .readyUntilStopped)
        let service = makeService(stream: stream, finalize: {
            #expect(stream.stopCount == 1)
            #expect(stream.hasFinishedRunning)
            return "ship it"
        })

        #expect(await service.start())
        #expect(service.combinedText.isEmpty)
        await service.stop()
        #expect(service.combinedText == "ship it")
        #expect(service.partialText.isEmpty)
        #expect(service.modelErrorMessage == nil)
    }

    @Test("release waits for final words and prevents overlapping recording or stop")
    func releaseWaitsForFinalDecode() async throws {
        let updates = UpdateBox()
        let finalizer = ControlledFinalizer()
        let service = makeService(
            updates: updates,
            finalize: { await finalizer.finish() }
        )

        #expect(await service.start())
        updates.update?(TranscriptionStreamUpdate(
            isRecording: true,
            confirmedText: "run the",
            partialText: "unit"
        ))
        let stopProbe = ControlledCallProbe()
        let stop = Task {
            await service.stop()
            stopProbe.markReturned()
        }
        await finalizer.waitUntilRequested()
        #expect(!stopProbe.didReturn)
        #expect(!(await service.start()))
        #expect(service.combinedText == "run the unit")

        let secondStopEntered = ControlledSignal()
        let secondStopProbe = ControlledCallProbe()
        let secondStop = Task {
            secondStopEntered.signal()
            await service.stop()
            secondStopProbe.markReturned()
        }
        await secondStopEntered.wait()
        #expect(!secondStopProbe.didReturn)
        #expect(await finalizer.callCount == 1)

        updates.update?(TranscriptionStreamUpdate(
            isRecording: false,
            confirmedText: "run the",
            partialText: "unit tes"
        ))
        await finalizer.resolve("run the unit tests")
        await stop.value
        await secondStop.value
        #expect(service.combinedText == "run the unit tests")
        #expect(service.partialText.isEmpty)
        #expect(secondStopProbe.didReturn)
        #expect(await finalizer.callCount == 1)
    }

    @Test("failed final decoding cannot send an incomplete command")
    func finalDecodeFailureClearsIncompleteCommand() async throws {
        let updates = UpdateBox()
        let service = makeService(updates: updates, finalize: {
            throw TestFailure.finalDecodeFailed
        })

        #expect(await service.start())
        updates.update?(TranscriptionStreamUpdate(
            isRecording: true,
            confirmedText: "remove the",
            partialText: ""
        ))
        await service.stop()
        #expect(service.combinedText.isEmpty)
        #expect(service.modelErrorMessage?.contains("Could not finish transcription") == true)
    }

    @Test("unexpected stream exits discard incomplete commands", arguments: [false, true])
    func unexpectedStreamExitClearsIncompleteCommand(throwsError: Bool) async throws {
        let stream = ControlledStream(behavior: .readyUntilStopped)
        let updates = UpdateBox()
        let service = makeService(stream: stream, updates: updates, finalize: {
            Issue.record("A failed stream must not finalize an incomplete recording")
            return "incomplete command"
        })

        #expect(await service.start())
        updates.update?(TranscriptionStreamUpdate(
            isRecording: true,
            confirmedText: "remove the",
            partialText: ""
        ))
        await waitUntil { service.combinedText == "remove the" }
        stream.endUnexpectedly(throwsError: throwsError)
        await waitUntil { service.modelErrorMessage != nil }
        #expect(!service.isTranscribing)
        #expect(service.combinedText.isEmpty)

        updates.update?(TranscriptionStreamUpdate(
            isRecording: false,
            confirmedText: "remove the",
            partialText: "old"
        ))
        await service.stop()
        #expect(service.combinedText.isEmpty)
        #expect(service.modelErrorMessage?.contains("Transcription stopped") == true)
    }

    @Test("releasing before microphone readiness never finalizes old audio")
    func releaseBeforeReadinessSkipsFinalDecode() async throws {
        let stream = ControlledStream(behavior: .waitWithoutReadiness)
        let service = makeService(stream: stream, finalize: {
            Issue.record("An unstarted recording must not finalize a previous audio buffer")
            return "stale audio"
        })

        let start = Task { await service.start() }
        await stream.waitUntilRunning()
        await service.stop()
        #expect(!(await start.value))
        #expect(service.combinedText.isEmpty)
    }

    @Test("denied microphone permission never starts a stream")
    func deniedMicrophonePermission() async throws {
        let stream = ControlledStream(behavior: .readyUntilStopped)
        let service = makeService(permission: { false }, stream: stream)

        #expect(!(await service.start()))
        #expect(!service.isTranscribing)
        #expect(stream.runCount == 0)
        #expect(service.modelErrorMessage?.contains("Microphone access") == true)
    }

    @Test("a normally returning stream is not mistaken for readiness")
    func streamReturnBeforeReadiness() async throws {
        let stream = ControlledStream(behavior: .returnBeforeReady)
        let service = makeService(stream: stream)

        #expect(!(await service.start()))
        #expect(!service.isTranscribing)
        #expect(service.modelErrorMessage?.contains("did not become ready") == true)
    }

    @Test("stopping while permission is pending prevents a late stream start")
    func earlyStopDuringPermission() async throws {
        let permission = ControlledPermission()
        let stream = ControlledStream(behavior: .readyUntilStopped)
        let service = makeService(
            permission: { await permission.request() },
            stream: stream
        )

        let start = Task { await service.start() }
        await permission.waitUntilRequested()
        await service.stop()
        await permission.resolve(true)

        #expect(!(await start.value))
        #expect(stream.runCount == 0)
        #expect(!service.isTranscribing)
    }

    @Test("stopping before the stream readiness callback cancels the owned stream")
    func earlyStopDuringStreamStart() async throws {
        let stream = ControlledStream(behavior: .waitWithoutReadiness)
        let service = makeService(stream: stream)

        let start = Task { await service.start() }
        await stream.waitUntilRunning()
        await service.stop()

        #expect(!(await start.value))
        #expect(stream.stopCount == 1)
        #expect(!service.isTranscribing)
    }

    @Test("start fails and concurrent stop waits while teardown is owned")
    func startDuringStopDoesNotOverlapReplacement() async throws {
        let audioSession = ControlledAudioSession()
        let stream = ControlledStream(behavior: .readyUntilStopped, blocksStop: true)
        let service = makeService(stream: stream, audioSession: audioSession)

        #expect(await service.start())
        #expect(service.isTranscribing)
        #expect(audioSession.activationCount == 1)

        let stop = Task { await service.stop() }
        await stream.waitUntilStopRequested()
        #expect(!service.isTranscribing)

        let overlappingStart = await service.start()
        #expect(!overlappingStart)
        #expect(stream.runCount == 1)
        #expect(stream.stopCount == 1)
        #expect(audioSession.activationCount == 1)
        #expect(audioSession.deactivationCount == 0)

        let secondStopEntered = ControlledSignal()
        let secondStopProbe = ControlledCallProbe()
        let secondStop = Task {
            secondStopEntered.signal()
            await service.stop()
            secondStopProbe.markReturned()
        }
        await secondStopEntered.wait()
        #expect(!secondStopProbe.didReturn)
        #expect(stream.stopCount == 1)

        stream.releaseStop()
        await stop.value
        await secondStop.value
        #expect(!service.isTranscribing)
        #expect(secondStopProbe.didReturn)
        #expect(audioSession.deactivationCount == 1)
    }

    @Test("cached-model removal waits for active stream teardown")
    func removalWaitsForStopCompletion() async throws {
        let stream = ControlledStream(behavior: .readyUntilStopped, blocksStop: true)
        let assetState = ControlledAssetState(installed: true)
        let service = TranscriptionService(
            assetInspector: { await assetState.snapshot() },
            assetRemover: { _ in await assetState.setInstalled(false) },
            modelLoader: { preparation, _ in
                guard case .loadCached(let cached) = preparation else {
                    throw TestFailure.unexpectedDownload
                }
                return TranscriptionLoadedModel(cacheEntry: cached)
            },
            permissionRequest: { true },
            streamFactory: { _, update in
                TranscriptionStreamHandle(
                    run: { try await stream.run(update: update) },
                    stop: { await stream.stop() }
                )
            }
        )

        #expect(await service.start())
        let stop = Task { await service.stop() }
        await stream.waitUntilStopRequested()

        let removalEntered = ControlledSignal()
        let removalProbe = ControlledCallProbe()
        let removal = Task {
            removalEntered.signal()
            await service.removeCachedModel()
            removalProbe.markReturned()
        }
        await removalEntered.wait()
        #expect(!removalProbe.didReturn)
        #expect(service.hasCachedModel)

        stream.releaseStop()
        await stop.value
        await removal.value
        #expect(removalProbe.didReturn)
        #expect(!service.hasCachedModel)
    }

    @Test("a failed start clears the previous transcript instead of leaking it")
    func failedStartClearsStaleTranscript() async throws {
        let permission = PermissionGate()
        let updates = UpdateBox()
        let stream = ControlledStream(behavior: .readyUntilStopped)
        let service = makeService(
            permission: { await permission.value },
            stream: stream,
            updates: updates
        )

        #expect(await service.start())
        updates.update?(TranscriptionStreamUpdate(
            isRecording: true,
            confirmedText: "ship it",
            partialText: ""
        ))
        await waitUntil { service.finalText == "ship it" }
        await service.stop()
        #expect(service.combinedText == "ship it")

        await permission.deny()
        #expect(await service.start() == false)
        #expect(service.combinedText.isEmpty)
        #expect(service.modelErrorMessage != nil)
    }

    private func makeService(
        loader: ControlledModelLoader? = nil,
        permission: @escaping @Sendable () async -> Bool = { true },
        stream: ControlledStream = ControlledStream(behavior: .readyUntilStopped),
        audioSession: ControlledAudioSession? = nil,
        updates: UpdateBox? = nil,
        finalize: @escaping @Sendable () async throws -> String? = { nil }
    ) -> TranscriptionService {
        let entry = SpeechModelCache.Entry(localeIdentifier: "en_US")
        return TranscriptionService(
            assetInspector: {
                SpeechModelCache.AssetSnapshot(
                    installedEntry: entry,
                    targetLocaleIdentifier: entry.localeIdentifier,
                    isAvailable: true,
                    legacyBytes: 0
                )
            },
            modelLoader: { preparation, _ in
                if let loader { return try await loader.load() }
                guard case .loadCached(let cached) = preparation else {
                    throw TestFailure.unexpectedDownload
                }
                return TranscriptionLoadedModel(cacheEntry: cached)
            },
            permissionRequest: permission,
            streamFactory: { loaded, update in
                #expect(loaded.cacheEntry == entry)
                updates?.update = update
                return TranscriptionStreamHandle(
                    run: { try await stream.run(update: update) },
                    stop: { await stream.stop() },
                    finalize: finalize
                )
            },
            activateAudioSession: { audioSession?.activate() },
            deactivateAudioSession: { audioSession?.deactivate() }
        )
    }

    private func waitUntil(_ predicate: @MainActor () -> Bool) async {
        while !predicate() { await Task.yield() }
    }
}

private enum TestFailure: Error {
    case unexpectedDownload
    case finalDecodeFailed
    case streamStopped
}

private actor ControlledAssetState {
    private var installed: Bool

    init(installed: Bool) {
        self.installed = installed
    }

    func setInstalled(_ value: Bool) {
        installed = value
    }

    func snapshot() -> SpeechModelCache.AssetSnapshot {
        let entry = installed ? SpeechModelCache.Entry(localeIdentifier: "en_US") : nil
        return SpeechModelCache.AssetSnapshot(
            installedEntry: entry,
            targetLocaleIdentifier: "en_US",
            isAvailable: true,
            legacyBytes: 0
        )
    }
}

private actor PermissionGate {
    private var allowed = true
    var value: Bool { allowed }
    func deny() { allowed = false }
}

private final class UpdateBox: @unchecked Sendable {
    var update: (@Sendable (TranscriptionStreamUpdate) -> Void)?
}

private actor ControlledModelLoader {
    let entry: SpeechModelCache.Entry
    private(set) var loadCount = 0
    private var releases: [CheckedContinuation<Void, Never>] = []

    init(entry: SpeechModelCache.Entry) {
        self.entry = entry
    }

    func load() async throws -> TranscriptionLoadedModel {
        loadCount += 1
        await withCheckedContinuation { releases.append($0) }
        return TranscriptionLoadedModel(cacheEntry: entry)
    }

    func waitForLoadCount(_ expected: Int) async {
        while loadCount < expected { await Task.yield() }
    }

    func releaseNext() {
        guard !releases.isEmpty else { return }
        releases.removeFirst().resume()
    }
}

private final class ControlledStream: @unchecked Sendable {
    enum Behavior: Sendable {
        case readyUntilStopped
        case waitWithoutReadiness
        case returnBeforeReady
    }

    private let behavior: Behavior
    private let blocksStop: Bool
    private let lock = NSLock()
    private let continuation: AsyncStream<Void>.Continuation
    private let stream: AsyncStream<Void>
    private var runs = 0
    private var stops = 0
    private var didFinishRunning = false
    private var shouldThrowOnExit = false
    private var stopReleased = false
    private var stopReleaseContinuation: CheckedContinuation<Void, Never>?

    init(behavior: Behavior, blocksStop: Bool = false) {
        self.behavior = behavior
        self.blocksStop = blocksStop
        let pair = AsyncStream<Void>.makeStream()
        stream = pair.stream
        continuation = pair.continuation
    }

    var runCount: Int { lock.withLock { runs } }
    var stopCount: Int { lock.withLock { stops } }
    var hasFinishedRunning: Bool { lock.withLock { didFinishRunning } }

    func run(update: @escaping @Sendable (TranscriptionStreamUpdate) -> Void) async throws {
        lock.withLock { runs += 1 }
        defer { lock.withLock { didFinishRunning = true } }
        switch behavior {
        case .returnBeforeReady:
            return
        case .readyUntilStopped:
            update(TranscriptionStreamUpdate(
                isRecording: true,
                confirmedText: "",
                partialText: ""
            ))
        case .waitWithoutReadiness:
            break
        }
        for await _ in stream {}
        if lock.withLock({ shouldThrowOnExit }) { throw TestFailure.streamStopped }
    }

    func endUnexpectedly(throwsError: Bool) {
        lock.withLock { shouldThrowOnExit = throwsError }
        continuation.finish()
    }

    func stop() async {
        lock.withLock { stops += 1 }
        if blocksStop { await waitForStopRelease() }
        continuation.finish()
    }

    func waitUntilRunning() async {
        while runCount == 0 { await Task.yield() }
    }

    func waitUntilStopRequested() async {
        while stopCount == 0 { await Task.yield() }
    }

    func releaseStop() {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            stopReleased = true
            defer { stopReleaseContinuation = nil }
            return stopReleaseContinuation
        }
        pending?.resume()
    }

    private func waitForStopRelease() async {
        await withCheckedContinuation { continuation in
            let alreadyReleased = lock.withLock { () -> Bool in
                guard !stopReleased else { return true }
                stopReleaseContinuation = continuation
                return false
            }
            if alreadyReleased { continuation.resume() }
        }
    }
}

private actor ControlledFinalizer {
    private(set) var callCount = 0
    private var continuation: CheckedContinuation<String, Never>?

    func finish() async -> String {
        callCount += 1
        return await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilRequested() async {
        while callCount == 0 { await Task.yield() }
    }

    func resolve(_ text: String) {
        continuation?.resume(returning: text)
        continuation = nil
    }
}

private final class ControlledSignal: @unchecked Sendable {
    private let continuation: AsyncStream<Void>.Continuation
    private let stream: AsyncStream<Void>

    init() {
        let pair = AsyncStream<Void>.makeStream()
        stream = pair.stream
        continuation = pair.continuation
    }

    func signal() {
        continuation.yield()
        continuation.finish()
    }

    func wait() async {
        for await _ in stream { return }
    }
}

@MainActor
private final class ControlledCallProbe {
    private(set) var didReturn = false

    func markReturned() {
        didReturn = true
    }
}

@MainActor
private final class ControlledAudioSession: @unchecked Sendable {
    private(set) var activationCount = 0
    private(set) var deactivationCount = 0

    func activate() {
        activationCount += 1
    }

    func deactivate() {
        deactivationCount += 1
    }
}

private actor ControlledPermission {
    private var requested = false
    private var continuation: CheckedContinuation<Bool, Never>?

    func request() async -> Bool {
        requested = true
        return await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilRequested() async {
        while !requested { await Task.yield() }
    }

    func resolve(_ granted: Bool) {
        continuation?.resume(returning: granted)
        continuation = nil
    }
}

private struct LegacyCacheFixture {
    let root: URL
    let documents: URL

    var cache: SpeechModelCache {
        SpeechModelCache(documentsURL: documents)
    }

    init(includeParakeetFiles: Bool) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("blau-transcription-tests-\(UUID().uuidString)", isDirectory: true)
        documents = root.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        if includeParakeetFiles {
            let folder = documents
                .appendingPathComponent("speech-models", isDirectory: true)
                .appendingPathComponent(SpeechModelCache.legacyParakeetModelName, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 7, count: 1024).write(to: folder.appendingPathComponent("weights.bin"))
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
