import AVFoundation
import AppKit
import CoreMedia
import CoreMediaIO
import Foundation
import OSLog

/// Thread-safe frame fan-out hub invoked on `frameQueue` (never touches main actor per frame).
private final class AppleDeviceFrameBroadcaster: NSObject,
    AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate,
    @unchecked Sendable {
    private let lock = NSLock()
    private let coordinator: CaptureCoordinator
    private var renderers: [UUID: (renderer: AVSampleBufferVideoRenderer, visible: Bool)] = [:]
    private var latestDisplaySample: CMSampleBuffer?
    private var lastDimensions: CGSize = .zero
    private var hasDeliveredFrame = false
    var onDimensionsChanged: (@Sendable (CGSize) -> Void)?
    var onFirstFrame: (@Sendable () -> Void)?

    init(coordinator: CaptureCoordinator) {
        self.coordinator = coordinator
    }

    @MainActor
    func register(paneID: UUID, layer: AVSampleBufferDisplayLayer, visible: Bool) {
        let renderer = layer.sampleBufferRenderer
        let cached: CMSampleBuffer? = lock.withLock {
            renderers[paneID] = (renderer, visible)
            return visible ? latestDisplaySample : nil
        }
        if let cached {
            enqueue(cached, on: renderer)
        }
    }

    @MainActor
    func setVisible(_ visible: Bool, for paneID: UUID) {
        let cached: (AVSampleBufferVideoRenderer, CMSampleBuffer)? = lock.withLock {
            guard var entry = renderers[paneID] else { return nil }
            entry.visible = visible
            renderers[paneID] = entry
            if visible, let sample = latestDisplaySample {
                return (entry.renderer, sample)
            }
            return nil
        }
        if let (renderer, sample) = cached {
            enqueue(sample, on: renderer)
        }
    }

    func unregister(paneID: UUID) {
        lock.withLock { _ = renderers.removeValue(forKey: paneID) }
    }

    func resetForNewAttach() {
        lock.withLock {
            hasDeliveredFrame = false
        }
    }

    func clearCachedFrame() {
        let targets: [AVSampleBufferVideoRenderer] = lock.withLock {
            latestDisplaySample = nil
            lastDimensions = .zero
            hasDeliveredFrame = false
            return renderers.values.map(\.renderer)
        }
        for renderer in targets {
            renderer.flush(removingDisplayedImage: true)
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        coordinator.captureOutput(output, didOutput: sampleBuffer, from: connection)
        guard output is AVCaptureVideoDataOutput else { return }

        if let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let dims = CMVideoFormatDescriptionGetDimensions(format)
            let size = CGSize(width: CGFloat(dims.width), height: CGFloat(dims.height))
            if size.width > 0, size.height > 0 {
                let changed: Bool = lock.withLock {
                    guard size != lastDimensions else { return false }
                    lastDimensions = size
                    return true
                }
                if changed {
                    onDimensionsChanged?(size)
                }
            }
        }

        let isFirst: Bool = lock.withLock {
            if hasDeliveredFrame { return false }
            hasDeliveredFrame = true
            return true
        }
        if isFirst {
            onFirstFrame?()
        }

        guard let displayCopy = makeImmediateDisplayCopy(of: sampleBuffer) else { return }
        let targets: [AVSampleBufferVideoRenderer] = lock.withLock {
            latestDisplaySample = displayCopy
            return renderers.values.compactMap { $0.visible ? $0.renderer : nil }
        }
        for renderer in targets {
            enqueue(displayCopy, on: renderer)
        }
    }

    private func makeImmediateDisplayCopy(of sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopy(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleBufferOut: &copy
        ) == noErr, let copy else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(copy, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately as NSString] = true
        }
        return copy
    }

    private func enqueue(_ sample: CMSampleBuffer, on renderer: AVSampleBufferVideoRenderer) {
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        if renderer.isReadyForMoreMediaData {
            renderer.enqueue(sample)
        }
    }
}

/// Shared per-physical-device capture engine supervised by `AppleDeviceSupervisor`.
/// One `AVCaptureSession` serves any number of pane subscribers via GPU
/// `AVSampleBufferDisplayLayer` frame fan-out and stays warm across workspace switches.
@MainActor
final class AppleDeviceStream: NSObject {
    struct Subscriber {
        let paneID: UUID
        let displayLayer: AVSampleBufferDisplayLayer
        var isVisible: Bool
        let onSnapshot: @MainActor (AppleDeviceStreamSnapshot) -> Void
        let onDimensions: @MainActor (CGSize) -> Void
        let onRecordingFinished: @MainActor (URL, String?) -> Void
    }

    private(set) var canonicalKey: String
    private(set) var targetID: String
    private(set) var preferredName: String?
    private(set) var latestDevice: IOSCaptureDevice?
    private(set) var captureDimensions: CGSize?

