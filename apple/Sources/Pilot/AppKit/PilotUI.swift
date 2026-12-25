import AppKit
import QuartzCore

@MainActor
enum PilotChooserLayout {
    static let sideInset: CGFloat = 16
    static var preferredWidth: CGFloat { 440 * CGFloat(PilotUIZoomController.shared.factor) }

    static func width(in availableWidth: CGFloat) -> CGFloat {
        min(preferredWidth, max(0, availableWidth - 2 * sideInset))
    }
}

enum PilotPageLayout {
    static let margin = LiquidGlassMetrics.Spacing.medium
    static let listInsets = uniformInsets(LiquidGlassMetrics.Spacing.large / 2)
    static let pageInsets = uniformInsets(margin / 2)

    private static func uniformInsets(_ inset: CGFloat) -> NSEdgeInsets {
        NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
    }
    static let sectionGap = LiquidGlassMetrics.Spacing.small
    static let controlGap = LiquidGlassMetrics.Spacing.xSmall

    static let backgroundColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua { return .windowBackgroundColor }
        return NSColor.windowBackgroundColor.blended(withFraction: 0.5, of: .white)
            ?? .windowBackgroundColor
    }

    static var panelInsets: NSEdgeInsets {
        NSEdgeInsets(top: margin, left: margin, bottom: margin, right: margin)
    }
}

/// Opaque pane surfaces and inset controls share the Projects corner geometry.
@MainActor
enum PilotPageCard {
    static let cornerRadius = LiquidGlassMetrics.Radius.card
    static let insetRadius = LiquidGlassMetrics.Radius.inner(outer: LiquidGlassMetrics.Radius.panel, padding: PilotPageLayout.margin)
    nonisolated static let darkFillChannel: UInt8 = 14
    nonisolated static let darkFillColor: NSColor = {
        let channel = CGFloat(darkFillChannel) / 255
        return NSColor(srgbRed: channel, green: channel, blue: channel, alpha: 1)
    }()
    static let fillColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return darkFillColor
        }
        return NSColor.windowBackgroundColor.blended(withFraction: 0.06, of: .black) ?? .controlBackgroundColor
    }

    static func round(_ view: NSView, radius: CGFloat = LiquidGlassMetrics.Radius.card) {
        view.wantsLayer = true
        view.layer?.cornerRadius = radius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
    }
}

@MainActor
enum PilotCardStyle {
    static let cornerRadius: CGFloat = 12
    static var fillColor: NSColor { PilotPageCard.fillColor }
}

/// The split view already provides the inspector material. A light wash of
/// the primary color separates its cards while leaving glass for controls.
@MainActor
final class InspectorCardBackground: NSView, PilotAccessibilityRefreshable {
    var selectionTint: NSColor? { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        PilotSharedDisplayObservers.registerAccessibility(self)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func applyAccessibilityDisplayOptions() { needsDisplay = true }

    override func updateLayer() {
        let primary = NSColor.labelColor
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let base = NSColor.windowBackgroundColor
        let fill: NSColor
        if opaque {
            fill = selectionTint.flatMap { base.blended(withFraction: $0.alphaComponent, of: $0.withAlphaComponent(1)) } ?? base
        } else {
            fill = selectionTint ?? primary.withAlphaComponent(primary.alphaComponent * 0.045)
        }
        layer?.backgroundColor = fill.cgColor
        PilotSurfaceStroke.apply(
            to: layer, cornerRadius: PilotCardStyle.cornerRadius,
            borderColor: primary.withAlphaComponent(primary.alphaComponent * 0.08),
            appearance: effectiveAppearance
        )
    }
}

/// A lightweight card surface for native lists. AppKit still owns selection,
/// keyboard navigation, row reuse and accessibility.
@MainActor
final class PilotCardRowView: NSTableRowView {
    /// `.card` is the standard rounded card. `.well` draws nothing at rest and
    /// tints a capsule when selected, for flat lists of launch targets.
    enum Shape { case card, pageCard, inspector, well }

