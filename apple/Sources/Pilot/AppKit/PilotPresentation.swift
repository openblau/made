import AppKit

/// Explicit keyboard navigation focuses the feature's editing surface rather
/// than an arbitrary scroll view or hidden control in its hierarchy.
@MainActor
protocol PilotPaneInputFocusing: AnyObject {
    func focusPaneInput()
}

/// Native presentation is independent of the lifetime of its session/model.
@MainActor
protocol PilotPanePresenting: AnyObject {
    func updatePresentation(isActive: Bool, isSelected: Bool)
}

/// Coordinates 3-tab sliding stream window transitions (`.active` / `.warm` / `.dormant`)
/// so neighbor Drone panes keep streams warm while distant panes detach cleanly.
@MainActor
protocol PilotPaneStreamWindowControlling: AnyObject {
    func setStreamWindowTier(_ tier: TerminalPresentationTier)
}

/// Global pages can supply retained controls for the window's centered toolbar.
@MainActor
protocol PilotPageToolbarProviding: AnyObject {
    var pageToolbarView: NSView { get }
    /// The page's finishing actions (Export, Copy), shown at the toolbar's
    /// trailing edge instead of beside the centered controls.
    var pageToolbarTrailingView: NSView? { get }
}

extension PilotPageToolbarProviding {
    var pageToolbarTrailingView: NSView? { nil }
}

/// A global page that names what it is showing (a date range, say). The
/// window title becomes "<page title> — Pilot".
@MainActor
protocol PilotPageTitleProviding: AnyObject {
    var pageTitle: String? { get }
    var pageSubtitle: String? { get }
    var onPageTitleChange: (() -> Void)? { get set }
}

extension PilotPageTitleProviding {
    var pageTitle: String? { nil }
    var pageSubtitle: String? { nil }
}

/// Called only when the user closes a pane, never when its view is detached.
@MainActor
protocol PilotPaneClosing: AnyObject {
    func closePane()
}

/// Save/conflict resolution must complete before the model or session is removed.
@MainActor
protocol PilotPaneCloseValidating: AnyObject {
    /// Recheck after other asynchronous saves or engine shutdown finishes.
    var isReadyToClose: Bool { get }
    func prepareToClose(_ completion: @escaping @MainActor (Bool) -> Void)
}

extension PilotPaneCloseValidating {
    var isReadyToClose: Bool { true }
}

/// A retained pane must follow workspace root changes without recreating its session.
@MainActor
protocol PilotPaneContextUpdating: AnyObject {
    func updateContext(rootPath: String?)
}
