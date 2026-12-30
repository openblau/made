import AppKit
import Observation

@MainActor
class RRBackgroundView: NSView {
    var fillColor: NSColor = PilotPageLayout.backgroundColor { didSet { needsDisplay = true } }
    var usesMaterial = false { didSet { updateMaterial() } }
    var borderColor: NSColor = .separatorColor { didSet { borderOverlay?.borderColor = borderColor } }
    var borderWidth: CGFloat? { didSet { borderOverlay?.lineWidth = borderWidth } }
    private var material: PilotMaterialView?
    private var borderOverlay: PilotSurfaceBorderView?
    override var isOpaque: Bool { !usesMaterial }
    override func draw(_ dirtyRect: NSRect) {
        guard !usesMaterial else { return }
        fillColor.setFill()
        bounds.intersection(dirtyRect).fill()
    }
    override func layout() {
        super.layout()
        let radius = layer?.cornerRadius ?? LiquidGlassMetrics.Radius.card
        material?.cornerRadius = radius
        borderOverlay?.cornerRadius = radius
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    private func updateMaterial() {
        if usesMaterial {
            let radius = layer?.cornerRadius ?? LiquidGlassMetrics.Radius.card
            let material = self.material ?? PilotMaterialView(content: NSView(), cornerRadius: radius)
            material.showsBorder = false
            self.material = material
            material.frame = bounds
            material.autoresizingMask = [.width, .height]
            if material.superview !== self { addSubview(material, positioned: .below, relativeTo: nil) }
            let border = self.borderOverlay ?? PilotSurfaceBorderView(
                cornerRadius: radius, borderColor: borderColor, lineWidth: borderWidth
            )
            self.borderOverlay = border
            border.cornerRadius = radius
            border.borderColor = borderColor
            border.lineWidth = borderWidth
            border.frame = bounds
            border.autoresizingMask = [.width, .height]
            if border.superview !== self { addSubview(border, positioned: .above, relativeTo: nil) }
        } else {
            material?.removeFromSuperview()
            borderOverlay?.removeFromSuperview()
        }
        needsDisplay = true
    }
}

@MainActor
final class RRDocumentView: NSView {
    override var isFlipped: Bool { true }
}

typealias RRButton = PilotActionButton

extension PilotActionButton {
    convenience init(_ title: String, symbol: String? = nil, action: @escaping () -> Void) {
        self.init(title: title, systemImage: symbol, action: action)
    }
    var perform: () -> Void {
        get { onAction }
        set { onAction = newValue }
    }
}

@MainActor
final class RRMenuItem: NSMenuItem {
    private var perform: () -> Void

    init(_ title: String, enabled: Bool = true, action: @escaping () -> Void) {
        perform = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    @objc private func invoke() { perform() }
}

/// One cancellable Observation registration per visible native controller.
/// Invalidations are delivered after the model mutation has completed.
@MainActor
final class RRObservation {
    private var generation = 0
    private var tracking: (() -> Void)?
    private var changed: (() -> Void)?

    func start(tracking: @escaping () -> Void, changed: @escaping () -> Void) {
        stop()
        self.tracking = tracking
        self.changed = changed
        arm(generation)
    }

    func stop() {
        generation += 1
        tracking = nil
        changed = nil
    }

    private func arm(_ token: Int) {
        guard token == generation, let tracking else { return }
        withObservationTracking(tracking) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, token == self.generation else { return }
                self.changed?()
                self.arm(token)
            }
        }
    }
}

@MainActor
final class RRZoomObservation {
    private var token: NSObjectProtocol?
    init(update: @escaping @MainActor () -> Void) {
        update()
        token = NotificationCenter.default.addObserver(forName: .cockpitUIZoomDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { update() }
        }
    }
    isolated deinit {
        if let token { NotificationCenter.default.removeObserver(token) }
    }
}

@MainActor
enum RRUI {
    static var zoom: CGFloat { CGFloat(PilotUIZoomController.shared.factor) }

    static func zoomControls(in view: NSView) {
        if let control = view as? NSControl, !(control is PilotLabel), !(control is PilotActionButton) {
            control.font = PilotTypography.font(size: 13)
        }
        for child in view.subviews { zoomControls(in: child) }
    }

    static func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular,
                      color: NSColor = .labelColor) -> NSTextField {
        let field = PilotUI.label(text, size: size, weight: weight, color: color)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    static func stack(_ views: [NSView] = [], axis: NSUserInterfaceLayoutOrientation = .vertical,
                      spacing: CGFloat = 8) -> NSStackView {
        let result = NSStackView(views: views)
        result.orientation = axis
        result.alignment = axis == .vertical ? .leading : .centerY
        result.spacing = spacing
        return result
    }

    static func pin(_ child: NSView, to parent: NSView, inset: CGFloat = 0) {
        pin(child, to: parent, insets: NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset))
    }

    static func pin(_ child: NSView, to parent: NSView, insets: NSEdgeInsets) {
        parent.addSubview(child)
        child.cockpitPinToEdges(of: parent, insets: insets)
    }

    static func clear(_ stack: NSStackView) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    static func fillWidth(_ stack: NSStackView) {
        stack.alignment = .leading
        for child in stack.arrangedSubviews {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor,
                                         constant: -stack.edgeInsets.left - stack.edgeInsets.right).isActive = true
        }
    }

    static func spacer() -> NSView {
        let view = NSView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }

    static func sheet(_ content: NSView, width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let container = NSView()
        window.contentView = container
        pin(content, to: container, inset: 20)
        return window
    }

    static func dismiss(_ window: NSWindow) {
        window.sheetParent?.endSheet(window)
    }
}

/// A trailing `NSSwitch` with a leading label, matching a SwiftUI
/// `Toggle(...).toggleStyle(.switch)` row. The label dims with the switch and
/// clicking it toggles the switch like a checkbox title would.
final class RRSwitch: NSSwitch {
    let label: NSTextField
    let row: NSStackView

    init(_ title: String, compact: Bool = false) {
        label = RRUI.label(title)
        row = RRUI.stack(axis: .horizontal, spacing: compact ? 6 : 8)
        super.init(frame: .zero)
        controlSize = .small
        setAccessibilityLabel(title)
        setContentHuggingPriority(.required, for: .horizontal)
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        if compact {
            for view in [label, self] as [NSView] { row.addArrangedSubview(view) }
        } else {
            let spacer = RRUI.spacer()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            for view in [label, spacer, self] as [NSView] { row.addArrangedSubview(view) }
        }
        label.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(labelClicked)))
    }

    @MainActor required init?(coder: NSCoder) { nil }

    var title: String { label.stringValue }

    /// Joins the Tab order even when Keyboard Navigation is off in System
    /// Settings, for forms where the switches follow text fields.
    var alwaysTabStop = false
    override var canBecomeKeyView: Bool { (alwaysTabStop && isEnabled && !isHiddenOrHasHiddenAncestor) || super.canBecomeKeyView }

    override var isEnabled: Bool {
        didSet { label.textColor = isEnabled ? .labelColor : .disabledControlTextColor }
    }

    override var toolTip: String? {
        didSet { label.toolTip = toolTip }
    }

    @objc private func labelClicked() {
        guard isEnabled else { return }
        state = state == .on ? .off : .on
        if let action { NSApp.sendAction(action, to: target, from: self) }
    }
}
