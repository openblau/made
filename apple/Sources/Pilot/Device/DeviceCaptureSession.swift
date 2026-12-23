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

/// Per-pane facade over the process-wide `AppleDeviceSupervisor` and shared
/// per-UDID `AppleDeviceStream`. Multiple panes viewing the same physical
/// iPhone/iPad share one USB capture session via GPU `AVSampleBufferDisplayLayer`
/// frame fan-out, staying warm across workspace switches with zero USB churn.
@MainActor
@Observable
final class DeviceCaptureSession: NSObject {
    /// Live video surface hosted by `DeviceCaptureHostView`. Created once so
    /// mounting/unmounting the view never mutates a running `AVCaptureSession`.
    @ObservationIgnored let displayLayer = AVSampleBufferDisplayLayer()
    /// Native video pixel dimensions reported by the live stream, for aspect-fit
    /// coordinate mapping in `DeviceCaptureHostView`.
    private(set) var captureSize: CGSize?

    var status: DeviceConnectionStatus = .picking
    var statusDetail: String?
    var devices: [IOSCaptureDevice] = []
    var isRefreshing: Bool = false
    /// Active CoreMediaIO or canonical device ID while streaming.
    var deviceUniqueID: String?
    /// Authoritative hardware UDID (`00008150-...`) when correlated via USB control plane.
    var deviceUDID: String?
    var deviceName: String?
    private(set) var preferredDeviceUniqueID: String?
    private(set) var preferredDeviceName: String?
    private(set) var isCameraPermissionDenied: Bool = false
    var isRecording: Bool = false
    var lastError: String?
    /// Increments on every successful clipboard write so the UI flashes a toast.
    var clipboardCopyCount: Int = 0
    /// Whether the live capture has an audio track wired up for recordings.
    var hasAudioInput: Bool = false
    /// Increments when recording starts without audio so the UI shows a notice.
    var recordingWithoutAudioCount: Int = 0

    @ObservationIgnored private let logger = Logger(subsystem: "app.blau.pilot.device", category: "capture")
    @ObservationIgnored private let selectionDefaults: UserDefaults
    @ObservationIgnored private let paneID: UUID
    @ObservationIgnored private let selectionPreferenceKey: String
    @ObservationIgnored private let selectionPreferenceNameKey: String
    @ObservationIgnored private let supervisor: AppleDeviceSupervisor
    @ObservationIgnored private let injectedDiscovery: (@Sendable () async -> DiscoveryResult)?
    @ObservationIgnored private var activeStream: AppleDeviceStream?
    @ObservationIgnored private var isPresentationVisible = true
    @ObservationIgnored private var isStarted = false
    @ObservationIgnored private var inventoryObservation: PilotObservation?
    @ObservationIgnored private var discoveryGeneration = 0
    @ObservationIgnored private var refreshPending = false

    struct DiscoveryResult: @unchecked Sendable {
        let attached: [AVCaptureDevice]
        let options: [IOSCaptureDevice]
    }

    private static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    init(
        paneID: UUID,
        defaults: UserDefaults = .standard,
        supervisor: AppleDeviceSupervisor = .shared,
        deviceDiscovery: (@Sendable () async -> DiscoveryResult)? = nil
    ) {
        self.paneID = paneID
        self.selectionDefaults = defaults
        self.supervisor = supervisor
        self.injectedDiscovery = deviceDiscovery
        self.selectionPreferenceKey = Self.preferenceKey(for: paneID)
        self.selectionPreferenceNameKey = Self.preferenceNameKey(for: paneID)
        self.preferredDeviceUniqueID = defaults.string(forKey: selectionPreferenceKey)
        self.preferredDeviceName = defaults.string(forKey: selectionPreferenceNameKey)
        super.init()

        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.clear.cgColor

        if deviceDiscovery == nil {
            if !supervisor.devices.isEmpty {
                devices = supervisor.devices
            } else if let cached = MobileDeviceCache.shared.appleDevices {
                devices = cached
            }
            isCameraPermissionDenied = supervisor.isCameraPermissionDenied
            observeSupervisorInventory()
        }
    }

