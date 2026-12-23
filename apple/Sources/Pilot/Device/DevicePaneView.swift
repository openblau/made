import AVFoundation
import AppKit

@MainActor
private final class DevicePanePresentationCoordinator {
    static let shared = DevicePanePresentationCoordinator()

    private var presentationIDsByPane: [UUID: Set<UUID>] = [:]
    private var pendingSuspensions: [UUID: Task<Void, Never>] = [:]

    func activate(paneID: UUID, presentationID: UUID) {
        pendingSuspensions.removeValue(forKey: paneID)?.cancel()
        presentationIDsByPane[paneID, default: []].insert(presentationID)
    }

    func deactivate(paneID: UUID, presentationID: UUID) {
        presentationIDsByPane[paneID]?.remove(presentationID)
        if presentationIDsByPane[paneID]?.isEmpty == true {
            presentationIDsByPane.removeValue(forKey: paneID)
        }
        guard presentationIDsByPane[paneID] == nil else { return }

        pendingSuspensions.removeValue(forKey: paneID)?.cancel()
        pendingSuspensions[paneID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled,
                  let self,
                  self.presentationIDsByPane[paneID] == nil else { return }
            self.pendingSuspensions.removeValue(forKey: paneID)
            DeviceCaptureRegistry.shared.suspend(paneID: paneID)
        }
    }
}

@MainActor
final class DevicePaneViewController: CapturePaneController {
    private let session: DeviceCaptureSession
    private let wireless: WirelessDeviceSession
    private let presentationID = UUID()
    private let pane: Pane
    private var polling: Task<Void, Never>?
    /// The spinner is for the first scan only; the 2-second background polls
    /// keep the last result on screen so the empty state doesn't flash.
    private var hasListedDevices = false
    private var isManualRefresh = false
    private var captureHost: DeviceCaptureHostView?
    private var selectedCaptureID: String?
    private var copiedCount: Int
    private var silentRecordingCount: Int

    override init(pane: Pane) {
        self.pane = pane
        session = DeviceCaptureRegistry.shared.session(for: pane.id)
        wireless = DeviceCaptureRegistry.shared.wirelessSession(for: pane.id)
        copiedCount = session.clipboardCopyCount
        silentRecordingCount = session.recordingWithoutAudioCount
        super.init(pane: pane)
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        polling?.cancel()
        if isPresentationActive {
            DevicePanePresentationCoordinator.shared.deactivate(paneID: paneID, presentationID: presentationID)
        }
    }

