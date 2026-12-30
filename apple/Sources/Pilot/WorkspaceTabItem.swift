import AppKit
import UniformTypeIdentifiers

@MainActor
final class PilotPaneTab: NSView, NSDraggingSource, PilotAccessibilityRefreshable {
    /// Matches the inspector's Actions/Tasks/PRs/Usage picker, so pane
    /// headers and that picker share one row height across the window.
    static let baseHeight: CGFloat = 32
    static var preferredHeight: CGFloat { max(baseHeight, 28 * CGFloat(PilotUIZoomController.shared.factor) + 4) }

    let pane: Pane
    var canClose = true { didSet { if canClose != oldValue { closeButton.isEnabled = canClose } } }
    var isSelected = false { didSet { if isSelected != oldValue { updateAppearance() } } }
    /// A hidden pane's tall strip: only the glass bubble shows (the strip lays
    /// its reveal button and Fast Command controls over it), but the bubble
    /// still selects, drags, accepts drops, and offers the context menu.
    var isCompact = false { didSet { if isCompact != oldValue { row.isHidden = isCompact; needsLayout = true } } }
    /// Room kept before the eye button for controls the strip overlays there.
    var trailingAccessoryWidth: CGFloat = 0 {
        didSet {
            guard trailingAccessoryWidth != oldValue else { return }
            accessorySpacerWidth.constant = trailingAccessoryWidth
            accessorySpacer.isHidden = trailingAccessoryWidth == 0
        }
    }
    /// Where the strip may overlay controls, in this view's coordinates.
    var trailingAccessoryFrame: NSRect { layoutSubtreeIfNeeded(); return convert(accessorySpacer.frame, from: row) }
    var payload: WorkspacePaneDragPayload
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    var onHide: (() -> Void)?
    var onDrop: ((WorkspacePaneDragPayload) -> Bool)?
    var contextMenuProvider: (() -> NSMenu)?
    private let title = NSTextField(labelWithString: "")
    private let droneBadge = PaneDroneBadge()
    private let activity = PaneTabActivityView()
    private let activityObservation = NativeSettingsObservation()
    private let hoverPreview = PaneHoverPreviewController()
    private let status = NSTextField(labelWithString: "")
    private let closeButton: ShellActionButton
    private let hideButton: ShellActionButton
    private var row: NSStackView!
    private let accessorySpacer = NSView()
    private var accessorySpacerWidth: NSLayoutConstraint!
    /// Liquid Glass capsule behind the row; nil with Reduce Transparency.
    private var glass: NSView?
    private var icon: NSView!
    private var agentBadge: AgentChatTabBadge?
    private struct ContentSignature: Equatable {
        let kind: PaneKind
        let isChoosingMode: Bool
        let title: String
        let drone: String?
        let droneID: UUID?
        let folder: String
        let isCollapsed: Bool
        let zoom: Double
    }
    private var contentSignature: ContentSignature?
    private var downPoint: NSPoint?
    private var statusTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init(pane: Pane, payload: WorkspacePaneDragPayload) {
        self.pane = pane
        self.payload = payload
        closeButton = ShellActionButton("", symbol: "xmark", perform: {})
        hideButton = ShellActionButton("", symbol: "eye.slash", perform: {})
        super.init(frame: .zero)
        // The new-tab path and where a terminal runs aren't observable, so
        // each change is posted.
        // `object` matching is by identity and a bridged UUID is a new object
        // each time, so filter on the ID instead.
        let paneID = pane.id
        observers = [Notification.Name.paneOpeningPathDidChange, .terminalDestinationDidChange].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard (note.object as? UUID) == paneID else { return }
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        wantsLayer = true
        layer?.cornerRadius = Self.preferredHeight / 2
        title.lineBreakMode = .byTruncatingTail
        title.font = .systemFont(ofSize: 12)
        status.font = .systemFont(ofSize: 10)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setAccessibilityIdentifier("pane.status")
        title.setAccessibilityIdentifier("pane.title")
        closeButton.perform = { [weak self] in self?.onClose?() }
        closeButton.toolTip = "Close pane"
        closeButton.setAccessibilityLabel("Close pane")
        hideButton.perform = { [weak self] in self?.onHide?() }
        hideButton.toolTip = "Hide or show pane"
        hideButton.setAccessibilityLabel("Hide or show pane")
        // Liquid Glass capsules, wider than tall, sized to the header row.
        for button in [closeButton, hideButton] {
            button.title = ""
            button.imagePosition = .imageOnly
            button.bezelStyle = .glass
            button.borderShape = .capsule
            button.controlSize = .small
            button.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            button.widthAnchor.constraint(equalToConstant: 32).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }
        if let state = pane.browserState, pane.kind == .browser, !pane.isChoosingMode {
            icon = BrowserFaviconView(state: state)
        } else {
            let symbol = pane.isChoosingMode ? "plus.square.on.square" : pane.kind.systemImageName
            icon = NSImageView(image: PilotSymbolCache.image(named: symbol) ?? NSImage())
        }
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 16).isActive = true
        accessorySpacerWidth = accessorySpacer.widthAnchor.constraint(equalToConstant: 0)
        accessorySpacerWidth.isActive = true
        accessorySpacer.isHidden = true
        let space = NSView()
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        space.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        row = shellStack([closeButton, icon, title, droneBadge, activity, space, status, accessorySpacer, hideButton], orientation: .horizontal, spacing: 4)
        row.distribution = .fill
        row.detachesHiddenViews = true
        row.setCustomSpacing(8, after: title)
        // During collapse the glass can become narrower than its hidden
        // controls. Let the row keep its intrinsic width until expanded.
        addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        let inset = LiquidGlassMetrics.Spacing.xxSmall
        let trailing = row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)
        trailing.priority = .init(999)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            trailing,
            row.topAnchor.constraint(equalTo: topAnchor, constant: inset),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -inset)
        ])
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        registerForDraggedTypes([NSPasteboard.PasteboardType(UTType.pilotPane.identifier)])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        PilotSharedDisplayObservers.registerAccessibility(self)
        hoverPreview.bind(to: self, store: CommandRouter.shared.workspaceStore) { [weak pane] in pane }
        refresh()
    }
    required init?(coder: NSCoder) { nil }
    isolated deinit {
        statusTask?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        activityObservation.stop()
        guard window != nil else { activity.cancelUpdate(); return }
        let id = pane.id
        activityObservation.start { [weak self] in
            guard let self else { return }
            let job = CommandRouter.shared.workspaceStore?.agentJobs.jobs.first { $0.paneID == id }
            activity.update(progress: job?.progress, attention: job?.needsAttention == true || PaneTriageStore.shared.isUnread(id),
                            muted: PaneTriageStore.shared.isMuted(id))
        }
    }

    override var isFlipped: Bool { true }

    func refresh() {
        let drone = pane.kind == .terminal && !pane.isChoosingMode && pane.runTarget != .local ? pane.runTargetName ?? "Drone" : nil
        let droneID = pane.terminalDestination.droneID ?? TerminalRunTargetStore.route(paneID: pane.id)?.droneID
        let displayTitle = [pane.tabTitle, drone].compactMap { $0 }.joined(separator: " · ")
        let signature = ContentSignature(kind: pane.kind, isChoosingMode: pane.isChoosingMode, title: pane.tabTitle, drone: drone, droneID: droneID, folder: pane.currentDirectory,
                                         isCollapsed: pane.isCollapsed, zoom: PilotUIZoomController.shared.factor)
        setAccessibilityValue(pane.isCollapsed ? "Collapsed" : (isSelected ? "Selected" : ""))
        guard contentSignature != signature else { return }
        contentSignature = signature
        if pane.kind == .browser, !pane.isChoosingMode, let state = pane.browserState {
            if !(icon is BrowserFaviconView) {
                // A new-tab placeholder can become a browser after its tab exists.
                replaceIcon(with: BrowserFaviconView(state: state))
            }
        } else {
            if icon is BrowserFaviconView {
                replaceIcon(with: NSImageView())
            }
            if let image = icon as? NSImageView {
                let symbol = pane.isChoosingMode ? "plus.square.on.square" : pane.kind.systemImageName
                image.image = PilotSymbolCache.image(named: symbol)
            }
        }
        if pane.kind == .agentChat, agentBadge == nil {
            let badge = AgentChatTabBadge(paneID: pane.id)
            row.insertArrangedSubview(badge, at: row.arrangedSubviews.count - 1)
            agentBadge = badge
        }
        // A chat names its agent at the other end, so it needs no icon.
        let isChat = pane.kind == .agentChat && !pane.isChoosingMode
        agentBadge?.isHidden = pane.kind != .agentChat
        icon.isHidden = isChat
        title.font = PilotTypography.font(size: 12, weight: isChat ? .semibold : .regular)
        status.font = PilotTypography.font(size: 10)
        title.stringValue = pane.tabTitle
        droneBadge.bind(id: droneID, name: drone, folder: pane.currentDirectory)
        title.toolTip = displayTitle
        hideButton.image = PilotSymbolCache.image(named: pane.isCollapsed ? "eye" : "eye.slash")
        hideButton.toolTip = pane.isCollapsed ? "Show \(displayTitle)" : "Hide \(displayTitle)"
        setAccessibilityLabel(displayTitle)
        needsLayout = true
        updateAppearance()
    }

    private func replaceIcon(with view: NSView) {
        view.widthAnchor.constraint(equalToConstant: 16).isActive = true
        view.heightAnchor.constraint(equalToConstant: 16).isActive = true
        if let index = row.arrangedSubviews.firstIndex(of: icon) {
            row.removeArrangedSubview(icon)
            icon.removeFromSuperview()
            row.insertArrangedSubview(view, at: index)
        }
        icon = view
    }

    private var isMonitoring = false
    func setActive(_ active: Bool) {
        let monitoring = active && pane.kind == .terminal
        guard monitoring != isMonitoring else { return }
        isMonitoring = monitoring
        statusTask?.cancel(); statusTask = nil
        guard monitoring else {
            if pane.kind != .terminal { updateStatus(agentName: nil, isDirty: nil) }
            return
        }
        statusTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if NSApp.isActive {
                    let agent = self.pane.liveShellAgent()?.displayName
                    let directory = self.pane.runTarget == .local ? self.pane.localWorkingDirectory ?? "" : ""
                    let dirty = directory.isEmpty ? nil : await GitDirtyStateCache.shared.isDirty(directory: directory)
                    guard !Task.isCancelled else { return }
                    self.updateStatus(agentName: agent, isDirty: dirty)
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func updateStatus(agentName: String?, isDirty: Bool?) {
        let nextStatus = [agentName, isDirty.map { $0 ? "Dirty" : "Clean" }].compactMap { $0 }.joined(separator: " · ")
        let nextToolTip = [title.stringValue, droneBadge.name ?? "", nextStatus].filter { !$0.isEmpty }.joined(separator: " — ")
        guard status.stringValue != nextStatus || toolTip != nextToolTip else { return }
        status.stringValue = nextStatus
        status.toolTip = nextStatus
        toolTip = nextToolTip
        setAccessibilityHelp(nextStatus)
        needsLayout = true
    }

    override func layout() {
        // Keep the title and actions readable in a narrow split. Metadata stays
        // available through the pane tooltip and accessibility help.
        let badge = droneBadge.isHidden ? 0 : droneBadge.fittingSize.width + 8
        let hideStatus = status.stringValue.isEmpty || bounds.width < 240 * CGFloat(PilotUIZoomController.shared.factor) + badge
        if status.isHidden != hideStatus { status.isHidden = hideStatus }
        super.layout()
        let radius = min(bounds.width, bounds.height) / 2
        layer?.cornerRadius = radius
        if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView, glass.cornerRadius != radius {
            glass.cornerRadius = radius
        }
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateAppearance() }
    func applyAccessibilityDisplayOptions() { updateAppearance() }

    private func updateAppearance() {
        let selectedTint = NSColor.controlAccentColor.withAlphaComponent(0.17)
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer?.borderWidth = contrast ? 1 : 0
        if !contrast && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            let surface: NSGlassEffectView
            if let current = glass as? NSGlassEffectView { surface = current } else {
                // Behind the row: clicks and drags on the bare glass travel up
                // the responder chain to this tab, and drops find its
                // registered types through the superview chain.
                surface = NSGlassEffectView()
                surface.frame = bounds
                surface.autoresizingMask = [.width, .height]
                surface.cornerRadius = min(bounds.width, bounds.height) / 2
                addSubview(surface, positioned: .below, relativeTo: nil)
                glass = surface
            }
            surface.tintColor = isSelected ? selectedTint : nil
            layer?.backgroundColor = nil
        } else {
            glass?.removeFromSuperview()
            glass = nil
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let base = NSColor.controlBackgroundColor
                let selected = base.blended(withFraction: 0.2, of: .controlAccentColor) ?? base
                layer?.backgroundColor = (isSelected ? selected : base).cgColor
                layer?.borderColor = (isSelected ? NSColor.controlAccentColor : NSColor.labelColor).cgColor
            }
        }
    }
    override func mouseDown(with event: NSEvent) { downPoint = convert(event.locationInWindow, from: nil); onSelect?() }
    override func mouseUp(with event: NSEvent) { downPoint = nil }
    override func mouseDragged(with event: NSEvent) {
        guard let downPoint else { return }
        let location = convert(event.locationInWindow, from: nil)
        guard hypot(location.x - downPoint.x, location.y - downPoint.y) >= 4,
              let data = try? JSONEncoder().encode(payload) else { return }
        self.downPoint = nil
        let item = NSPasteboardItem()
        item.setData(data, forType: NSPasteboard.PasteboardType(UTType.pilotPane.identifier))
        let dragging = NSDraggingItem(pasteboardWriter: item)
        let image = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) { cacheDisplay(in: bounds, to: rep); image.addRepresentation(rep) }
        dragging.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [dragging], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { context == .withinApplication ? .move : [] }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenuProvider?() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let payload = decode(sender) else { return [] }
        // A tab dragged over itself is not a destination worth announcing.
        if payload.paneID != pane.id { PilotMotion.setDropHighlight(true, on: self) }
        return .move
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { PilotMotion.setDropHighlight(false, on: self) }
    override func draggingEnded(_ sender: NSDraggingInfo) { PilotMotion.setDropHighlight(false, on: self) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        PilotMotion.setDropHighlight(false, on: self)
        guard let payload = decode(sender) else { return false }
        return onDrop?(payload) ?? false
    }
    private func decode(_ sender: NSDraggingInfo) -> WorkspacePaneDragPayload? {
        guard let data = sender.draggingPasteboard.data(forType: NSPasteboard.PasteboardType(UTType.pilotPane.identifier)), data.count <= 16_384 else { return nil }
        return try? JSONDecoder().decode(WorkspacePaneDragPayload.self, from: data)
    }
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }
}

