import AppKit
import CoreTransferable
import Synchronization
import UniformTypeIdentifiers

extension UTType {
    static let pilotPane = UTType(exportedAs: "app.blau.pilot.pane")
}

enum WorkspacePaneSurface: String, Codable, Hashable {
    case main
    case `extension`
}

struct WorkspacePaneDragPayload: Codable, Hashable, Transferable {
    let paneID: UUID
    let sourceWorkspaceID: UUID
    let projectID: UUID
    let sourceSurface: WorkspacePaneSurface

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .pilotPane)
    }
}

/// A pane whose content can run under the pane header's Liquid Glass, so the
/// glass shows what scrolls beneath it. The slot gives the content the full
/// pane and reports how much of its top the header covers, padding included.
@MainActor
protocol PilotPaneHeaderUnderlaying: AnyObject {
    func setHeaderInset(_ inset: CGFloat)
}

private enum PaneLayoutMetrics {
    static let dividerHitThickness = LiquidGlassMetrics.Spacing.xSmall
    static let paneSpacing: CGFloat = 6
    @MainActor static var panelCornerRadius: CGFloat {
        PilotPaneTab.preferredHeight / 2 + LiquidGlassMetrics.Spacing.xSmall
    }
    @MainActor static var collapsedPaneThickness: CGFloat {
        PilotPaneTab.preferredHeight + 2 * LiquidGlassMetrics.Spacing.xSmall
    }
}

/// Pane size floors. The relative 0.1 floor alone let a divider drag (or a
/// narrower window) squeeze a pane to 37–65pt, where pane headers clip and
/// picker titles break a letter per line. An expanded pane therefore keeps
/// at least `minimumPaneLength` points whenever the stack fits every expanded
/// pane at that length; a stack too small for that keeps the relative floor.
enum PaneSizing {
    /// Enough for a pane header: glyph, a short title, and two small buttons.
    static let minimumPaneLength: Double = 160
    static let minimumRelativeFraction = 0.1

    /// The smallest fraction a divider drag may leave an expanded pane.
    static func minimumFraction(expandedSize: Double?, expandedCount: Int) -> Double {
        guard let expandedSize, expandedSize > 0, expandedCount > 0,
              minimumPaneLength * Double(expandedCount) <= expandedSize else {
            return minimumRelativeFraction
        }
        return max(minimumRelativeFraction, minimumPaneLength / expandedSize)
    }

    /// New fractions for the pair either side of a divider. The pair's total is
    /// preserved, and neither side is pushed below `minimumFraction`; a side
    /// already below it (a window that just got narrower) may grow but not
    /// shrink, so the result never jumps, goes negative, or overflows the pair.
    static func resizedPair(
        leading: Double,
        trailing: Double,
        delta: Double,
        minimumFraction: Double
    ) -> (leading: Double, trailing: Double) {
        let leading = max(0, leading)
        let trailing = max(0, trailing)
        let total = leading + trailing
        let lower = min(minimumFraction, leading)
        let upper = total - min(minimumFraction, trailing)
        let newLeading = min(max(leading + delta, lower), upper)
        return (newLeading, total - newLeading)
    }

    /// Lifts every expanded pane below `minimumPaneLength` up to it, taking the
    /// space proportionally from the larger panes. Input fractions sum to 1;
    /// so does the output. When the panes can't all fit at the floor, the
    /// fractions come back unchanged (the previous, purely relative layout).
    static func flooredFractions(_ fractions: [UUID: Double], expandedSize: Double) -> [UUID: Double] {
        guard !fractions.isEmpty, expandedSize > 0,
              minimumPaneLength * Double(fractions.count) <= expandedSize else { return fractions }
        let floor = minimumPaneLength / expandedSize
        var pinned = Set<UUID>()
        while true {
            let free = fractions.filter { !pinned.contains($0.key) }
            let remaining = max(0, 1 - Double(pinned.count) * floor)
            let freeTotal = free.values.reduce(0, +)
            let scaled = free.mapValues { value in
                freeTotal > 0 ? value / freeTotal * remaining : remaining / Double(free.count)
            }
            let undersized = scaled.filter { $0.value < floor }.map(\.key)
            // `count * floor <= 1` means at least one pane always stays free.
            guard !undersized.isEmpty, undersized.count < free.count else {
                return scaled.merging(pinned.map { ($0, floor) }) { scaledValue, _ in scaledValue }
            }
            pinned.formUnion(undersized)
        }
    }
}

/// Retains each visited mode of a pane, including its input and session state.
/// Transfers and mode changes detach views; deletion closes every retained mode.
@MainActor
final class PilotPaneControllerCache {
    static let shared = PilotPaneControllerCache()
    private struct Key: Hashable {
        let paneID: UUID
        let kind: PaneKind
    }
    private var controllers: [Key: NSViewController] = [:]
    private var currentKeys: [UUID: Key] = [:]
    private var activeStreamPaneIDs: Set<UUID> = []
    private var warmStreamPaneIDs: Set<UUID> = []
    var onCloseValidationFailure: ((UUID) -> Void)?
    var allControllers: [NSViewController] { Array(controllers.values) }

