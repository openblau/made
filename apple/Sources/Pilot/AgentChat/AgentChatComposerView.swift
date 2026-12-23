import AppKit

@MainActor
final class AgentChatComposerTextView: NSTextView {
    var onPasteMedia: ((NSPasteboard) -> Bool)?
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Bool)?
    var onFocus: (() -> Void)?
    /// Shift-Tab: moves focus to the transcript.
    var onBacktab: (() -> Bool)?
    /// Cmd-. stops the running turn.
    var onStop: (() -> Bool)?
    var placeholder = "Message" { didSet { if oldValue != placeholder { needsDisplay = true } } }

    convenience init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        isVerticallyResizable = true
        isHorizontallyResizable = false
        container.widthTracksTextView = true
        container.heightTracksTextView = false
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        AgentChatMediaPasteboard.types + super.readablePasteboardTypes.filter { !AgentChatMediaPasteboard.types.contains($0) }
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        AgentChatMediaPasteboard.types + super.acceptableDragTypes.filter { !AgentChatMediaPasteboard.types.contains($0) }
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        registerForDraggedTypes(AgentChatMediaPasteboard.types)
    }

    required init?(coder: NSCoder) { nil }

    override func paste(_ sender: Any?) {
        if onPasteMedia?(NSPasteboard.general) == true { return }
        super.paste(sender)
    }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if onPasteMedia?(pboard) == true { return true }
        return super.readSelection(from: pboard, type: type)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        AgentChatMediaPasteboard.canRead(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        AgentChatMediaPasteboard.canRead(sender.draggingPasteboard) || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if onPasteMedia?(sender.draggingPasteboard) == true { return true }
        return super.performDragOperation(sender)
    }

    override func becomeFirstResponder() -> Bool {
        onFocus?()
        return super.becomeFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        // An input method owns Return while composing marked text.
        if !hasMarkedText(), event.keyCode == 36 || event.keyCode == 76 {
            if event.modifierFlags.intersection([.option, .shift]).isEmpty {
                onSubmit?()
            } else {
                insertNewline(nil)
            }
            return
        }
        if !hasMarkedText(), event.keyCode == 53, onCancel?() == true { return }
        if !hasMarkedText(), AgentChatTimelineKey(event) == .stop, onStop?() == true { return }
        super.keyDown(with: event)
    }

    override func insertBacktab(_ sender: Any?) {
        if onBacktab?() == true { return }
        super.insertBacktab(sender)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        (placeholder as NSString).draw(at: NSPoint(x: textContainerInset.width + 4, y: textContainerInset.height), withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: 13),
            .foregroundColor: AgentChatPalette.color(.textMuted),
        ])
    }
}

