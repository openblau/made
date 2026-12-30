import AppKit

// Building blocks of the model picker popover. Controls keep native focus,
// keyboard activation and accessibility over the glass surface.

extension AgentChatPalette.Token {
    /// Popover surface: near-black in dark (the reference), white in light.
    static let pickerSurface = Self(light: 0xFFFFFF, dark: 0x151618)
    static let pickerHairline = Self(light: 0xE2E4E8, dark: 0x2A2C30)
    /// Subtle fills on the picker surface.
    static let pickerFill = Self(light: 0xEEF0F2, dark: 0x232529)
    /// A fill raised above `pickerFill`.
    static let pickerRaised = Self(light: 0xFFFFFF, dark: 0x36393E)
    /// Hovered or keyboard-highlighted rows.
    static let pickerHighlight = Self(light: 0xEBEDF0, dark: 0x24262A)
    /// Unrestricted permission modes (glyph only), harmonized with the shell yellow accent.
    static var pickerWarning: Self { AgentChatPalette.colorway.pickerWarning }
    /// Anthropic's clay mark; other providers' marks are monochrome.
    static let pickerClaude = Self(light: 0xB8583A, dark: 0xD97757)
}

extension AgentChatPalette {
    /// Picker text on every picker surface; each must meet 4.5:1.
    static var pickerTextPairs: [(name: String, text: Token, surface: Token)] {
        var pairs: [(String, Token, Token)] = []
        let texts: [(String, Token)] = [("textPrimary", .textPrimary), ("textMuted", .textMuted), ("pickerWarning", .pickerWarning)]
        let surfaces: [(String, Token)] = [("pickerSurface", .pickerSurface), ("pickerFill", .pickerFill),
                                           ("pickerRaised", .pickerRaised), ("pickerHighlight", .pickerHighlight)]
        for (surfaceName, surface) in surfaces {
            for (textName, text) in texts { pairs.append(("\(textName) on \(surfaceName)", text, surface)) }
        }
        return pairs
    }
}

/// Provider marks shared by the rail, rows and trigger: the asset-catalog
/// brand symbol of `ChatAgent.provider` (the Plan Usage cards use the same).
@MainActor
enum AgentModelPickerBrand {
    private static var imageCache: [ChatAgent: NSImage] = [:]

    static func image(for agent: ChatAgent) -> NSImage? {
        if let cached = imageCache[agent] { return cached }
        guard let img = agent.provider.flatMap({ NSImage(named: $0.brandSymbol) })
            ?? NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: agent.displayName) else { return nil }
        imageCache[agent] = img
        return img
    }

    static func tint(for agent: ChatAgent, emphasized: Bool) -> NSColor {
        if agent == .claude { return AgentChatPalette.color(.pickerClaude) }
        return AgentChatPalette.color(emphasized ? .textPrimary : .textMuted)
    }

    static func imageView(pointSize: CGFloat) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.symbolConfiguration = .init(pointSize: pointSize, weight: .regular)
        view.setAccessibilityElement(false)
        return view
    }
}

/// A flipped container (list documents and columns).
final class AgentModelPickerFlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Rail

/// One rail tab: ★ Favorites or a provider mark, with the accent bar on the
/// trailing edge while selected.
@MainActor
final class AgentModelPickerRailButton: NSButton {
    let kind: AgentModelPickerState.Tab.Kind
    private let hoverTitle: String
    private(set) var hoverPanel: NSPanel?
    private(set) var isSelectedTab = false
    var onPress: () -> Void = {}

