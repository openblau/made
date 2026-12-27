import AppKit

/// Presentation ownership is separate from the pane's persistent terminal
/// session. Detaching this controller never closes tmux or a Drone session.
@MainActor
final class TerminalPaneViewController: NSViewController, PilotPanePresenting, PilotPaneClosing, PilotPaneInputFocusing {
    let pane: Pane
    var onSelect: (() -> Void)?
    private var terminalView: GhosttyMetalView?
    private var droneController: DroneTerminalViewController?
    private var active = false
    private var selected = false
    private var closed = false
    private let paneID: UUID
    private var installedOwnership: TerminalDestinationOwnership?
    private var destinationObserver: (any NSObjectProtocol)?

    init(pane: Pane) {
        self.pane = pane
        paneID = pane.id
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = NSView()
        installDestination()
        // The Run On menu moves a live pane between this Mac and Drones.
        destinationObserver = NotificationCenter.default.addObserver(
            forName: .terminalDestinationDidChange, object: nil, queue: .main
        ) { [weak self] note in
            let paneID = note.object as? UUID
            MainActor.assumeIsolated {
                guard let self, !self.closed, paneID == self.paneID else { return }
                self.destinationDidChange()
            }
        }
    }

    private func destinationDidChange() {
        let destination = pane.terminalDestination
        // A Drone with no session ID is starting a new shell on the same Drone.
        let restarts = destination.kind == .drone && destination.remoteSessionID == nil
        guard destination.ownership != installedOwnership || restarts else { return }
        let hadFocus = (view.window?.firstResponder as? NSView)?.isDescendant(of: view) == true
        removeContent()
        for child in children { child.removeFromParent() }
        for content in view.subviews { content.removeFromSuperview() }
        installDestination()
        if hadFocus { focusPaneInput() }
    }

    private func installDestination() {
        let destination = pane.terminalDestination
        installedOwnership = destination.ownership
        let runtime = GhosttyRuntime.shared
        runtime.userZoomFactor = PilotUIZoomController.shared.factor
        if destination.kind == .drone, destination.isValid {
            let pane = pane
            let controller = DroneTerminalViewController(pane: pane, makeSurface: { socket in
                guard let app = runtime.remoteApp else { return nil }
                let terminal = GhosttyMetalView(app: app, pane: pane, remoteSocket: socket)
                return terminal.surface == nil ? nil : terminal
            })
            controller.onSelect = { [weak self] in self?.onSelect?() }
            droneController = controller
            addChild(controller)
            install(controller.view)
        } else if case .local = pane.terminalSession.bootstrap(workingDirectory: pane.currentDirectory) {
            if let app = runtime.app {
                let terminal = GhosttyMetalView(app: app, pane: pane)
                terminal.linkState.openResolvedURLHandler = { [weak self] url, kind in
                    guard let self, DronePortForwards.loopbackPort(url) != nil else {
                        return GhosttyTerminalLinkOpener.openResolvedURL(url, kind: kind)
                    }
                    let routed = CommandRouter.shared.activeRoutedTargets(for: pane.id)
                    guard !routed.isEmpty else {
                        return GhosttyTerminalLinkOpener.openResolvedURL(url, kind: kind)
                    }
                    Task { [weak self] in
                        guard let self, !closed else { return }
                        for (host, session) in routed {
                            guard let client = DroneStore.shared.terminalClient(for: host) as? DroneRemoteTerminalClient,
                                  let listeners = try? await client.listeningPorts(session: session),
                                  let listener = DronePortForwards.matchingListener(for: url, in: listeners),
                                  let forwarded = try? await DroneStore.shared.portForwards.forwardedURL(url, host: host, target: listener),
                                  let workspace = pane.workspace, !closed else { continue }
                            let browser = workspace.addBrowserPane(side: .right)
                            let state = browser.browserState ?? BrowserState(engine: .webKit)
                            browser.browserState = state
                            state.urlText = forwarded.absoluteString
                            state.navigate()
                            workspace.focusPane(browser)
                            return
                        }
                        _ = GhosttyTerminalLinkOpener.openResolvedURL(url, kind: kind)
                    }
                    return true
                }
                terminalView = terminal
                install(terminal)
            } else {
                installError("The terminal renderer could not start. Close this pane and try again.")
            }
        } else {
            installError("The terminal destination is invalid. Close this pane and try again.")
        }
        applyPresentation()
    }

    private func removeContent() {
        terminalView?.dispose()
        terminalView = nil
        droneController?.closePane()
        droneController = nil
    }

    private func install(_ content: NSView) {
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: view.topAnchor),
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func installError(_ message: String) {
        let error = NSTextField(wrappingLabelWithString: message)
        error.textColor = .labelColor
        install(error)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        applyPresentation()
    }

    func updatePresentation(isActive: Bool, isSelected: Bool) {
        active = isActive
        selected = isSelected
        if isViewLoaded { applyPresentation() }
    }

    /// Explicit pane navigation focuses the destination's own input. A remote
    /// pane that is still connecting must relinquish the previous pane's input.
    func focusPaneInput() {
        guard active, selected, !closed, !pane.isCollapsed, isViewLoaded,
              let window = view.window else { return }
        if let droneController {
            droneController.focusPaneInput()
        } else {
            TerminalPaneInputFocus.move(to: terminalView, in: window)
        }
    }

    private func applyPresentation() {
        guard !closed else { return }
        let visible = active && !pane.isCollapsed
        terminalView?.setPresentationActive(visible)
        droneController?.updatePresentation(isActive: visible, isSelected: selected)
        if visible, selected, let terminalView, let window = view.window,
           window.firstResponder == nil || window.firstResponder === window.contentView {
            window.makeFirstResponder(terminalView)
        }
    }

    func closePane() {
        guard !closed else { return }
        closed = true
        destinationObserver.map(NotificationCenter.default.removeObserver)
        destinationObserver = nil
        removeContent()
    }

    isolated deinit { closePane() }
}

@MainActor
enum TerminalPaneInputFocus {
    static func move(to target: NSView?, in window: NSWindow) {
        if let target, target.window === window, !target.isHiddenOrHasHiddenAncestor,
           (target as? NSControl)?.isEnabled != false, window.makeFirstResponder(target) {
            return
        }
        window.makeFirstResponder(nil)
    }
}