    override func presentationDidChange(isActive: Bool) {
        polling?.cancel()
        polling = nil
        captureHost?.isHidden = !isActive
        if isActive {
            DevicePanePresentationCoordinator.shared.activate(paneID: paneID, presentationID: presentationID)
            if !wireless.isEnabled { session.resumePresentation() }
            polling = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard let self, self.isPresentationActive else { return }
                    if !self.wireless.isEnabled, self.session.status == .picking,
                       !self.session.isRefreshing, self.session.devices.isEmpty {
                        self.session.refreshDevices()
                    }
                }
            }
        } else {
            selectedCaptureID = nil
            DevicePanePresentationCoordinator.shared.deactivate(paneID: paneID, presentationID: presentationID)
        }
    }

    override func renderPresentation() {
        if !isPaneSelected || session.status != .streaming || wireless.isEnabled { selectedCaptureID = nil }
        if copiedCount != session.clipboardCopyCount {
            copiedCount = session.clipboardCopyCount
            showToast("Screenshot Copied")
        }
        if silentRecordingCount != session.recordingWithoutAudioCount {
            silentRecordingCount = session.recordingWithoutAudioCount
            showToast("Recording without audio", symbol: "mic.slash.fill", duration: .milliseconds(2500), color: .systemOrange)
        }
        if let mirroring = wireless.mirroring {
            renderMirroring(mirroring)
            return
        }
        if wireless.isEnabled {
            let rendererID = wireless.renderer.map { String(describing: ObjectIdentifier($0)) } ?? "none"
            present(key: "wireless-\(wireless.status)-\(rendererID)") {
                WirelessDeviceView(session: wireless, useUSB: { [weak self] in self?.useUSB() })
            }
            return
        }
        switch session.status {
        case .streaming:
            IOSCaptureServiceRestarter.shared.captureDidRecover()
            guard let captureID = session.deviceUniqueID else { return }
            let name = session.deviceName ?? "iPhone"
            let label = [name, pane.workspace?.name, "live iPhone screen"].compactMap { $0 }.joined(separator: ", ")
            present(key: "streaming-\(captureID)") {
                let host = DeviceCaptureHostView(session: session)
                host.showError = { [weak self] message in
                    self?.showToast(message, symbol: "exclamationmark.triangle", duration: .seconds(3), color: .systemOrange)
                }
                captureHost = host
                return host.group(identifier: "device.\(paneID.uuidString).\(captureID)", label: label)
            }
            activateControl()
            let control = PhoneControl.shared
            captureHost?.superview?.setAccessibilityLabel(label)
            captureHost?.destination = control.target(for: paneID, capture: captureID)
            captureHost?.controlStatus = control.paneID == paneID ? control.status : .off
            captureHost?.videoSize = session.captureSize
        case .picking:
            renderPicker()
        case .connecting:
            let detail = session.statusDetail ?? session.deviceName
            present(key: "connecting-\(detail ?? "")") {
                CapturePaneMessage("Connecting…", symbol: "arrow.triangle.2.circlepath", detail: detail,
                    loading: true, actions: [mirroringAction(), wirelessAction()])
            }
        case .failed(let message):
            let denied = session.isCameraPermissionDenied
            let restarter = IOSCaptureServiceRestarter.shared
            present(key: "failed-\(message)-\(denied)-\(restarter.isRestarting)-\(restarter.nextScope)") {
                var actions: [CapturePaneAction]
                if denied {
                    actions = [
                        CapturePaneAction(title: "Open Camera Settings", symbol: "gear", perform: { [weak self] in self?.session.openCameraPrivacySettings() }),
                        CapturePaneAction(title: "Check Again", symbol: "arrow.clockwise", perform: { [weak self] in self?.session.retry() }),
                    ]
                } else {
                    actions = [
                        CapturePaneAction(title: "Retry", symbol: "arrow.clockwise", perform: { [weak self] in self?.session.retry() }),
                        restartCaptureServiceAction(),
                        CapturePaneAction(title: "Back to Devices", symbol: "list.bullet", perform: { [weak self] in self?.session.chooseAnotherDevice() }),
                    ]
                }
                actions += [mirroringAction(), wirelessAction()]
                return CapturePaneMessage(denied ? "Camera Access Required" : "Capture Failed", symbol: denied ? "video.slash" : "exclamationmark.triangle", detail: message, actions: actions)
            }
        }
    }

    private func renderPicker() {
        let items = session.devices.map { device in
            CapturePickerItem(id: device.id, title: device.name, detail: device.detail, symbol: "apps.iphone",
                select: { [weak self] in self?.session.connect(device) })
        }
        if !session.isRefreshing { hasListedDevices = true; isManualRefresh = false }
        let message: NSView?
        if !items.isEmpty {
            message = nil
        } else if session.isRefreshing, !hasListedDevices {
            message = CapturePaneMessage("Looking for devices…", symbol: "apps.iphone", loading: true)
        } else if let error = session.lastError {
            message = CapturePaneMessage("Couldn't List Devices", symbol: "exclamationmark.triangle", detail: error)
        } else {
            message = CapturePaneMessage("No USB Devices Found", symbol: "apps.iphone", detail: "Connect an iPhone or iPad over USB, trust this Mac, and keep its screen awake. If it is connected and still missing, restart the capture service.")
        }
        // An iPhone that is plugged in but never listed usually means the
        // capture daemon is wedged, so the empty picker offers the restart too.
        let actions = (items.isEmpty ? [restartCaptureServiceAction()] : []) + [mirroringAction(), wirelessAction()]
        presentPicker(title: "iOS Device", refreshing: session.isRefreshing && (!hasListedDevices || isManualRefresh),
            refresh: { [weak self] in self?.isManualRefresh = true; self?.session.refreshDevices() }, actions: actions, items: items, message: message,
            detail: session.preferredDeviceName.map { "Waiting for \($0)" })
    }

    private func mirroringAction() -> CapturePaneAction {
        CapturePaneAction(title: "iPhone Mirroring (View Only)", symbol: "iphone", perform: { [weak self] in
            self?.session.stop()
            self?.wireless.startMirroring()
        })
    }

    private func wirelessAction() -> CapturePaneAction {
        CapturePaneAction(title: "Share Wirelessly…", symbol: "airplay.video", perform: { [weak self] in
            self?.session.stop()
            self?.wireless.start()
        })
    }

    private func openMirroringAction() -> CapturePaneAction {
        CapturePaneAction(title: "Open iPhone Mirroring", symbol: "arrow.up.forward.app", perform: { ScreenContinuity.showApp() })
    }

    private func renderMirroring(_ mirroring: IPhoneMirroringSession) {
        let status = mirroring.status
        let key = "iphone-mirroring-\(ObjectIdentifier(mirroring))-\(status)"
        present(key: key) {
            let start = CapturePaneAction(title: "Start Preview", symbol: "play.fill", perform: { [weak mirroring] in mirroring?.start() })
            let usb = CapturePaneAction(title: "Use USB", symbol: "cable.connector", perform: { [weak self] in self?.useUSB() })
            switch status {
            case .previewing:
                let host = NSView()
                host.wantsLayer = true
                host.layer = mirroring.layer
                host.setAccessibilityElement(true)
                host.setAccessibilityRole(.image)
                host.setAccessibilityLabel("iPhone Mirroring preview. Use the iPhone Mirroring app to interact.")
                return host
            case .starting:
                return CapturePaneMessage("Opening iPhone Mirroring…", symbol: "iphone",
                    detail: "Finish connecting in Apple’s app, then return here to view your iPhone.",
                    loading: true, actions: [openMirroringAction(), usb])
            case .permissionRequired:
                let settings = CapturePaneAction(title: "Allow Screen Recording…", symbol: "gear", perform: { [weak mirroring] in
                    if CGRequestScreenCaptureAccess() {
                        mirroring?.start()
                    } else {
                        SetupPermissions().openSettings(.screenRecording)
                    }
                })
                return CapturePaneMessage("Allow Screen Recording", symbol: "rectangle.inset.filled.and.person.filled",
                    detail: "Allow Pilot to capture the iPhone Mirroring window in System Settings. Then start the preview again.",
                    actions: [settings, start, usb])
            case .failed(let message):
                return CapturePaneMessage("Preview Unavailable", symbol: "exclamationmark.triangle",
                    detail: message, actions: [openMirroringAction(), start, usb])
            case .stopped:
                return CapturePaneMessage("iPhone Mirroring", symbol: "iphone",
                    detail: "Preview Apple’s window here. Use iPhone Mirroring for taps and typing.", actions: [start, usb])
            }
        }
    }

    /// Kills macOS's wedged iPhone capture daemon behind the administrator
    /// password prompt, then reconnects. Always a click, never automatic. If
    /// that did not bring the device back, the same button restarts `usbmuxd`
    /// too.
    private func restartCaptureServiceAction() -> CapturePaneAction {
        let restarter = IOSCaptureServiceRestarter.shared
        return CapturePaneAction(title: restarter.nextScope.actionTitle, symbol: "wrench.and.screwdriver",
            enabled: !restarter.isRestarting, perform: { [weak self] in self?.restartCaptureService() })
    }

    private func restartCaptureService() {
        Task { @MainActor [weak self] in
            let scope = IOSCaptureServiceRestarter.shared.nextScope
            let outcome = await IOSCaptureServiceRestarter.shared.restart()
            guard let self else { return }
            switch outcome {
            case .restarted:
                self.session.captureServiceDidRestart()
                self.showToast(scope == .captureService ? "Capture Service Restarted" : "USB & Capture Services Restarted")
            case .failed(let message):
                self.showToast(message, symbol: "exclamationmark.triangle.fill", duration: .seconds(4), color: .systemOrange)
            case .cancelled, nil:
                break
            }
        }
    }

    private func useUSB() {
        wireless.useUSB()
        session.start()
    }

    private func activateControl() {
        guard isPresentationActive, !wireless.isEnabled, session.status == .streaming,
              let captureID = session.deviceUniqueID else { return }
        // Only a selection change may take control from another live pane.
        // Re-rendering two selected panes in separate windows must not bounce ownership.
        let newlySelected = isPaneSelected && selectedCaptureID != captureID
        selectedCaptureID = isPaneSelected ? captureID : nil
        PhoneControl.shared.activate(paneID: paneID, captureID: captureID,
                                     udid: session.deviceUDID,
                                     name: session.deviceName ?? session.preferredDeviceName,
                                     selected: newlySelected)
    }

    override func toolbarActions() -> [CapturePaneAction] {
        if let mirroring = wireless.mirroring {
            let active = mirroring.status == .previewing || mirroring.status == .starting
            return [
                openMirroringAction(),
                CapturePaneAction(title: active ? "Stop Preview" : "Start Preview", symbol: active ? "stop.fill" : "play.fill",
                    perform: { [weak mirroring] in
                        if active { mirroring?.stop() } else { mirroring?.start() }
                    }),
                CapturePaneAction(title: "Use USB", symbol: "cable.connector", perform: { [weak self] in self?.useUSB() }),
                wirelessAction(),
            ]
        }
        let streaming = session.status == .streaming && !wireless.isEnabled
        return [
            CapturePaneAction(title: session.isRecording ? "Stop Recording" : "Record Screen", symbol: session.isRecording ? "stop.circle.fill" : "record.circle", enabled: streaming || session.isRecording, perform: { [weak self] in self?.session.toggleRecording() }),
            CapturePaneAction(title: "Take Screenshot", symbol: "camera.viewfinder", enabled: streaming, perform: { [weak self] in self?.session.takeScreenshot() }),
            CapturePaneAction(title: "Copy Screenshot", symbol: "clipboard", enabled: streaming, perform: { [weak self] in self?.session.copyScreenshotToClipboard() }),
            CapturePaneAction(title: "Choose Device", symbol: "list.bullet", enabled: !session.isCameraPermissionDenied, perform: { [weak self] in
                self?.wireless.useUSB()
                self?.session.chooseAnotherDevice()
            }),
            wirelessAction(),
            CapturePaneAction(title: "Developer Tools", symbol: "hammer", perform: { SafariWebInspector.open() }),
        ]
    }
}