    /// Applies the 3-tab sliding stream window (`[active - 1, active, active + 1]`)
    /// across all retained pane controllers before workspace deactivation so
    /// neighbor Drone panes stay warm while distant panes cleanly detach.
    func applyStreamWindow(activePaneIDs: Set<UUID>, warmPaneIDs: Set<UUID>) {
        activeStreamPaneIDs = activePaneIDs
        warmStreamPaneIDs = warmPaneIDs.subtracting(activePaneIDs)
        for (key, controller) in controllers {
            guard let windowAware = controller as? PilotPaneStreamWindowControlling else { continue }
            let tier: TerminalPresentationTier
            if activeStreamPaneIDs.contains(key.paneID) {
                tier = .active
            } else if warmStreamPaneIDs.contains(key.paneID) {
                tier = .warm
            } else {
                tier = .dormant
            }
            windowAware.setStreamWindowTier(tier)
        }
    }

    func streamWindowTier(for paneID: UUID) -> TerminalPresentationTier {
        if activeStreamPaneIDs.contains(paneID) { return .active }
        if warmStreamPaneIDs.contains(paneID) { return .warm }
        return .dormant
    }

    func controller(for pane: Pane, rootPath: String?, factory: (Pane, String?) -> NSViewController) -> NSViewController {
        let key = Key(paneID: pane.id, kind: pane.kind)
        if let previous = currentKeys[pane.id], previous != key, let controller = controllers[previous] {
            (controller as? PilotPanePresenting)?.updatePresentation(isActive: false, isSelected: false)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        currentKeys[pane.id] = key
        if let controller = controllers[key] {
            (controller as? PilotPaneContextUpdating)?.updateContext(rootPath: rootPath)
            return controller
        }
        let controller = factory(pane, rootPath)
        controllers[key] = controller
        (controller as? PilotPaneStreamWindowControlling)?.setStreamWindowTier(streamWindowTier(for: pane.id))
        (controller as? PilotPaneContextUpdating)?.updateContext(rootPath: rootPath)
        return controller
    }

    func existingController(for id: UUID) -> NSViewController? { currentKeys[id].flatMap { controllers[$0] } }

    func retainOnly(_ ids: Set<UUID>) {
        PaneOpeningChoices.retainOnly(ids)
        for key in controllers.keys.filter({ !ids.contains($0.paneID) }) {
            guard let controller = controllers.removeValue(forKey: key) else { continue }
            (controller as? PilotPanePresenting)?.updatePresentation(isActive: false, isSelected: false)
            (controller as? PilotPaneClosing)?.closePane()
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        currentKeys = currentKeys.filter { ids.contains($0.key) }
    }

    func prepareToClose(ids: Set<UUID>? = nil, completion: @escaping @MainActor (Bool) -> Void) {
        let values = controllers.filter { ids == nil || ids!.contains($0.key.paneID) }.map(\.value)
        Self.validate(values, onFailure: { [weak self] controller in
            self?.revealCloseFailure(controller)
        }, completion: completion)
    }

    /// A user can edit an already-saved pane while another pane or Chromium
    /// shutdown is still awaiting completion. Approval must not outlive edits.
    func validateCloseReadiness(ids: Set<UUID>? = nil) -> Bool {
        let values = controllers.filter { ids == nil || ids!.contains($0.key.paneID) }.map(\.value)
        guard let changed = Self.closeReadinessFailure(in: values) else { return true }
        revealCloseFailure(changed)
        return false
    }

    private func revealCloseFailure(_ controller: NSViewController) {
        guard let id = controllers.first(where: { $0.value === controller })?.key.paneID else { return }
        onCloseValidationFailure?(id)
    }

    private static func closeReadinessFailure(in controllers: [NSViewController]) -> NSViewController? {
        controllers.first { ($0 as? PilotPaneCloseValidating)?.isReadyToClose == false }
    }

    static func validate(_ controllers: [NSViewController], onFailure: ((NSViewController) -> Void)? = nil,
                         completion: @escaping @MainActor (Bool) -> Void) {
        validateNext(controllers, onFailure: onFailure) { allowed in
            guard allowed else { completion(false); return }
            if let changed = closeReadinessFailure(in: controllers) {
                onFailure?(changed)
                completion(false)
            } else { completion(true) }
        }
    }

    private static func validateNext(_ controllers: [NSViewController], onFailure: ((NSViewController) -> Void)?,
                                     completion: @escaping @MainActor (Bool) -> Void) {
        guard let controller = controllers.first else { completion(true); return }
        let remaining = Array(controllers.dropFirst())
        guard let validating = controller as? PilotPaneCloseValidating else {
            validateNext(remaining, onFailure: onFailure, completion: completion); return
        }
        validating.prepareToClose { allowed in
            if allowed { validateNext(remaining, onFailure: onFailure, completion: completion) } else {
                onFailure?(controller)
                completion(false)
            }
        }
    }

    func closeAll() { retainOnly([]) }
}

@MainActor
final class PilotWorkspaceViewController: NSViewController {
    let workspace: Workspace
    let projectID: UUID
    let surface: WorkspacePaneSurface
    private let cache: PilotPaneControllerCache
    private let factory: (Pane, String?) -> NSViewController
    private let onDrop: (WorkspacePaneDragPayload, Pane) -> Bool
    var onSelectionChange: (() -> Void)?
    var onClosePane: ((Pane) -> Void)?
    private var panes: [UUID: PilotPaneSlot] = [:]
    private var active = false
    private let layoutView = PilotPaneLayoutView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))

