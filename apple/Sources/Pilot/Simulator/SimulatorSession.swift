import AVFoundation
import AppKit
import CoreGraphics
import Foundation
import OSLog

/// Pure, testable reconnect and retry policy for `SimulatorSession`.
/// Mirrors Apple's `SimDeviceScreenAdapter` post-boot retry ladder while
/// bounding automatic reconnects so a broken CoreSimulator daemon surfaces an
/// actionable failure instead of spinning forever.
struct SimulatorReconnectPolicy: Sendable, Equatable {
    enum RecoveryDecision: Sendable, Equatable {
        case externalShutdown(String)
        case reconnect(delay: Duration, reverifyBoot: Bool)
        case giveUp(String)
    }

    let startupRetryDelays: [Duration]
    let hidAttachRetryDelays: [Duration]
    let recoveryDelay: Duration
    let thrashWindow: TimeInterval
    let maxQuickRecoveries: Int
    private(set) var consecutiveQuickRecoveries = 0

    init(
        startupRetryDelays: [Duration] = [
            .milliseconds(150),
            .milliseconds(300),
            .milliseconds(500),
            .milliseconds(800),
            .milliseconds(1_200),
        ],
        hidAttachRetryDelays: [Duration] = [
            .milliseconds(400),
            .milliseconds(800),
            .milliseconds(1_500),
        ],
        recoveryDelay: Duration = .milliseconds(350),
        thrashWindow: TimeInterval = 15,
        maxQuickRecoveries: Int = 3
    ) {
        self.startupRetryDelays = startupRetryDelays
        self.hidAttachRetryDelays = hidAttachRetryDelays
        self.recoveryDelay = recoveryDelay
        self.thrashWindow = thrashWindow
        self.maxQuickRecoveries = maxQuickRecoveries
    }

    mutating func reset() {
        consecutiveQuickRecoveries = 0
    }

    mutating func recordInvalidation(
        reason: SimConnectionInvalidationReason,
        deviceName: String,
        now: TimeInterval,
        streamingSince: TimeInterval?
    ) -> RecoveryDecision {
        if reason.isExternalShutdown {
            consecutiveQuickRecoveries = 0
            return .externalShutdown("\(deviceName) was shut down.")
        }

        if let since = streamingSince, now - since < thrashWindow {
            consecutiveQuickRecoveries += 1
        } else {
            consecutiveQuickRecoveries = 0
        }

        if consecutiveQuickRecoveries > maxQuickRecoveries {
            return .giveUp(
                "Lost the connection to \(deviceName) repeatedly (\(reason.logDescription)). Click Retry to reconnect."
            )
        }

        let reverifyBoot: Bool = switch reason {
        case .contextInvalidated, .serviceReconnected, .deviceNotBooted, .deviceRebooted:
            true
        case .staleIOClient, .surfaceUnavailable:
            false
        }
        return .reconnect(delay: recoveryDelay, reverifyBoot: reverifyBoot)
    }
}

/// Drives one iPhone Simulator pane via **direct simulator forwarding**: boots a
/// device with `simctl`, captures its framebuffer `IOSurface` straight from
/// CoreSimulator/SimulatorKit via a fresh `SimServiceContext` (never Apple's
/// poisoned shared context cache), and injects touch/keyboard with SimulatorKit's
/// HID client.
///
/// Runtime-only (the registry keys it by `Pane.id`); no SwiftData. Async capture
/// work is tagged with a monotonic `captureGeneration` so a teardown or new boot
/// invalidates superseded work.
@MainActor
@Observable
final class SimulatorSession {
    enum Status: Equatable {
        case picking
        case booting(String)
        case starting(String)
        case streaming
        case failed(String)
        case toolingMissing
    }

    var status: Status = .picking
    var devices: [SimRuntimeGroup] = []
    var isRefreshing = false
    var lastError: String?
    var isRecording = false
    /// Increments after each successful clipboard write so the pane can show a
    /// confirmation even when screenshots are copied back-to-back.
    var clipboardCopyCount = 0

