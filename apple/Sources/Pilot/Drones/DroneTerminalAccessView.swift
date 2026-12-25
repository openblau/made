import AppKit

/// Replaces a Drone terminal the Drone has not allowed. Only the Drone's own
/// Mac can allow it, so this offers the command to run there.
@MainActor
final class DroneTerminalAccessView: NSStackView {
    private let setupCommand: () throws -> String
    private let note = NSTextField(wrappingLabelWithString: "")

    init(droneName: String, setupCommand: @escaping () throws -> String) {
        self.setupCommand = setupCommand
        super.init(frame: .zero)
        let title = NSTextField(wrappingLabelWithString: "\(droneName) doesn’t allow terminals yet")
        title.font = PilotTypography.font(size: 15, weight: .semibold)
        let steps = NSTextField(wrappingLabelWithString: "Run this in Terminal on \(droneName). "
            + "It updates Drone, allows terminals for this Pilot, and restarts it, which interrupts any "
            + "running jobs. The terminal then opens here by itself.")
        // The token is a secret, so it is copied but never shown.
        let command = NSTextField(wrappingLabelWithString: DroneStore.autoPairCommand(token: "••••••"))
        command.font = PilotTypography.font(size: 12, monospaced: true)
        command.isSelectable = false
        command.setAccessibilityIdentifier("terminal.remote-access-command")
        let copy = NativeSettingsButton("Copy Command") { [weak self] in self?.copyCommand() }
        copy.setAccessibilityIdentifier("terminal.remote-access-copy")
        note.stringValue = "The copied command includes a secret pairing token. Use it only on a Mac you own."
        for label in [steps, note] {
            label.font = PilotTypography.font(size: 12)
            label.textColor = .secondaryLabelColor
        }
        orientation = .vertical
        alignment = .leading
        spacing = 12
        for child in [title, steps, command, copy, note] {
            addArrangedSubview(child)
            child.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
    }

    required init?(coder: NSCoder) { nil }

    func copyCommand(to pasteboard: NSPasteboard = .general) {
        do {
            let command = try setupCommand()
            pasteboard.clearContents()
            pasteboard.setString(command, forType: .string)
            note.stringValue = "Copied. It includes a secret pairing token, so use it only on a Mac you own."
        } catch {
            note.stringValue = "Pilot could not create a pairing token. Try again from Settings > Drones."
        }
    }
}