    init(workspace: Workspace, projectID: UUID, surface: WorkspacePaneSurface,
         cache: PilotPaneControllerCache, factory: @escaping (Pane, String?) -> NSViewController,
         onDrop: @escaping (WorkspacePaneDragPayload, Pane) -> Bool) {
        self.workspace = workspace
        self.projectID = projectID
        self.surface = surface
        self.cache = cache
        self.factory = factory
        self.onDrop = onDrop
        super.init(nibName: nil, bundle: nil)
        returnObserver = NotificationCenter.default.addObserver(
            forName: .paneDidReturnToNewTab, object: nil, queue: .main
        ) { [weak self] note in
            guard let id = note.object as? UUID else { return }
            MainActor.assumeIsolated {
                // A split animation can retain a retired controller past its
                // store's lifetime. Route by mounted slots without fetching
                // every workspace's SwiftData relationships on notification.
                guard let self, self.layoutView.workspace != nil, self.panes[id] != nil else { return }
                self.refresh(isActive: self.active)
                self.onSelectionChange?()
                self.focusSelectedPane()
            }
        }
        // Renames the header, and lays out a pane a chat opened on a Drone.
        destinationObserver = NotificationCenter.default.addObserver(
            forName: .terminalDestinationDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let id = note.object as? UUID else { return }
            MainActor.assumeIsolated {
                guard let self, self.layoutView.workspace != nil, self.panes[id] != nil else { return }
                self.refresh(isActive: self.active)
                self.onSelectionChange?()
            }
        }
    }
    required init?(coder: NSCoder) { nil }
    isolated deinit {
        returnObserver.map(NotificationCenter.default.removeObserver)
        destinationObserver.map(NotificationCenter.default.removeObserver)
    }
    private var returnObserver: NSObjectProtocol?
    private var destinationObserver: NSObjectProtocol?
    override func loadView() {
        let canvas = RRBackgroundView(frame: layoutView.frame)
        view = canvas
        layoutView.workspace = workspace
        RRUI.pin(layoutView, to: canvas, inset: PilotPageLayout.pageInsets.left)
    }