final class DeviceCaptureHostView: NSView {
    private let captureSession: DeviceCaptureSession
    private let displayLayer: AVSampleBufferDisplayLayer
    private var screenDrag = DeviceScreenDragGesture()
    private let bar = PhoneControlBar()
    private var press: (point: PhonePoint, rect: CGRect, timestamp: TimeInterval)?
    private var scroll = PhonePreviewScroll()
    var showError: ((String) -> Void)?
    var destination: PhoneControl.Target? {
        didSet {
            guard oldValue != destination else { return }
            press = nil
            scroll = PhonePreviewScroll()
            screenDrag.release()
            bar.field.resetDraft()
            if window?.firstResponder === self { window?.makeFirstResponder(nil) }
            updateControls()
        }
    }

    var controlStatus: PhoneControl.Status = .off {
        didSet {
            guard controlStatus != oldValue else { return }
            updateControls()
        }
    }

    var videoSize: CGSize? {
        didSet {
            guard videoSize != oldValue else { return }
            window?.invalidateCursorRects(for: self)
        }
    }

    private var isControlling: Bool {
        guard case .connected = controlStatus, let destination else { return false }
        return captureSession.status == .streaming && captureSession.deviceUniqueID == destination.captureID
    }

    @discardableResult
    private func send(_ input: PhoneControl.Input) -> Bool {
        guard window != nil, !isHiddenOrHasHiddenAncestor, isControlling else { return false }
        return PhoneControl.shared.send(input, to: destination)
    }