    var subscriberCount: Int { subscribers.count }

    private weak var supervisor: AppleDeviceSupervisor?
    private let logger = Logger(subsystem: "app.blau.pilot.device", category: "stream")
    private let session = AVCaptureSession()
    private let audioPreview = AVCaptureAudioPreviewOutput()
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()
    private let frameQueue = DispatchQueue(label: "app.blau.pilot.device.stream-frames")
    private let coordinator = CaptureCoordinator()
    private let broadcaster: AppleDeviceFrameBroadcaster

    private var subscribers: [UUID: Subscriber] = [:]
    private var epoch: UInt64 = 0
    private var circuitBreaker = AppleDeviceCircuitBreaker()
    private var status: DeviceConnectionStatus = .connecting
    private var statusDetail: String?
    private var hasAudioInput = false
    private var isRecording = false
    private var isCameraPermissionDenied = false
    private var lastError: String?
    private var attachedCMIOUniqueID: String?
    private var attachedCMIOObjectID: UInt32?
    private var streamingSince: TimeInterval?
    private var firstFrameReceived = false
    private var isReEnumeratingUSB = false
    private var isAttaching = false
    private var startupRuntimeError: (epoch: UInt64, isStaleUSB: Bool, summary: String)?
    private var reconcileTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var warmIdleTask: Task<Void, Never>?
    private var cmioDeviceListeners: [(objectID: CMIOObjectID, selector: CMIOObjectPropertySelector, block: CMIOObjectPropertyListenerBlock)] = []
    private var runtimeErrorObserver: NSObjectProtocol?

    private let warmIdleGrace: Duration
    private static let defaultWarmIdleGrace: Duration = .seconds(60)
    private static let cmioWaitGrace: TimeInterval = 3.0
    private static let watchdogInterval: Duration = .seconds(2)
    private static let startupGrace: TimeInterval = 4.0