    func refresh(isActive: Bool) {
        loadViewIfNeeded()
        layoutView.workspace = workspace
        active = isActive
        let sorted = workspace.sortedPanes
        let ids = Set(sorted.map(\.id))
        for id in panes.keys.filter({ !ids.contains($0) }) {
            panes.removeValue(forKey: id)?.detach()
        }
        var slots: [PilotPaneSlot] = []
        for pane in sorted {
            let slot: PilotPaneSlot
            if let existing = panes[pane.id] { slot = existing } else {
                let payload = WorkspacePaneDragPayload(paneID: pane.id, sourceWorkspaceID: workspace.id,
                                                       projectID: projectID, sourceSurface: surface)
                slot = PilotPaneSlot(pane: pane, payload: payload)
                slot.onSelect = { [weak self, weak pane] in
                    guard let self, let pane else { return }
                    // A hidden pane stays hidden: only its eye button reveals
                    // it, so its strip controls can be used without opening it.
                    self.workspace.selectedPaneID = pane.id
                    if pane.kind == .terminal, !pane.isChoosingMode, !pane.isCollapsed {
                        self.workspace.setFrontmostTerminalPaneID(pane.id)
                    }
                    self.workspace.syncDefaultRootPathIfNeeded()
                    self.onSelectionChange?()
                    self.refresh(isActive: self.active)
                }
                slot.onReveal = { [weak self, weak pane] in
                    guard let self, let pane else { return }
                    self.workspace.expandPane(pane)
                    self.workspace.syncDefaultRootPathIfNeeded()
                    self.onSelectionChange?()
                    self.refresh(isActive: self.active)
                    self.focusSelectedPane()
                }
                slot.onFocus = { [weak self] in self?.focusSelectedPane() }
                slot.onModeChange = { [weak self] in
                    guard let self else { return }
                    self.refresh(isActive: self.active)
                    self.onSelectionChange?()
                    self.focusSelectedPane()
                }
                slot.tab.onClose = { [weak self, weak pane] in if let pane { self?.onClosePane?(pane) } }
                slot.tab.onHide = { [weak self, weak pane, weak slot] in
                    guard let self, let pane else { return }
                    // On a hidden pane's wide strip the header's eye is the
                    // reveal button, so it shows and focuses like that one.
                    if pane.isCollapsed { slot?.onReveal?(); return }
                    self.workspace.collapsePane(pane)
                    self.refresh(isActive: self.active)
                }
                slot.tab.onDrop = { [weak self, weak pane] payload in
                    guard let self, let pane else { return false }
                    let result = self.onDrop(payload, pane)
                    self.refresh(isActive: self.active)
                    return result
                }
                slot.tab.contextMenuProvider = { [weak self, weak pane] in
                    guard let self, let pane else { return NSMenu() }
                    return self.contextMenu(for: pane)
                }
                panes[pane.id] = slot
            }
            slot.tab.canClose = workspace.canClosePane(pane)
            // A hidden pane's strip is the same glass bubble, tinted the same
            // way when it is the selection.
            slot.tab.isSelected = workspace.selectedPaneID == pane.id
            slot.tab.refresh()
            slot.refreshOpeningChoice()
            slot.tab.setActive(isActive && !pane.isCollapsed && !pane.isChoosingMode)
            // Collapsing must detach the constrained content before its host
            // shrinks to the narrow reveal strip.
            if pane.isCollapsed { slot.detachContent() }
            slots.append(slot)
        }
        // Resolve the new pane geometry before attaching a controller. Adding
        // native controls to a zero-sized host makes AppKit break constraints
        // and lay out the same hierarchy again after the split is sized.
        layoutView.setSlots(slots)
        layoutView.layoutSubtreeIfNeeded()
        for slot in slots {
            let pane = slot.pane
            if pane.isCollapsed {
                slot.showCollapsed()
            } else if pane.isChoosingMode {
                // Do not start a terminal, browser, or capture session until
                // the user chooses what this new pane should open.
                slot.showOpeningChoice()
            } else {
                let controller = cache.controller(for: pane, rootPath: workspace.effectiveRootPath, factory: factory)
                if controller.parent !== self {
                    controller.view.removeFromSuperview()
                    controller.removeFromParent()
                    addChild(controller)
                }
                slot.attach(controller)
                (controller as? PilotPanePresenting)?.updatePresentation(isActive: isActive, isSelected: isActive && workspace.selectedPaneID == pane.id)
            }
        }
    }

    func deactivate() {
        active = false
        layoutView.workspace = nil
        for slot in panes.values { slot.tab.setActive(false); slot.detach() }
    }

    func focusSelectedPane() {
        guard let pane = workspace.selectedPane else { return }
        if pane.isCollapsed {
            // Nothing in a hidden pane can take keys; do not leave them going
            // to the pane that was selected before.
            if let responder = view.window?.firstResponder as? NSView, responder.isDescendant(of: view) {
                view.window?.makeFirstResponder(nil)
            }
            return
        }
        if pane.isChoosingMode { panes[pane.id]?.focusOpeningChoice(); return }
        guard let controller = cache.existingController(for: pane.id) else { return }
        if let focusing = controller as? PilotPaneInputFocusing { focusing.focusPaneInput(); return }
        func responder(in view: NSView) -> NSView? {
            guard !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let control = view as? NSControl, !control.isEnabled { return nil }
            for child in view.subviews { if let found = responder(in: child) { return found } }
            return view.acceptsFirstResponder ? view : nil
        }
        if let target = responder(in: controller.view) { view.window?.makeFirstResponder(target) }
    }

    private func contextMenu(for pane: Pane) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ShellMenuItem(pane.isCollapsed ? "Show Pane" : "Hide Pane") { [weak self] in
            if pane.isCollapsed { self?.workspace.expandPane(pane) } else { self?.workspace.collapsePane(pane) }
        })
        menu.addItem(ShellMenuItem(workspace.focusedPaneID == pane.id ? "Restore Pane Layout" : "Focus Pane") { [weak self] in self?.workspace.focusPane(pane) })
        menu.addItem(ShellMenuItem("Close Pane", enabledWhen: { [weak self] in (self?.workspace.panes.count ?? 0) > 1 || self?.surface == .extension }) { [weak self] in self?.onClosePane?(pane) })
        menu.addItem(.separator())
        let launcher = WorkspacePaneLauncher(workspace: workspace)
        for (title, side) in [("Add Pane on Left", Workspace.Side.left), ("Add Pane on Right", Workspace.Side.right)] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = launcher.makeMenu(side: side)
            menu.addItem(item)
        }
        menu.addItem(ShellMenuItem(workspace.axis == .vertical ? "Stack Panes Vertically" : "Arrange Panes Horizontally") { [weak self] in
            guard let self else { return }
            self.workspace.axis = self.workspace.axis == .vertical ? .horizontal : .vertical
            _ = self.workspace.modelContext?.saveReporting()
        })
        menu.addItem(ShellMenuItem("Reset Pane Sizes") { [weak self] in self?.workspace.resetPaneSizes() })
        return menu
    }
}