    isolated deinit {
        inventoryObservation?.stop()
        unsubscribeFromStream()
    }

    // MARK: - Lifecycle

    /// Starts USB control-plane + CMIO discovery for a picker (e.g. New Tab)
    /// without prompting for Camera TCC until the user selects a device.
    func startForPicker() {
        isStarted = true
        isPresentationVisible = true
        guard injectedDiscovery == nil else {
            refreshDevices()
            return
        }
        startSupervisorIfAllowed()
        refreshDevices()
    }

    /// Starts the pane: if a saved device preference exists, attaches through
    /// the shared supervisor immediately; otherwise refreshes the picker list.
    /// Never cancels an in-flight `connect(_:)` call.
    func start() {
        isPresentationVisible = true
        if activeStream != nil {
            activeStream?.setSubscriberVisible(true, for: paneID)
            return
        }
        guard !isStarted else { return }
        isStarted = true
        guard injectedDiscovery == nil else {
            refreshDevices()
            return
        }
        startSupervisorIfAllowed()
        if let preferredID = preferredDeviceUniqueID {
            subscribeToStream(targetID: preferredID, preferredName: preferredDeviceName)
        } else {
            refreshDevices()
        }
    }

    /// Resumes a visible pane after a workspace switch. If its shared USB stream
    /// stayed warm, frame display and audio resume in 0 ms with zero USB churn.
    func resumePresentation() {
        isPresentationVisible = true
        if let activeStream {
            activeStream.setSubscriberVisible(true, for: paneID)
        } else {
            start()
        }
    }

    /// Pauses display rendering and audio when the pane hides (workspace switch),
    /// keeping the shared USB capture stream warm so switching back never bounces
    /// USB Config 6 <-> 5.
    func suspendPresentation() {
        isPresentationVisible = false
        PhoneControl.shared.stop(for: paneID)
        activeStream?.setSubscriberVisible(false, for: paneID)
    }

    func retry() {
        isStarted = true
        isPresentationVisible = true
        isCameraPermissionDenied = false
        lastError = nil
        guard injectedDiscovery == nil else {
            refreshDevices()
            return
        }
        startSupervisorIfAllowed()
        if let activeStream {
            activeStream.explicitRetry()
        } else if let preferredID = preferredDeviceUniqueID {
            subscribeToStream(targetID: preferredID, preferredName: preferredDeviceName)
        } else {
            refreshDevices()
        }
    }

    /// Hard teardown when a pane is closed, deleted, or switched to wireless.
    func stop() {
        isStarted = false
        isPresentationVisible = false
        discoveryGeneration &+= 1
        isRefreshing = false
        refreshPending = false
        PhoneControl.shared.stop(for: paneID)
        unsubscribeFromStream()
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        captureSize = nil
        deviceUniqueID = nil
        deviceUDID = nil
        deviceName = nil
        hasAudioInput = false
        isRecording = false
        statusDetail = nil
        status = .picking
    }

    // MARK: - Device list & selection

    static func preferenceKey(for paneID: UUID) -> String {
        "Pilot.DeviceCapture.preferredDevice.\(paneID.uuidString.lowercased())"
    }

    static func preferenceNameKey(for paneID: UUID) -> String {
        "Pilot.DeviceCapture.preferredDeviceName.\(paneID.uuidString.lowercased())"
    }

    func refreshDevices() {
        if let injectedDiscovery {
            refreshInjectedDevices(using: injectedDiscovery)
            return
        }
        startSupervisorIfAllowed()
        isRefreshing = true
        Task { [weak self] in
            guard let self else { return }
            let list = await self.supervisor.refreshInventory()
            self.devices = list
            self.isRefreshing = self.supervisor.isRefreshing
            self.isCameraPermissionDenied = self.supervisor.isCameraPermissionDenied
            self.lastError = nil
            if self.activeStream == nil, self.isStarted, let preferredID = self.preferredDeviceUniqueID,
               let matched = AppleDeviceIdentity.match(
                   preferredID: preferredID,
                   preferredName: self.preferredDeviceName,
                   in: list
               ) {
                self.subscribeToStream(targetID: matched.id, preferredName: matched.name)
            }
        }
    }