    init(
        supervisor: AppleDeviceSupervisor,
        canonicalKey: String,
        targetID: String,
        preferredName: String?,
        initialDevice: IOSCaptureDevice?,
        warmIdleGrace: Duration = AppleDeviceStream.defaultWarmIdleGrace
    ) {
        self.supervisor = supervisor
        self.canonicalKey = canonicalKey
        self.targetID = targetID
        self.preferredName = preferredName ?? initialDevice?.name
        self.latestDevice = initialDevice
        self.warmIdleGrace = warmIdleGrace
        self.broadcaster = AppleDeviceFrameBroadcaster(coordinator: coordinator)
        super.init()

        audioPreview.volume = 1.0
        videoDataOutput.alwaysDiscardsLateVideoFrames = true
        videoDataOutput.setSampleBufferDelegate(broadcaster, queue: frameQueue)
        audioDataOutput.setSampleBufferDelegate(broadcaster, queue: frameQueue)

        broadcaster.onDimensionsChanged = { [weak self] size in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.captureDimensions = size
                for sub in self.subscribers.values {
                    sub.onDimensions(size)
                }
            }
        }
        broadcaster.onFirstFrame = { [weak self] in
            Task { @MainActor [weak self] in
                self?.firstFrameReceived = true
            }
        }
        coordinator.onFinish = { [weak self] url, errorMessage in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRecording = false
                if let errorMessage {
                    self.lastError = "Recording failed: \(errorMessage)"
                }
                self.broadcastSnapshot()
                for sub in self.subscribers.values {
                    sub.onRecordingFinished(url, errorMessage)
                }
            }
        }

        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: session,
            queue: nil
        ) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let summary = CMIOScreenCaptureProbe.describeError(error)
            let isStale = CMIOScreenCaptureProbe.isStaleUSBAssistantError(error)
            Task { @MainActor [weak self] in
                self?.handleRuntimeError(summary: summary, isStaleUSB: isStale)
            }
        }
    }

    isolated deinit {
        if let runtimeErrorObserver {
            NotificationCenter.default.removeObserver(runtimeErrorObserver)
        }
        teardownNow()
        coordinator.shutdown()
    }

    func updateTargetMetadata(
        canonicalKey: String,
        canonicalID: String,
        preferredName: String?,
        knownDevice: IOSCaptureDevice?
    ) {
        self.canonicalKey = canonicalKey
        targetID = canonicalID
        if let preferredName, !preferredName.isEmpty {
            self.preferredName = preferredName
        }
        if let knownDevice {
            latestDevice = knownDevice
        }
    }

    func matchesCMIOUniqueID(_ normalizedCMIOID: String) -> Bool {
        if let attached = attachedCMIOUniqueID, AppleDeviceIdentity.normalize(attached) == normalizedCMIOID {
            return true
        }
        if let known = latestDevice?.cmioUniqueID, AppleDeviceIdentity.normalize(known) == normalizedCMIOID {
            return true
        }
        return false
    }

    func addSubscriber(_ subscriber: Subscriber) {
        warmIdleTask?.cancel()
        warmIdleTask = nil
        subscribers[subscriber.paneID] = subscriber
        broadcaster.register(paneID: subscriber.paneID, layer: subscriber.displayLayer, visible: subscriber.isVisible)
        updateAudioMonitorVolume()
        if let captureDimensions {
            subscriber.onDimensions(captureDimensions)
        }
        subscriber.onSnapshot(currentSnapshot())

        if status != .streaming {
            scheduleReconcile(immediate: true)
        }
    }

    func setSubscriberVisible(_ visible: Bool, for paneID: UUID) {
        guard var sub = subscribers[paneID] else { return }
        sub.isVisible = visible
        subscribers[paneID] = sub
        broadcaster.setVisible(visible, for: paneID)
        updateAudioMonitorVolume()

        let anyVisible = subscribers.values.contains(where: \.isVisible)
        if anyVisible {
            warmIdleTask?.cancel()
            warmIdleTask = nil
            if status != .streaming {
                scheduleReconcile(immediate: true)
            }
        } else {
            // Keep the USB capture stream warm across workspace switches so
            // switching back is instant with zero USB Config 6 <-> 5 churn.
            scheduleWarmIdleTeardown()
        }
    }

    func removeSubscriber(paneID: UUID) {
        subscribers.removeValue(forKey: paneID)
        broadcaster.unregister(paneID: paneID)
        updateAudioMonitorVolume()

        if subscribers.isEmpty {
            teardownNow()
            supervisor?.releaseStreamIfIdle(self)
        } else if !subscribers.values.contains(where: \.isVisible) {
            scheduleWarmIdleTeardown()
        }
    }

    func explicitRetry() {
        circuitBreaker.resetForExplicitAction()
        lastError = nil
        isCameraPermissionDenied = false
        scheduleReconcile(immediate: true)
    }

    func handleCaptureServiceRestarted() {
        guard !subscribers.isEmpty else { return }
        circuitBreaker.resetForExplicitAction()
        lastError = nil
        scheduleReconcile(immediate: true)
    }

    func handleCMIODeviceDisconnected() {
        circuitBreaker.markDeviceAbsent()
        if status == .streaming {
            logger.warning("CMIO device disconnected for \(self.displayName, privacy: .public)")
            detachSessionOnly()
            status = .connecting
            statusDetail = "Waiting for \(displayName)…"
            broadcastSnapshot()
            scheduleReconcile(immediate: false, delay: .milliseconds(350))
        }
    }

    func inventoryDidUpdate(devices: [IOSCaptureDevice]) {
        guard !subscribers.isEmpty else { return }
        let matched = AppleDeviceIdentity.match(preferredID: targetID, preferredName: preferredName, in: devices)
        let previousDevice = latestDevice
        latestDevice = matched
        if let matched {
            preferredName = matched.name
        }

        if matched == nil {
            circuitBreaker.markDeviceAbsent()
            if status == .streaming {
                detachSessionOnly()
                status = .connecting
                statusDetail = "Waiting for \(displayName)…"
                broadcastSnapshot()
            }
            return
        }

        // Never preempt an in-flight USB re-enumeration wait loop or an active
        // `AVCaptureSession.startRunning()` attach (which transiently bounces
        // USB Config 5 -> 6 on usbmuxd while Apple's DAL plugin brings up Valeria@2).
        guard !isReEnumeratingUSB, !isAttaching else { return }

        // If we are waiting, connecting, or in an open circuit and the device
        // reappeared or obtained a fresh CMIOObjectID, reconcile immediately!
        if status != .streaming {
            if case .failed = status {
                let snap = matched?.cmioUniqueID.flatMap { supervisor?.cmioSnapshot(forUniqueID: $0) }
                if circuitBreaker.shouldProbeWhileOpen(
                    now: ProcessInfo.processInfo.systemUptime,
                    devicePresent: matched?.cmioUniqueID != nil,
                    cmioSnapshot: snap
                ) {
                    scheduleReconcile(immediate: true)
                }
            } else if previousDevice?.readiness != matched?.readiness
                        || previousDevice?.cmioUniqueID != matched?.cmioUniqueID
                        || previousDevice?.cmioObjectID != matched?.cmioObjectID {
                scheduleReconcile(immediate: true)
            }
        }
    }

    // MARK: - Media Actions

    func currentFrame() -> CGImage? {
        guard status == .streaming else { return nil }
        return coordinator.latestFrame()
    }

    func nextFrame(timeout: TimeInterval = 2) async throws -> CGImage {
        try await coordinator.nextFrame(timeout: timeout)
    }

    func toggleRecording() {
        guard status == .streaming || isRecording else { return }
        if isRecording {
            coordinator.stopRecording()
            return
        }
        guard videoDataOutput.connection(with: .video) != nil else {
            lastError = "No video stream available to record."
            broadcastSnapshot()
            return
        }
        let url = DeviceCaptureSession.timestampedURL(folder: "Desktop", name: "iPhone Recording", ext: "mov")
        guard coordinator.startRecording(to: url) else {
            lastError = "A recording is already being prepared or saved. Wait for it to finish and retry."
            broadcastSnapshot()
            return
        }
        isRecording = true
        lastError = nil
        broadcastSnapshot()
    }

    // MARK: - Level-Based Reconciler

    private var displayName: String {
        latestDevice?.name ?? preferredName ?? "iPhone"
    }

    private func scheduleWarmIdleTeardown() {
        warmIdleTask?.cancel()
        warmIdleTask = Task { [weak self] in
            guard let grace = self?.warmIdleGrace else { return }
            do { try await Task.sleep(for: grace) } catch { return }
            guard let self, !Task.isCancelled else { return }
            guard !self.subscribers.values.contains(where: \.isVisible) else { return }
            self.logger.info("stopping warm idle stream for \(self.displayName, privacy: .public)")
            self.teardownNow()
            self.status = .connecting
            self.statusDetail = "Reconnecting \(self.displayName)…"
            self.broadcastSnapshot()
        }
    }

    private func scheduleReconcile(immediate: Bool, delay: Duration = .zero) {
        guard !subscribers.isEmpty else { return }
        epoch &+= 1
        let currentEpoch = epoch
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self] in
            if !immediate, delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard let self, !Task.isCancelled, self.epoch == currentEpoch else { return }
            await self.reconcile(epoch: currentEpoch)
        }
    }

    private func reconcile(epoch runEpoch: UInt64) async {
        guard !subscribers.isEmpty, epoch == runEpoch, let supervisor else { return }

        // 1. Verify camera permission (required by macOS for CoreMediaIO screen capture).
        let auth = supervisor.cameraAuthorizationStatus()
        if auth == .denied || auth == .restricted {
            isCameraPermissionDenied = true
            status = .failed("Pilot needs camera permission to mirror the iPhone screen.")
            statusDetail = nil
            broadcastSnapshot()
            return
        }
        if auth == .notDetermined {
            status = .connecting
            statusDetail = "Waiting for camera permission…"
            broadcastSnapshot()
            let granted = await supervisor.requestCameraAccess()
            guard epoch == runEpoch, !subscribers.isEmpty else { return }
            guard granted else {
                isCameraPermissionDenied = true
                status = .failed("Pilot needs camera permission to mirror the iPhone screen.")
                statusDetail = nil
                broadcastSnapshot()
                return
            }
        }
        isCameraPermissionDenied = false
        supervisor.enableScreenCaptureDevices()

        // 2. Refresh authoritative inventory so desired vs observed is fresh.
        let currentDevices = await supervisor.refreshInventory()
        guard epoch == runEpoch, !subscribers.isEmpty else { return }

        guard let device = AppleDeviceIdentity.match(
            preferredID: targetID,
            preferredName: preferredName,
            in: currentDevices
        ) else {
            // Physically unplugged or mid-USB-reset: wait calmly for hot-plug!
            circuitBreaker.markDeviceAbsent()
            status = .connecting
            statusDetail = "Waiting for \(displayName)…"
            broadcastSnapshot()
            scheduleReconcile(immediate: false, delay: .seconds(1.5))
            return
        }

        latestDevice = device
        preferredName = device.name

        // 3. Branch on observed readiness from the control plane.
        switch device.readiness {
        case .needsTrust:
            await reconcileNeedsTrust(device: device, epoch: runEpoch)
        case .usbOnly:
            await reconcileUSBOnly(device: device, epoch: runEpoch)
        case .wedged:
            await handleFailure(
                kind: .staleCMIO,
                summary: "CoreMediaIO reported \(device.name) is dead or errored.",
                device: device,
                epoch: runEpoch
            )
        case .ready:
            await reconcileAttach(device: device, epoch: runEpoch)
        }
    }

    private func reconcileNeedsTrust(device: IOSCaptureDevice, epoch runEpoch: UInt64) async {
        guard let supervisor else { return }
        status = .connecting
        statusDetail = "Unlock \(device.name) and tap Trust…"
        broadcastSnapshot()
        if let udid = device.udid {
            _ = await supervisor.requestTrust(forUDID: udid)
        }
        guard epoch == runEpoch, !subscribers.isEmpty else { return }
        scheduleReconcile(immediate: false, delay: .seconds(2))
    }

    private func reconcileUSBOnly(device: IOSCaptureDevice, epoch runEpoch: UInt64) async {
        guard let supervisor else { return }
        status = .connecting
        statusDetail = "Waking USB screen capture for \(device.name)…"
        broadcastSnapshot()
        supervisor.enableScreenCaptureDevices()

        // Give `iOSScreenCaptureAssistant` up to `cmioWaitGrace` seconds to
        // publish a newly connected or freshly awakened iPhone before resetting it.
        let deadline = ProcessInfo.processInfo.systemUptime + Self.cmioWaitGrace
        while ProcessInfo.processInfo.systemUptime < deadline {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard epoch == runEpoch, !subscribers.isEmpty else { return }
            let refreshed = await supervisor.refreshInventory()
            guard epoch == runEpoch, !subscribers.isEmpty else { return }
            if let updated = AppleDeviceIdentity.match(preferredID: targetID, preferredName: preferredName, in: refreshed),
               updated.readiness == .ready {
                latestDevice = updated
                await reconcileAttach(device: updated, epoch: runEpoch)
                return
            }
        }

        // Still physically on USB and paired, yet missing from CoreMediaIO ->
        // escalate through the circuit breaker (Tier 2 per-device USB re-enumeration).
        await handleFailure(
            kind: .missingFromCMIO,
            summary: "\(device.name) is connected over USB but macOS's capture service has not published it.",
            device: device,
            epoch: runEpoch
        )
    }

    private func reconcileAttach(device: IOSCaptureDevice, epoch runEpoch: UInt64) async {
        guard let supervisor, let cmioUniqueID = device.cmioUniqueID else { return }
        guard let avDevice = supervisor.avCaptureDevice(for: cmioUniqueID) else {
            scheduleReconcile(immediate: false, delay: .milliseconds(400))
            return
        }

        // Readiness probe immediately before attach.
        if let snap = supervisor.cmioSnapshot(forUniqueID: cmioUniqueID),
           !snap.isAlive || snap.hasStreamingError {
            await handleFailure(
                kind: .staleCMIO,
                summary: "CMIO preflight reported unhealthy device (alive=\(snap.isAlive), err=\(snap.hasStreamingError))",
                device: device,
                epoch: runEpoch
            )
            return
        }

        status = .connecting
        statusDetail = "Connecting to \(device.name)…"
        broadcastSnapshot()
        startupRuntimeError = nil
        broadcaster.resetForNewAttach()
        firstFrameReceived = false
        supervisor.recordUSBTransition(forDeviceKey: canonicalKey)

        nonisolated(unsafe) let captureSession = session
        nonisolated(unsafe) let captureDevice = avDevice
        nonisolated(unsafe) let videoOut = videoDataOutput
        nonisolated(unsafe) let audioOut = audioDataOutput
        nonisolated(unsafe) let audioPrev = audioPreview
        let cmioObjectID = device.cmioObjectID
        isAttaching = true
        defer { isAttaching = false }
        let attachResult: AttachOutcome = await withCheckedContinuation { continuation in
            AppleDeviceSupervisor.cmioControlQueue.async {
                let outcome = Self.configureAndStart(
                    captureSession,
                    device: captureDevice,
                    videoOutput: videoOut,
                    audioOutput: audioOut,
                    audioPreview: audioPrev,
                    cmioObjectID: cmioObjectID
                )
                continuation.resume(returning: outcome)
            }
        }

        guard epoch == runEpoch, !subscribers.isEmpty else {
            // Stale attach fenced out by a newer epoch or teardown!
            nonisolated(unsafe) let staleSession = session
            AppleDeviceSupervisor.cmioControlQueue.async {
                Self.stopAndClear(staleSession)
            }
            return
        }

        let startupErr = startupRuntimeError?.epoch == runEpoch ? startupRuntimeError : nil
        startupRuntimeError = nil

        switch attachResult {
        case let .success(hasAudio, warnings, objID):
            if let startupErr {
                detachSessionOnly()
                await handleFailure(
                    kind: startupErr.isStaleUSB ? .staleCMIO : .transientStreamDrop,
                    summary: "startup runtime error (\(startupErr.summary))",
                    device: device,
                    epoch: runEpoch
                )
                return
            }
            for warning in warnings {
                logger.warning("\(warning, privacy: .public)")
            }
            attachedCMIOUniqueID = cmioUniqueID
            attachedCMIOObjectID = objID ?? device.cmioObjectID
            hasAudioInput = hasAudio
            lastError = nil
            statusDetail = nil
            status = .streaming
            streamingSince = ProcessInfo.processInfo.systemUptime
            updateAudioMonitorVolume()
            installCMIODeviceHealthListeners(objectID: attachedCMIOObjectID)
            IOSCaptureServiceRestarter.shared.captureDidRecover()
            broadcastSnapshot()
            startLivenessWatchdog(epoch: runEpoch)

        case let .failure(message, _):
            logger.error("capture attach failed for \(device.name, privacy: .public): \(message, privacy: .public)")
            await handleFailure(
                kind: .transientStreamDrop,
                summary: message,
                device: device,
                epoch: runEpoch
            )
        }
    }

    private func handleRuntimeError(summary: String, isStaleUSB: Bool) {
        if status == .connecting {
            // Ignore late runtime errors delivered after detaching a previous session.
            guard isAttaching else { return }
            logger.error("startup runtime error on \(self.displayName, privacy: .public): \(summary, privacy: .public)")
            startupRuntimeError = (epoch: epoch, isStaleUSB: isStaleUSB, summary: summary)
            return
        }
        guard status == .streaming else { return }
        logger.error("streaming runtime error on \(self.displayName, privacy: .public): \(summary, privacy: .public)")
        triggerFailureFromLiveStream(
            kind: isStaleUSB ? .staleCMIO : .transientStreamDrop,
            summary: summary
        )
    }

    private func triggerFailureFromLiveStream(
        kind: AppleDeviceCircuitBreaker.FailureKind,
        summary: String
    ) {
        if let since = streamingSince {
            circuitBreaker.recordHealthyStream(duration: ProcessInfo.processInfo.systemUptime - since)
        }
        let device = latestDevice
        detachSessionOnly()
        epoch &+= 1
        let nextEpoch = epoch
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.epoch == nextEpoch else { return }
            await self.handleFailure(
                kind: kind,
                summary: summary,
                device: device,
                epoch: nextEpoch
            )
        }
    }

    private func handleFailure(
        kind: AppleDeviceCircuitBreaker.FailureKind,
        summary: String,
        device: IOSCaptureDevice?,
        epoch runEpoch: UInt64
    ) async {
        guard epoch == runEpoch, !subscribers.isEmpty, let supervisor else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let usbSerial = device?.usbSerial
        let action = circuitBreaker.recordFailure(
            kind: kind,
            now: now,
            hasUSBSerial: usbSerial?.isEmpty == false,
            cmioObjectID: device?.cmioObjectID ?? attachedCMIOObjectID
        )

        switch action {
        case .softRetry(let delay):
            logger.warning("soft-retrying \(self.displayName, privacy: .public) in \(String(format: "%.2f", delay))s (\(summary, privacy: .public))")
            status = .connecting
            statusDetail = "Reconnecting \(displayName)…"
            broadcastSnapshot()
            scheduleReconcile(immediate: false, delay: .milliseconds(Int(delay * 1000)))

        case .reEnumerateUSB(let delay):
            guard let usbSerial, !usbSerial.isEmpty else {
                openCircuitFailure(kind: kind, summary: summary, epoch: runEpoch)
                return
            }
            logger.notice("auto-healing \(self.displayName, privacy: .public) via per-device USB re-enumeration (\(summary, privacy: .public))")
            status = .connecting
            statusDetail = "Resetting USB link for \(displayName)…"
            broadcastSnapshot()

            isReEnumeratingUSB = true
            defer { isReEnumeratingUSB = false }

            if delay > 0 {
                do { try await Task.sleep(for: .milliseconds(Int(delay * 1000))) } catch { return }
                guard epoch == runEpoch, !subscribers.isEmpty else { return }
            }

            let resetResult = await supervisor.reEnumerateUSBDevice(serial: usbSerial, deviceKey: canonicalKey)
            guard epoch == runEpoch, !subscribers.isEmpty else { return }

            switch resetResult {
            case .success:
                // Wait for macOS + iOSScreenCaptureAssistant to re-publish the fresh CMIOObjectID (~1.5s).
                let oldObjectID = device?.cmioObjectID ?? attachedCMIOObjectID
                let deadline = ProcessInfo.processInfo.systemUptime + 6.0
                while ProcessInfo.processInfo.systemUptime < deadline {
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    guard epoch == runEpoch, !subscribers.isEmpty else { return }
                    let refreshed = await supervisor.refreshInventory()
                    guard epoch == runEpoch, !subscribers.isEmpty else { return }
                    if let fresh = AppleDeviceIdentity.match(preferredID: targetID, preferredName: preferredName, in: refreshed),
                       fresh.readiness == .ready,
                       oldObjectID == nil || fresh.cmioObjectID != oldObjectID {
                        latestDevice = fresh
                        await reconcileAttach(device: fresh, epoch: runEpoch)
                        return
                    }
                }
                // Re-enumeration ran, wait one more reconcile cycle (which will open circuit if still missing).
                scheduleReconcile(immediate: true)

            case .failure(let error):
                logger.error("per-device USB re-enumeration failed for \(self.displayName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                openCircuitFailure(kind: kind, summary: error.localizedDescription, epoch: runEpoch)
            }

        case .openCircuit:
            openCircuitFailure(kind: kind, summary: summary, epoch: runEpoch)
        }
    }

    private func openCircuitFailure(
        kind: AppleDeviceCircuitBreaker.FailureKind,
        summary: String,
        epoch runEpoch: UInt64
    ) {
        logger.error("circuit opened for \(self.displayName, privacy: .public): \(summary, privacy: .public)")
        let message: String = switch kind {
        case .staleCMIO:
            "macOS's iPhone capture service lost its USB link to \(displayName). Restart the capture service, or unplug and reconnect the device."
        case .missingFromCMIO:
            "\(displayName) is connected over USB, but macOS's capture service didn't publish its screen. Unlock the device, restart the capture service, or reconnect the cable."
        case .transientStreamDrop:
            "The video feed for \(displayName) keeps dropping. Restart the capture service, or unplug and reconnect the device."
        }
        detachSessionOnly()
        status = .failed(message)
        statusDetail = nil
        broadcastSnapshot()
        startOpenCircuitSelfHeal(epoch: runEpoch)
    }

    private func startOpenCircuitSelfHeal(epoch runEpoch: UInt64) {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.epoch == runEpoch, !self.subscribers.isEmpty,
                      case .failed = self.status, let supervisor = self.supervisor else { return }
                let refreshed = await supervisor.refreshInventory()
                guard self.epoch == runEpoch, !self.subscribers.isEmpty else { return }
                let matched = AppleDeviceIdentity.match(
                    preferredID: self.targetID,
                    preferredName: self.preferredName,
                    in: refreshed
                )
                let snap = matched?.cmioUniqueID.flatMap { supervisor.cmioSnapshot(forUniqueID: $0) }
                if self.circuitBreaker.shouldProbeWhileOpen(
                    now: ProcessInfo.processInfo.systemUptime,
                    devicePresent: matched?.cmioUniqueID != nil,
                    cmioSnapshot: snap
                ) {
                    self.scheduleReconcile(immediate: true)
                    return
                }
            }
        }
    }

    private func startLivenessWatchdog(epoch runEpoch: UInt64) {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.watchdogInterval) } catch { return }
                guard let self, self.epoch == runEpoch, self.status == .streaming,
                      let since = self.streamingSince else { return }

                let uptime = ProcessInfo.processInfo.systemUptime
                let elapsed = uptime - since
                if elapsed >= AppleDeviceCircuitBreaker.healthyResetDuration {
                    self.circuitBreaker.recordHealthyStream(duration: elapsed)
                }
                guard elapsed > Self.startupGrace else { continue }

                // Check session.isRunning on cmioControlQueue + CMIO live health.
                nonisolated(unsafe) let captureSession = self.session
                let cmioID = self.attachedCMIOUniqueID
                let supervisor = self.supervisor
                let (running, snap): (Bool, CMIODeviceSnapshot?) = await withCheckedContinuation { continuation in
                    AppleDeviceSupervisor.cmioControlQueue.async {
                        let isRun = captureSession.isRunning
                        let cmioSnap = cmioID.flatMap { CMIOScreenCaptureProbe.snapshot(forUniqueID: $0) }
                        continuation.resume(returning: (isRun, cmioSnap))
                    }
                }
                guard self.epoch == runEpoch, self.status == .streaming else { return }

                if let snap, !snap.isAlive || snap.hasStreamingError {
                    self.logger.warning("liveness probe detected unhealthy CMIO state on \(self.displayName, privacy: .public)")
                    self.triggerFailureFromLiveStream(
                        kind: .staleCMIO,
                        summary: "CMIO liveness failed (alive=\(snap.isAlive), err=\(snap.hasStreamingError))"
                    )
                    return
                }
                if !running {
                    self.logger.warning("liveness probe detected stopped session on \(self.displayName, privacy: .public)")
                    _ = supervisor
                    self.triggerFailureFromLiveStream(
                        kind: .transientStreamDrop,
                        summary: "AVCaptureSession stopped running"
                    )
                    return
                }
            }
        }
    }

    // MARK: - CMIO Property Listeners & Teardown

    private func installCMIODeviceHealthListeners(objectID: UInt32?) {
        removeCMIODeviceHealthListeners()
        guard let objectID else { return }
        let selectors: [CMIOObjectPropertySelector] = [
            CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsAlive),
            CMIOObjectPropertySelector(kCMIODevicePropertyDeviceHasStreamingError),
        ]
        for selector in selectors {
            var address = CMIOObjectPropertyAddress(
                mSelector: selector,
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            guard CMIOObjectHasProperty(objectID, &address) else { continue }
            let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.checkCMIODeviceListenerHealth()
                }
            }
            if CMIOObjectAddPropertyListenerBlock(objectID, &address, AppleDeviceSupervisor.cmioControlQueue, block) == noErr {
                cmioDeviceListeners.append((objectID, selector, block))
            }
        }
    }

    private func removeCMIODeviceHealthListeners() {
        for entry in cmioDeviceListeners {
            var address = CMIOObjectPropertyAddress(
                mSelector: entry.selector,
                mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
            )
            _ = CMIOObjectRemovePropertyListenerBlock(
                entry.objectID,
                &address,
                AppleDeviceSupervisor.cmioControlQueue,
                entry.block
            )
        }
        cmioDeviceListeners.removeAll()
    }

    private func checkCMIODeviceListenerHealth() {
        guard status == .streaming, let cmioID = attachedCMIOUniqueID else { return }
        guard let snap = supervisor?.cmioSnapshot(forUniqueID: cmioID),
              !snap.isAlive || snap.hasStreamingError else { return }
        logger.warning("CMIO property listener flagged unhealthy device \(self.displayName, privacy: .public)")
        handleRuntimeError(
            summary: "CMIO property change (alive=\(snap.isAlive), err=\(snap.hasStreamingError))",
            isStaleUSB: true
        )
    }

    private func detachSessionOnly() {
        watchdogTask?.cancel()
        watchdogTask = nil
        removeCMIODeviceHealthListeners()
        coordinator.cancelPendingFrames(reason: .detached)
        if isRecording {
            coordinator.stopRecording(reason: "Recording stopped because the capture device disconnected.")
            isRecording = false
        }
        attachedCMIOUniqueID = nil
        attachedCMIOObjectID = nil
        hasAudioInput = false
        streamingSince = nil
        firstFrameReceived = false
        nonisolated(unsafe) let captureSession = session
        AppleDeviceSupervisor.cmioControlQueue.async {
            Self.stopAndClear(captureSession)
        }
    }

    private func teardownNow() {
        epoch &+= 1
        reconcileTask?.cancel()
        reconcileTask = nil
        warmIdleTask?.cancel()
        warmIdleTask = nil
        detachSessionOnly()
        broadcaster.clearCachedFrame()
    }

    private func updateAudioMonitorVolume() {
        let anyVisible = subscribers.values.contains(where: \.isVisible)
        audioPreview.volume = anyVisible ? 1.0 : 0.0
    }

    private func currentSnapshot() -> AppleDeviceStreamSnapshot {
        AppleDeviceStreamSnapshot(
            status: status,
            statusDetail: statusDetail,
            deviceID: latestDevice?.id ?? targetID,
            udid: latestDevice?.udid,
            cmioUniqueID: attachedCMIOUniqueID ?? latestDevice?.cmioUniqueID,
            deviceName: latestDevice?.name ?? preferredName,
            hasAudioInput: hasAudioInput,
            isRecording: isRecording,
            isCameraPermissionDenied: isCameraPermissionDenied,
            lastError: lastError
        )
    }

    private func broadcastSnapshot() {
        let snap = currentSnapshot()
        for sub in subscribers.values {
            sub.onSnapshot(snap)
        }
    }

    // MARK: - AVCaptureSession Wiring (Runs Only on `cmioControlQueue`)

    private enum AttachOutcome: Sendable {
        case success(hasAudioInput: Bool, warnings: [String], cmioObjectID: UInt32?)
        case failure(String, cmioObjectID: UInt32?)
    }

    nonisolated private static func configureAndStart(
        _ session: AVCaptureSession,
        device: AVCaptureDevice,
        videoOutput: AVCaptureVideoDataOutput,
        audioOutput: AVCaptureAudioDataOutput,
        audioPreview: AVCaptureAudioPreviewOutput,
        cmioObjectID: UInt32?
    ) -> AttachOutcome {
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
                if let formatWarning = DeviceCaptureSession.configureHighestResolutionFormat(for: device) {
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
                abortConfiguration(session)
                return .failure("Pilot couldn't add the required iOS video output.", cmioObjectID: cmioObjectID)
            }
            session.addOutput(videoOutput)

            if !hasAudioSource, let pairedAudio = DeviceCaptureSession.pairedAudioDevice(forVideo: device) {
                do {
                    let audioInput = try AVCaptureDeviceInput(device: pairedAudio)
                    if session.canAddInput(audioInput) {
                        session.addInput(audioInput)
                        hasAudioSource = true
                    } else {
                        warnings.append("The paired iOS audio input could not be added; recording video only.")
                    }
                } catch {
                    warnings.append("The paired iOS audio input failed: \(error.localizedDescription)")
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
            abortConfiguration(session)
            return .failure(failure, cmioObjectID: cmioObjectID)
        }
        session.commitConfiguration()

        if !session.isRunning { session.startRunning() }
        guard session.isRunning else {
            stopAndClear(session)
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
}