    init(tab: AgentModelPickerState.Tab) {
        kind = tab.kind
        hoverTitle = switch tab.kind {
        case .favorites, .agent(.kimi): tab.title
        case .agent(let agent): agent.fleetHarness.entry.provider
        }
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        setButtonType(.momentaryChange)
        focusRingType = .exterior
        target = self
        action = #selector(press)
        setAccessibilityLabel(tab.title)
        if hoverTitle != tab.title { setAccessibilityHelp(hoverTitle) }
        setAccessibilityRole(.radioButton)
        switch tab.kind {
        case .favorites:
            image = NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)
            setAccessibilityIdentifier("agent-model-picker.tab.favorites")
        case .agent(let agent):
            image = AgentModelPickerBrand.image(for: agent)
            setAccessibilityIdentifier("agent-model-picker.tab.\(agent.rawValue)")
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override var canBecomeKeyView: Bool { !isHidden }

    func configure(selected: Bool, scale: CGFloat) {
        isSelectedTab = selected
        setAccessibilityValue(selected ? 1 : 0)
        let size: CGFloat = kind == .favorites ? 17 : 24
        symbolConfiguration = .init(pointSize: size * scale, weight: kind == .favorites ? .semibold : .regular)
        switch kind {
        case .favorites: contentTintColor = AgentChatPalette.color(.textPrimary)
        case .agent(let agent): contentTintColor = AgentModelPickerBrand.tint(for: agent, emphasized: selected)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            AgentModelPickerDrawing.highlight.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 2), xRadius: 8, yRadius: 8).fill()
        }
        super.draw(dirtyRect)
        guard isSelectedTab else { return }
        let height = min(bounds.height - 8, 20 * bounds.height / 36)
        let bar = NSRect(x: bounds.maxX - 6, y: bounds.midY - height / 2, width: 3, height: height)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
    }

    /// Show the provider immediately, outside the grid when the screen allows.
    override func mouseEntered(with event: NSEvent) {
        guard hoverPanel == nil, let window, let screen = window.screen else { return }
        let scale = CGFloat(PilotUIZoomController.shared.factor)
        let label = AgentChatText.makeLabel()
        AgentChatText.apply(label, text: hoverTitle, font: AgentChatText.font(12, .medium), color: .textPrimary)
        label.sizeToFit()
        label.frame.origin = NSPoint(x: 6 * scale, y: 4 * scale)
        let size = NSSize(width: label.frame.width + 12 * scale, height: label.frame.height + 8 * scale)
        let anchor = window.convertToScreen(convert(bounds, to: nil))
        let gap = 6 * scale
        let right = anchor.maxX + gap
        let x = right + size.width <= screen.visibleFrame.maxX ? right : anchor.minX - gap - size.width
        let frame = NSRect(x: x, y: anchor.midY - size.height / 2, width: size.width, height: size.height)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.appearance = effectiveAppearance
        let surface = AgentChatSurfaceView(fill: .pickerRaised, border: .pickerHairline, cornerRadius: 6 * scale)
        surface.addSubview(label)
        panel.contentView = surface
        hoverPanel = panel
        window.addChildWindow(panel, ordered: .above)
    }

    override func mouseExited(with event: NSEvent) { hideHoverPanel() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        hideHoverPanel()
        super.viewWillMove(toWindow: newWindow)
    }

    private func hideHoverPanel() {
        guard let hoverPanel else { return }
        hoverPanel.parent?.removeChildWindow(hoverPanel)
        hoverPanel.orderOut(nil)
        self.hoverPanel = nil
    }

    @objc private func press() {
        hideHoverPanel()
        onPress()
    }
}

/// A grid intersection commits a model and an effort level together.
@MainActor
final class AgentModelEffortCell: NSButton {
    var onPick: () -> Void = {}
    private var selected: Bool
    private var hovering = false
    private var glass: NSGlassEffectView?
    private weak var dragPreview: AgentModelEffortCell?

    init(model: String, level: String, selected: Bool) {
        self.selected = selected
        super.init(frame: .zero)
        title = ""
        isBordered = false
        focusRingType = .exterior
        setButtonType(.momentaryChange)
        setAccessibilityRole(.radioButton)
        target = self
        action = #selector(pick)
        configure(model: model, level: level, selected: selected, hidden: false, enabled: true)
    }

    func configure(model: String, level: String, selected: Bool, hidden: Bool, enabled: Bool) {
        let label = "\(model) · \(level)"
        if toolTip != label {
            toolTip = label
            setAccessibilityLabel(label)
        }
        let changed = self.selected != selected || isHidden != hidden || isEnabled != enabled
        self.selected = selected
        isHidden = hidden
        isEnabled = enabled
        setAccessibilityValue(selected ? 1 : 0)
        if changed || glass == nil && selected {
            updateGlass()
        }
    }

