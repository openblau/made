import CoreGraphics
import CoreMedia
import ScreenCaptureKit
import Testing
@testable import Pilot

@Suite("Screen-mirroring bitrate policy")
struct ScreenMirrorBitrateTests {
    @Test("Registered main window wins even when the extension is larger")
    func registeredMainWindowWinsOverLargerExtension() {
        let bundleID = "app.blau.pilot"
        let mainWindowID: CGWindowID = 10
        let candidates = [
            ScreenMirrorWindowCandidate(
                windowID: mainWindowID,
                bundleIdentifier: bundleID,
                isOnScreen: true,
                width: 1_000,
                height: 700,
                hasTitle: true,
                windowLayer: 0
            ),
            ScreenMirrorWindowCandidate(
                windowID: 20,
                bundleIdentifier: bundleID,
                isOnScreen: true,
                width: 1_600,
                height: 1_200,
                hasTitle: true,
                windowLayer: 0
            )
        ]

        let selectedID = ScreenMirrorWindowSelectionPolicy.pickWindowID(
            from: candidates,
            bundleIdentifier: bundleID,
            preferredWindowID: mainWindowID
        )

        #expect(selectedID == mainWindowID)
    }

    @Test("A registered Main window never falls back to Extension")
    func missingRegisteredMainWindowDoesNotSelectExtension() {
        let bundleID = "app.blau.pilot"
        let candidates = [
            ScreenMirrorWindowCandidate(
                windowID: 20,
                bundleIdentifier: bundleID,
                isOnScreen: true,
                width: 1_600,
                height: 1_200,
                hasTitle: true,
                windowLayer: 0
            )
        ]

        let selectedID = ScreenMirrorWindowSelectionPolicy.pickWindowID(
            from: candidates,
            bundleIdentifier: bundleID,
            preferredWindowID: 10
        )

        #expect(selectedID == nil)
    }

    @Test("First congestion report steps down below initial and clamps at 2 Mbps floor")
    func firstCongestionReportDoesNotIncreaseBitrate() {
        let initial = StreamBitratePolicy.initial
        var bitrate = StreamBitratePolicy.next(
            current: initial,
            feedback: FrameProtocol.LinkFeedback(lossPct: 8, rttMs: 200, queueDepth: 3)
        )

        #expect(StreamBitratePolicy.minimum == 2_000_000)
        #expect(initial >= StreamBitratePolicy.minimum)
        #expect(bitrate < initial)

        // Sustained congestion smoothly reaches the 2 Mbps floor.
        for _ in 0..<6 {
            bitrate = StreamBitratePolicy.next(
                current: bitrate,
                feedback: FrameProtocol.LinkFeedback(lossPct: 2, rttMs: 100, queueDepth: 2)
            )
        }
        #expect(bitrate == StreamBitratePolicy.minimum)
    }