    let shape: Shape

    private let horizontalInset: CGFloat
    private let maximumWidth: CGFloat?
    private var material: PilotMaterialView?
    private var inspectorCard: InspectorCardBackground?

    init(shape: Shape = .card, horizontalInset: CGFloat? = nil, maximumWidth: CGFloat? = nil) {
        self.maximumWidth = maximumWidth
        self.shape = shape
        self.horizontalInset = horizontalInset ?? (shape == .pageCard ? PilotPageLayout.listInsets.left : 4)
        super.init(frame: .zero)
        if shape == .inspector {
            let background = InspectorCardBackground()
            inspectorCard = background
            addSubview(background)
        } else if shape != .well {
            let material = PilotMaterialView(content: NSView(), cornerRadius: shape == .pageCard ? PilotPageCard.cornerRadius : PilotCardStyle.cornerRadius)
            self.material = material
            addSubview(material)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let card = cardGeometry
        inspectorCard?.frame = card.rect
        material?.frame = card.rect
        material?.cornerRadius = card.radius
    }

    override func drawBackground(in dirtyRect: NSRect) {
        inspectorCard?.selectionTint = nil
        material?.tintColor = nil
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let tint = NSColor.controlAccentColor.withAlphaComponent(isEmphasized ? 0.22 : 0.12)
        if let inspectorCard {
            inspectorCard.selectionTint = tint
            return
        }
        if let material {
            material.tintColor = tint
            return
        }
        let card = cardGeometry
        tint.setFill()
        NSBezierPath(roundedRect: card.rect, xRadius: card.radius, yRadius: card.radius).fill()
    }

    private var cardGeometry: (rect: NSRect, radius: CGFloat) {
        let inset = max(horizontalInset, (bounds.width - (maximumWidth ?? bounds.width)) / 2)
        let rect = bounds.insetBy(dx: inset, dy: 3)
        let radius: CGFloat = switch shape {
        case .well: rect.height / 2
        case .card, .inspector: PilotCardStyle.cornerRadius
        case .pageCard: PilotPageCard.cornerRadius
        }
        return (rect, radius)
    }
}

/// Brief content transitions with immediate model, focus and hit-test updates.
/// Only the incoming native surface is composited; no snapshots or timers are
/// retained, and repeated selection replaces the same animation.
@MainActor
enum PilotMotion {
    static let contentAnimationKey = "cockpit.content-reveal"

    static func reveal(_ view: NSView, animated: Bool = true) {
        view.layer?.removeAnimation(forKey: contentAnimationKey)
        guard animated, view.window?.isVisible == true,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        view.wantsLayer = true
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 0
        animation.toValue = 1
        animation.duration = 0.16
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        view.layer?.add(animation, forKey: contentAnimationKey)
    }

    // MARK: Transient surfaces (toasts, pills)

    static let presenceAnimationKey = "cockpit.presence"
    static let presenceDuration: TimeInterval = 0.16
    /// Transient surfaces settle from (and leave to) this scale about their centre.
    static let presenceScale: CGFloat = 0.97

    /// Shows a transient surface: it fades in and settles from 97 % about its
    /// centre. Under Reduce Motion it only fades. Interrupting a `dismiss`
    /// cancels it, so a repeat trigger never ends hidden.
    static func present(_ view: NSView, animated: Bool = true) {
        view.layer?.removeAnimation(forKey: presenceAnimationKey)
        presenceGeneration &+= 1
        view.layer?.setValue(presenceGeneration, forKey: presenceGenerationKey)
        view.alphaValue = 1
        view.isHidden = false
        guard animated, view.window?.isVisible == true else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        layer.add(presenceAnimation(appearing: true, bounds: view.bounds), forKey: presenceAnimationKey)
    }