    required init?(coder: NSCoder) { nil }
    @objc private func pick() { if isEnabled { onPick() } }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) && !isHidden ? self : nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; updateGlass() }
    override func mouseExited(with event: NSEvent) { hovering = false; updateGlass() }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        preview(self)
    }

    override func mouseDragged(with event: NSEvent) { preview(cell(at: event)) }

    override func mouseUp(with event: NSEvent) {
        let target = cell(at: event)
        preview(nil)
        target?.performClick(nil)
    }

    private func cell(at event: NSEvent) -> AgentModelEffortCell? {
        guard let document = superview, let clip = document.enclosingScrollView?.contentView,
              clip.bounds.contains(clip.convert(event.locationInWindow, from: nil)) else { return nil }
        let point = document.convert(event.locationInWindow, from: nil)
        return document.subviews.compactMap { $0 as? AgentModelEffortCell }
            .first { $0.isEnabled && $0.frame.contains(point) }
    }

    private func preview(_ cell: AgentModelEffortCell?) {
        guard dragPreview !== cell else { return }
        dragPreview?.hovering = false
        dragPreview?.updateGlass()
        dragPreview = cell
        cell?.hovering = true
        cell?.updateGlass()
    }

    private func updateGlass() {
        let lit = selected || (hovering && isEnabled)
        if lit && glass == nil {
            let lens = NSGlassEffectView()
            lens.style = .clear
            if #available(macOS 27.0, *) { lens.effectIsInteractive = true }
            lens.contentView = AgentModelSelectionSheen()
            lens.setAccessibilityElement(false)
            addSubview(lens)
            glass = lens
        }
        glass?.isHidden = !lit
        glass?.tintColor = NSColor.systemBlue.withAlphaComponent(selected ? 0.85 : 0.2)
        glass?.contentView?.isHidden = !selected
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        guard let glass else { return }
        let diameter = min(bounds.width, bounds.height) * (selected ? 0.64 : 0.5)
        glass.frame = NSRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2, width: diameter, height: diameter)
        glass.cornerRadius = diameter / 2
        glass.contentView?.frame = glass.bounds
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !selected, !hovering || !isEnabled else { return }
        NSColor.labelColor.withAlphaComponent(isEnabled ? 0.32 : 0.12).setFill()
        let width = bounds.height * 0.36
        let rect = NSRect(x: bounds.midX - width / 2, y: bounds.midY - 2, width: width, height: 4)
        NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
    }
}

/// A small reflection keeps the selected lens distinct from the hover preview
/// even over a uniform backdrop. The glass itself supplies the blue tint.
private final class AgentModelSelectionSheen: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        if window == nil || reduceTransparency {
            NSColor.systemBlue.setFill()
            circle.fill()
            if reduceTransparency { return }
        }
        NSGradient(colors: [NSColor.white.withAlphaComponent(0.55), .systemBlue.withAlphaComponent(0.36),
                            .systemBlue.withAlphaComponent(0.24), .cyan.withAlphaComponent(0.36)])?
            .draw(in: circle, angle: -70)
        NSColor.white.withAlphaComponent(0.35).setStroke()
        circle.stroke()
    }
}

// MARK: - Model row

/// `{brand} {name} {✓}` … `{☆}`. Hover reveals the favorite toggle;
/// the context menu adds or removes the favorite. A reorderable row can be
/// dragged, or moved with its VoiceOver actions.
@MainActor
final class AgentModelPickerRowView: NSView {
    struct Callbacks {
        var select: () -> Void = {}
        var toggleFavorite: () -> Void = {}
        var hover: (Bool) -> Void = { _ in }
        /// Starts a drag that grabbed the row this far below its top edge.
        var beginDrag: (CGFloat) -> Bool = { _ in false }
        /// The pointer moved, in window coordinates.
        var drag: (NSPoint) -> Void = { _ in }
        var drop: () -> Void = {}
        /// Moves the row up (-1) or down (1); false at the end of the list.
        var move: (Int) -> Bool = { _ in false }
    }

