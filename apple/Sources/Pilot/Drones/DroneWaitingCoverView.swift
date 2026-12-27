import AppKit

/// The pill only receives events inside its own bounds. Scrollback stays interactive below it.
@MainActor
final class DroneWaitingCoverView: NSView {
    enum State: Equatable {
        case connecting, reconnecting(Int), paused, failed(String)
    }
    var retry: (() -> Void)?
    var resume: (() -> Void)?
    var diagnostics: (() -> Void)?
    private var current: State?
    private let label = shellLabel("")
    private let action = ShellActionButton("Retry") { }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let diagnostics = ShellActionButton("Diagnostics") { [weak self] in self?.diagnostics?() }
        action.perform = { [weak self] in
            guard let self else { return }
            if current == .paused { resume?() } else { retry?() }
        }
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let content = shellStack([label, action, diagnostics], orientation: .horizontal, spacing: 6)
        content.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        shellPin(PilotGlassView(content: content, cornerRadius: 16), to: self)
        setAccessibilityIdentifier("terminal.drone-waiting-cover")
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }

    func show(_ state: State?) {
        guard state != current else { return }
        current = state
        isHidden = state == nil
        guard let state else { return }
        let text: String = switch state {
        case .connecting: "Connecting…"
        case .reconnecting(let attempt): "Reconnecting · Attempt \(attempt)"
        case .paused: "Connection paused"
        case .failed(let reason): reason
        }
        label.stringValue = text
        label.toolTip = text
        action.title = state == .paused ? "Resume" : "Retry"
        action.setAccessibilityLabel(action.title)
        action.isHidden = state == .connecting
    }
}