    /// Hides a transient surface along the path `present` brought it in, then
    /// sets `isHidden`. A `present` before the fade ends wins.
    static func dismiss(_ view: NSView, animated: Bool = true) {
        view.layer?.removeAnimation(forKey: presenceAnimationKey)
        guard animated, !view.isHidden, view.window?.isVisible == true, let layer = view.layer else {
            view.isHidden = true
            view.alphaValue = 1
            return
        }
        presenceGeneration &+= 1
        let generation = presenceGeneration
        layer.setValue(generation, forKey: presenceGenerationKey)
        view.alphaValue = 0
        layer.add(presenceAnimation(appearing: false, bounds: view.bounds), forKey: presenceAnimationKey)
        // A main-queue deadline, not a CATransaction completion: the hide must
        // not depend on the render server. Any later present/dismiss bumps the
        // generation, so only this uninterrupted fade hides the view.
        DispatchQueue.main.asyncAfter(deadline: .now() + presenceDuration) { [weak view] in
            MainActor.assumeIsolated {
                guard let view, view.layer?.value(forKey: presenceGenerationKey) as? Int == generation else { return }
                view.isHidden = true
                view.alphaValue = 1
            }
        }
    }

    private static let presenceGenerationKey = "cockpit.presence.generation"
    private static var presenceGeneration = 0

    private static func presenceAnimation(appearing: Bool, bounds: NSRect) -> CAAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = appearing ? 0 : 1
        fade.toValue = appearing ? 1 : 0
        var animations: [CAAnimation] = [fade]
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // AppKit backing layers anchor at their origin: scale about the centre.
            let centre = CATransform3DMakeTranslation(bounds.midX, bounds.midY, 0)
            let scaled = CATransform3DTranslate(
                CATransform3DScale(centre, presenceScale, presenceScale, 1), -bounds.midX, -bounds.midY, 0)
            let scale = CABasicAnimation(keyPath: "transform")
            scale.fromValue = NSValue(caTransform3D: appearing ? scaled : CATransform3DIdentity)
            scale.toValue = NSValue(caTransform3D: appearing ? CATransform3DIdentity : scaled)
            animations.append(scale)
        }
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = presenceDuration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        return group
    }

    // MARK: Drop targets

    static let dropHighlightName = "cockpit.drop-highlight"

    /// Drop-target feedback: the selection tint fades in over 0.12 s while a
    /// valid drag hovers, and clears instantly when it leaves or lands.
    static func setDropHighlight(_ active: Bool, on view: NSView, cornerRadius: CGFloat = 6) {
        view.wantsLayer = true
        guard let host = view.layer else { return }
        let existing = host.sublayers?.first { $0.name == dropHighlightName }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard active else { existing?.removeFromSuperlayer(); return }
        if let existing { existing.frame = host.bounds; return }
        let overlay = CALayer()
        overlay.name = dropHighlightName
        overlay.frame = host.bounds
        overlay.cornerRadius = max(cornerRadius, host.cornerRadius)
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            overlay.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.12).cgColor
        }
        host.addSublayer(overlay)
        guard view.window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.12
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        overlay.add(fade, forKey: "fade")
    }
}

@MainActor
protocol PilotZoomRefreshable: AnyObject {
    func applyUIZoom()
}

@MainActor
protocol PilotAccessibilityRefreshable: AnyObject {
    func applyAccessibilityDisplayOptions()
}

/// Process-wide single observers for rare zoom and accessibility display changes,
/// avoiding per-control NotificationCenter registrations during panel mounts.
@MainActor
enum PilotSharedDisplayObservers {
    private static let zoomTargets = NSHashTable<AnyObject>.weakObjects()
    private static let accessibilityTargets = NSHashTable<AnyObject>.weakObjects()
    private static var installedZoom = false
    private static var installedAccessibility = false