    private(set) var row: AgentModelPickerState.Row
    let glyph = AgentModelPickerBrand.imageView(pointSize: 16)
    let nameLabel = AgentChatText.makeLabel()
    let check = NSImageView()
    let favoriteButton = NSButton()
    private(set) var isHovered = false
    private(set) var isHighlighted = false
    private(set) var enabled: Bool
    private(set) var isReorderable = false
    /// True from the first drag movement until the button is released.
    private(set) var isDragging = false { didSet { if oldValue != isDragging { needsDisplay = true } } }
    private var pressPoint: NSPoint?
    let scale: CGFloat
    var callbacks = Callbacks()

    init(row: AgentModelPickerState.Row, enabled: Bool, reorderable: Bool, scale: CGFloat) {
        self.row = row
        self.enabled = enabled
        self.scale = scale
        super.init(frame: .zero)
        glyph.image = AgentModelPickerBrand.image(for: row.agent)
        glyph.symbolConfiguration = .init(pointSize: 24 * scale, weight: .regular)
        glyph.contentTintColor = AgentModelPickerBrand.tint(for: row.agent, emphasized: false)
        check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        check.symbolConfiguration = .init(pointSize: 12 * scale, weight: .medium)
        check.contentTintColor = AgentChatPalette.color(.textMuted)
        favoriteButton.isBordered = false
        favoriteButton.imagePosition = .imageOnly
        favoriteButton.title = ""
        favoriteButton.target = self
        favoriteButton.action = #selector(toggleFavorite)
        favoriteButton.isHidden = true
        favoriteButton.setAccessibilityIdentifier("agent-model-picker.favorite")
        for view in [glyph, nameLabel, check, favoriteButton] as [NSView] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("agent-model-picker.row")
        configure(row: row, enabled: enabled, reorderable: reorderable)
    }

    required init?(coder: NSCoder) { nil }

