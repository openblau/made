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
        let policyChanges = NotificationCenter.default.publisher(for: PilotDevicePolicySnapshot.changed)
            .map { _ in false }
        subscription = updater.publisher(for: \.canCheckForUpdates)
            .merge(with: policyChanges)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let enabled = self.canCheckForUpdates
                    for button in self.buttons { button.isEnabled = enabled }
                    for item in self.menuItems { item.isEnabled = enabled }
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

    private var canCheckForUpdates: Bool { updater.canCheckForUpdates && PilotDevicePolicySnapshot.shared.allows("allow_auto_update") }

    @objc private func checkForUpdates() {
        guard canCheckForUpdates else { return }
        Task { @MainActor [weak self] in
            guard let self, await PilotDevicePolicySnapshot.shared.current().allows("allow_auto_update"), updater.canCheckForUpdates else { return }
            updater.checkForUpdates()
        }
    }
}