    @Test("ABR steps down on queueDepth >= 2, RTT >= 60ms, loss > 0, or sendLatency >= 25ms")
    func bitrateStepsDownOnRealCongestionSignals() {
        let current = 12_000_000
        #expect(StreamBitratePolicy.next(
            current: current,
            feedback: FrameProtocol.LinkFeedback(lossPct: 0, rttMs: 10, queueDepth: 2)
        ) < current)
        #expect(StreamBitratePolicy.next(
            current: current,
            feedback: FrameProtocol.LinkFeedback(lossPct: 0, rttMs: 60, queueDepth: 0)
        ) < current)
        #expect(StreamBitratePolicy.next(
            current: current,
            feedback: FrameProtocol.LinkFeedback(lossPct: 0.25, rttMs: 10, queueDepth: 0)
        ) < current)
        #expect(StreamBitratePolicy.next(
            current: current,
            feedback: FrameProtocol.LinkFeedback(lossPct: 0, rttMs: 10, queueDepth: 0),
            sendLatencyMs: 25
        ) < current)
    }

    @Test("ABR never ramps up while FPS is throttled or RTT/sendLatency/queue are elevated")
    func bitrateNeverRampsUpWhileDegraded() {
        let current = 10_000_000
        let cleanFeedback = FrameProtocol.LinkFeedback(lossPct: 0, rttMs: 10, queueDepth: 0)

        #expect(StreamBitratePolicy.next(
            current: current,
            feedback: cleanFeedback,
            sendLatencyMs: 5,
            isFrameRateThrottled: true
        ) == current)
        #expect(StreamBitratePolicy.next(
            current: current,
            feedback: FrameProtocol.LinkFeedback(lossPct: 0, rttMs: 45, queueDepth: 0),
            sendLatencyMs: 5
        ) == current)
        #expect(StreamBitratePolicy.next(
            current: current,
            feedback: cleanFeedback,
            sendLatencyMs: 20
        ) == current)
        #expect(StreamBitratePolicy.next(
            current: current,
            feedback: FrameProtocol.LinkFeedback(lossPct: 0, rttMs: 10, queueDepth: 1),
            sendLatencyMs: 5
        ) == current)
        // Only a genuinely clean, unthrottled link ramps upward.
        #expect(StreamBitratePolicy.next(
            current: current,
            feedback: cleanFeedback,
            sendLatencyMs: 5,
            isFrameRateThrottled: false
        ) > current)
    }

    @Test("Encoder timing keeps a 2-second GOP and accurate frame duration across FPS tiers")
    func encoderTimingTracksFrameRate() {
        #expect(StreamEncoderTimingPolicy.maxKeyFrameInterval(for: 60) == 120)
        #expect(StreamEncoderTimingPolicy.maxKeyFrameInterval(for: 30) == 60)
        #expect(StreamEncoderTimingPolicy.maxKeyFrameInterval(for: 20) == 40)
        #expect(StreamEncoderTimingPolicy.frameDuration(for: 60) == CMTime(value: 1, timescale: 60))
        #expect(StreamEncoderTimingPolicy.frameDuration(for: 30) == CMTime(value: 1, timescale: 30))
        #expect(StreamEncoderTimingPolicy.frameDuration(for: 20) == CMTime(value: 1, timescale: 20))

        let limits = StreamEncoderTimingPolicy.dataRateLimits(forBitrate: 8_000_000)
        #expect(limits.count == 2)
        #expect(limits[0].intValue == 1_500_000)
        #expect(limits[1].doubleValue == 1.0)
    }

    @Test("Retina capture dimensions multiply points by backing scale factor up to 4K wide")
    func retinaCaptureDimensionsScaleAndClamp() {
        let retina = ScreenMirrorCaptureDimensions.pixelSize(
            forPointFrame: CGRect(x: 0, y: 0, width: 1_440, height: 900),
            backingScaleFactor: 2
        )
        #expect(retina.width == 2_880)
        #expect(retina.height == 1_800)

        let clamped = ScreenMirrorCaptureDimensions.pixelSize(
            forPointFrame: CGRect(x: 0, y: 0, width: 2_560, height: 1_440),
            backingScaleFactor: 2
        )
        #expect(clamped.width == 3_840)
        #expect(clamped.height == 2_160)
    }

    @Test("Default widget snapshot settings emit 640px once per 60 seconds")
    func snapshotDefaultsMatchWidgetCadence() {
        #expect(SnapshotGate.defaultInterval == 60)
        #expect(SnapshotGate.defaultPixelSize == 640)
    }

    @Test("Rejected forced frame restores the keyframe request for its replacement")
    func rejectedForcedFrameRestoresRequest() {
        var latch = KeyframeRequestLatch()
        latch.request()

        let rejectedFrameWasForced = latch.takeForSubmission()
        #expect(rejectedFrameWasForced)
        #expect(!latch.isPending)

        latch.restoreAfterRejectedSubmission(rejectedFrameWasForced)
        let replacementWasForced = latch.takeForSubmission()
        #expect(replacementWasForced)
    }

    @Test("Failed encoder output requests a recovery keyframe")
    func failedEncoderOutputRequestsRecoveryKeyframe() {
        var latch = KeyframeRequestLatch()
        latch.restoreAfterOutputFailure()

        let recoveryWasForced = latch.takeForSubmission()
        #expect(recoveryWasForced)
    }

    @Test("Snapshot gate throttles to one admission per interval")
    func snapshotGateThrottlesToInterval() {
        var gate = SnapshotGate(interval: 7)
        func pts(_ seconds: Double) -> CMTime {
            CMTime(seconds: seconds, preferredTimescale: 600)
        }

        let first = gate.admit(pts: pts(0))
        #expect(first)
        gate.finish()

        let beforeInterval = gate.admit(pts: pts(6.9))
        #expect(!beforeInterval)
        let atInterval = gate.admit(pts: pts(7))
        #expect(atInterval)
    }

    @Test("Snapshot gate admits at most one render in flight")
    func snapshotGateBoundsInFlightRenders() {
        var gate = SnapshotGate(interval: 7)
        func pts(_ seconds: Double) -> CMTime {
            CMTime(seconds: seconds, preferredTimescale: 600)
        }

        let first = gate.admit(pts: pts(0))
        #expect(first)
        // Interval elapsed but the previous render is still running: a slow
        // render must never stack retained capture buffers.
        let whileRenderInFlight = gate.admit(pts: pts(20))
        #expect(!whileRenderInFlight)
        gate.finish()
        let afterFinish = gate.admit(pts: pts(20))
        #expect(afterFinish)
    }
}

// MARK: - Capture lifecycle (#446)

/// Fake capture stream whose `startCapture()` can be held open so a test can
/// call `ScreenMirror.stop()` while a start is in flight.
@MainActor
private final class FakeMirrorCaptureStream: ScreenMirrorCaptureStream {
    var holdsStart = false
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private var pendingStart: CheckedContinuation<Void, Never>?

    var isStartPending: Bool { pendingStart != nil }

