import AppKit
import Combine
import Sparkle

/// Own this action for as long as its native menu item or button is installed.
@MainActor
final class SoftwareUpdateAction: NSObject, NSMenuItemValidation {
    private let updater: SPUUpdater
    private var subscription: AnyCancellable?
    private var buttons: [NSButton] = []
    private var menuItems: [NSMenuItem] = []

    init(updater: SPUUpdater) {
        self.updater = updater
        super.init()
        subscription = updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                let enabled = enabled && DevicePolicy.load(.pilot).allows("allow_auto_update")
                MainActor.assumeIsolated {
                    self?.buttons.forEach { $0.isEnabled = enabled }
                    self?.menuItems.forEach { $0.isEnabled = enabled }
                }
            }
    }

    func makeMenuItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        item.target = self
        item.isEnabled = canCheckForUpdates
        menuItems.append(item)
        return item
    }

    func makeButton() -> NSButton {
        let button = NativeSettingsButton("Check for Updates…") { [weak self] in self?.checkForUpdates() }
        button.isEnabled = canCheckForUpdates
        buttons.append(button)
        return button
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { canCheckForUpdates }

    private var canCheckForUpdates: Bool { updater.canCheckForUpdates && DevicePolicy.load(.pilot).allows("allow_auto_update") }

    @objc private func checkForUpdates() {
        guard canCheckForUpdates else { return }
        updater.checkForUpdates()
    }
}