/// Coalesces bursts of semantic progress without starting a display timer on idle tabs.
@MainActor
private final class PaneTabActivityView: NSView {
    private struct Indicators: Equatable {
        var progress: Double?
        var attention = false
        var muted = false

        var count: Int { (progress == nil ? 0 : 1) + (attention ? 1 : 0) + (muted ? 1 : 0) }
    }

    private var displayed = Indicators()
    private var pending = Indicators()
    private var updateTask: Task<Void, Never>?
    private let clock = ContinuousClock()
    private var nextDraw = ContinuousClock.now
    private var unit: CGFloat { 12 * CGFloat(PilotUIZoomController.shared.factor) }
    override var intrinsicContentSize: NSSize { .init(width: unit * CGFloat(displayed.count), height: unit) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }
    isolated deinit { updateTask?.cancel() }

    func update(progress: Double?, attention: Bool, muted: Bool) {
        pending = Indicators(progress: progress.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }, attention: attention, muted: muted)
        guard displayed != pending, updateTask == nil else { return }
        if clock.now >= nextDraw { apply(); return }
        let deadline = nextDraw
        updateTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self else { return }
            updateTask = nil
            apply()
        }
    }

    func cancelUpdate() { updateTask?.cancel(); updateTask = nil }

    private func apply() {
        guard displayed != pending else { return }
        displayed = pending
        nextDraw = clock.now.advanced(by: .milliseconds(34))
        isHidden = displayed == Indicators()
        let description = [displayed.progress.map { "Progress " + $0.formatted(.percent.precision(.fractionLength(0))) },
                           displayed.attention ? "Needs attention" : nil, displayed.muted ? "Muted" : nil].compactMap { $0 }.joined(separator: ", ")
        setAccessibilityLabel(description)
        toolTip = description
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = unit * 0.34
        var x = unit / 2
        if let progress = displayed.progress {
            let center = NSPoint(x: x, y: bounds.midY)
            let circle = NSBezierPath(ovalIn: NSRect(x: x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
            NSColor.labelColor.setStroke()
            circle.stroke()
            NSColor.controlAccentColor.setFill()
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                circle.fill()
            } else if progress > 0 {
                let sector = NSBezierPath()
                sector.move(to: center)
                sector.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * CGFloat(progress), clockwise: true)
                sector.close()
                sector.fill()
            }
            x += unit
        }
        if displayed.attention {
            NSColor.systemOrange.setFill()
            let dot = NSBezierPath(ovalIn: NSRect(x: x - radius / 1.5, y: bounds.midY - radius / 1.5, width: radius * 4 / 3, height: radius * 4 / 3))
            dot.fill()
            if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast { NSColor.labelColor.setStroke(); dot.stroke() }
            x += unit
        }
        if displayed.muted {
            PilotSymbolCache.image(named: "bell.slash")?.draw(in: NSRect(x: x - unit / 2, y: bounds.midY - unit / 2, width: unit, height: unit))
        }
    }
}