@MainActor
private final class PilotPaneSlot: NSView {
    let pane: Pane
    let paneID: UUID
    private(set) var isCollapsed: Bool
    let tab: PilotPaneTab
    var onSelect: (() -> Void)?
    /// The eye button: the only thing that shows a hidden pane again.
    var onReveal: (() -> Void)?
    var onFocus: (() -> Void)?
    var onModeChange: (() -> Void)?
    private let content = NSView()
    private let material = PilotMaterialView(content: PilotPanelView(), cornerRadius: PaneLayoutMetrics.panelCornerRadius)
    private let borderOverlay = PilotSurfaceBorderView(cornerRadius: PaneLayoutMetrics.panelCornerRadius)
    private var modePicker: PilotNewTabView?
    private weak var controller: NSViewController?
    private let reveal = ShellActionButton("Show Pane", symbol: "eye", perform: {})
    /// A hidden terminal keeps its Fast Command controls in the strip, so a
    /// dev server can be restarted or stopped without revealing the pane.
    private var collapsedActions: TerminalFastCommandToolbarActions?
    override var isFlipped: Bool { true }

    init(pane: Pane, payload: WorkspacePaneDragPayload) {
        self.pane = pane
        paneID = pane.id
        isCollapsed = pane.isCollapsed
        tab = PilotPaneTab(pane: pane, payload: payload)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = PaneLayoutMetrics.panelCornerRadius
        layer?.cornerCurve = .continuous
        material.showsBorder = false
        material.frame = bounds
        material.autoresizingMask = [.width, .height]
        addSubview(material)
        refreshAppearance()
        // The header contains Auto Layout controls. Give it a valid initial
        // size before the first split-view layout resolves its actual frame.
        tab.frame = NSRect(x: 0, y: 0, width: PaneSizing.minimumPaneLength,
                           height: PilotPaneTab.preferredHeight)
        // The header sits above the content so underlaying content shows
        // through its glass.
        addSubview(content); addSubview(tab)
        borderOverlay.frame = bounds
        borderOverlay.autoresizingMask = [.width, .height]
        addSubview(borderOverlay)
        tab.onSelect = { [weak self] in self?.onSelect?(); self?.onFocus?() }
        reveal.perform = { [weak self] in self?.onReveal?() }
        reveal.title = ""
        reveal.imagePosition = .imageOnly
        reveal.bezelStyle = .glass
        reveal.borderShape = .circle
        reveal.controlSize = .small
        reveal.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        reveal.toolTip = "Show \(pane.displayTitle)"
        reveal.setAccessibilityLabel("Show \(pane.displayTitle)")
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        let radius = layer?.cornerRadius ?? PaneLayoutMetrics.panelCornerRadius
        material.cornerRadius = radius
        borderOverlay.cornerRadius = radius
    }

    func refreshOpeningChoice() {
        isCollapsed = pane.isCollapsed
        if !pane.isChoosingMode {
            modePicker?.removeFromSuperview()
            modePicker = nil
        }
        needsLayout = true
    }

    func showOpeningChoice() {
        detach()
        reveal.removeFromSuperview()
        collapsedActions?.removeFromSuperview()
        if modePicker == nil {
            let picker = PilotNewTabView(pane: pane)
            picker.onChange = { [weak self] in
                guard let self else { return }
                self.onModeChange?()
                PilotMotion.reveal(self.content)
            }
            modePicker = picker
        }
        guard let modePicker else { return }
        if modePicker.superview !== content { content.addSubview(modePicker) }
        modePicker.isHidden = false
        modePicker.frame = content.bounds
        modePicker.autoresizingMask = [.width, .height]
    }

    func focusOpeningChoice() {
        guard let modePicker, !modePicker.isHiddenOrHasHiddenAncestor else { return }
        window?.makeFirstResponder(modePicker)
    }

    func attach(_ controller: NSViewController) {
        let switchingMode = self.controller != nil && self.controller !== controller
        self.controller = controller
        reveal.removeFromSuperview()
        collapsedActions?.removeFromSuperview()
        if controller.view.superview !== content {
            controller.view.removeFromSuperview()
            controller.view.frame = content.bounds
            controller.view.autoresizingMask = [.width, .height]
            content.addSubview(controller.view)
        }
        controller.view.frame = content.bounds
        controller.view.autoresizingMask = [.width, .height]
        if switchingMode { PilotMotion.reveal(content) }
    }
    func detach() {
        collapsedActions?.removeFromSuperview()
        detachContent()
    }