    private func forward(_ line: String?) -> Bool {
        guard isControlling else { return false }
        guard let line, let text = PhoneText(line) else {
            showError?("Use one line of up to 500 US keyboard characters.")
            return false
        }
        guard send(.text(text)) else {
            showError?("iPhone input isn’t ready. Try again.")
            return false
        }
        return true
    }

    @objc func paste(_ sender: Any?) {
        guard window?.firstResponder === self, press == nil, isControlling else { return }
        _ = forward(NSPasteboard.general.string(forType: .string))
    }

    private func updateControls() {
        let ready = isControlling
        bar.home.isEnabled = ready
        bar.field.isEnabled = ready
        bar.send.isEnabled = ready
        window?.invalidateCursorRects(for: self)
        setAccessibilityHelp(ready
            ? "Click to tap, drag or scroll to swipe, and type to send keys. Command-drag exports the screen."
            : "Control connects automatically for the selected USB iPhone.")
        guard ready, let target = destination else {
            setAccessibilityCustomActions([])
            return
        }
        var actions = PhoneSwipeDirection.allCases.map { direction in
            NSAccessibilityCustomAction(name: "Swipe \(direction.rawValue)") { [weak self] in
                guard let self, self.destination == target else { return false }
                return self.send(.gesture(direction.path))
            }
        }
        actions.append(NSAccessibilityCustomAction(name: "Paste from Mac") { [weak self] in
            guard let self, self.destination == target, self.isControlling else { return false }
            return self.forward(NSPasteboard.general.string(forType: .string))
        })
        actions.append(NSAccessibilityCustomAction(name: "Paste from Device") { [weak self] in
            guard let self, self.destination == target else { return false }
            return self.send(.key(modifiers: 0x08, usage: 0x19)) && self.send(.keyUp)
        })
        setAccessibilityCustomActions(actions)
    }