    static func registerZoom(_ target: any PilotZoomRefreshable) {
        if !installedZoom {
            installedZoom = true
            NotificationCenter.default.addObserver(
                forName: .cockpitUIZoomDidChange, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    for object in zoomTargets.allObjects {
                        (object as? any PilotZoomRefreshable)?.applyUIZoom()
                    }
                }
            }
        }
        zoomTargets.add(target)
    }

    static func registerAccessibility(_ target: any PilotAccessibilityRefreshable) {
        if !installedAccessibility {
            installedAccessibility = true
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    for object in accessibilityTargets.allObjects {
                        (object as? any PilotAccessibilityRefreshable)?.applyAccessibilityDisplayOptions()
                    }
                }
            }
        }
        accessibilityTargets.add(target)
    }
}

/// Bounded main-actor cache for SF Symbol lookups so list cells and panel mounts
/// avoid repeating CoreUI symbol catalog lookups.
@MainActor
enum PilotSymbolCache {
    private struct Key: Hashable {
        let name: String
        let description: String?
        let pointSize: Int // tenths of a point; 0 means unconfigured
        let weightRaw: CGFloat
    }

    private static var cache: [Key: NSImage] = [:]

    static func image(
        named name: String,
        accessibilityDescription: String? = nil,
        pointSize: CGFloat? = nil,
        weight: NSFont.Weight = .regular
    ) -> NSImage? {
        let sizeKey = pointSize.map { Int(($0 * 10).rounded()) } ?? 0
        let key = Key(
            name: name,
            description: accessibilityDescription,
            pointSize: sizeKey,
            weightRaw: pointSize == nil ? 0 : weight.rawValue
        )
        if let cached = cache[key] { return cached }
        guard var image = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription) else {
            return nil
        }
        if let pointSize {
            image = image.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)) ?? image
        }
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        cache[key] = image
        return image
    }
}

@MainActor
final class PilotActionButton: NSButton, PilotZoomRefreshable {
    var onAction: () -> Void
    var baseFontSize: CGFloat = NSFont.systemFontSize {
        didSet { if baseFontSize != oldValue { refreshFont() } }
    }

    init(title: String = "", systemImage: String? = nil, action: @escaping () -> Void) {
        onAction = action
        super.init(frame: .zero)
        self.title = title
        applyPilotGlassStyle()
        if let systemImage {
            image = PilotSymbolCache.image(named: systemImage, accessibilityDescription: title)
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        if !title.isEmpty { setAccessibilityLabel(title) }
        target = self
        self.action = #selector(performAction(_:))
        refreshFont()
        PilotSharedDisplayObservers.registerZoom(self)
    }

    required init?(coder: NSCoder) { nil }
    @objc private func performAction(_ sender: Any?) { onAction() }

    func applyUIZoom() { refreshFont() }

    private func refreshFont() {
        font = PilotTypography.font(size: baseFontSize)
        invalidateIntrinsicContentSize()
    }
}

@MainActor
final class PilotLabel: NSTextField, PilotZoomRefreshable {
    var baseFontSize: CGFloat = NSFont.systemFontSize {
        didSet { if baseFontSize != oldValue { refreshFont() } }
    }
    var fontWeight: NSFont.Weight = .regular {
        didSet { if fontWeight != oldValue { refreshFont() } }
    }
    var usesMonospacedFont = false {
        didSet { if usesMonospacedFont != oldValue { refreshFont() } }
    }

    init(_ text: String, size: CGFloat, weight: NSFont.Weight, monospaced: Bool = false, color: NSColor) {
        super.init(frame: .zero)
        baseFontSize = size
        fontWeight = weight
        usesMonospacedFont = monospaced
        stringValue = text
        textColor = color
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        lineBreakMode = .byWordWrapping
        maximumNumberOfLines = 0
        refreshFont()
        PilotSharedDisplayObservers.registerZoom(self)
    }

    required init?(coder: NSCoder) { nil }

    func configureFont(size: CGFloat, weight: NSFont.Weight, monospaced: Bool? = nil) {
        let nextMonospaced = monospaced ?? usesMonospacedFont
        guard baseFontSize != size || fontWeight != weight || usesMonospacedFont != nextMonospaced else { return }
        baseFontSize = size
        fontWeight = weight
        usesMonospacedFont = nextMonospaced
        refreshFont()
    }