    // Keep the strip's buttons attached when a click selects a collapsed pane
    // and refreshes the workspace during AppKit's mouse tracking.
    func detachContent() {
        tab.setActive(false)
        guard let controller else { return }
        // The destination window may already have reparented this retained
        // controller. A late source refresh must not deactivate its new host.
        if controller.view.superview === content {
            (controller as? PilotPanePresenting)?.updatePresentation(isActive: false, isSelected: false)
            controller.view.removeFromSuperview()
            controller.removeFromParent()
        }
        self.controller = nil
    }
    func showCollapsed() {
        modePicker?.isHidden = true
        if reveal.superview !== self { addSubview(reveal) }
        if pane.kind == .terminal, !pane.isChoosingMode {
            let actions = collapsedActions ?? TerminalFastCommandToolbarActions(pane: pane)
            actions.usesGlassCircles = true
            collapsedActions = actions
            if actions.superview !== self { addSubview(actions) }
        } else {
            collapsedActions?.removeFromSuperview()
        }
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let inset = LiquidGlassMetrics.Spacing.xSmall
        content.isHidden = isCollapsed
        if isCollapsed {
            // The hidden pane keeps its header bubble so it can still be
            // selected, dragged to reorder, and dropped on. A wide strip
            // (stacked panes) shows the full header, whose eye reveals the
            // pane; a tall strip (side-by-side panes) shows a bare bubble
            // with the eye at the top and Fast Commands below it.
            let padding = min(inset, min(bounds.width, bounds.height) / 2)
            let bubble = bounds.insetBy(dx: padding, dy: padding)
            let radius = min(bubble.width, bubble.height) / 2 + padding
            layer?.cornerRadius = radius
            material.cornerRadius = radius
            borderOverlay.cornerRadius = radius
            let vertical = bounds.height >= bounds.width
            let actions = collapsedActions.flatMap { $0.superview === self ? $0 : nil }
            let gap = TerminalFastCommandToolbarActions.glassSpacing
            tab.isHidden = bubble.width <= 0 || bubble.height <= 0
            tab.isCompact = vertical
            tab.trailingAccessoryWidth = !vertical && actions != nil ? actions!.preferredLength + gap : 0
            tab.frame = tab.isHidden ? .zero : bubble
            if vertical {
                let side = min(24, max(0, bubble.width - 8), max(0, bubble.height - 8))
                reveal.isHidden = side <= 0
                reveal.frame = NSRect(x: bubble.midX - side / 2, y: bubble.minY + (bubble.width - side) / 2,
                                      width: side, height: side)
            } else {
                reveal.isHidden = true
            }
            if let actions {
                actions.orientation = vertical ? .vertical : .horizontal
                let length = actions.preferredLength
                if vertical {
                    let top = reveal.frame.maxY + gap
                    actions.frame = NSRect(x: bubble.midX - 14, y: top, width: 28,
                                           height: min(length, max(0, bubble.maxY - top - 2)))
                } else {
                    let slot = convert(tab.trailingAccessoryFrame, from: tab)
                    actions.frame = NSRect(x: slot.minX, y: bubble.midY - 14,
                                           width: min(length, max(0, slot.width - gap)), height: 28)
                }
                actions.isHidden = actions.frame.width < 28 || actions.frame.height < 28
            }
            return
        }
        tab.isCompact = false
        tab.trailingAccessoryWidth = 0
        let top = min(inset, bounds.height)
        let height = min(PilotPaneTab.preferredHeight, max(0, bounds.height - top))
        tab.isHidden = height == 0
        if height > 0 {
            tab.frame = NSRect(x: inset, y: top, width: max(0, bounds.width - 2 * inset), height: height)
        }
        let radius = min(bounds.width / 2, height / 2 + top)
        layer?.cornerRadius = radius
        material.cornerRadius = radius
        borderOverlay.cornerRadius = radius
        let contentTop = top + height
        // Layout must not read the SwiftData model: a deleted pane traps.
        if modePicker == nil, let underlay = controller as? PilotPaneHeaderUnderlaying {
            content.frame = bounds
            underlay.setHeaderInset(min(bounds.height, contentTop + inset))
        } else {
            content.frame = NSRect(x: 0, y: contentTop, width: bounds.width, height: max(0, bounds.height - contentTop))
        }
        controller?.view.frame = content.bounds
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let result = super.hitTest(point)
        if result != nil, NSApp.currentEvent?.type == .leftMouseDown, pane.workspace?.selectedPaneID != pane.id { onSelect?() }
        return result
    }
}

@MainActor
private final class PilotPaneLayoutView: NSView {
    weak var workspace: Workspace?
    private var slots: [PilotPaneSlot] = []
    private var dividers: [PilotPaneDivider] = []
    private var isVertical = true
    private var expandedFractions: [UUID: Double] = [:]
    private let empty = NSTextField(labelWithString: "Add a pane using the toolbar.")
    override var isFlipped: Bool { true }