    func startCapture() async throws {
        startCount += 1
        guard holdsStart else { return }
        await withCheckedContinuation { continuation in
            pendingStart = continuation
        }
    }

    func releaseStart() {
        pendingStart?.resume()
        pendingStart = nil
    }

    func stopCapture() async throws {
        stopCount += 1
    }

    func updateConfiguration(_ configuration: SCStreamConfiguration) async throws {}
}

/// Fake capture source: no ScreenCaptureKit, no screen-recording permission.
/// The window lookup can also be held open, and `providesWindow = false`
/// models the main window not being on screen yet.
@MainActor
private final class FakeMirrorCaptureSource: ScreenMirrorCaptureSource {
    var providesWindow = true
    var holdsLookup = false
    var holdsStart = false
    private(set) var lookupCount = 0
    private(set) var streams: [FakeMirrorCaptureStream] = []
    private var pendingLookup: CheckedContinuation<Void, Never>?

    var isLookupPending: Bool { pendingLookup != nil }

    func hasCaptureAccess() -> Bool { true }

    func makeStream(
        mainWindowID: () -> CGWindowID?,
        configuration: (CGRect) -> SCStreamConfiguration
    ) async throws -> (any ScreenMirrorCaptureStream)? {
        lookupCount += 1
        if holdsLookup {
            await withCheckedContinuation { continuation in
                pendingLookup = continuation
            }
        }
        guard providesWindow, mainWindowID() != nil else { return nil }
        _ = configuration(CGRect(x: 0, y: 0, width: 1_280, height: 800))
        let stream = FakeMirrorCaptureStream()
        stream.holdsStart = holdsStart
        streams.append(stream)
        return stream
    }

    func releaseLookup() {
        pendingLookup?.resume()
        pendingLookup = nil
    }
}

@MainActor
@Suite("Screen-mirroring capture lifecycle")
struct ScreenMirrorLifecycleTests {
    private func makeMirror(_ source: FakeMirrorCaptureSource) -> ScreenMirror {
        let mirror = ScreenMirror(
            sender: FrameSender(usesEphemeralIdentity: true),
            captureSource: source,
            restartDelay: .milliseconds(10)
        )
        mirror.setMainWindowID(1)
        return mirror
    }

    /// Polls `condition` on the main actor until it holds or `timeout` passes.
    private func eventually(
        timeout: Duration = .seconds(2),
        _ condition: () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    @Test("stop() stops a running capture")
    func stopStopsRunningCapture() async {
        let source = FakeMirrorCaptureSource()
        let mirror = makeMirror(source)

        mirror.start()
        let started = await eventually { source.streams.first?.startCount == 1 }
        #expect(started)
        #expect(mirror.isRunning)

        mirror.stop()
        let stopped = await eventually { source.streams.first?.stopCount == 1 }
        #expect(stopped)
        #expect(!mirror.isRunning)
    }

    @Test("stop() during startCapture stops the late stream")
    func stopDuringStartCaptureStopsLateStream() async {
        let source = FakeMirrorCaptureSource()
        source.holdsStart = true
        let mirror = makeMirror(source)

        mirror.start()
        let pending = await eventually { source.streams.first?.isStartPending == true }
        #expect(pending)

        mirror.stop()
        source.streams.first?.releaseStart()

        // The stream that finished starting after stop() must be stopped, not
        // committed as the live capture.
        let stopped = await eventually { source.streams.first?.stopCount == 1 }
        #expect(stopped)
        #expect(!mirror.isRunning)
        #expect(source.lookupCount == 1)
    }

    @Test("stop() during the window lookup never starts a stream")
    func stopDuringWindowLookupNeverStartsStream() async {
        let source = FakeMirrorCaptureSource()
        source.holdsLookup = true
        let mirror = makeMirror(source)

        mirror.start()
        let pending = await eventually { source.isLookupPending }
        #expect(pending)

        mirror.stop()
        source.releaseLookup()

        try? await Task.sleep(for: .milliseconds(50))
        #expect(source.streams.allSatisfy { $0.startCount == 0 })
        #expect(!mirror.isRunning)
    }

    @Test("stop() cancels the no-window retry")
    func stopCancelsNoWindowRetry() async {
        let source = FakeMirrorCaptureSource()
        source.providesWindow = false
        let mirror = makeMirror(source)

        mirror.start()
        // Positive control: without stop() the retry keeps looking.
        let retried = await eventually { source.lookupCount >= 2 }
        #expect(retried)

        mirror.stop()
        // Let a start() already dispatched before stop() drain.
        try? await Task.sleep(for: .milliseconds(30))
        let lookupsAfterStop = source.lookupCount

        // Many retry intervals later, nothing has looked again.
        try? await Task.sleep(for: .milliseconds(150))
        #expect(source.lookupCount == lookupsAfterStop)
        #expect(!mirror.isRunning)
        #expect(source.streams.isEmpty)
    }
}
