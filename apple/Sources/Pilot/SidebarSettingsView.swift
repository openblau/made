import AppKit
import UserNotifications

/// Settings > Sidebar: one switch per global mode. Hiding a mode removes its
/// sidebar row and View menu toggle and leaves it if it is showing.
@MainActor
final class SidebarSettingsViewController: NSViewController {
    let visibility: SidebarFeatureVisibility
    private let policy: PilotActivityAlertPolicy
    private var toggles: [SidebarFeature: NSSwitch] = [:]
    private let observation = NativeSettingsObservation()

    init(visibility: SidebarFeatureVisibility, defaults: UserDefaults = .standard) {
        policy = PilotActivityAlertPolicy(defaults: defaults)
        self.visibility = visibility
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let stack = NativeSettingsUI.column()
        let rows: [NSView] = SidebarFeature.allCases.map { feature in
            let toggle = NativeSettingsUI.toggle("Show \(feature.title) in Sidebar")
            toggle.identifier = .init("sidebar.visibility.\(feature.rawValue)")
            toggle.target = self
            toggle.action = #selector(visibilityChanged(_:))
            toggles[feature] = toggle
            return NativeSettingsUI.formRow(feature.title, icon: feature.symbolName, accessories: [toggle])
        }
        NativeSettingsUI.fillWidth(NativeSettingsUI.group("Show in Sidebar", rows), in: stack)
        let channels = PilotActivityAlertPolicy.Channel.allCases
        let titles = ["Tab", "Notification", "Dock", "Sound"]
        var matrix: [[NSView]] = [[NSTextField(labelWithString: "")] + titles.map { NSTextField(labelWithString: $0) }]
        for state in PilotActivityAlertPolicy.State.allCases {
            var row: [NSView] = [NSTextField(labelWithString: state.rawValue.capitalized)]
            for (index, channel) in channels.enumerated() {
                let button = NSButton(checkboxWithTitle: "", target: self, action: #selector(alertChanged(_:)))
                button.identifier = .init(state.rawValue + "." + channel.rawValue)
                button.setAccessibilityLabel(state.rawValue.capitalized + " " + titles[index])
                button.state = policy.allows(state, channel) ? .on : .off
                row.append(button)
            }
            matrix.append(row)
        }
        let grid = NSGridView(views: matrix)
        grid.columnSpacing = 16
        let gain = NSSlider(value: Double(policy.volume), minValue: 0, maxValue: 1, target: self, action: #selector(volumeChanged(_:)))
        gain.setAccessibilityLabel("Activity sound volume")
        NativeSettingsUI.fillWidth(NativeSettingsUI.group("Activity Alerts", [grid, NativeSettingsUI.formRow("Sound volume", accessories: [gain])]), in: stack)
        view = NativeSettingsUI.page(stack)
        render()
    }

    @objc private func alertChanged(_ sender: NSButton) {
        let values = sender.identifier?.rawValue.split(separator: ".") ?? []
        guard values.count == 2, let state = PilotActivityAlertPolicy.State(rawValue: String(values[0])),
              let channel = PilotActivityAlertPolicy.Channel(rawValue: String(values[1])) else { return }
        let enabled = sender.state == .on
        policy.set(enabled, state: state, channel: channel)
        if enabled, channel == .notification {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        }
    }

    @objc private func volumeChanged(_ sender: NSSlider) { policy.volume = sender.floatValue }

    override func viewWillAppear() {
        super.viewWillAppear()
        observation.start { [weak self] in self?.render() }
    }
    override func viewWillDisappear() {
        super.viewWillDisappear()
        observation.stop()
    }

    @objc private func visibilityChanged(_ sender: NSSwitch) {
        guard let feature = toggles.first(where: { $0.value === sender })?.key else { return }
        visibility.setVisible(sender.state == .on, for: feature)
    }

    private func render() {
        for (feature, toggle) in toggles { toggle.state = visibility.isVisible(feature) ? .on : .off }
    }
}