    func group(identifier: String, label: String) -> NSView {
        let name = captureSession.deviceName ?? "iPhone"
        let group = NSView()
        group.setAccessibilityElement(true)
        group.setAccessibilityRole(.group)
        group.setAccessibilityIdentifier(identifier)
        group.setAccessibilityLabel(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityIdentifier(identifier + ".screen")
        setAccessibilityLabel("\(name) screen")
        bar.home.setAccessibilityIdentifier(identifier + ".home")
        bar.home.onAction = { [weak self] in self?.send(.gesture(PhoneGesturePath.home())) }
        bar.field.setAccessibilityIdentifier(identifier + ".text")
        bar.field.setAccessibilityLabel("Forward text to \(name)")
        bar.field.forward = { [weak self] text in self?.forward(text) == true }
        bar.send.setAccessibilityIdentifier(identifier + ".send")
        bar.send.setAccessibilityLabel("Send text to \(name)")
        for view in [self as NSView, bar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            group.addSubview(view)
        }
        let inset = LiquidGlassMetrics.Spacing.xSmall
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: group.leadingAnchor), trailingAnchor.constraint(equalTo: group.trailingAnchor),
            topAnchor.constraint(equalTo: group.topAnchor), bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: group.leadingAnchor, constant: inset),
            bar.trailingAnchor.constraint(equalTo: group.trailingAnchor, constant: -inset),
            bar.bottomAnchor.constraint(equalTo: group.bottomAnchor, constant: -inset),
        ])
        updateControls()
        return group
    }

    init(session: DeviceCaptureSession) {
        self.captureSession = session
        displayLayer = session.displayLayer
        super.init(frame: .zero)
        wantsLayer = true
        let host = CALayer()
        host.backgroundColor = NSColor.clear.cgColor
        layer = host

        displayLayer.removeFromSuperlayer()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.clear.cgColor
        host.addSublayer(displayLayer)
    }

    @MainActor required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        displayLayer.frame = bounds
    }

    override var acceptsFirstResponder: Bool { isControlling }

    override func resetCursorRects() {
        if isControlling, let rect = videoRect() { addCursorRect(rect, cursor: .pointingHand) }
    }

    /// The video's on-screen rect in this view's (unflipped) coordinates.
    private func videoRect() -> CGRect? {
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let source = captureSession.captureSize ?? bounds.size
        guard source.width > 0, source.height > 0 else { return nil }
        let scale = min(bounds.width / source.width, bounds.height / source.height)
        let width = source.width * scale
        let height = source.height * scale
        let rect = CGRect(
            x: (bounds.width - width) / 2,
            y: (bounds.height - height) / 2,
            width: width,
            height: height
        )
        return rect.width > 1 && rect.height > 1 && rect.minX.isFinite && rect.minY.isFinite ? rect : nil
    }

    /// The phone point under an event, or nil outside the video. `clamp`
    /// keeps a drag that leaves the video pinned to its edge.
    private func phonePoint(for event: NSEvent, clamp: Bool = false) -> PhonePoint? {
        guard let rect = videoRect() else { return nil }
        return Self.phonePoint(at: convert(event.locationInWindow, from: nil), in: rect, clamp: clamp)
    }

    static func phonePoint(at local: CGPoint, in rect: CGRect, clamp: Bool = false) -> PhonePoint? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        let point = PhonePoint(x: Double((local.x - rect.minX) / rect.width), y: Double((rect.maxY - local.y) / rect.height))
        if clamp { return point.clamped }
        return point.isValid ? point : nil
    }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isControlling }

    override func accessibilityFrame() -> NSRect {
        guard let window, let rect = videoRect() else { return super.accessibilityFrame() }
        return window.convertToScreen(convert(rect, to: nil))
    }

    override func mouseDown(with event: NSEvent) {
        press = nil
        scroll = PhonePreviewScroll()
        if screenDrag.press(at: event.locationInWindow, modifiers: event.modifierFlags, requiresCommand: isControlling) { return }
        guard let rect = videoRect(), let point = phonePoint(for: event) else { return }
        window?.makeFirstResponder(self)
        press = (point, rect, event.timestamp)
    }

    override func mouseDragged(with event: NSEvent) {
        guard screenDrag.drag(to: event.locationInWindow) else { return }
        let frame = captureSession.currentFrame() ?? DeviceScreenDrag.displayedFrame(of: displayLayer)
        DeviceScreenDrag.begin(from: self, event: event, frame: frame, name: "iphone")
    }

    override func mouseUp(with event: NSEvent) {
        defer { press = nil; screenDrag.release() }
        guard let press, videoRect() == press.rect, let end = phonePoint(for: event, clamp: true) else { return }
        let distance = hypot((end.x - press.point.x) * press.rect.width, (end.y - press.point.y) * press.rect.height)
        let path = distance < 5
            ? PhoneGesturePath.tap(at: press.point, held: event.timestamp - press.timestamp)
            : PhoneGesturePath.drag(from: press.point, to: end)
        send(.gesture(path))
    }

    override func rightMouseDown(with event: NSEvent) {
        guard isControlling, phonePoint(for: event) != nil else { return super.rightMouseDown(with: event) }
        send(.assistiveTouchMenu)
    }

    override func scrollWheel(with event: NSEvent) {
        guard isControlling, press == nil, phonePoint(for: event) != nil,
              event.modifierFlags.isDisjoint(with: [.option, .command, .control]) else {
            scroll = PhonePreviewScroll()
            return super.scrollWheel(with: event)
        }
        let delta = CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
        if let direction = scroll.consume(delta: delta, phase: event.phase, momentum: event.momentumPhase,
                                          precise: event.hasPreciseScrollingDeltas, timestamp: event.timestamp) {
            send(.gesture(direction.path))
        }
    }

    override func swipe(with event: NSEvent) {
        guard isControlling, press == nil, phonePoint(for: event) != nil,
              event.modifierFlags.isDisjoint(with: [.option, .command, .control]),
              let direction = PhonePreviewScroll.direction(CGPoint(x: -event.deltaX, y: -event.deltaY))
        else { return super.swipe(with: event) }
        scroll = PhonePreviewScroll()
        send(.gesture(direction.path))
    }

    override func resignFirstResponder() -> Bool {
        if isControlling { send(.keyUp) }
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard isControlling, let usage = HIDKeyMap.usage(forKeyCode: event.keyCode), usage <= 0xFF else {
            return super.keyDown(with: event)
        }
        send(.key(modifiers: PhoneHIDReport.modifiers(event.modifierFlags), usage: UInt8(usage)))
    }

    override func keyUp(with event: NSEvent) {
        guard isControlling else { return super.keyUp(with: event) }
        send(.keyUp)
    }
}