    /// Applies new values for the same model (favorite, current, enabled)
    /// without replacing the view, so hover and focus survive.
    func configure(row: AgentModelPickerState.Row, enabled: Bool, reorderable: Bool) {
        self.row = row
        self.enabled = enabled
        isReorderable = reorderable
        AgentChatText.apply(nameLabel, text: row.name, font: AgentChatText.font(15),
                            color: row.isPlaceholder ? .textMuted : .textPrimary)
        check.isHidden = !row.isCurrent
        configureFavoriteButton()
        favoriteButton.isHidden = !isHovered || row.isPlaceholder
        alphaValue = enabled ? 1 : 0.45
        toolTip = enabled ? row.detail : row.disabledReason ?? row.detail
        setAccessibilityLabel(row.isCurrent ? "\(row.name), current" : row.name)
        setAccessibilityHelp(enabled ? row.detail : row.disabledReason ?? row.detail)
        setAccessibilityEnabled(enabled)
        var actions = row.isPlaceholder ? [] : [NSAccessibilityCustomAction(name: favoriteTitle) { [weak self] in
            self?.callbacks.toggleFavorite()
            return true
        }]
        if reorderable {
            actions += [("Move Up", -1), ("Move Down", 1)].map { name, step in
                NSAccessibilityCustomAction(name: name) { [weak self] in self?.callbacks.move(step) ?? false }
            }
        }
        setAccessibilityCustomActions(actions)
        needsLayout = true
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    var favoriteTitle: String { row.isFavorite ? "Remove from Favorites" : "Add to Favorites" }

    private func configureFavoriteButton() {
        favoriteButton.image = NSImage(systemSymbolName: row.isFavorite ? "star.fill" : "star", accessibilityDescription: nil)
        favoriteButton.symbolConfiguration = .init(pointSize: 13 * scale, weight: .medium)
        favoriteButton.contentTintColor = AgentChatPalette.color(row.isFavorite ? .textPrimary : .textMuted)
        favoriteButton.setAccessibilityLabel(favoriteTitle)
        favoriteButton.toolTip = favoriteTitle
    }

    func setHighlighted(_ highlighted: Bool) {
        guard isHighlighted != highlighted else { return }
        isHighlighted = highlighted
        setAccessibilitySelected(highlighted)
        needsDisplay = true
    }

    func setHovering(_ hovering: Bool) {
        isHovered = hovering
        favoriteButton.isHidden = !hovering || row.isPlaceholder
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let height = bounds.height
        let glyphSize = 24 * scale
        glyph.frame = NSRect(x: 5 * scale, y: (height - glyphSize) / 2, width: glyphSize, height: glyphSize)
        var trailing = bounds.width - 8 * scale
        if !favoriteButton.isHidden {
            let size = 20 * scale
            favoriteButton.frame = NSRect(x: trailing - size, y: (height - size) / 2, width: size, height: size)
            trailing = favoriteButton.frame.minX - 6 * scale
        }
        let nameX = 33 * scale
        let checkWidth = check.isHidden ? 0 : 22 * scale
        let nameFit = AgentModelPickerDrawing.fit(nameLabel)
        let nameWidth = max(0, min(nameFit.width, trailing - nameX - checkWidth))
        let lineHeight = nameFit.height
        nameLabel.frame = NSRect(x: nameX, y: (height - lineHeight) / 2, width: nameWidth, height: lineHeight)
        let checkSize = 14 * scale
        check.frame = NSRect(x: nameLabel.frame.maxX + 8 * scale, y: (height - checkSize) / 2, width: checkSize, height: checkSize)
    }

    override func draw(_ dirtyRect: NSRect) {
        // A dragged row sits on the picker's raised drag surface instead.
        guard (isHighlighted || isHovered) && enabled && !isDragging else { return }
        AgentModelPickerDrawing.highlight.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        if !favoriteButton.isHidden, favoriteButton.frame.contains(local) { return favoriteButton }
        return self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        setHovering(true)
        callbacks.hover(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovering(false)
        callbacks.hover(false)
    }

    override func mouseDown(with event: NSEvent) { pressPoint = convert(event.locationInWindow, from: nil) }

    override func mouseDragged(with event: NSEvent) {
        guard isReorderable || isDragging, let pressPoint else { return }
        if !isDragging {
            let point = convert(event.locationInWindow, from: nil)
            guard hypot(point.x - pressPoint.x, point.y - pressPoint.y) >= 4, callbacks.beginDrag(pressPoint.y) else { return }
            isDragging = true
        }
        callbacks.drag(event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
        pressPoint = nil
        if isDragging {
            isDragging = false
            callbacks.drop()
            return
        }
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        press()
    }

    override func accessibilityPerformPress() -> Bool {
        press()
        return enabled
    }

    func press() {
        guard enabled else { return }
        callbacks.select()
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    func contextMenu() -> NSMenu? {
        guard !row.isPlaceholder else { return nil }
        let menu = NSMenu()
        let item = NSMenuItem(title: favoriteTitle, action: #selector(toggleFavorite), keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: row.isFavorite ? "star.slash" : "star", accessibilityDescription: nil)
        menu.addItem(item)
        return menu
    }

    @objc func toggleFavorite() { callbacks.toggleFavorite() }
}

// MARK: - Reasoning choices

/// A reasoning column heading. Tab reaches the grid and ↑/↓ move between levels.
@MainActor
final class AgentModelPickerChoiceButton: NSButton {
    private(set) var choice: AgentModelPickerState.Choice
    var onPress: () -> Void = {}
    var onArrow: (Int) -> Void = { _ in }
    private var hovering = false
    private var scale: CGFloat
    private(set) var preferredWidth: CGFloat = 0

    init(choice: AgentModelPickerState.Choice, enabled: Bool, scale: CGFloat) {
        self.choice = choice
        self.scale = scale
        super.init(frame: .zero)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .exterior
        target = self
        action = #selector(press)
        setAccessibilityRole(.radioButton)
        setAccessibilityIdentifier("agent-model-picker.reasoning")
        configure(choice: choice, enabled: enabled, scale: scale)
    }

    func configure(choice: AgentModelPickerState.Choice, enabled: Bool, scale: CGFloat) {
        let changed = self.choice != choice || isEnabled != enabled || self.scale != scale
        self.choice = choice
        self.scale = scale
        isEnabled = enabled
        // Measure the selected weight so switching effort never moves the columns.
        let font = AgentChatText.font(11, .semibold)
        let width = (choice.name as NSString).size(withAttributes: [.font: font]).width + 8 * scale
        preferredWidth = min(96 * scale, max(32 * scale, width))
        toolTip = width > preferredWidth ? [choice.name, choice.detail].compactMap { $0 }.joined(separator: "\n") : choice.detail
        setAccessibilityLabel(choice.name)
        setAccessibilityValue(choice.isCurrent ? 1 : 0)
        setAccessibilityHelp(choice.detail)
        if changed { needsDisplay = true }
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHidden }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill() }

    override func draw(_ dirtyRect: NSRect) {
        if (hovering || isHighlighted) && isEnabled {
            AgentModelPickerDrawing.highlight.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        let font = AgentChatText.font(11, choice.isCurrent ? .semibold : .regular)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .paragraphStyle: paragraph,
            .foregroundColor: NSColor.labelColor.withAlphaComponent(isEnabled ? 1 : 0.45),
        ]
        let text = choice.name as NSString
        let width = max(1, bounds.width - 2)
        let height = ceil(text.size(withAttributes: attributes).height)
        text.draw(in: NSRect(x: 1, y: (bounds.height - height) / 2, width: width, height: height), withAttributes: attributes)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: onArrow(1)
        case 126: onArrow(-1)
        case 36, 76: performClick(nil)
        default: super.keyDown(with: event)
        }
    }

    @objc private func press() { onPress() }
}

@MainActor
enum AgentModelPickerDrawing {
    /// Hover and press fill. Translucent, so it reads as a wash on the glass
    /// surface instead of an opaque box.
    static var highlight: NSColor { NSColor.labelColor.withAlphaComponent(0.10) }

    /// The untruncated single-line size of a label's current text and font.
    static func fit(_ field: NSTextField) -> NSSize {
        let unbounded = NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        let size = field.cell?.cellSize(forBounds: unbounded) ?? .zero
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    /// Draws a template symbol filled with `color` (snapshot-safe tinting).
    static func draw(_ image: NSImage, in rect: NSRect, color: NSColor) {
        let tinted = NSImage(size: rect.size, flipped: false) { bounds in
            image.draw(in: bounds)
            color.set()
            bounds.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

// MARK: - Footer

/// Uses the provider's exact speed IDs for selection and its descriptions for tooltips.
@MainActor
final class AgentModelPickerFastToggle: NSSegmentedControl {
    private var choices: [ACPConfigOption.Choice] = []
    var onChange: (String) -> Void = { _ in }

    override init(frame: NSRect) {
        super.init(frame: frame)
        trackingMode = .selectOne
        applyPilotGlassStyle()
        controlSize = .large
        target = self
        action = #selector(changed)
        setAccessibilityLabel("Speed")
        setAccessibilityIdentifier("agent-model-picker.speed")
    }

    required init?(coder: NSCoder) { nil }
    @objc private func changed() {
        guard isEnabled, choices.indices.contains(selectedSegment) else { return }
        onChange(choices[selectedSegment].id)
    }

    func configure(option: ACPConfigOption?, enabled: Bool) {
        let next = option?.choices ?? []
        if choices != next {
            choices = next
            segmentCount = choices.count
            for (index, choice) in choices.enumerated() {
                let label: String = switch choice.id.lowercased() {
                case "off", "default", "standard": "Standard"
                case "on", "fast", "priority": "Fast"
                case "ultrafast", "ultra-fast": "Ultrafast"
                default: choice.name
                }
                setLabel(label, forSegment: index)
                setImage(label == "Fast" ? NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil) : nil,
                         forSegment: index)
                setToolTip(choice.detail, forSegment: index)
            }
        }
        selectedSegment = choices.firstIndex { $0.id == option?.currentID } ?? -1
        isEnabled = enabled
    }

    var preferredSize: NSSize { intrinsicContentSize }

    override func keyDown(with event: NSEvent) {
        guard isEnabled, event.keyCode == 123 || event.keyCode == 124 else { super.keyDown(with: event); return }
        selectedSegment = min(segmentCount - 1, max(0, selectedSegment + (event.keyCode == 124 ? 1 : -1)))
        changed()
    }
}

/// `{shield} {mode} ⌃`: opens the permission-mode menu above itself.
@MainActor
final class AgentModelPickerModeButton: NSButton {
    var modeName = "" { didSet { setAccessibilityValue(modeName); needsDisplay = true } }
    var isUnrestricted = false { didSet { needsDisplay = true } }
    var scale: CGFloat = 1
    var onPress: () -> Void = {}

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .exterior
        target = self
        action = #selector(press)
        setAccessibilityLabel("Permission mode")
        setAccessibilityIdentifier("agent-model-picker.mode")
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHidden }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill() }

    var shieldSymbol: String { isUnrestricted ? "shield.slash" : "checkmark.shield" }

    private var labelFont: NSFont { AgentChatText.font(13, .medium) }

    var preferredSize: NSSize {
        let text = ceil((modeName as NSString).size(withAttributes: [.font: labelFont]).width)
        return NSSize(width: text + 48 * scale, height: 28 * scale)
    }

    private struct SymbolTintKey: Hashable {
        let name: String
        let pointSize: CGFloat
        let bold: Bool
        let warning: Bool
        let enabled: Bool
        let dark: Bool
    }
    private static var tintedSymbolCache: [SymbolTintKey: NSImage] = [:]

    private func cachedTintedSymbol(
        name: String, pointSize: CGFloat, weight: NSFont.Weight, warning: Bool, color: NSColor
    ) -> NSImage? {
        let dark = AgentChatPalette.isDark(effectiveAppearance)
        let key = SymbolTintKey(
            name: name, pointSize: pointSize, bold: weight == .semibold,
            warning: warning, enabled: isEnabled, dark: dark
        )
        if let cached = Self.tintedSymbolCache[key] { return cached }
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight)) else { return nil }
        let tinted = NSImage(size: base.size, flipped: false) { bounds in
            base.draw(in: bounds)
            color.set()
            bounds.fill(using: .sourceAtop)
            return true
        }
        if Self.tintedSymbolCache.count >= 64 { Self.tintedSymbolCache.removeAll(keepingCapacity: true) }
        Self.tintedSymbolCache[key] = tinted
        return tinted
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            AgentModelPickerDrawing.highlight.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        let alpha: CGFloat = isEnabled ? 1 : 0.45
        let muted = AgentChatPalette.color(.textMuted).withAlphaComponent(alpha)
        var x = 4 * scale
        let shieldColor = isUnrestricted ? AgentChatPalette.color(.pickerWarning).withAlphaComponent(alpha) : muted
        if let shield = cachedTintedSymbol(
            name: shieldSymbol, pointSize: 13 * scale, weight: .regular, warning: isUnrestricted, color: shieldColor
        ) {
            shield.draw(in: NSRect(x: x, y: (bounds.height - shield.size.height) / 2,
                                   width: shield.size.width, height: shield.size.height),
                        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += shield.size.width + 7 * scale
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: labelFont, .foregroundColor: muted]
        let size = (modeName as NSString).size(withAttributes: attributes)
        (modeName as NSString).draw(at: NSPoint(x: x, y: (bounds.height - size.height) / 2), withAttributes: attributes)
        if let chevron = cachedTintedSymbol(
            name: "chevron.up", pointSize: 9 * scale, weight: .semibold, warning: false, color: muted
        ) {
            chevron.draw(in: NSRect(x: bounds.maxX - 4 * scale - chevron.size.width,
                                    y: (bounds.height - chevron.size.height) / 2,
                                    width: chevron.size.width, height: chevron.size.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    @objc private func press() { onPress() }
}