    private(set) var bootedDeviceName: String?
    private(set) var bootedUDID: String?
    private(set) var activeDevice: SimDevice?
    var canRetry: Bool { activeDevice != nil }

    /// Live video surface; hosted by `SimulatorCaptureHostView`.
    @ObservationIgnored let displayLayer = AVSampleBufferDisplayLayer()
    /// Framebuffer pixel size, for input coordinate mapping. Read directly by the
    /// (AppKit) host view, so it doesn't need SwiftUI observation.
    @ObservationIgnored private(set) var captureSize: CGSize?

    @ObservationIgnored private var framebuffer: SimulatorFramebuffer?
    @ObservationIgnored private var hid: SimulatorHID?
    @ObservationIgnored private var captureGeneration = 0
    @ObservationIgnored private var isPresentationActive = true
    @ObservationIgnored private var streamingSince: TimeInterval?
    @ObservationIgnored private var reconnectPolicy = SimulatorReconnectPolicy()
    @ObservationIgnored private var hidAttachTask: Task<Void, Never>?
    @ObservationIgnored private var hidRecoveryCount = 0
    @ObservationIgnored private var recordingProcess: Process?
    @ObservationIgnored private var recordingID: UUID?
    @ObservationIgnored private var recordingURL: URL?
    @ObservationIgnored private var recordingStopWasRequested = false
    @ObservationIgnored private let logger = Logger(subsystem: "app.blau.pilot.simulator", category: "session")

    private static let maxHIDRecoveriesPerStream = 4

    init() {
        devices = MobileDeviceCache.shared.simulators ?? []
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.clear.cgColor
    }

    // MARK: - Device list

    private enum LoadResult: Sendable {
        case success([SimRuntimeGroup])
        case toolingMissing
        case failure(String)
    }