    func setSlots(_ next: [PilotPaneSlot]) {
        let changed = slots.map(ObjectIdentifier.init) != next.map(ObjectIdentifier.init)
        if changed {
            for slot in slots { slot.removeFromSuperview() }
            for divider in dividers { divider.removeFromSuperview() }
            slots = next
            dividers = []
            for slot in slots { addSubview(slot) }
            if slots.count > 1 {
                for index in 0..<(slots.count - 1) {
                    let divider = PilotPaneDivider(frame: .zero)
                    divider.onResize = { [weak self] delta in
                        guard let self, let workspace = self.workspace else { return }
                        let expanded = self.expandedLength
                        guard expanded > 0 else { return }
                        workspace.resizePanes(leadingID: self.slots[index].paneID, trailingID: self.slots[index + 1].paneID,
                                              delta: Double(delta / expanded), expandedSize: Double(expanded))
                        self.expandedFractions = workspace.normalizedExpandedSizeFractions
                        self.needsLayout = true
                        self.layoutSubtreeIfNeeded()
                    }
                    divider.onEnd = { [weak workspace] in workspace?.persistPaneSizes() }
                    dividers.append(divider); addSubview(divider)
                }
            }
        }
        if let workspace {
            isVertical = workspace.axis == .vertical
            expandedFractions = workspace.normalizedExpandedSizeFractions
            for (index, divider) in dividers.enumerated() {
                divider.isEnabled = workspace.canResizePanes(leadingID: slots[index].paneID, trailingID: slots[index + 1].paneID)
            }
        }
        if slots.isEmpty { if empty.superview == nil { addSubview(empty) } } else { empty.removeFromSuperview() }
        needsLayout = true
    }

    private var expandedLength: CGFloat {
        let total = isVertical ? bounds.width : bounds.height
        let collapsed = slots.filter(\.isCollapsed).count
        let spacing = CGFloat(max(0, slots.count - 1)) * PaneLayoutMetrics.paneSpacing
        return max(0, total - spacing - CGFloat(collapsed) * PaneLayoutMetrics.collapsedPaneThickness)
    }

    override func layout() {
        super.layout()
        let total = isVertical ? bounds.width : bounds.height
        // Geometry is a render snapshot. Window animations may outlive the
        // owning model context, and do not need to query SwiftData every frame.
        let fractions = PaneSizing.flooredFractions(expandedFractions, expandedSize: Double(expandedLength))
        let collapsedCount = slots.filter(\.isCollapsed).count
        let spacing = CGFloat(max(0, slots.count - 1)) * PaneLayoutMetrics.paneSpacing
        let available = max(0, total - spacing)
        let collapsedSize = collapsedCount > 0 ? min(PaneLayoutMetrics.collapsedPaneThickness, available / CGFloat(max(1, slots.count))) : 0
        let expanded = max(0, available - CGFloat(collapsedCount) * collapsedSize)
        var position: CGFloat = 0
        for (index, slot) in slots.enumerated() {
            let length = slot.isCollapsed ? collapsedSize : expanded * CGFloat(fractions[slot.paneID] ?? 0)
            slot.frame = isVertical ? NSRect(x: position, y: 0, width: length, height: bounds.height)
                                   : NSRect(x: 0, y: position, width: bounds.width, height: length)
            position += length
            if dividers.indices.contains(index) {
                let divider = dividers[index]
                divider.isVertical = isVertical
                let hitInset = (PaneLayoutMetrics.dividerHitThickness - PaneLayoutMetrics.paneSpacing) / 2
                divider.frame = isVertical
                    ? NSRect(x: position - hitInset, y: 0, width: PaneLayoutMetrics.dividerHitThickness, height: bounds.height)
                    : NSRect(x: 0, y: position - hitInset, width: bounds.width, height: PaneLayoutMetrics.dividerHitThickness)
                position += PaneLayoutMetrics.paneSpacing
            }
        }
        empty.sizeToFit()
        empty.frame.origin = NSPoint(x: max(12, (bounds.width - empty.frame.width) / 2), y: max(12, bounds.height / 2))
    }
}

@MainActor
private final class PilotPaneDivider: NSView {
    var isVertical = true { didSet { setAccessibilityLabel(isVertical ? "Resize panels horizontally" : "Resize panels vertically") } }
    var isEnabled = true { didSet { setAccessibilityEnabled(isEnabled) } }
    var onResize: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?
    private var previous: NSPoint?
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { isEnabled }
    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.splitter)
        setAccessibilityLabel("Resize panels")
    }
    required init?(coder: NSCoder) { nil }
    override func accessibilityPerformIncrement() -> Bool { resizeByKeyboard(12) }
    override func accessibilityPerformDecrement() -> Bool { resizeByKeyboard(-12) }
    private func resizeByKeyboard(_ delta: CGFloat) -> Bool {
        guard isEnabled else { return false }
        onResize?(delta); onEnd?(); return true
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123, 126: _ = resizeByKeyboard(-12)
        case 124, 125: _ = resizeByKeyboard(12)
        default: super.keyDown(with: event)
        }
    }
    override func resetCursorRects() { if isEnabled { addCursorRect(bounds, cursor: isVertical ? .resizeLeftRight : .resizeUpDown) } }
    override func mouseDown(with event: NSEvent) { if isEnabled { previous = event.locationInWindow } }
    override func mouseDragged(with event: NSEvent) {
        guard let previous else { return }
        let current = event.locationInWindow
        self.previous = current
        onResize?(isVertical ? current.x - previous.x : previous.y - current.y)
    }
    override func mouseUp(with event: NSEvent) { previous = nil; onEnd?() }
}