    func applyUIZoom() { refreshFont() }

    private func refreshFont() {
        font = PilotTypography.font(size: baseFontSize, weight: fontWeight, monospaced: usesMonospacedFont)
        invalidateIntrinsicContentSize()
    }
}

@MainActor
enum PilotUI {
    static func label(_ text: String, role: PilotTypography.Role, color: NSColor = .labelColor) -> PilotLabel {
        PilotLabel(text, size: role.size, weight: role.weight, monospaced: role == .metric, color: color)
    }

    static func label(
        _ text: String,
        size: CGFloat = NSFont.systemFontSize,
        weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor
    ) -> PilotLabel {
        PilotLabel(text, size: size, weight: weight, color: color)
    }

    static func hStack(_ views: [NSView], spacing: CGFloat = LiquidGlassMetrics.Spacing.xSmall) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }

    static func vStack(_ views: [NSView], spacing: CGFloat = LiquidGlassMetrics.Spacing.xSmall) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        return stack
    }

    static func symbol(_ name: String, size: CGFloat = 16, color: NSColor = .secondaryLabelColor) -> NSImageView {
        let view = NSImageView()
        view.image = PilotSymbolCache.image(named: name, pointSize: size, weight: .regular)
        view.contentTintColor = color
        view.setAccessibilityElement(false)
        return view
    }

    static func scrollView(documentView: NSView, horizontal: Bool = false) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = horizontal
        scroll.autohidesScrollers = true
        scroll.documentView = documentView
        return scroll
    }

    static func divider() -> NSBox {
        let divider = NSBox()
        divider.boxType = .separator
        return divider
    }
}

extension NSView {
    /// Pins an already-added child, without retaining a controller or model.
    @MainActor
    func cockpitPinToEdges(of parent: NSView, insets: NSEdgeInsets = NSEdgeInsets()) {
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: insets.left),
            trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -insets.right),
            topAnchor.constraint(equalTo: parent.topAnchor, constant: insets.top),
            bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -insets.bottom)
        ])
    }
}

/// A compact native tab row. Legacy scrollbars get space only on overflow;
/// overlay scrollbars never take height away from the controls.
@MainActor
final class PilotTabStrip: NSView {
    let scrollView = NSScrollView()
    private let stack: NSStackView
    private let document = PilotTabDocument()
    private var stripHeight: NSLayoutConstraint!

    init(stack: NSStackView) {
        self.stack = stack
        super.init(frame: .zero)
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = document
        // The strip positions this stack manually. A zero-width autoresizing
        // constraint must not enter the stack's fitting-size calculation.
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        addSubview(scrollView)
        stripHeight = heightAnchor.constraint(equalToConstant: 40)
        stripHeight.isActive = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrollerStyleChanged),
            name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    @objc private func scrollerStyleChanged(_ notification: Notification) {
        // AppKit retile events also need to update the enclosing row's height.
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let zoom = CGFloat(PilotUIZoomController.shared.factor)
        let padding = LiquidGlassMetrics.Spacing.xxSmall * zoom
        let fitting = stack.fittingSize
        let rowHeight = max(28 * zoom, fitting.height)
        let width = max(bounds.width, ceil(fitting.width))
        let contentHeight = rowHeight + padding * 2
        let height = NSScrollView.frameSize(
            forContentSize: NSSize(width: bounds.width, height: contentHeight),
            horizontalScrollerClass: width > bounds.width + 0.5 ? NSScroller.self : nil,
            verticalScrollerClass: nil, borderType: .noBorder,
            controlSize: scrollView.horizontalScroller?.controlSize ?? .regular,
            scrollerStyle: scrollView.scrollerStyle).height
        if stripHeight.constant != height { stripHeight.constant = height }
        scrollView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
        document.frame = NSRect(x: 0, y: 0, width: width, height: contentHeight)
        stack.frame = NSRect(x: 0, y: padding, width: width, height: rowHeight)
        scrollView.tile()
    }
}

