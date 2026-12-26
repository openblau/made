import AppKit

/// The selected Drone and its current connection or transfer beside the pane title.
@MainActor
final class PaneDroneBadge: NSView {
    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let observation = NativeSettingsObservation()
    private var droneID: UUID?
    private var folder: String?
    private(set) var name: String?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        label.lineBreakMode = .byTruncatingTail
        label.textColor = .labelColor
        label.setAccessibilityIdentifier("pane.drone")
        let row = NSStackView(views: [icon, label])
        row.spacing = 3
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        label.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        update()
    }

    required init?(coder: NSCoder) { nil }

    func bind(id: UUID?, name: String?, folder: String?) {
        self.droneID = id
        self.folder = folder
        self.name = name
        observe()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observe()
    }

    private func observe() {
        observation.stop()
        guard window != nil, droneID != nil else { return update() }
        observation.start { [weak self] in self?.update() }
    }

    func update() {
        label.font = PilotTypography.font(size: 10, weight: .semibold)
        guard let id = droneID, let name else { isHidden = true; return }
        let store = DroneStore.shared
        let progress = DroneTransferCenter.shared.progress(droneID: id, folder: folder)
        let presentation: (String, String, NSColor)
        if let progress {
            presentation = ("arrow.up.arrow.down", "Copying " + String(progress.percent) + "%", .systemBlue)
        } else {
            switch store.states[id] {
            case .connected where store.machineStatuses[id] == .draining: presentation = ("pause.circle", "Draining", .systemOrange)
            case .connected where store.machineStatuses[id] == .syncing: presentation = ("arrow.triangle.2.circlepath", "Syncing", .systemBlue)
            case .connected: presentation = ("checkmark.circle.fill", "Connected", .systemGreen)
            case .paused: presentation = ("pause.fill", "Paused", .secondaryLabelColor)
            case .unauthorized, .pairing: presentation = ("lock.fill", "Needs approval", .systemOrange)
            case .connecting, .offline(_, .some): presentation = ("arrow.clockwise", "Reconnecting", .systemOrange)
            case .incompatible: presentation = ("exclamationmark.circle", "Incompatible", .systemRed)
            default: presentation = ("wifi.slash", "Offline", .secondaryLabelColor)
            }
        }
        isHidden = false
        label.stringValue = name
        let size = label.font?.pointSize ?? 10
        icon.symbolConfiguration = .init(pointSize: size, weight: .semibold)
        icon.image = NSImage(systemSymbolName: presentation.0, accessibilityDescription: presentation.1)
        icon.contentTintColor = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? .labelColor : presentation.2
        var details = [name, presentation.1]
        if let route = store.diagnostics[id]?.routeSnapshot {
            details.append(route.tailscalePathHint?.kind.rawValue ?? route.interfaceType.rawValue)
            if let rtt = route.lastRTTMilliseconds { details.append(String(format: "%.1f ms", rtt)) }
        }
        toolTip = details.joined(separator: " · ")
        label.setAccessibilityLabel(toolTip)
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.cornerRadius = bounds.height / 2
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.24 : 0.14).cgColor
    }
    override func layout() { super.layout(); layer?.cornerRadius = bounds.height / 2 }
}