private let persistentTerminalLastActivityBySession = Mutex<[String: TerminalProcessActivity]>([:])

extension PersistentTerminalSession {
    /// A pane restored while collapsed has never mounted Ghostty. Create its
    /// shell only on an explicit run, leaving any surviving session untouched.
    static func prepareForFastCommand(
        sessionName: String, workingDirectory: String, routing: [String: String] = [:]
    ) async -> Bool {
        guard let tmuxPath = tmuxExecutablePath() else { return false }
        let executable = URL(fileURLWithPath: tmuxPath)
        let probe = ProcessInvocation(
            executableURL: executable, arguments: ["has-session", "-t", "=\(sessionName)"],
            timeout: .seconds(1), standardOutputLimit: 1024, standardErrorLimit: 4096
        )
        if (try? await ProcessRunner.run(probe)) != nil { return true }
        guard !Task.isCancelled else { return false }
        let directory = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = directory.isEmpty ? NSHomeDirectory() : (directory as NSString).expandingTildeInPath
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "TMUX")
        environment.removeValue(forKey: "NO_COLOR")
        let create = ProcessInvocation(
            executableURL: executable,
            arguments: serverOptions
                + ["new-session", "-d", "-s", sessionName, "-c", path, "-e", "COLORTERM=truecolor"]
                + routing.sorted { $0.key < $1.key }.flatMap { ["-e", "\($0.key)=\($0.value)"] }
                + sessionOptions,
            currentDirectoryURL: URL(fileURLWithPath: path, isDirectory: true),
            environment: environment, timeout: .seconds(2), standardOutputLimit: 1024, standardErrorLimit: 4096
        )
        if (try? await ProcessRunner.run(create)) != nil { return true }
        // A simultaneous reveal may have won the race to create this session.
        return (try? await ProcessRunner.run(probe)) != nil
    }

    /// Foreground activity served from the single batched `list-panes -a` cache
    /// instead of spawning a per-pane `tmux display-message` subprocess.
    static func cachedForegroundActivity(sessionName: String) -> TerminalProcessActivity? {
        guard let currentCommand = paneRuntime(sessionName: sessionName)?.currentCommand else { return nil }
        return TerminalProcessActivity.classify(currentCommand: currentCommand)
    }

    static func clearCachedActivity(sessionName: String) {
        persistentTerminalLastActivityBySession.withLock { _ = $0.removeValue(forKey: sessionName) }
    }

    private static func recordCachedActivity(_ activity: TerminalProcessActivity, for sessionName: String) {
        persistentTerminalLastActivityBySession.withLock { cache in
            if cache.count >= 512, cache[sessionName] == nil {
                cache.removeAll(keepingCapacity: true)
            }
            cache[sessionName] = activity
        }
    }

    static func foregroundActivity(
        sessionName: String,
        unavailableActivity: TerminalProcessActivity = .idle
    ) async -> TerminalProcessActivity {
        // Periodic toolbar pollers pass `.idle`; destructive close checks pass `.running`.
        // Serve pollers from the batched `list-panes -a` cache while active, and skip
        // spawning tmux completely while Pilot is inactive in the background.
        if unavailableActivity == .idle {
            let isAppActive = await MainActor.run { NSApp?.isActive ?? true }
            if !isAppActive {
                return persistentTerminalLastActivityBySession.withLock { $0[sessionName] } ?? .idle
            }
            if let cached = cachedForegroundActivity(sessionName: sessionName) {
                recordCachedActivity(cached, for: sessionName)
                return cached
            }
            return persistentTerminalLastActivityBySession.withLock { $0[sessionName] } ?? .idle
        }
        return await liveForegroundActivity(
            sessionName: sessionName,
            unavailableActivity: unavailableActivity
        )
    }

    static func liveForegroundActivity(
        sessionName: String,
        unavailableActivity: TerminalProcessActivity = .idle
    ) async -> TerminalProcessActivity {
        guard let tmuxPath = tmuxExecutablePath() else { return unavailableActivity }
        guard let result = try? await ProcessRunner.run(ProcessInvocation(
            executableURL: URL(fileURLWithPath: tmuxPath),
            arguments: ["display-message", "-p", "-t", "=\(sessionName):", "#{pane_current_command}"],
            timeout: .seconds(1), standardOutputLimit: 4096, standardErrorLimit: 4096
        )) else { return .running }
        guard result.termination == .exit(0),
              !result.standardOutputString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return unavailableActivity
        }
        let activity = TerminalProcessActivity.classify(currentCommand: result.standardOutputString)
        recordCachedActivity(activity, for: sessionName)
        return activity
    }
}