private final class PilotTabDocument: NSView {
    override var isFlipped: Bool { true }
}

/// A transparent container for native split columns and panes.
@MainActor
final class PilotPanelView: NSView {}

/// Shared surface stroke styling for grouped cards, panes, and floating panels.
@MainActor
enum PilotSurfaceStroke {
    static var width: CGFloat {
        NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            ? LiquidGlassMetrics.Stroke.increasedContrastWidth
            : LiquidGlassMetrics.Stroke.width
    }

    static func color(_ borderColor: NSColor = .separatorColor, appearance: NSAppearance) -> NSColor {
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            return NSColor.labelColor.withAlphaComponent(LiquidGlassMetrics.Stroke.increasedContrastOpacity)
        }
        guard borderColor == .separatorColor else { return borderColor }
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let opacity = isDark ? LiquidGlassMetrics.Stroke.darkOpacity : LiquidGlassMetrics.Stroke.lightOpacity
        return NSColor.labelColor.withAlphaComponent(opacity)
    }

    static func apply(
        to layer: CALayer?,
        cornerRadius: CGFloat,
        borderColor: NSColor = .separatorColor,
        lineWidth: CGFloat? = nil,
        appearance: NSAppearance
    ) {
        guard let layer else { return }
        layer.cornerCurve = .continuous
        layer.cornerRadius = cornerRadius
        layer.borderWidth = lineWidth ?? width
        appearance.performAsCurrentDrawingAppearance {
            layer.borderColor = color(borderColor, appearance: appearance).cgColor
        }
    }
}

/// Non-interactive border overlay that keeps a surface's stroke above opaque content.
@MainActor
final class PilotSurfaceBorderView: NSView, PilotAccessibilityRefreshable {
    var borderColor: NSColor = .separatorColor { didSet { refreshAppearance() } }
    var lineWidth: CGFloat? { didSet { refreshAppearance() } }
    var cornerRadius: CGFloat { didSet { refreshAppearance() } }

    init(
        cornerRadius: CGFloat = LiquidGlassMetrics.Radius.card,
        borderColor: NSColor = .separatorColor,
        lineWidth: CGFloat? = nil
    ) {
        self.cornerRadius = cornerRadius
        self.borderColor = borderColor
        self.lineWidth = lineWidth
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = nil
        layer?.zPosition = 1
        setAccessibilityElement(false)
        refreshAppearance()
        PilotSharedDisplayObservers.registerAccessibility(self)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func applyAccessibilityDisplayOptions() {
        refreshAppearance()
    }

    private func refreshAppearance() {
        PilotSurfaceStroke.apply(
            to: layer,
            cornerRadius: cornerRadius,
            borderColor: borderColor,
            lineWidth: lineWidth,
            appearance: effectiveAppearance
        )
    }
}

/// Translucent grouped-content material with opaque accessibility fallbacks.
@MainActor
final class PilotMaterialView: NSView, PilotAccessibilityRefreshable {
    let content: NSView
    var tintColor: NSColor? { didSet { configureSurface() } }
    var borderColor: NSColor = .separatorColor { didSet { configureSurface() } }
    var showsBorder = true { didSet { configureSurface() } }
    var cornerRadius: CGFloat { didSet { configureSurface() } }
    private let effect = NSVisualEffectView()
    private let borderOverlay: PilotSurfaceBorderView

    init(
        content: NSView,
        cornerRadius: CGFloat = LiquidGlassMetrics.Radius.panel,
        tintColor: NSColor? = nil
    ) {
        self.content = content
        self.cornerRadius = cornerRadius
        self.tintColor = tintColor
        borderOverlay = PilotSurfaceBorderView(cornerRadius: cornerRadius)
        super.init(frame: .zero)
        setAccessibilityElement(false)
        effect.setAccessibilityElement(false)
        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.wantsLayer = true
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        addSubview(effect)
        effect.cockpitPinToEdges(of: self)
        effect.addSubview(content)
        content.cockpitPinToEdges(of: effect)
        addSubview(borderOverlay)
        borderOverlay.cockpitPinToEdges(of: self)
        configureSurface()
        PilotSharedDisplayObservers.registerAccessibility(self)
    }