    func refreshDevices() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task {
            let result = await Self.loadDevices()
            self.isRefreshing = false
            switch result {
            case .success(let groups):
                self.devices = groups
                MobileDeviceCache.shared.record(simulators: groups)
                self.lastError = nil
                if self.status == .toolingMissing { self.status = .picking }
            case .toolingMissing:
                self.status = .toolingMissing
            case .failure(let message):
                self.logger.error("simctl list failed: \(message, privacy: .public)")
                self.devices = []
                self.lastError = message
            }
        }
    }

    private static func loadDevices() async -> LoadResult {
        await Task.detached(priority: .userInitiated) {
            do {
                return .success(try SimctlBridge.listDevices())
            } catch SimctlError.toolingMissing {
                return .toolingMissing
            } catch {
                return .failure(error.localizedDescription)
            }
        }.value
    }

    // MARK: - Boot + capture

    func boot(_ device: SimDevice) {
        reconnectPolicy.reset()
        beginConnection(to: device, verifyBoot: true, initialStatus: .booting(device.name))
    }

    func retry() {
        guard let device = activeDevice else { return }
        boot(device)
    }

    private func beginConnection(to device: SimDevice, verifyBoot: Bool, initialStatus: Status) {
        captureGeneration &+= 1
        let generation = captureGeneration
        teardownCapture()

        activeDevice = device
        bootedDeviceName = device.name
        bootedUDID = device.udid
        status = initialStatus

        Task { [weak self] in
            if verifyBoot {
                let outcome = await Self.performBoot(device)
                guard let self, generation == self.captureGeneration else { return }
                switch outcome {
                case .none:
                    self.status = .starting(device.name)
                    self.startCapture(device: device, generation: generation)
                case .toolingMissing:
                    self.status = .toolingMissing
                case .message(let message):
                    self.logger.error("simulator boot failed for \(device.udid, privacy: .public): \(message, privacy: .public)")
                    self.status = .failed(message)
                }
            } else {
                guard let self, generation == self.captureGeneration else { return }
                self.startCapture(device: device, generation: generation)
            }
        }
    }

    private enum BootOutcome: Sendable { case none; case toolingMissing; case message(String) }

    /// Always invokes `simctl boot` (which tolerates already-booted/booting
    /// devices) instead of trusting a cached `SimDevice.isBooted` snapshot from
    /// the picker, then waits for `bootstatus -b` so system services are ready.
    private static func performBoot(_ device: SimDevice) async -> BootOutcome {
        await Task.detached(priority: .userInitiated) {
            do {
                try SimctlBridge.boot(udid: device.udid)
                try SimctlBridge.bootStatus(udid: device.udid)
                return .none
            } catch SimctlError.toolingMissing {
                return .toolingMissing
            } catch SimctlError.commandFailed(let message) {
                return .message(message)
            } catch {
                return .message(error.localizedDescription)
            }
        }.value
    }

    private struct CaptureStartResult: Sendable {
        let hid: SimulatorHID?
        let framebuffer: SimulatorFramebuffer?
        let errorDescription: String?
    }

    func setPresentationActive(_ active: Bool) {
        guard isPresentationActive != active else { return }
        isPresentationActive = active
        framebuffer?.setPaused(!active)
    }

    private func startCapture(device: SimDevice, generation: Int) {
        guard generation == captureGeneration else { return }
        let udid = device.udid
        let startPaused = !isPresentationActive
        let retryDelays = reconnectPolicy.startupRetryDelays
        nonisolated(unsafe) let sampleRenderer = displayLayer.sampleBufferRenderer
        let logger = self.logger

        Task { [weak self] in
            let onSize: @Sendable (Int, Int) -> Void = { [weak self] width, height in
                Task { @MainActor in
                    guard let self, generation == self.captureGeneration else { return }
                    self.captureSize = CGSize(width: width, height: height)
                }
            }
            let onFramebufferInvalidated: @Sendable (SimConnectionInvalidationReason) -> Void = { [weak self] reason in
                Task { @MainActor in
                    self?.handleFramebufferInvalidation(reason, generation: generation)
                }
            }
            let onHIDInvalidated: @Sendable (String) -> Void = { [weak self] reason in
                Task { @MainActor in
                    self?.handleHIDInvalidation(reason, generation: generation)
                }
            }

            let result = await Task.detached(priority: .userInitiated) { () -> CaptureStartResult in
                // Keep xcode-select, dlopen, and CoreSimulator XPC off @MainActor.
                // Retry across post-boot SimRenderServer / CoreSimulator bringup races,
                // opening a brand-new SimServiceContext on every attempt so we never
                // inherit a stale connection or invalidated context.
                let totalAttempts = retryDelays.count + 1
                var lastErrorDescription = "unknown error"

                for attempt in 0..<totalAttempts {
                    if Task.isCancelled {
                        return CaptureStartResult(hid: nil, framebuffer: nil, errorDescription: "cancelled")
                    }
                    let framebuffer = SimulatorFramebuffer(
                        renderer: sampleRenderer,
                        onSize: onSize,
                        onInvalidated: onFramebufferInvalidated
                    )
                    do {
                        let connection = try SimPrivateFrameworks.openConnection(
                            udid: udid,
                            refreshDeveloperDir: attempt > 0
                        )
                        do {
                            try framebuffer.start(connection: connection, paused: startPaused)
                        } catch {
                            framebuffer.stop()
                            connection.invalidate()
                            throw error
                        }
                        let hid = try? SimulatorHID(
                            connection: connection,
                            ownsConnection: false,
                            onInvalidated: onHIDInvalidated
                        )
                        if attempt > 0 {
                            logger.notice("simulator capture attached on attempt \(attempt + 1) for \(udid, privacy: .public)")
                        }
                        return CaptureStartResult(hid: hid, framebuffer: framebuffer, errorDescription: nil)
                    } catch {
                        framebuffer.stop()
                        lastErrorDescription = error.localizedDescription
                        logger.warning(
                            "simulator capture attempt \(attempt + 1)/\(totalAttempts) failed for \(udid, privacy: .public): \(lastErrorDescription, privacy: .public)"
                        )
                        if attempt < retryDelays.count {
                            try? await Task.sleep(for: retryDelays[attempt])
                        }
                    }
                }
                return CaptureStartResult(hid: nil, framebuffer: nil, errorDescription: lastErrorDescription)
            }.value

            guard let self, generation == self.captureGeneration else {
                result.hid?.stop()
                result.framebuffer?.stop()
                return
            }
            if let framebuffer = result.framebuffer {
                self.hid = result.hid
                self.framebuffer = framebuffer
                self.hidRecoveryCount = 0
                self.streamingSince = ProcessInfo.processInfo.systemUptime
                framebuffer.setPaused(!self.isPresentationActive)
                self.status = .streaming
                if result.hid == nil {
                    self.scheduleHIDAttachmentRetry(udid: udid, generation: generation)
                }
            } else {
                self.status = .failed(
                    "Couldn't read the simulator framebuffer (\(result.errorDescription ?? "unknown error")). This needs a full Xcode with the private CoreSimulator/SimulatorKit frameworks."
                )
            }
        }
    }

    private func handleFramebufferInvalidation(_ reason: SimConnectionInvalidationReason, generation: Int) {
        guard generation == captureGeneration, let device = activeDevice else { return }
        logger.warning("simulator session invalidated (\(device.name, privacy: .public)): \(reason.logDescription, privacy: .public)")

        let decision = reconnectPolicy.recordInvalidation(
            reason: reason,
            deviceName: device.name,
            now: ProcessInfo.processInfo.systemUptime,
            streamingSince: streamingSince
        )

        switch decision {
        case .externalShutdown(let message):
            captureGeneration &+= 1
            teardownCapture()
            status = .failed(message)
        case .giveUp(let message):
            captureGeneration &+= 1
            teardownCapture()
            status = .failed(message)
        case .reconnect(let delay, let reverifyBoot):
            captureGeneration &+= 1
            let reconnectGeneration = captureGeneration
            teardownCapture()
            status = .starting(device.name)
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, reconnectGeneration == self.captureGeneration else { return }
                self.beginConnection(
                    to: device,
                    verifyBoot: reverifyBoot,
                    initialStatus: reverifyBoot ? .booting(device.name) : .starting(device.name)
                )
            }
        }
    }

    private func handleHIDInvalidation(_ reason: String, generation: Int) {
        guard generation == captureGeneration,
              status == .streaming,
              let udid = bootedUDID else { return }
        hid?.stop()
        hid = nil
        guard hidRecoveryCount < Self.maxHIDRecoveriesPerStream else {
            logger.error("simulator HID recovery cap reached (\(reason, privacy: .public))")
            return
        }
        hidRecoveryCount += 1
        logger.warning("rebuilding simulator HID (\(self.hidRecoveryCount)/\(Self.maxHIDRecoveriesPerStream)): \(reason, privacy: .public)")
        scheduleHIDAttachmentRetry(udid: udid, generation: generation)
    }

    private func scheduleHIDAttachmentRetry(udid: String, generation: Int) {
        hidAttachTask?.cancel()
        let delays = reconnectPolicy.hidAttachRetryDelays
        let logger = self.logger
        hidAttachTask = Task { [weak self] in
            let onHIDInvalidated: @Sendable (String) -> Void = { [weak self] reason in
                Task { @MainActor in
                    self?.handleHIDInvalidation(reason, generation: generation)
                }
            }
            for delay in delays {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled,
                      let self,
                      generation == self.captureGeneration,
                      self.status == .streaming,
                      self.hid == nil else { return }

                let freshHID = await Task.detached(priority: .userInitiated) { () -> SimulatorHID? in
                    do {
                        return try SimulatorHID(deviceUDID: udid, onInvalidated: onHIDInvalidated)
                    } catch {
                        logger.debug("simulator HID retry failed: \(error.localizedDescription, privacy: .public)")
                        return nil
                    }
                }.value

                guard !Task.isCancelled,
                      generation == self.captureGeneration,
                      self.status == .streaming,
                      self.hid == nil else {
                    freshHID?.stop()
                    return
                }
                if let freshHID {
                    self.hid = freshHID
                    logger.notice("simulator HID reattached for \(udid, privacy: .public)")
                    return
                }
            }
        }
    }

    // MARK: - Teardown

    private func teardownCapture() {
        hidAttachTask?.cancel()
        hidAttachTask = nil
        stopRecording()
        hid?.stop()
        hid = nil
        framebuffer?.stop()
        framebuffer = nil
        streamingSince = nil
        captureSize = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    /// Stop capturing but leave the simulator booted. Called by the registry on
    /// pane removal.
    func stop() {
        captureGeneration &+= 1
        teardownCapture()
    }

    func chooseAnotherDevice() {
        stop()
        activeDevice = nil
        bootedDeviceName = nil
        bootedUDID = nil
        reconnectPolicy.reset()
        status = .picking
        refreshDevices()
    }

    func shutdownSimulator() {
        let udid = bootedUDID
        stop()
        activeDevice = nil
        bootedDeviceName = nil
        bootedUDID = nil
        reconnectPolicy.reset()
        status = .picking
        if let udid {
            Task {
                await Self.performShutdown(udid)
                self.refreshDevices()
            }
        } else {
            refreshDevices()
        }
    }

    private static func performShutdown(_ udid: String) async {
        await Task.detached(priority: .utility) { try? SimctlBridge.shutdown(udid: udid) }.value
    }

    // MARK: - Media capture

    func toggleRecording() {
        guard status == .streaming || isRecording else { return }
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        guard !isRecording, status == .streaming, let udid = bootedUDID else { return }

        let url = Self.timestampedURL(name: "Simulator Recording", ext: "mov")
        let process = SimctlBridge.makeVideoRecordingProcess(udid: udid, to: url)
        let id = UUID()
        process.terminationHandler = { [weak self] process in
            let status = process.terminationStatus
            Task { @MainActor [weak self] in
                self?.recordingDidFinish(id: id, terminationStatus: status)
            }
        }

        // Install the identity before launch so even an immediate simctl exit
        // is matched by the termination callback. Roll it back if launch itself
        // throws before a child process exists.
        recordingProcess = process
        recordingID = id
        recordingURL = url
        recordingStopWasRequested = false
        isRecording = true
        lastError = nil

        do {
            try process.run()
        } catch {
            recordingProcess = nil
            recordingID = nil
            recordingURL = nil
            recordingStopWasRequested = false
            isRecording = false
            lastError = "Couldn't start recording: \(error.localizedDescription)"
            logger.error("start recording failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Send SIGINT instead of terminating the process so `simctl` writes the
    /// movie trailer and leaves a playable file on the Desktop.
    private func stopRecording() {
        guard let process = recordingProcess else { return }
        recordingStopWasRequested = true
        if process.isRunning {
            process.interrupt()
        }
    }

    private func recordingDidFinish(id: UUID, terminationStatus: Int32) {
        guard recordingID == id else { return }

        let stopWasRequested = recordingStopWasRequested
        let url = recordingURL
        recordingProcess = nil
        recordingID = nil
        recordingURL = nil
        recordingStopWasRequested = false
        isRecording = false

        let fileSize = url.flatMap { url -> Int64? in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes?[.size] as? NSNumber)?.int64Value
        } ?? 0
        guard fileSize > 0 else {
            lastError = "Recording ended without producing a video."
            logger.error("simulator recording produced no video")
            return
        }

        if !stopWasRequested, terminationStatus != 0 {
            lastError = "Recording stopped unexpectedly (simctl exited \(terminationStatus))."
            logger.error("simulator recording exited unexpectedly: \(terminationStatus)")
        } else {
            lastError = nil
        }
    }

    func takeScreenshot() {
        guard status == .streaming, let udid = bootedUDID else { return }
        let url = Self.timestampedURL(name: "Simulator Screenshot", ext: "png")
        Task { [weak self] in
            let errorMessage = await Self.saveScreenshot(udid: udid, to: url)
            guard let self, self.bootedUDID == udid else { return }
            if let errorMessage {
                self.lastError = "Couldn't save screenshot: \(errorMessage)"
                self.logger.error("save screenshot failed: \(errorMessage, privacy: .public)")
            } else {
                self.lastError = nil
            }
        }
    }

    func copyScreenshotToClipboard() {
        guard status == .streaming, let udid = bootedUDID else { return }
        Task { [weak self] in
            let result = await Self.captureScreenshotData(udid: udid)
            guard let self, self.bootedUDID == udid else { return }
            switch result {
            case .success(let pngData):
                guard let image = NSImage(data: pngData) else {
                    self.lastError = "Couldn't decode the simulator screenshot."
                    return
                }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                let wroteImage = pasteboard.writeObjects([image])
                let wrotePNG = pasteboard.setData(pngData, forType: .png)
                let wroteAny = wroteImage || wrotePNG
                if wroteAny {
                    self.lastError = nil
                    self.clipboardCopyCount &+= 1
                } else {
                    self.lastError = "Couldn't put the screenshot on the clipboard."
                }
            case .failure(let message):
                self.lastError = "Couldn't copy screenshot: \(message)"
                self.logger.error("copy screenshot failed: \(message, privacy: .public)")
            }
        }
    }

    private enum ScreenshotDataResult: Sendable {
        case success(Data)
        case failure(String)
    }

    private static func saveScreenshot(udid: String, to url: URL) async -> String? {
        await Task.detached(priority: .userInitiated) {
            do {
                try SimctlBridge.takeScreenshot(udid: udid, to: url)
                return nil
            } catch {
                return simctlErrorMessage(error)
            }
        }.value
    }

    private static func captureScreenshotData(udid: String) async -> ScreenshotDataResult {
        await Task.detached(priority: .userInitiated) {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("Pilot Simulator Screenshot \(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: url) }
            do {
                try SimctlBridge.takeScreenshot(udid: udid, to: url)
                return .success(try Data(contentsOf: url))
            } catch {
                return .failure(simctlErrorMessage(error))
            }
        }.value
    }

    nonisolated private static func simctlErrorMessage(_ error: Error) -> String {
        switch error {
        case SimctlError.toolingMissing:
            "Full Xcode is required to capture the simulator."
        case SimctlError.commandFailed(let message):
            message
        default:
            error.localizedDescription
        }
    }

    private static func timestampedURL(name: String, ext: String) -> URL {
        CaptureTimestampFormatter.mediaURL(name: name, ext: ext)
    }

    // MARK: - Input (normalized 0…1 coords, forwarded straight to the simulator)

    func touch(_ phase: SimulatorHID.TouchPhase, normalizedX: Double, normalizedY: Double, edge: SimulatorHID.Edge = .none) {
        hid?.sendTouch(phase, x: normalizedX, y: normalizedY, edge: edge)
    }

    /// Two-finger pinch (normalized coords for each finger).
    func pinch(_ phase: SimulatorHID.TouchPhase, x1: Double, y1: Double, x2: Double, y2: Double) {
        hid?.sendMultiTouch(phase, x1: x1, y1: y1, x2: x2, y2: y2)
    }

    /// Trackpad scroll, as normalized deltas + the cursor anchor.
    func scroll(normalizedDX: Double, normalizedDY: Double, anchorX: Double, anchorY: Double) {
        hid?.sendScroll(normalizedDX: normalizedDX, normalizedDY: normalizedDY, anchorX: anchorX, anchorY: anchorY)
    }

    func goHome() {
        hid?.sendHome()
    }

    func keyUsage(_ usage: UInt32, down: Bool) {
        hid?.sendKeyUsage(usage, down: down)
    }
}