/// One glass surface behind the draft, attachments and actions. Keeping
/// controls outside the effect preserves focus when accessibility changes.
@MainActor
final class AgentChatComposerCard: NSView {
    var onPasteMedia: ((NSPasteboard) -> Bool)?
    private let glass = PilotGlassView(content: PilotPanelView())
    private var receivingDrop = false {
        didSet {
            guard receivingDrop != oldValue else { return }
            glass.tintColor = receivingDrop ? NSColor.controlAccentColor.withAlphaComponent(0.25) : nil
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        addSubview(glass)
        glass.cockpitPinToEdges(of: self)
        setAccessibilityIdentifier("agent-chat.composer-card")
        registerForDraggedTypes(AgentChatMediaPasteboard.types)
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        receivingDrop = AgentChatMediaPasteboard.canRead(sender.draggingPasteboard)
        return receivingDrop ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { draggingEntered(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { receivingDrop = false }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { receivingDrop }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        receivingDrop = false
        return onPasteMedia?(sender.draggingPasteboard) ?? false
    }
}

/// Keeps native button focus, keyboard activation and accessibility while
/// drawing the compact circular send action used inside the composer. While
/// a turn runs, a non-empty draft is sent as a steer or queued instead.
@MainActor
final class AgentChatSendButton: NSButton {
    enum Mode: Equatable { case send, steer, queue }

    private(set) var mode = Mode.send

    // Standard push-button alignment adds vertical bezel overhang. This
    // custom circular surface needs its visible bounds to match its layout.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        imagePosition = .imageOnly
        focusRingType = .exterior
        setButtonType(.momentaryPushIn)
        update(mode: .send, enabled: false)
    }

    required init?(coder: NSCoder) { nil }

    func update(mode: Mode, enabled: Bool) {
        self.mode = mode
        let (symbol, label, tip) = switch mode {
        case .send: ("arrow.up", "Send message", "Send (Return); Option-Return inserts a newline")
        case .steer: ("arrow.turn.down.right", "Steer current run", "Send to the running turn (Return)")
        case .queue: ("text.badge.plus", "Queue for next turn", "Queue for after this turn (Return)")
        }
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        isEnabled = enabled
        contentTintColor = enabled ? AgentChatPalette.color(.thread) : AgentChatPalette.color(.textMuted)
        setAccessibilityLabel(label)
        toolTip = tip
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let fill: NSColor = isEnabled ? AgentChatPalette.color(.live) : .labelColor.withAlphaComponent(0.07)
        (isHighlighted ? fill.withAlphaComponent(0.75) : fill).setFill()
        NSBezierPath(ovalIn: bounds).fill()
        super.draw(dirtyRect)
    }
}

/// The persistent Stop control (Cmd-.), visible while a turn or background
/// agents run. Background agents alone can't be stopped from the client.
@MainActor
final class AgentChatStopButton: NSButton {
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        imagePosition = .imageOnly
        focusRingType = .exterior
        setButtonType(.momentaryPushIn)
        image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        setAccessibilityIdentifier("agent-chat.stop")
        setAccessibilityLabel("Stop")
        update(turnRunning: false)
    }

    required init?(coder: NSCoder) { nil }

    func update(turnRunning: Bool) {
        isEnabled = turnRunning
        contentTintColor = turnRunning ? AgentChatPalette.color(.textPrimary) : AgentChatPalette.color(.textMuted)
        toolTip = turnRunning ? "Stop the running turn (Cmd-.)"
            : "Background agents keep running; Stop cancels only a running turn."
        setAccessibilityHelp(toolTip)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let fill = AgentChatPalette.color(.hover).withAlphaComponent(isHighlighted ? 0.95 : 0.7)
        fill.setFill()
        NSBezierPath(ovalIn: bounds).fill()
        super.draw(dirtyRect)
    }
}

/// "Steering current run" or "Queued for next turn" (removable), shown in the
/// composer because the placeholder's contrast is too low to carry the state.
@MainActor
final class AgentChatComposerChip: NSView {
    let label = NSTextField(labelWithString: "")
    let removeButton = NSButton()
    var onRemove: () -> Void = {}

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityIdentifier("agent-chat.composer-chip")
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        removeButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Remove queued message")
        removeButton.isBordered = false
        removeButton.imagePosition = .imageOnly
        removeButton.target = self
        removeButton.action = #selector(remove)
        removeButton.setAccessibilityIdentifier("agent-chat.composer-chip.remove")
        let stack = NSStackView(views: [label, removeButton])
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// `detail` (redacted) is the tooltip, e.g. the queued text.
    func update(text: String, detail: String?, removable: Bool) {
        label.stringValue = text
        label.font = PilotTypography.font(size: 11, weight: .medium)
        label.textColor = AgentChatPalette.color(.live)
        label.toolTip = detail
        removeButton.isHidden = !removable
        setAccessibilityLabel(text)
        setAccessibilityHelp(detail)
    }

    @objc private func remove() { onRemove() }
}

/// "Auto-approve" (label and small switch) at the top right of the composer,
/// opposite the Steer / Queue chip. Shown only while a session is up; the
/// session owns the state and asks before it turns on.
@MainActor
final class AgentChatAutoApproveControl: NSView {
    static let title = "Auto-approve"
    static let tip = "Approve the agent's requests automatically for this session"
    let label = NSTextField(labelWithString: title)
    let toggle = NSSwitch()
    var onToggle: (Bool) -> Void = { _ in }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        toolTip = Self.tip
        label.toolTip = Self.tip
        label.textColor = AgentChatPalette.color(.textMuted)
        label.setAccessibilityElement(false)
        toggle.controlSize = .mini
        toggle.target = self
        toggle.action = #selector(toggled)
        toggle.toolTip = Self.tip
        toggle.setAccessibilityLabel("Auto-approve requests")
        toggle.setAccessibilityIdentifier("agent-chat.auto-approve")
        toggle.setAccessibilityHelp(Self.tip)
        let click = NSClickGestureRecognizer(target: self, action: #selector(labelClicked))
        label.addGestureRecognizer(click)
        let stack = NSStackView(views: [label, toggle])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.lineBreakMode = .byTruncatingTail
        updateFont()
    }

    required init?(coder: NSCoder) { nil }

    var isOn: Bool { toggle.state == .on }

    /// Shows `on` (also while the confirmation sheet is up).
    func update(on: Bool) {
        let state: NSControl.StateValue = on ? .on : .off
        if toggle.state != state { toggle.state = state }
    }

    /// Narrow split panes keep only the switch (its tooltip and accessibility
    /// label still name it).
    func update(compact: Bool) {
        if label.isHidden != compact { label.isHidden = compact }
    }

    func updateFont() {
        label.font = PilotTypography.font(size: 11, weight: .medium)
    }

    @objc private func toggled() { onToggle(toggle.state == .on) }

    @objc private func labelClicked() {
        toggle.state = toggle.state == .on ? .off : .on
        toggled()
    }
}