    required init?(coder: NSCoder) { nil }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        configureSurface()
    }

    func applyAccessibilityDisplayOptions() {
        configureSurface()
    }

    private func configureSurface() {
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let opaque = reduceTransparency || increaseContrast
        effect.state = opaque ? .inactive : .followsWindowActiveState
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.borderWidth = 0
        borderOverlay.isHidden = !showsBorder
        borderOverlay.cornerRadius = cornerRadius
        borderOverlay.borderColor = borderColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let base = NSColor.controlBackgroundColor
            let fill = tintColor.map { base.blended(withFraction: $0.alphaComponent, of: $0.withAlphaComponent(1)) ?? base }
            effect.layer?.backgroundColor = opaque ? (fill ?? base).cgColor : tintColor?.cgColor
        }
    }
}

/// Grouped content on the shared page material; floating controls use glass.
@MainActor
final class PilotCardView: NSView {
    let content: NSView
    var borderColor: NSColor = .separatorColor { didSet { refreshAppearance() } }
    var cornerRadius: CGFloat = LiquidGlassMetrics.Radius.card { didSet { refreshAppearance() } }
    private let material: PilotMaterialView
    private let borderOverlay: PilotSurfaceBorderView

    init(content: NSView, padding: CGFloat = LiquidGlassMetrics.Spacing.small) {
        self.content = content
        material = PilotMaterialView(content: NSView(), cornerRadius: LiquidGlassMetrics.Radius.card)
        material.showsBorder = false
        borderOverlay = PilotSurfaceBorderView(cornerRadius: LiquidGlassMetrics.Radius.card)
        super.init(frame: .zero)
        PilotPageCard.round(self, radius: cornerRadius)
        addSubview(material)
        material.cockpitPinToEdges(of: self)
        addSubview(content)
        content.cockpitPinToEdges(of: self, insets: NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding))
        addSubview(borderOverlay)
        borderOverlay.cockpitPinToEdges(of: self)
        refreshAppearance()
    }

    required init?(coder: NSCoder) { nil }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        PilotPageCard.round(self, radius: cornerRadius)
        material.cornerRadius = cornerRadius
        borderOverlay.borderColor = borderColor
        borderOverlay.cornerRadius = cornerRadius
    }
}

/// Native glass with a legible opaque fallback for Reduce Transparency.
@MainActor
final class PilotGlassView: NSView, PilotAccessibilityRefreshable {
    let content: NSView
    var tintColor: NSColor? { didSet { configureSurface() } }
    var cornerRadius: CGFloat { didSet { configureSurface() } }
    var isInteractive: Bool { didSet { configureSurface() } }
    private var surface: NSView?

    init(
        content: NSView,
        cornerRadius: CGFloat = LiquidGlassMetrics.Radius.panel,
        tintColor: NSColor? = nil,
        interactive: Bool = false
    ) {
        self.content = content
        self.cornerRadius = cornerRadius
        self.tintColor = tintColor
        isInteractive = interactive
        super.init(frame: .zero)
        configureSurface()
        PilotSharedDisplayObservers.registerAccessibility(self)
    }

