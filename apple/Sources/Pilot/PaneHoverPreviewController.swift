import AppKit

/// A stalled pointer can inspect a pane without selecting it or taking terminal input focus.
@MainActor
final class PaneHoverPreviewController: NSResponder {
    private weak var host: NSView?
    private var source: (() -> Pane?)?
    private weak var store: WorkspaceStore?
    private var area: NSTrackingArea?
    private var dwell: Task<Void, Never>?
    private var panel: NSPanel?
    private var observers: [NSObjectProtocol] = []

    func bind(to host: NSView, store: WorkspaceStore?, source: @escaping () -> Pane?) {
        if let area { self.host?.removeTrackingArea(area) }
        dismiss()
        self.host = host
        self.store = store
        self.source = source
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect, .activeInKeyWindow], owner: self, userInfo: nil)
        host.addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) {
        dismiss()
        dwell = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            self?.present()
        }
    }

    override func mouseExited(with event: NSEvent) { dismiss() }

    func dismiss() {
        dwell?.cancel()
        dwell = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
    }

    private func present() {
        guard let host, let window = host.window, window.isKeyWindow, NSEvent.pressedMouseButtons == 0,
              host.visibleRect.contains(host.convert(window.mouseLocationOutsideOfEventStream, from: nil)),
              let pane = source?() else { return }
        let job = store?.agentJobs.jobs.first { $0.paneID == pane.id }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.edgeInsets = .init(top: 10, left: 12, bottom: 10, right: 12)
        let title = NSTextField(labelWithString: pane.tabTitle)
        title.font = PilotTypography.font(size: 12, weight: .semibold)
        stack.addArrangedSubview(title)
        if let job { stack.addArrangedSubview(NSTextField(labelWithString: job.agentName + " · " + job.statusText)) }
        if let id = pane.terminalDestination.droneID ?? TerminalRunTargetStore.route(paneID: pane.id)?.droneID {
            let fleet = DroneStore.shared
            var details = [pane.runTargetName ?? "Drone"]
            if let route = fleet.diagnostics[id]?.routeSnapshot { details.append(route.tailscalePathHint?.kind.rawValue ?? route.interfaceType.rawValue) }
            if let slots = fleet.fleetSlotCapacity(on: id) { details.append(String(slots) + " slots free") }
            stack.addArrangedSubview(NSTextField(labelWithString: details.joined(separator: " · ")))
        }
        if let text = GhosttyMetalView.view(for: pane.id)?.viewportText(maximumBytes: 128 * 1024) {
            let tail = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(4)
                .map { String($0.prefix(96)) }.joined(separator: "\n")
            if !tail.isEmpty {
                let output = NSTextField(labelWithString: tail)
                output.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
                output.maximumNumberOfLines = 4
                output.lineBreakMode = .byTruncatingTail
                stack.addArrangedSubview(output)
            }
        }
        let point = window.convertPoint(toScreen: host.convert(NSPoint(x: 0, y: host.bounds.midY), to: nil))
        let visible = window.screen?.visibleFrame ?? window.frame
        let size = NSSize(width: min(320, max(140, stack.fittingSize.width)), height: max(34, stack.fittingSize.height))
        let frame = NSRect(x: min(max(visible.minX, point.x), visible.maxX - size.width),
                           y: min(max(visible.minY, point.y - size.height - 14), visible.maxY - size.height),
                           width: size.width, height: size.height)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.backgroundColor = .windowBackgroundColor
        panel.contentView = stack
        self.panel = panel
        for event in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: event, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            })
        }
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
    }

    isolated deinit {
        dismiss()
        if let area { host?.removeTrackingArea(area) }
    }
}