    func connect(_ option: IOSCaptureDevice) {
        // Set `isStarted` synchronously so a subsequent `start()` / `resumePresentation()`
        // from `DevicePaneViewController` cannot race or cancel this selection.
        isStarted = true
        isPresentationVisible = true
        lastError = nil
        status = .connecting
        statusDetail = "Connecting to \(option.name)…"

        preferredDeviceUniqueID = option.id
        preferredDeviceName = option.name
        deviceName = option.name
        deviceUDID = option.udid
        selectionDefaults.set(option.id, forKey: selectionPreferenceKey)
        selectionDefaults.set(option.name, forKey: selectionPreferenceNameKey)

        guard injectedDiscovery == nil else { return }
        startSupervisorIfAllowed()
        subscribeToStream(targetID: option.id, preferredName: option.name)
    }

    func chooseAnotherDevice() {
        guard !isCameraPermissionDenied else { return }
        PhoneControl.shared.stop(for: paneID)
        unsubscribeFromStream()
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true)
        captureSize = nil
        deviceUniqueID = nil
        deviceUDID = nil
        deviceName = nil
        hasAudioInput = false
        isRecording = false
        statusDetail = nil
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

    // MARK: - Recording & Screenshot

    func toggleRecording() {
        guard status == .streaming || isRecording, let activeStream else { return }
        let starting = !isRecording
        activeStream.toggleRecording()
        if starting, activeStream.latestDevice != nil, !hasAudioInput {
            recordingWithoutAudioCount += 1
        }
    }

    func currentFrame() -> CGImage? {
        guard status == .streaming else { return nil }
        return activeStream?.currentFrame()
    }