    required init?(coder: NSCoder) { nil }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        configureSurface()
    }

    func applyAccessibilityDisplayOptions() {
        configureSurface()
    }

    private func configureSurface() {
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        if #available(macOS 26.0, *), !opaque {
            let glass: NSGlassEffectView
            if let current = surface as? NSGlassEffectView {
                glass = current
            } else {
                content.removeFromSuperview()
                surface?.removeFromSuperview()
                glass = NSGlassEffectView()
                glass.contentView = content
                surface = glass
                addSubview(glass)
                glass.cockpitPinToEdges(of: self)
                content.cockpitPinToEdges(of: glass)
            }
            glass.cornerRadius = cornerRadius
            glass.tintColor = tintColor
            if #available(macOS 27.0, *) { glass.effectIsInteractive = isInteractive }
        } else {
            let material: NSVisualEffectView
            if let current = surface as? NSVisualEffectView {
                material = current
            } else {
                content.removeFromSuperview()
                surface?.removeFromSuperview()
                material = NSVisualEffectView()
                surface = material
                addSubview(material)
                material.cockpitPinToEdges(of: self)
                material.addSubview(content)
                content.cockpitPinToEdges(of: material)
            }
            material.material = .popover
            material.blendingMode = .withinWindow
            material.state = opaque ? .inactive : .followsWindowActiveState
            material.wantsLayer = true
            material.layer?.cornerRadius = cornerRadius
            material.layer?.masksToBounds = true
            effectiveAppearance.performAsCurrentDrawingAppearance {
                material.layer?.cornerCurve = .continuous
                material.layer?.borderWidth = opaque ? PilotSurfaceStroke.width : 0
                material.layer?.borderColor = PilotSurfaceStroke.color(appearance: effectiveAppearance).cgColor
                material.layer?.backgroundColor = opaque
                    ? NSColor.windowBackgroundColor.cgColor
                    : tintColor?.cgColor
            }
        }
    }
}

/// Toolbar content that draws its own capsules, so the window's feature item
/// must not add a bezel around all of it.
@MainActor
protocol PilotSelfBezeledToolbar: NSView {}

/// Page toolbar content split into control groups. Segmented controls supply
/// their own capsule; other groups receive a glass surface. The window's
/// feature toolbar item drops its shared bezel when it hosts this view.
@MainActor
final class PilotToolbarGroups: NSStackView, PilotSelfBezeledToolbar {
    static let capsuleHeight: CGFloat = 32

    init(trailingActions: Bool = false) {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        if trailingActions { edgeInsets.right = PilotPageLayout.margin }
    }
    required init?(coder: NSCoder) { nil }

    func setGroups(_ groups: [[NSView]]) {
        for view in arrangedSubviews {
            removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for group in groups {
            // AppKit owns the segmented control's bezel, padding, and size.
            // Another glass capsule makes its selection pill look undersized.
            if #available(macOS 27.0, *), group.count == 1, let tabs = group.first as? NSSegmentedControl, tabs.role == .tabs {
                // In a toolbar AppKit draws a tab picker's pill but not its
                // track, so the track is a glass capsule here. The pill is
                // inset, so it does not look undersized the way a
                // full-height selection would.
                tabs.controlSize = .large
                tabs.borderShape = .capsule
                let row = NSStackView(views: [tabs])
                row.edgeInsets = NSEdgeInsets(top: 0, left: 3, bottom: 0, right: 3)
                let capsule = PilotGlassView(content: row, cornerRadius: Self.capsuleHeight / 2)
                capsule.translatesAutoresizingMaskIntoConstraints = false
                capsule.heightAnchor.constraint(equalToConstant: Self.capsuleHeight).isActive = true
                addArrangedSubview(capsule)
                continue
            }
            if group.count == 1, let segmented = group.first as? NSSegmentedControl {
                segmented.controlSize = .extraLarge
                segmented.heightAnchor.constraint(equalToConstant: Self.capsuleHeight).isActive = true
                if #available(macOS 26.0, *) { segmented.borderShape = .capsule }
                // A picker that asked to look like a tab view keeps that role.
                if #available(macOS 27.0, *), segmented.role == .automatic { segmented.role = .valueSelection }
                addArrangedSubview(segmented)
                continue
            }
            let row = NSStackView(views: group)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            // Room for focus rings and the capsule's rounded ends.
            row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
            let capsule = PilotGlassView(content: row, cornerRadius: Self.capsuleHeight / 2)
            capsule.translatesAutoresizingMaskIntoConstraints = false
            capsule.heightAnchor.constraint(equalToConstant: Self.capsuleHeight).isActive = true
            addArrangedSubview(capsule)
        }
    }
}
