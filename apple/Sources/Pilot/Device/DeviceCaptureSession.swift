import AVFoundation
import AppKit
import CoreMediaIO
import Foundation
import ImageIO
import OSLog
import Observation
import UniformTypeIdentifiers

enum DeviceConnectionStatus: Sendable, Equatable {
    case picking
    case connecting
    case streaming
    case failed(String)
}

enum CaptureFrameError: LocalizedError, Equatable {
    case timedOut
    case cancelled
    case sessionStopped
    case detached
    case coordinatorReleased

    var errorDescription: String? {
        switch self {
        case .timedOut:
            "No video frame arrived before the screenshot timed out. Wake the device and retry."
        case .cancelled:
            "The screenshot request was cancelled."
        case .sessionStopped:
            "The screenshot was cancelled because device capture stopped."
        case .detached:
            "The screenshot was cancelled because the device disconnected. Reconnect it and retry."
        case .coordinatorReleased:
            "The screenshot was cancelled because the capture pane closed."
        }
    }
}

// DeviceCaptureSession — drives an `AVCaptureSession` that mirrors a
// USB-tethered iPhone, the same way QuickTime's "Movie Recording" does:
// it flips the CMIO `AllowScreenCaptureDevices` switch so the iPhone
// shows up as an external AVCaptureDevice, then attaches video + audio
// inputs and exposes the session for an `AVCaptureVideoPreviewLayer`.
//
// Also exposes record-to-disk and one-shot screenshot, the two QuickTime
// affordances we want next to the preview.
@MainActor
@Observable
final class DeviceCaptureSession: NSObject {
    @ObservationIgnored let session: AVCaptureSession
    @ObservationIgnored let previewLayer: AVCaptureVideoPreviewLayer

    var status: DeviceConnectionStatus = .picking
    var devices: [IOSCaptureDevice] = []
    var isRefreshing: Bool = false
    var deviceUniqueID: String?
    var deviceName: String?
    private(set) var preferredDeviceUniqueID: String?
    private(set) var preferredDeviceName: String?
    private(set) var isCameraPermissionDenied: Bool = false
    var isRecording: Bool = false
    var lastError: String?
    /// Increments on every successful clipboard write. UI binds `.onChange`
    /// to this to flash a "Copied" toast — counter instead of `Date?` so
    /// back-to-back copies still fire the observation.
    var clipboardCopyCount: Int = 0
    /// Whether the live capture has an audio input wired up, so recordings
    /// include sound. False when no paired audio device was found/added — a
    /// recording then comes out video-only.
    var hasAudioInput: Bool = false
    /// Increments when a recording starts with no audio track, so the UI can
    /// flash a one-time "recording without audio" notice. Counter (not a flag)
    /// so back-to-back silent recordings each fire the observation, same idiom
    /// as `clipboardCopyCount`.
    var recordingWithoutAudioCount: Int = 0