    func takeScreenshot() {
        guard status == .streaming, let activeStream else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let cgImage = try await activeStream.nextFrame()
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

    func copyScreenshotToClipboard() {
        guard status == .streaming, let activeStream else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let cgImage = try await activeStream.nextFrame()
                let pngData = await Self.encodePNGOffMain(cgImage: cgImage)
                let image = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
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

    // MARK: - Stream Subscription

    private func startSupervisorIfAllowed() {
        // Never spin up real hardware monitors inside XCTest unless the test
        // explicitly injected a non-shared test supervisor.
        guard supervisor !== AppleDeviceSupervisor.shared || !Self.isRunningUnderXCTest else { return }
        supervisor.startMonitoring()
    }

    private func observeSupervisorInventory() {
        let obs = PilotObservation { [weak self] in
            guard let self else { return }
            let latest = self.supervisor.devices
            let refreshing = self.supervisor.isRefreshing
            let denied = self.supervisor.isCameraPermissionDenied
            if self.supervisor.hasCompletedInitialScan || !latest.isEmpty {
                if self.devices != latest {
                    self.devices = latest
                }
            }
            if self.isRefreshing != refreshing {
                self.isRefreshing = refreshing
            }
            if self.activeStream == nil, self.isCameraPermissionDenied != denied {
                self.isCameraPermissionDenied = denied
            }
        }
        obs.start()
        inventoryObservation = obs
    }

    private func subscribeToStream(targetID: String, preferredName: String?) {
        let targetStream = supervisor.stream(forTargetID: targetID, preferredName: preferredName)
        if activeStream === targetStream {
            targetStream.setSubscriberVisible(isPresentationVisible, for: paneID)
            return
        }
        unsubscribeFromStream()
        activeStream = targetStream
        targetStream.addSubscriber(AppleDeviceStream.Subscriber(
            paneID: paneID,
            displayLayer: displayLayer,
            isVisible: isPresentationVisible,
            onSnapshot: { [weak self] snapshot in
                self?.applyStreamSnapshot(snapshot)
            },
            onDimensions: { [weak self] size in
                self?.captureSize = size
            },
            onRecordingFinished: { [weak self] url, errorMessage in
                self?.recordingDidFinish(url: url, errorMessage: errorMessage)
            }
        ))
    }

    private func unsubscribeFromStream() {
        guard let existing = activeStream else { return }
        activeStream = nil
        existing.removeSubscriber(paneID: paneID)
    }

    private func applyStreamSnapshot(_ snapshot: AppleDeviceStreamSnapshot) {
        status = snapshot.status
        statusDetail = snapshot.statusDetail
        hasAudioInput = snapshot.hasAudioInput
        isRecording = snapshot.isRecording
        isCameraPermissionDenied = snapshot.isCameraPermissionDenied
        if let error = snapshot.lastError {
            lastError = error
        }
        if let name = snapshot.deviceName, !name.isEmpty {
            deviceName = name
            if preferredDeviceName != name {
                preferredDeviceName = name
                selectionDefaults.set(name, forKey: selectionPreferenceNameKey)
            }
        }
        deviceUDID = snapshot.udid
        if let canonicalID = snapshot.deviceID, !canonicalID.isEmpty,
           preferredDeviceUniqueID != canonicalID,
           AppleDeviceIdentity.isHardwareUDID(canonicalID) {
            // Upgrade persisted preference from a legacy CMIO UUID to the stable hardware UDID.
            preferredDeviceUniqueID = canonicalID
            selectionDefaults.set(canonicalID, forKey: selectionPreferenceKey)
        }
        if snapshot.status == .streaming {
            deviceUniqueID = snapshot.cmioUniqueID ?? snapshot.deviceID
        } else {
            deviceUniqueID = nil
        }
    }

    private func recordingDidFinish(url: URL, errorMessage: String?) {
        isRecording = false
        if let errorMessage {
            lastError = "Recording failed: \(errorMessage)"
            logger.error("recording failed: \(errorMessage)")
            return
        }
        verifyNativeAspectRatio(of: url)
    }

    private func refreshInjectedDevices(using discovery: @escaping @Sendable () async -> DiscoveryResult) {
        guard !isRefreshing else {
            refreshPending = true
            return
        }
        refreshPending = false
        isRefreshing = true
        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        Task { [weak self] in
            let result = await discovery()
            guard let self, generation == self.discoveryGeneration else { return }
            self.isRefreshing = false
            if self.refreshPending {
                self.refreshInjectedDevices(using: discovery)
                return
            }
            self.devices = result.options
            self.lastError = nil
            if self.deviceUniqueID == nil, self.isStarted, self.preferredDeviceUniqueID == nil {
                self.status = .picking
            }
        }
    }

    // MARK: - CMIO & Hardware Helpers

    /// Flip `kCMIOHardwarePropertyAllowScreenCaptureDevices` so macOS publishes
    /// USB-tethered iPhones/iPads as `AVCaptureDevice`s. Idempotent.
    nonisolated static func enableScreenCaptureDevices() {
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

    static func loadDevices() async -> DiscoveryResult {
        let options = await AppleDeviceSupervisor.shared.refreshInventory()
        return DiscoveryResult(attached: [], options: options)
    }

    nonisolated static func attachedScreenCaptureDevices() -> [AVCaptureDevice] {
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

        var byUniqueID: [String: AVCaptureDevice] = [:]
        for device in video where Self.isEligibleIOSScreenCaptureDevice(device) {
            byUniqueID[device.uniqueID] = device
        }
        for device in muxed where Self.isEligibleIOSScreenCaptureDevice(device) {
            byUniqueID[device.uniqueID] = device
        }
        return Array(byUniqueID.values)
    }

    nonisolated static func pairedAudioDevice(forVideo video: AVCaptureDevice) -> AVCaptureDevice? {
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

    nonisolated static func configureHighestResolutionFormat(for device: AVCaptureDevice) -> String? {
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

    // MARK: - PNG Encoding & Timestamps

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
