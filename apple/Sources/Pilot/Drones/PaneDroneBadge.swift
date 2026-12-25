import AppKit

/// The name of the Drone a terminal runs on, beside its title.
@MainActor
final class PaneDroneBadge: NSView {
    private let label = NSTextField(labelWithString: "")
    var name: String? { didSet { if name != oldValue { update() } } }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        label.lineBreakMode = .byTruncatingTail
        label.textColor = .labelColor
        label.setAccessibilityIdentifier("pane.drone")
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        // A narrow header shortens this name before the title.
        label.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        update()
    }

    required init?(coder: NSCoder) { nil }

    /// Also picks up a changed zoom level.
    func update() {
        label.font = PilotTypography.font(size: 10, weight: .semibold)
        label.stringValue = name ?? ""
        toolTip = name.map { "Commands run on \($0)" }
        isHidden = name == nil
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.cornerRadius = bounds.height / 2
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
    }
    override func layout() { super.layout(); layer?.cornerRadius = bounds.height / 2 }
}