    @ObservationIgnored private let logger = Logger(subsystem: "app.blau.pilot.device", category: "capture")
    @ObservationIgnored private let audioPreview = AVCaptureAudioPreviewOutput()
    @ObservationIgnored private let videoDataOutput = AVCaptureVideoDataOutput()
    @ObservationIgnored private let audioDataOutput = AVCaptureAudioDataOutput()
    @ObservationIgnored private let frameQueue = DispatchQueue(label: "app.blau.pilot.device.frame")
    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "app.blau.pilot.device.capture")
    @ObservationIgnored private let selectionDefaults: UserDefaults
    @ObservationIgnored private let selectionPreferenceKey: String
    @ObservationIgnored private let selectionPreferenceNameKey: String
    @ObservationIgnored private let deviceDiscovery: @Sendable () async -> DiscoveryResult
    @ObservationIgnored private var discoveryGeneration = 0
    @ObservationIgnored private var refreshPending = false
    /// Drives the bounded rescan that catches an already-connected iPhone the
    /// one-shot discovery races against (see `scheduleRescan`).
    @ObservationIgnored private var rescanAttemptsRemaining = 0
    @ObservationIgnored private var rescanActive = false
    /// Invalidates camera-permission callbacks when a pane stops or the user
    /// deliberately returns to the picker. Without this, a late TCC callback
    /// can resurrect a capture after teardown.
    @ObservationIgnored private var lifecycleGeneration = 0
    @ObservationIgnored private var isStarted = false
    /// Invalidates the completion of queued session transactions. All
    /// `AVCaptureSession` configuration and start/stop calls run on
    /// `sessionQueue`; this token prevents an older attach from publishing
    /// `.streaming` after a newer detach has already reset the UI state.
    @ObservationIgnored private var sessionTransactionGeneration = 0

    @ObservationIgnored private var failedRescanActive = false
    @ObservationIgnored private var failedRescanGeneration = 0
    @ObservationIgnored private var attachedCMIOObjectID: UInt32?
    @ObservationIgnored private var staleDeviceGate: IOSCaptureStaleDeviceGate?
    @ObservationIgnored private var connectingTransactionGeneration: Int?
    @ObservationIgnored private var startupRuntimeError: (generation: Int, isStaleUSB: Bool, summary: String)?

    /// Health watchdog. The capture session can die silently after extended use
    /// — most often a media-services reset (`mediaserverd` restarts under memory
    /// or thermal pressure) — which stops the session *without* firing a
    /// device-disconnect. `status` then stays `.streaming` while the preview goes
    /// black with no overlay and no way back short of relaunching. We catch this
    /// two ways: the session's `runtimeErrorNotification` (the immediate signal),
    /// and a polling watchdog that notices `session.isRunning` has gone false.
    ///
    /// We deliberately key on `isRunning`, not on frame delivery: an iPhone
    /// whose screen sleeps or locks legitimately stops sending frames while the
    /// session stays healthy and running, and QuickTime doesn't tear that down
    /// either — it resumes when the screen wakes. Treating a frame stall as
    /// death would spuriously rebuild (and ultimately fail) a perfectly good
    /// connection every time the phone auto-locks.
    @ObservationIgnored private var watchdogActive = false
    /// Monotonic time the current attach went `.streaming`, so the watchdog
    /// gives `startRunning()` a beat to take effect before trusting `isRunning`.
    @ObservationIgnored private var streamingSince: TimeInterval?
    /// True while a teardown+re-attach is in flight, so overlapping triggers
    /// (watchdog tick + runtime-error notification) don't stack.
    @ObservationIgnored private var recovering = false
    /// Cancellation token for the in-flight recovery's delayed re-attach. Bumped
    /// by `recover()` (superseding any prior attempt) and by `cancelRecovery()`
    /// (from `stop()`), so a queued re-attach can't resurrect a torn-down session.
    @ObservationIgnored private var recoveryGeneration = 0
    /// Counts deaths that happen almost immediately after a recovery re-attach. A
    /// stream that survives longer than `thrashWindow` resets it; exceeding
    /// `maxQuickFailures` stops the thrash and surfaces an actionable failure.
    @ObservationIgnored private var consecutiveQuickFailures = 0
    /// Cancellation token for the watchdog tick chain. Bumped on every
    /// start/stop so a tick scheduled before a teardown dies on its next fire
    /// even if a fresh attach has since set `watchdogActive` true again —
    /// guaranteeing exactly one live chain.
    @ObservationIgnored private var watchdogGeneration = 0
    private static let watchdogInterval: TimeInterval = 2
    /// Grace after an attach before the watchdog trusts `isRunning == false`,
    /// covering the async `startRunning()` latency.
    private static let recoveryStartupGrace: TimeInterval = 5
    private static let reattachDelay: TimeInterval = 0.5
    /// ~`maxReattachAttempts * reattachDelay` seconds of re-discovery before we
    /// give up and tell the user to replug.
    private static let maxReattachAttempts = 10
    private static let thrashWindow: TimeInterval = 10
    private static let maxQuickFailures = 3
    /// Cadence of the `.failed`-state self-heal poll. Slower than the startup
    /// rescan (0.5s): this is a passive background heal, not a launch race, so a
    /// gentle 2s beat is enough and keeps it from reading as a tight retry nag.
    private static let failedRescanInterval: TimeInterval = 2

    /// Grabs one-shot frames (screenshots) and writes recordings to disk via
    /// `AVAssetWriter`. We write the exact frames the session delivers — the
    /// same ones the preview shows — rather than routing through
    /// `AVCaptureMovieFileOutput`, whose output dimensions follow the session
    /// preset. On macOS the preset can't be `.inputPriority` (iOS-only), so a
    /// movie file output bakes a letterboxed 16:9 frame instead of the device's
    /// tall screen; writing the data-output buffers ourselves preserves the
    /// device's real aspect ratio (issue #56).
    @ObservationIgnored private let coordinator = CaptureCoordinator()

    struct DiscoveryResult: @unchecked Sendable {
        let attached: [AVCaptureDevice]
        let options: [IOSCaptureDevice]
    }

    private struct DeviceLookupResult: @unchecked Sendable {
        let device: AVCaptureDevice?
        let cmioSnapshot: CMIODeviceSnapshot?
    }

    nonisolated private static let discoveryQueue = DispatchQueue(
        label: "app.blau.pilot.device.discovery",
        qos: .userInitiated
    )

    init(
        paneID: UUID,
        defaults: UserDefaults = .standard,
        deviceDiscovery: (@Sendable () async -> DiscoveryResult)? = nil
    ) {
        // Adding a preview to a running session stops and restarts the USB
        // stream on the calling thread. Wire it once before the first start.
        let session = AVCaptureSession()
        self.session = session
        previewLayer = AVCaptureVideoPreviewLayer(session: session)
        // The system discovery seeds from, and writes back to, the app-wide
        // cache so an already-connected iPhone lists the moment a picker opens.
        if let deviceDiscovery {
            self.deviceDiscovery = deviceDiscovery
        } else {
            self.deviceDiscovery = {
                let result = await DeviceCaptureSession.loadDevices()
                await MainActor.run { MobileDeviceCache.shared.record(appleDevices: result.options) }
                return result
            }
        }
        selectionDefaults = defaults
        selectionPreferenceKey = Self.preferenceKey(for: paneID)
        selectionPreferenceNameKey = Self.preferenceNameKey(for: paneID)
        preferredDeviceUniqueID = defaults.string(forKey: selectionPreferenceKey)
        preferredDeviceName = defaults.string(forKey: selectionPreferenceNameKey)
        super.init()
        if deviceDiscovery == nil, let cached = MobileDeviceCache.shared.appleDevices { devices = cached }
        Self.enableScreenCaptureDevices()
        audioPreview.volume = 1.0
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        videoDataOutput.setSampleBufferDelegate(coordinator, queue: frameQueue)
        audioDataOutput.setSampleBufferDelegate(coordinator, queue: frameQueue)
        coordinator.onFinish = { [weak self] url, errorMessage in
            Task { @MainActor in
                self?.recordingDidFinish(url: url, errorMessage: errorMessage)
            }
        }
        observeConnections()
        observeSessionRuntime()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        coordinator.shutdown()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        requestCaptureAccess()
    }

    func retry() {
        isStarted = true
        staleDeviceGate = nil
        consecutiveQuickFailures = 0
        cancelRecovery()
        requestCaptureAccess()
    }

    private func requestCaptureAccess() {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        // The CMIO `AllowScreenCaptureDevices` flag is the toggle that makes
        // QuickTime's iPhone source appear; it's also what surfaces the
        // device list under the camera TCC bucket. We need camera permission
        // before AVFoundation will hand us the device, so prompt up-front.
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isStarted,
                          generation == self.lifecycleGeneration else { return }
                    guard granted else {
                        self.isCameraPermissionDenied = true
                        self.status = .failed("Pilot needs camera permission to mirror the iPhone screen.")
                        return
                    }
                    self.isCameraPermissionDenied = false
                    Self.enableScreenCaptureDevices()
                    self.refreshDevices()
                }
            }
        }
    }

    func stop() {
        isStarted = false
        lifecycleGeneration &+= 1
        cancelRecovery()
        coordinator.cancelPendingFrames(reason: .sessionStopped)
        if isRecording {
            coordinator.stopRecording()
        }
        detach()
    }

    // MARK: - Device list

    static func preferenceKey(for paneID: UUID) -> String {
        "Pilot.DeviceCapture.preferredDevice.\(paneID.uuidString.lowercased())"
    }

    static func preferenceNameKey(for paneID: UUID) -> String {
        "Pilot.DeviceCapture.preferredDeviceName.\(paneID.uuidString.lowercased())"
    }

    /// Refresh the capture-source picker. A previously chosen device may
    /// reconnect automatically, but an unconfigured pane never grabs an
    /// arbitrary `AVCaptureDevice` just because it happens to sort first.
    func refreshDevices() {
        guard !isRefreshing else {
            // A hot-plug can arrive after discovery took its snapshot but
            // before the result reaches the main actor. Coalesce those events.
            refreshPending = true
            return
        }
        refreshPending = false
        isRefreshing = true
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        Task {
            let result = await deviceDiscovery()
            guard generation == discoveryGeneration else { return }
            isRefreshing = false
            if refreshPending {
                refreshDevices()
                return
            }
            devices = result.options
            lastError = nil

            guard deviceUniqueID == nil, isStarted else { return }
            guard let preferredDeviceUniqueID else {
                status = .picking
                return
            }
            if let preferred = result.attached.first(where: { $0.uniqueID == preferredDeviceUniqueID }) {
                attach(preferred)
            } else {
                status = .picking
                scheduleRescan()
            }
        }
    }

    func connect(_ option: IOSCaptureDevice) {
        cancelDiscovery()
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        staleDeviceGate = nil
        consecutiveQuickFailures = 0
        cancelRecovery()
        status = .connecting
        lastError = nil
        Task { [weak self] in
            let lookup = await Self.findAttachedDevice(uniqueID: option.id)
            guard let self, generation == self.lifecycleGeneration else { return }
            guard let device = lookup.device else {
                self.status = .picking
                self.refreshDevices()
                self.lastError = "That device is no longer available. Reconnect it, then refresh the list."
                return
            }
            self.isStarted = true
            self.preferredDeviceUniqueID = option.id
            self.preferredDeviceName = option.name
            self.selectionDefaults.set(option.id, forKey: self.selectionPreferenceKey)
            self.selectionDefaults.set(option.name, forKey: self.selectionPreferenceNameKey)
            self.lastError = nil
            self.attach(device)
        }
    }

    func chooseAnotherDevice() {
        guard !isCameraPermissionDenied else { return }
        lifecycleGeneration &+= 1
        staleDeviceGate = nil
        consecutiveQuickFailures = 0
        cancelRecovery()
        if isRecording {
            coordinator.stopRecording()
            isRecording = false
        }
        detach()
        preferredDeviceUniqueID = nil
        preferredDeviceName = nil
        selectionDefaults.removeObject(forKey: selectionPreferenceKey)
        selectionDefaults.removeObject(forKey: selectionPreferenceNameKey)
        status = .picking
        refreshDevices()
    }

    func openCameraPrivacySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        ) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Recording

    func toggleRecording() {
        guard status == .streaming else { return }
        if isRecording {
            coordinator.stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        guard !isRecording else { return }
        guard videoDataOutput.connection(with: .video) != nil else {
            lastError = "No video stream available to record."
            return
        }
        let url = Self.timestampedURL(folder: "Desktop", name: "iPhone Recording", ext: "mov")
        guard coordinator.startRecording(to: url) else {
            lastError = "A recording is already being prepared or saved. Wait for it to finish and retry."
            return
        }
        isRecording = true
        lastError = nil
        // No paired audio device means the writer has no audio track to fill —
        // surface a one-time notice so the silent recording isn't a surprise.
        if !hasAudioInput {
            recordingWithoutAudioCount += 1
        }
    }

    fileprivate func recordingDidFinish(url: URL, errorMessage: String?) {
        isRecording = false
        if let errorMessage {
            lastError = "Recording failed: \(errorMessage)"
            logger.error("recording failed: \(errorMessage)")
            return
        }
        verifyNativeAspectRatio(of: url)
    }

    // MARK: - Screenshot

    /// The most recent frame of the live feed, for dragging the screen out.
    func currentFrame() -> CGImage? {
        guard status == .streaming else { return nil }
        return coordinator.latestFrame()
    }

    func takeScreenshot() {
        guard status == .streaming else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let cgImage = try await self.coordinator.nextFrame()
                let url = Self.timestampedURL(folder: "Desktop", name: "iPhone Screenshot", ext: "png")
                let errorMessage = await Self.writePNGOffMain(cgImage: cgImage, to: url)
                if let errorMessage {
                    self.lastError = errorMessage
                    self.logger.error("save screenshot failed: \(errorMessage)")
                } else {
                    self.lastError = nil
                }
            } catch {
                self.lastError = error.localizedDescription
            }
        }
    }

    /// Copies a single frame of the live device feed to the general
    /// pasteboard as a PNG-backed `NSImage`, so it pastes into Messages,
    /// Notes, Preview, design tools, etc. Mirrors `takeScreenshot()`
    /// without touching disk.
    func copyScreenshotToClipboard() {
        guard status == .streaming else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let cgImage = try await self.coordinator.nextFrame()
                let pngData = await Self.encodePNGOffMain(cgImage: cgImage)
                let image = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                // Write `NSImage` so paste targets that prefer image data get
                // it, and add an explicit PNG representation for clients that
                // ask for raw bytes (Slack, browsers, etc.).
                var wroteAny = pasteboard.writeObjects([image])
                if let pngData {
                    pasteboard.setData(pngData, forType: .png)
                    wroteAny = true
                }
                if !wroteAny {
                    self.lastError = "Couldn't put the screenshot on the clipboard."
                } else {
                    self.lastError = nil
                    self.clipboardCopyCount &+= 1
                }
            } catch {
                self.lastError = error.localizedDescription
            }
        }
    }

    nonisolated private static func encodePNGOffMain(cgImage: CGImage) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            encodePNGData(cgImage)
        }.value
    }

    nonisolated private static func writePNGOffMain(cgImage: CGImage, to url: URL) async -> String? {
        await Task.detached(priority: .userInitiated) {
            guard let data = encodePNGData(cgImage) else {
                return "Couldn't encode screenshot as PNG."
            }
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return nil
            } catch {
                return "Couldn't save screenshot: \(error.localizedDescription)"
            }
        }.value
    }

    nonisolated private static func encodePNGData(_ cgImage: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    static func timestampedURL(
        folder: String,
        name: String,
        ext: String,
        date: Date = Date(),
        uniqueID: UUID = UUID()
    ) -> URL {
        CaptureTimestampFormatter.mediaURL(folder: folder, name: name, ext: ext, date: date, uniqueID: uniqueID)
    }

    // MARK: - CMIO toggle

    /// Flip `kCMIOHardwarePropertyAllowScreenCaptureDevices` so the OS
    /// publishes USB-tethered iPhones as `AVCaptureDevice`s. This is the
    /// same flag QuickTime sets when it offers "iPhone" as a recording
    /// source. Idempotent — safe to call on every launch.
    static func enableScreenCaptureDevices() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0, nil,
            UInt32(MemoryLayout.size(ofValue: allow)),
            &allow
        )
    }

    /// An iPhone that's already plugged in when the pane opens never fires
    /// `wasConnectedNotification`, and the OS needs a beat to publish the
    /// screen-capture device after the CMIO flag flips and camera access is
    /// granted — so the first exact-ID lookup can miss it. Poll a few times so
    /// a previously selected phone already on the cable reconnects without an
    /// unplug/replug, while never falling back to another attached device.
    private func scheduleRescan() {
        guard preferredDeviceUniqueID != nil else { return }
        rescanAttemptsRemaining = 10  // ~5s at a 0.5s cadence
        guard !rescanActive else { return }  // a poll chain is already running
        rescanActive = true
        rescanTick()
    }

    private func rescanTick() {
        guard deviceUniqueID == nil, rescanAttemptsRemaining > 0 else {
            rescanActive = false
            return
        }
        rescanAttemptsRemaining -= 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                // `rescanActive` gates the queued tick the same way the watchdog
                // and recovery generations gate theirs: `cancelDiscovery()` (from
                // `stop()`/`detach()`/`attach()`) clears it, so a tick queued
                // before the pane closed can't fire a stray attach() and
                // resurrect a torn-down session.
                guard let self, self.rescanActive, self.deviceUniqueID == nil,
                      let targetID = self.preferredDeviceUniqueID else {
                    self?.rescanActive = false
                    return
                }
                Task { [weak self] in
                    let lookup = await Self.findAttachedDevice(uniqueID: targetID)
                    guard let self, self.rescanActive, self.deviceUniqueID == nil,
                          self.preferredDeviceUniqueID == targetID else { return }
                    if let device = lookup.device {
                        self.attach(device)
                    } else {
                        self.rescanTick()
                    }
                }
            }
        }
    }

    /// A picker refresh and the saved-device rescan can both find the phone.
    /// Once one wins, a late result must not start another capture transaction.
    private func cancelDiscovery() {
        discoveryGeneration &+= 1
        isRefreshing = false
        refreshPending = false
        rescanAttemptsRemaining = 0
        rescanActive = false
        stopFailedRescan()
    }

    // MARK: - Failed-state self-heal

    /// Begin polling for the device to reappear while we're stranded in
    /// `.failed`. Idempotent; superseded cleanly by `stopFailedRescan` (which
    /// `attach`/`detach` call), so exactly one chain is ever live.
    private func startFailedRescan() {
        guard preferredDeviceUniqueID != nil, !failedRescanActive else { return }
        failedRescanActive = true
        failedRescanGeneration &+= 1
        failedRescanTick(generation: failedRescanGeneration)
    }

    private func stopFailedRescan() {
        failedRescanActive = false
        failedRescanGeneration &+= 1
    }

    private func failedRescanTick(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.failedRescanInterval) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.failedRescanActive,
                      generation == self.failedRescanGeneration,
                      let targetID = self.preferredDeviceUniqueID else { return }
                Task { [weak self] in
                    let lookup = await Self.findAttachedDevice(uniqueID: targetID)
                    guard let self, self.failedRescanActive,
                          generation == self.failedRescanGeneration,
                          self.preferredDeviceUniqueID == targetID else { return }
                    let shouldReconnect: Bool
                    if var gate = self.staleDeviceGate, gate.uniqueID == targetID {
                        let decision = gate.evaluateRescan(
                            devicePresent: lookup.device != nil,
                            cmioSnapshot: lookup.cmioSnapshot
                        )
                        self.staleDeviceGate = gate
                        shouldReconnect = decision == .reconnect
                    } else {
                        shouldReconnect = lookup.device != nil
                            && lookup.cmioSnapshot?.isAlive != false
                            && lookup.cmioSnapshot?.hasStreamingError != true
                    }
                    if shouldReconnect, let device = lookup.device {
                        self.staleDeviceGate = nil
                        self.consecutiveQuickFailures = 0
                        self.attach(device)  // attach() calls stopFailedRescan()
                    } else {
                        self.failedRescanTick(generation: generation)
                    }
                }
            }
        }
    }

    static func loadDevices() async -> DiscoveryResult {
        await withCheckedContinuation { continuation in
            discoveryQueue.async {
                let attached = attachedScreenCaptureDevices()
                continuation.resume(returning: DiscoveryResult(attached: attached, options: sortedOptions(from: attached)))
            }
        }
    }

    nonisolated private static func findAttachedDevice(uniqueID: String) async -> DeviceLookupResult {
        await withCheckedContinuation { continuation in
            discoveryQueue.async {
                let device = attachedScreenCaptureDevices().first { $0.uniqueID == uniqueID }
                let snapshot = CMIOScreenCaptureProbe.snapshot(forUniqueID: uniqueID)
                continuation.resume(returning: DeviceLookupResult(device: device, cmioSnapshot: snapshot))
            }
        }
    }

    nonisolated private static func attachedScreenCaptureDevices() -> [AVCaptureDevice] {
        // The CMIO screen-capture pathway publishes the iPhone as an
        // `.external` device that normally delivers `.muxed` video+audio.
        // Continuity Camera (which streams the phone's camera, not its screen)
        // reports as `.continuityCamera` and is always rejected. Some OS/device
        // combinations publish a video-only representation too, so query both
        // media types and apply the same conservative iOS identity policy.
        let muxed = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external],
            mediaType: .muxed,
            position: .unspecified
        ).devices

        let video = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external],
            mediaType: .video,
            position: .unspecified
        ).devices

        // A source can be published in both sessions under the same unique ID.
        // Insert video first and let the muxed representation win so recordings
        // retain the device audio track. Check the actual screen format since
        // third-party HDMI/USB capture cards can also advertise muxed media.
        var byUniqueID: [String: AVCaptureDevice] = [:]
        for device in video where Self.isEligibleIOSScreenCaptureDevice(device) {
            byUniqueID[device.uniqueID] = device
        }
        for device in muxed where Self.isEligibleIOSScreenCaptureDevice(device) {
            byUniqueID[device.uniqueID] = device
        }
        return Array(byUniqueID.values)
    }

    nonisolated private static func captureDeviceOption(_ device: AVCaptureDevice) -> IOSCaptureDevice {
        IOSCaptureDevice(id: device.uniqueID, name: device.localizedName, modelID: device.modelID)
    }

    nonisolated private static func sortedOptions(from devices: [AVCaptureDevice]) -> [IOSCaptureDevice] {
        devices.map(Self.captureDeviceOption).sorted {
            let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
            return nameOrder == .orderedSame ? $0.id < $1.id : nameOrder == .orderedAscending
        }
    }

    nonisolated private static func isEligibleIOSScreenCaptureDevice(_ device: AVCaptureDevice) -> Bool {
        guard device.isConnected, device.deviceType != .continuityCamera, !device.isContinuityCamera else { return false }
        return IOSCaptureDiscoveryPolicy.includes(
            name: device.localizedName,
            modelID: device.modelID,
            manufacturer: device.manufacturer,
            isMuxed: device.hasMediaType(.muxed),
            transportType: device.transportType,
            formats: device.formats.map(\.formatDescription)
        )
    }

    // MARK: - Hot-plug

    private func observeConnections() {
        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleDeviceConnected),
            name: AVCaptureDevice.wasConnectedNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleDeviceDisconnected(_:)),
            name: AVCaptureDevice.wasDisconnectedNotification,
            object: nil
        )
    }

    @objc nonisolated private func handleDeviceConnected() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isStarted, self.deviceUniqueID == nil,
                      self.status != .connecting || self.recovering,
                      !self.isCameraPermissionDenied else { return }
                // Only a genuine physical replug (not a re-enumeration mid-recovery)
                // is a clean slate — clearing strikes while recovering would let a
                // device that dies-and-re-enumerates every cycle dodge the thrash cap
                // forever. Check before `cancelRecovery()` flips the flag.
                if !self.recovering {
                    self.consecutiveQuickFailures = 0
                    self.staleDeviceGate = nil
                }
                // Supersede any in-flight recovery re-attach so it can't fire a
                // second, redundant attach() on the stream we're about to build.
                self.cancelRecovery()
                self.status = .picking
                self.refreshDevices()
            }
        }
    }

    @objc nonisolated private func handleDeviceDisconnected(_ note: Notification) {
        let lostID = (note.object as? AVCaptureDevice)?.uniqueID
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let lostID else { return }
                if self.staleDeviceGate?.uniqueID == lostID {
                    self.staleDeviceGate?.markDeviceDisconnected()
                }
                if self.isStarted, self.status == .picking, !self.isCameraPermissionDenied {
                    self.refreshDevices()
                    return
                }
                guard lostID == self.deviceUniqueID else { return }
                self.detach()
                self.refreshDevices()
            }
        }
    }

    // MARK: - Session health

    /// A device disconnect is only one way a stream dies. After extended use the
    /// session itself fails — most often a media-services reset — which stops it
    /// without firing a device-disconnect. AVFoundation reports that through the
    /// session's runtime-error notification, so observe it and rebuild on the
    /// spot. AVFoundation notifications may arrive on arbitrary queues, so all
    /// selector handlers explicitly hop to the main actor before touching state.
    private func observeSessionRuntime() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionRuntimeError(_:)),
            name: AVCaptureSession.runtimeErrorNotification,
            object: session
        )
    }

    @objc nonisolated private func handleSessionRuntimeError(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
        let summary = CMIOScreenCaptureProbe.describeError(error)
        let isStaleUSB = CMIOScreenCaptureProbe.isStaleUSBAssistantError(error)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.status == .connecting, let generation = self.connectingTransactionGeneration {
                    self.logger.error("capture session startup runtime error: \(summary, privacy: .public)")
                    self.startupRuntimeError = (generation: generation, isStaleUSB: isStaleUSB, summary: summary)
                    return
                }
                guard self.status == .streaming else { return }
                self.logger.error("capture session runtime error: \(summary, privacy: .public)")
                self.recover(
                    reason: "runtime error (\(summary))",
                    isStaleUSBAssistant: isStaleUSB,
                    failedCMIOObjectID: self.attachedCMIOObjectID
                )
            }
        }
    }

    private func startWatchdog() {
        guard !watchdogActive else { return }
        watchdogActive = true
        watchdogGeneration &+= 1
        watchdogTick(generation: watchdogGeneration)
    }

    private func stopWatchdog() {
        watchdogActive = false
        watchdogGeneration &+= 1
    }

    private func watchdogTick(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.watchdogInterval) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.watchdogActive, generation == self.watchdogGeneration else { return }
                self.checkStreamHealth()
                // checkStreamHealth() may have torn the session down; only the
                // current generation re-arms, so a superseded tick can't persist.
                guard self.watchdogActive, generation == self.watchdogGeneration else { return }
                self.watchdogTick(generation: generation)
            }
        }
    }

    /// Backstop for the runtime-error notification: while we believe we're
    /// `.streaming`, a session whose `isRunning` has gone false is dead (a
    /// media-services reset stops it), so rebuild. Frame delivery is *not* the
    /// signal — a sleeping/locked iPhone stops sending frames with the session
    /// still healthy, and rebuilding that would be a regression. We wait out a
    /// startup grace so the async `startRunning()` after an attach has time to
    /// flip `isRunning` true before we judge it.
    private func checkStreamHealth() {
        guard status == .streaming, !recovering, let since = streamingSince,
              ProcessInfo.processInfo.systemUptime - since > Self.recoveryStartupGrace else { return }
        let generation = sessionTransactionGeneration
        nonisolated(unsafe) let captureSession = session
        sessionQueue.async { [weak self] in
            guard !captureSession.isRunning else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.status == .streaming, !self.recovering,
                          generation == self.sessionTransactionGeneration else { return }
                    self.recover(reason: "session stopped running")
                }
            }
        }
    }

    private func recover(
        reason: String,
        isStaleUSBAssistant: Bool = false,
        failedCMIOObjectID: UInt32? = nil
    ) {
        guard !recovering else { return }

        // A stream that dropped almost immediately after the last rebuild is
        // thrashing; one that ran a while is a fresh, independent failure.
        let now = ProcessInfo.processInfo.systemUptime
        if isStaleUSBAssistant {
            consecutiveQuickFailures += 1
        } else if let since = streamingSince, now - since >= Self.thrashWindow {
            consecutiveQuickFailures = 0
        } else {
            consecutiveQuickFailures += 1
        }
        let failureCap = isStaleUSBAssistant ? 1 : Self.maxQuickFailures
        if consecutiveQuickFailures > failureCap {
            logger.error("capture recovery gave up (\(reason, privacy: .public))")
            let displayName = deviceName ?? preferredDeviceName ?? "the iPhone"
            let message = if isStaleUSBAssistant {
                "macOS's iPhone capture service lost its USB link to \(displayName). Restart the capture service, or unplug and reconnect the device."
            } else {
                "The iPhone video feed keeps dropping. Restart the capture service, or unplug the device and reconnect it."
            }
            failRecovery(
                message,
                failedCMIOObjectID: failedCMIOObjectID ?? attachedCMIOObjectID,
                sawAbsenceSinceFailure: false
            )
            return
        }

        recovering = true
        recoveryGeneration &+= 1
        let generation = recoveryGeneration
        logger.warning("recovering iPhone capture (\(reason, privacy: .public))")

        if isRecording {
            coordinator.stopRecording()
            isRecording = false
        }
        detach()
        status = .connecting
        scheduleReattach(generation: generation, attempt: 1)
    }

    private func scheduleReattach(generation: Int, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reattachDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.recovering, generation == self.recoveryGeneration else { return }
                guard let targetID = self.preferredDeviceUniqueID else {
                    self.recovering = false
                    return
                }
                Task { [weak self] in
                    let lookup = await Self.findAttachedDevice(uniqueID: targetID)
                    guard let self, self.recovering, generation == self.recoveryGeneration,
                          self.preferredDeviceUniqueID == targetID else { return }
                    if let device = lookup.device {
                        self.recovering = false
                        self.attach(device)
                    } else if attempt >= Self.maxReattachAttempts {
                        self.logger.error("capture recovery gave up: device never re-enumerated")
                        self.recovering = false
                        self.failRecovery(
                            "Lost the iPhone video feed. Restart the capture service, or unplug the device and reconnect it.",
                            failedCMIOObjectID: nil,
                            sawAbsenceSinceFailure: true
                        )
                    } else {
                        self.scheduleReattach(generation: generation, attempt: attempt + 1)
                    }
                }
            }
        }
    }

    private func failRecovery(
        _ message: String,
        failedCMIOObjectID: UInt32?,
        sawAbsenceSinceFailure: Bool
    ) {
        let targetID = preferredDeviceUniqueID
        cancelRecovery()
        consecutiveQuickFailures = 0
        detach()
        status = .failed(message)
        if let targetID {
            staleDeviceGate = IOSCaptureStaleDeviceGate(
                uniqueID: targetID,
                failedCMIOObjectID: failedCMIOObjectID,
                sawAbsenceSinceFailure: sawAbsenceSinceFailure
            )
        }
        startFailedRescan()
    }

    /// Invalidate any in-flight delayed re-attach so it can't run after teardown.
    private func cancelRecovery() {
        recovering = false
        recoveryGeneration &+= 1
    }

    // MARK: - Session wiring

    private enum SessionAttachResult: Sendable {
        case success(hasAudioInput: Bool, warnings: [String], cmioObjectID: UInt32?)
        case failure(String, cmioObjectID: UInt32?)
    }

    private func attach(_ device: AVCaptureDevice) {
        guard device.uniqueID == preferredDeviceUniqueID else {
            logger.error("refusing to attach an unselected iOS device")
            status = .picking
            return
        }
        cancelDiscovery()
        status = .connecting
        deviceName = device.localizedName
        hasAudioInput = false
        sessionTransactionGeneration &+= 1
        let generation = sessionTransactionGeneration
        connectingTransactionGeneration = generation
        startupRuntimeError = nil
        let selectedID = device.uniqueID
        let selectedName = device.localizedName
        nonisolated(unsafe) let captureSession = session
        nonisolated(unsafe) let captureDevice = device
        nonisolated(unsafe) let captureVideoOutput = videoDataOutput
        nonisolated(unsafe) let captureAudioOutput = audioDataOutput
        nonisolated(unsafe) let captureAudioPreview = audioPreview

        sessionQueue.async { [weak self] in
            let cmioSnapshot = CMIOScreenCaptureProbe.snapshot(forUniqueID: selectedID)
            let result: SessionAttachResult
            if let cmioSnapshot, !cmioSnapshot.isAlive {
                result = .failure(
                    "macOS reports \(selectedName) is no longer alive in the screen capture service. Restart the capture service, or unplug and reconnect the device.",
                    cmioObjectID: cmioSnapshot.objectID
                )
            } else {
                result = Self.configureAndStart(
                    captureSession,
                    device: captureDevice,
                    videoOutput: captureVideoOutput,
                    audioOutput: captureAudioOutput,
                    audioPreview: captureAudioPreview,
                    cmioObjectID: cmioSnapshot?.objectID
                )
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, generation == self.sessionTransactionGeneration else { return }
                    self.connectingTransactionGeneration = nil
                    let startupError = self.startupRuntimeError?.generation == generation ? self.startupRuntimeError : nil
                    self.startupRuntimeError = nil

                    switch result {
                    case let .success(hasAudioInput, warnings, cmioObjectID):
                        guard self.isStarted, self.preferredDeviceUniqueID == selectedID else { return }
                        // Guard against Apple's AVCaptureSession_Tundra bug where
                        // `startRunning()` leaves `isRunning == true` even after
                        // `CMIOGraphStart` already posted a runtime error (`'!dev'`).
                        if let startupError {
                            self.attachedCMIOObjectID = cmioObjectID
                            self.recover(
                                reason: "startup runtime error (\(startupError.summary))",
                                isStaleUSBAssistant: startupError.isStaleUSB,
                                failedCMIOObjectID: cmioObjectID
                            )
                            return
                        }
                        for warning in warnings {
                            self.logger.warning("\(warning, privacy: .public)")
                        }
                        self.attachedCMIOObjectID = cmioObjectID
                        self.staleDeviceGate = nil
                        self.hasAudioInput = hasAudioInput
                        self.deviceUniqueID = selectedID
                        self.deviceName = selectedName
                        self.preferredDeviceName = selectedName
                        self.selectionDefaults.set(selectedName, forKey: self.selectionPreferenceNameKey)
                        self.status = .streaming
                        self.streamingSince = ProcessInfo.processInfo.systemUptime
                        self.startWatchdog()
                    case let .failure(message, cmioObjectID):
                        self.logger.error("iOS capture attach failed: \(message, privacy: .public)")
                        self.failRecovery(
                            message,
                            failedCMIOObjectID: cmioObjectID,
                            sawAbsenceSinceFailure: false
                        )
                    }
                }
            }
        }
    }

    private func detach() {
        cancelDiscovery()
        stopWatchdog()
        connectingTransactionGeneration = nil
        startupRuntimeError = nil
        attachedCMIOObjectID = nil
        coordinator.cancelPendingFrames(reason: .detached)
        if isRecording {
            coordinator.stopRecording(reason: "Recording stopped because the capture device disconnected.")
        }
        hasAudioInput = false
        sessionTransactionGeneration &+= 1
        nonisolated(unsafe) let captureSession = session
        sessionQueue.async {
            Self.stopAndClear(captureSession)
        }

        deviceUniqueID = nil
        deviceName = nil
        isRecording = false
        streamingSince = nil
        status = .picking
    }

    nonisolated private static func configureAndStart(
        _ session: AVCaptureSession,
        device: AVCaptureDevice,
        videoOutput: AVCaptureVideoDataOutput,
        audioOutput: AVCaptureAudioDataOutput,
        audioPreview: AVCaptureAudioPreviewOutput,
        cmioObjectID: UInt32?
    ) -> SessionAttachResult {
        if session.isRunning { session.stopRunning() }

        var failure: String?
        var warnings: [String] = []
        var hasAudioSource = device.hasMediaType(.muxed)
        var hasUsableAudioOutput = false

        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }

        do {
            let videoInput = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(videoInput) {
                session.addInput(videoInput)
                if let formatWarning = configureHighestResolutionFormat(for: device) {
                    warnings.append(formatWarning)
                }
            } else {
                failure = "Pilot couldn't add the selected iOS device as a video input."
            }
        } catch {
            failure = "Pilot couldn't open the selected iOS device: \(error.localizedDescription)"
        }

        if failure == nil {
            guard session.canAddOutput(videoOutput) else {
                Self.abortConfiguration(session)
                return .failure("Pilot couldn't add the required iOS video output.", cmioObjectID: cmioObjectID)
            }
            session.addOutput(videoOutput)

            if !hasAudioSource, let pairedAudio = pairedAudioDevice(forVideo: device) {
                do {
                    let audioInput = try AVCaptureDeviceInput(device: pairedAudio)
                    if session.canAddInput(audioInput) {
                        session.addInput(audioInput)
                        hasAudioSource = true
                    } else {
                        warnings.append("The exactly paired iOS audio input could not be added; recording video only.")
                    }
                } catch {
                    warnings.append("The exactly paired iOS audio input failed: \(error.localizedDescription)")
                }
            }

            if hasAudioSource {
                if session.canAddOutput(audioOutput) {
                    session.addOutput(audioOutput)
                    hasUsableAudioOutput = true
                } else {
                    warnings.append("The iOS audio data output could not be added; recording video only.")
                }
                if session.canAddOutput(audioPreview) {
                    session.addOutput(audioPreview)
                } else {
                    warnings.append("The iOS live audio monitor could not be added.")
                }
            }
        }

        if let failure {
            Self.abortConfiguration(session)
            return .failure(failure, cmioObjectID: cmioObjectID)
        }
        session.commitConfiguration()

        if !session.isRunning { session.startRunning() }
        guard session.isRunning else {
            Self.stopAndClear(session)
            return .failure("Pilot configured the selected iOS device, but capture did not start.", cmioObjectID: cmioObjectID)
        }
        return .success(hasAudioInput: hasUsableAudioOutput, warnings: warnings, cmioObjectID: cmioObjectID)
    }

    nonisolated private static func abortConfiguration(_ session: AVCaptureSession) {
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        session.commitConfiguration()
    }

    nonisolated private static func stopAndClear(_ session: AVCaptureSession) {
        if session.isRunning { session.stopRunning() }
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        session.commitConfiguration()
    }

    nonisolated private static func pairedAudioDevice(forVideo video: AVCaptureDevice) -> AVCaptureDevice? {
        let candidates = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external],
            mediaType: .audio,
            position: .unspecified
        ).devices

        return candidates.first {
            IOSCaptureAudioPairingPolicy.matches(
                videoUniqueID: video.uniqueID,
                audioUniqueID: $0.uniqueID
            )
        }
    }

    nonisolated private static func configureHighestResolutionFormat(for device: AVCaptureDevice) -> String? {
        guard device.formats.count > 1 else { return nil }
        let bestFormat = device.formats.max { lhs, rhs in
            let lhsSize = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let rhsSize = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            let lhsPixels = Int(lhsSize.width) * Int(lhsSize.height)
            let rhsPixels = Int(rhsSize.width) * Int(rhsSize.height)
            if lhsPixels != rhsPixels {
                return lhsPixels < rhsPixels
            }
            return lhs.videoSupportedFrameRateRanges.bestFrameRate
                < rhs.videoSupportedFrameRateRanges.bestFrameRate
        }

        guard let bestFormat, bestFormat != device.activeFormat else { return nil }
        do {
            try device.lockForConfiguration()
            device.activeFormat = bestFormat
            device.unlockForConfiguration()
            return nil
        } catch {
            return "Screen capture format selection failed: \(error.localizedDescription)"
        }
    }

    /// Log the saved recording's real dimensions so we can confirm it kept the
    /// device's native aspect ratio (a tall phone screen, not a 16:9 frame) —
    /// read from the finished file, independent of the live preview (issue #56).
    private func verifyNativeAspectRatio(of url: URL) {
        let logger = self.logger
        Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let size = try? await track.load(.naturalSize) else { return }
            let w = Int(size.width.rounded())
            let h = Int(size.height.rounded())
            logger.info("recording saved at \(w)x\(h) (\(h >= w ? "portrait" : "landscape"))")
        }
    }
}

private extension [AVFrameRateRange] {
    var bestFrameRate: Double {
        map(\.maxFrameRate).max() ?? 0
    }
}
