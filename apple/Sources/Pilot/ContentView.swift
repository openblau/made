import AppKit
import Observation

struct WorkspaceNumberShortcut: Identifiable, Equatable {
    let number: Int
    let workspaceID: UUID
    var id: UUID { workspaceID }
}

enum WorkspaceNumberShortcuts {
    static func shortcuts(for workspaceIDs: [UUID]) -> [WorkspaceNumberShortcut] {
        Array(workspaceIDs.prefix(9).enumerated()).map { WorkspaceNumberShortcut(number: $0.offset + 1, workspaceID: $0.element) }
    }
}

/// A small value adapter retains the stale-selection guards used by the
/// inspector without coupling the application model to SwiftUI.Binding.
struct PilotValueBinding<Value> {
    let get: () -> Value
    let set: (Value) -> Void
    var wrappedValue: Value {
        get { get() }
        nonmutating set { set(newValue) }
    }
}

enum ContentView {
    @MainActor
    static func makeInspectorPresentedBinding(for workspace: Workspace?, in store: WorkspaceStore) -> PilotValueBinding<Bool> {
        let allowsPresentation = store.isWorkspaceDetailVisible
        return PilotValueBinding(get: {
            guard allowsPresentation, store.isWorkspaceDetailVisible, let workspace,
                  store.selectedWorkspace === workspace else { return false }
            return workspace.isInspectorPresented
        }, set: { isPresented in
            guard allowsPresentation, store.isWorkspaceDetailVisible, let workspace,
                  store.selectedWorkspace === workspace else { return }
            workspace.setInspectorPresented(isPresented)
        })
    }
}

struct PilotConnectionStatus: Equatable {
    let name: String
    let symbol: String
    let isConnected: Bool
    var detail: String? = nil
    var fleet: DroneStore?
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.symbol == rhs.symbol && lhs.isConnected == rhs.isConnected && lhs.detail == rhs.detail && lhs.fleet === rhs.fleet
    }
}

@MainActor
final class PilotWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    let store: WorkspaceStore
    let extensionController: ExtensionWorkspaceController
    let surface: WorkspacePaneSurface
    private lazy var extensionUndo = ClosedPaneUndoStack()
    var closedPaneUndo: ClosedPaneUndoStack { surface == .main ? .shared : extensionUndo }
    let paneCache: PilotPaneControllerCache

    /// Title for a window showing `workspaceName`. The main surface shows only the
    /// workspace name (the app name is redundant in its own window); the extension
    /// surface keeps an " — Extendo" suffix so the two windows stay distinguishable.
    static func windowTitle(workspaceName: String, surface: WorkspacePaneSurface) -> String {
        switch surface {
        case .main: workspaceName
        case .extension: workspaceName + " — " + PilotWindowID.extendoTitle
        }
    }
    var onWindowActivate: (() -> Void)?
    var onWindowIDChange: ((CGWindowID?) -> Void)?
    var onSelectionChange: ((Workspace?, Pane?) -> Void)?
    var featureToolbarFactory: ((Pane) -> NSView?)? { didSet { lastToolbarPaneID = nil; refreshToolbar() } }
    var inspectorFactory: ((Workspace) -> NSViewController?)? { didSet { refreshInspector() } }
    var overlayFactory: (() -> NSViewController?)?
    var remoteOverlayController: NSViewController? {
        didSet {
            oldValue?.view.removeFromSuperview()
            layoutDrawingOverlay()
        }
    }
    var statusItems: [PilotConnectionStatus] = [] { didSet { sidebarContainer?.statusBar.statusItems = statusItems } }
    var isPeerRecording = false { didSet { sidebarContainer?.statusBar.isRecording = isPeerRecording } }
    private(set) var isDrawingActive = false
    private let paneFactory: (Pane, String?) -> NSViewController
    private let globalFactory: (SidebarSelection) -> NSViewController?
    private let splitController = PilotSplitViewController()
    private let bodyController = PilotWindowBodyController()
    private var drawingOverlay: NSViewController?
    private let inspectorContainer = NSViewController()
    private let sidebarContainer: PilotSidebarContainer?
    private var sidebarItem: NSSplitViewItem?
    private var inspectorItem: NSSplitViewItem!
    private var workspaceController: PilotWorkspaceViewController?
    private let streamDemandID = UUID()
    private var requestedTerminalPanes: Set<UUID> = []
    private var workspaceControllers: [UUID: PilotWorkspaceViewController] = [:]
    private var globalControllers: [SidebarSelection: NSViewController] = [:]
    private var inspectorController: NSViewController?
    private var lastInspectorWorkspaceID: UUID?
    private var lastToolbarPaneID: UUID?
    private var lastToolbarKind: PaneKind?
    private var lastToolbarGlobalMode: SidebarSelection?
    private var lastExtensionState: ExtensionWorkspaceSyncState?
    private var observedGeneration = 0
    private var refreshScheduled = false
    private var closeApproved = false
    private var closePending = false
    private var isRefreshing = false
    private var isShowingWindow = false
    private var newWorkspaceSheet: NewWorkspaceSheet?
    private lazy var workspaceDirectoryFinder = DirectoryFinder()
    private var observers: [NSObjectProtocol] = []
    private var notesKeyMonitor: Any?
    private weak var toolbarDraw: NSToolbarItem?
    private var toolbarFeature: NSToolbarItem?
    private var toolbarPageActions: NSToolbarItem?
    private var cachedLauncherItem: NSToolbarItem?
    private var cachedDrawItem: NSToolbarItem?
    private var cachedInspectorItem: NSToolbarItem?
    private let emptyFeaturePlaceholder = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 28))
    private let emptyActionsPlaceholder = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 28))
    private static let drawInactiveImage = NSImage(systemSymbolName: "pencil.tip.crop.circle", accessibilityDescription: "Annotate")
    private static let drawActiveImage = NSImage(systemSymbolName: "pencil.tip.crop.circle.fill", accessibilityDescription: "Annotate")
    private var launcher: WorkspacePaneLauncher?
    private var focusHistory = PaneFocusHistory()
    private var windowVisible = false

    var selectedWorkspace: Workspace? {
        if surface == .extension { return extensionController.selectedWorkspace }
        return store.isWorkspaceDetailVisible ? store.selectedWorkspace : nil
    }
    var selectedPane: Pane? { selectedWorkspace?.selectedPane }
    var allPaneControllers: [NSViewController] { paneCache.allControllers }

    init(store: WorkspaceStore, extensionController: ExtensionWorkspaceController,
         surface: WorkspacePaneSurface, defaults: UserDefaults = .standard, isLive: Bool = true, paneCache: PilotPaneControllerCache = .shared,
         paneFactory: @escaping (Pane, String?) -> NSViewController,
         globalFactory: @escaping (SidebarSelection) -> NSViewController?) {
        self.store = store
        self.extensionController = extensionController
        self.surface = surface
        self.paneCache = paneCache
        self.paneFactory = paneFactory
        self.globalFactory = globalFactory
        sidebarContainer = surface == .main ? PilotSidebarContainer(store: store, defaults: defaults, isLive: isLive) : nil
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: surface == .main ? 1440 : 1000, height: 920),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        let requestedFrame = window.frame
        window.title = surface == .main ? "Pilot" : PilotWindowID.extendoTitle
        window.identifier = NSUserInterfaceItemIdentifier(surface == .main ? PilotWindowID.main : PilotWindowID.extendo)
        window.minSize = NSSize(width: surface == .main ? 760 : 560, height: 480)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self
        splitController.onToggleInspector = { [weak self] in self?.toggleInspector() }
        splitController.splitView.isVertical = true
        splitController.splitView.dividerStyle = .thin
        // v2: the inspector narrowed to 330–450pt; a fresh key keeps a
        // width saved under the old 440pt floor from overriding it.
        if isLive { splitController.splitView.autosaveName = surface == .main ? "cockpit-main-columns-v2" : "cockpit-extendo-columns-v2" }
        if surface == .main, let sidebarContainer {
            let sidebar = NSSplitViewItem(sidebarWithViewController: sidebarContainer)
            // The sidebar's toolbar region holds the window controls, the sidebar
            // toggle, and New Workspace, which need 184pt. Any narrower and AppKit
            // clips New Workspace behind an overflow chevron over the content.
            sidebar.minimumThickness = 192
            sidebar.maximumThickness = 420
            sidebar.canCollapse = true
            sidebar.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
            sidebar.titlebarSeparatorStyle = .none
            splitController.addSplitViewItem(sidebar)
            sidebarItem = sidebar
        }
        let content = NSSplitViewItem(viewController: bodyController)
        // AppKit can float the two glass columns above the window. The
        // body controller pins its content to the resulting safe area.
        content.automaticallyAdjustsSafeAreaInsets = true
        content.minimumThickness = 260
        splitController.addSplitViewItem(content)
        inspectorContainer.view = PilotPanelView()
        inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorContainer)
        // Leave room for the pane launchers, annotation button, and inspector toggle.
        inspectorItem.minimumThickness = 330
        inspectorItem.maximumThickness = 450
        inspectorItem.canCollapse = true
        inspectorItem.titlebarSeparatorStyle = .none
        inspectorItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        inspectorItem.isCollapsed = true
        splitController.addSplitViewItem(inspectorItem)
        splitController.view.frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
        window.contentViewController = splitController
        // AppKit synchronizes toolbars with the same identifier. Independent
        // fixtures can show different pages and have different item counts.
        let toolbarID = isLive ? "cockpit.toolbar.\(surface.rawValue)" : UUID().uuidString
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier(toolbarID))
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [ToolbarID.feature]
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.setFrame(requestedFrame, display: false)
        let frameName = surface == .main ? PilotWindowID.main : PilotWindowID.extendo
        if let savedFrame = defaults.string(forKey: "NSWindow Frame " + frameName), !savedFrame.isEmpty {
            window.setFrame(from: savedFrame)
        } else if isLive {
            if !window.setFrameUsingName(frameName) { window.center() }
        } else { window.center() }
        if isLive { window.setFrameAutosaveName(frameName) }
        sidebarContainer?.sidebar.onSelect = { [weak self] in self?.select($0) }
        sidebarContainer?.sidebar.onNewWorkspace = { [weak self] in self?.presentNewWorkspace(groupID: $0) }
        sidebarContainer?.sidebar.onDeleteWorkspace = { [weak self] in self?.deleteWorkspace($0) }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.windowVisible else { return }
                self.scheduleRefresh()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .cockpitUIZoomDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.windowVisible else { return }
                self.refresh()
            }
        })

    }
    required init?(coder: NSCoder) { nil }
    isolated deinit {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        if let notesKeyMonitor { NSEvent.removeMonitor(notesKeyMonitor) }
        workspaceController?.deactivate()
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        layoutDrawingOverlay()
        windowVisible = true
        closeApproved = false
        if surface == .extension { ExtensionWindowVisibility.shared.isVisible = true }
        refresh()
        observe()
        installNotesKeyMonitor()
        sidebarContainer?.sidebar.startMonitoring()
        sidebarContainer?.statusBar.start()
        isShowingWindow = true
        window?.makeKeyAndOrderFront(sender)
        isShowingWindow = false
        onWindowIDChange?(window.map { CGWindowID($0.windowNumber) })
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard windowVisible else { return }
        onWindowActivate?()
        if !isShowingWindow { refresh() }
    }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard windowVisible else { return }
        scheduleRefresh()
    }
    func windowDidResize(_ notification: Notification) {
        bodyController.view.needsLayout = true
        layoutDrawingOverlay()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if closeApproved { return true }
        guard !closePending else { return false }
        closePending = true
        let workspaces = surface == .main ? store.workspaces : extensionController.mountedWorkspaces.map(\.workspace)
        let ids = Set(workspaces.flatMap { $0.panes.map(\.id) })
        paneCache.prepareToClose(ids: ids) { [weak self] allowed in
            guard let self else { return }
            guard allowed else { self.closePending = false; return }
            Task { @MainActor in
                let panes = workspaces.flatMap(\.panes).filter { ids.contains($0.id) }
                let details = self.surface == .main ? TerminalCloseConfirmation.fleetDetails(store: .shared) : []
                let approved = await TerminalCloseConfirmation.approved(panes: panes, extraDetails: details, verb: "Close Window")
                self.closePending = false
                if approved && self.paneCache.validateCloseReadiness(ids: ids) {
                    self.closeApproved = true
                    sender.performClose(nil)
                }
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        windowVisible = false
        updateTerminalDemand([])
        setDrawingActive(false)
        observedGeneration += 1
        workspaceController?.deactivate()
        for controller in globalControllers.values { (controller as? PilotPanePresenting)?.updatePresentation(isActive: false, isSelected: false) }
        (inspectorController as? InspectorViewController)?.setPresentationActive(false)
        sidebarContainer?.sidebar.stopMonitoring()
        sidebarContainer?.statusBar.stop()
        if let notesKeyMonitor { NSEvent.removeMonitor(notesKeyMonitor); self.notesKeyMonitor = nil }
        if surface == .extension { ExtensionWindowVisibility.shared.isVisible = false }
        onWindowIDChange?(nil)
    }

    func select(_ selection: SidebarSelection) {
        if case .workspace(let id) = selection { store.selectWorkspace(id) } else if let feature = SidebarFeature(selection) { store.enterMode(feature) }
        refresh()
        observe()
        focusSelectedPane()
    }

    private func updateTerminalDemand(_ panes: Set<UUID>) {
        let provider = TerminalSessionProvider.shared
        provider.updateWindowDemand(panes, for: streamDemandID)
        for id in panes.symmetricDifference(requestedTerminalPanes) {
            let controller = paneCache.existingController(for: id) as? DroneTerminalViewController
            controller?.updateStreamDemand(provider.wantsRemoteStream(for: id))
        }
        requestedTerminalPanes = panes
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let sources = store.workspaces
        let sync = ExtensionWorkspaceSyncState(source: ExtensionWorkspaceSource(store.selectedWorkspace), sourceWorkspaceIDs: sources.map(\.id))
        if lastExtensionState != sync {
            lastExtensionState = sync
            extensionController.update(with: store.selectedWorkspace, validSourceIDs: Set(sources.map(\.id)))
        }
        // A removed pane can remain a detached SwiftData object. Membership,
        // rather than a fetch of every Pane record, defines session ownership.
        let mountedWorkspaces = extensionController.mountedWorkspaces.map(\.workspace)
        let liveWorkspaces = sources + mountedWorkspaces
        let livePaneIDs = Set(liveWorkspaces.flatMap { $0.panes.map(\.id) })
        paneCache.retainOnly(livePaneIDs)
        focusHistory.prune(keeping: livePaneIDs)
        if let pane = selectedPane, !pane.isCollapsed { focusHistory.visit(pane.id) }
        let presentedWorkspaces = surface == .main ? sources : mountedWorkspaces
        let streamPanes: Set<UUID>
        if windowVisible, let selected = selectedWorkspace,
           let index = presentedWorkspaces.firstIndex(where: { $0.id == selected.id }) {
            let neighbors = presentedWorkspaces[max(0, index - 1)...min(presentedWorkspaces.count - 1, index + 1)]
            streamPanes = Set(neighbors.flatMap { $0.panes.filter { !$0.isCollapsed && $0.terminalDestination.kind == .drone }.map(\.id) })
        } else { streamPanes = [] }
        updateTerminalDemand(streamPanes)
        let presentedWorkspaceIDs = Set(presentedWorkspaces.map(\.id))
        for id in workspaceControllers.keys.filter({ !presentedWorkspaceIDs.contains($0) }) {
            guard let stale = workspaceControllers.removeValue(forKey: id) else { continue }
            stale.deactivate()
            bodyController.release(stale)
        }
        let active = windowVisible && window?.occlusionState.contains(.visible) == true
        if let workspace = selectedWorkspace {
            if workspaceController?.workspace !== workspace {
                workspaceController?.deactivate()
                let controller: PilotWorkspaceViewController
                if let cached = workspaceControllers[workspace.id] {
                    controller = cached
                } else {
                    controller = PilotWorkspaceViewController(workspace: workspace,
                        projectID: surface == .extension ? (store.selectedWorkspaceID ?? workspace.id) : workspace.id,
                        surface: surface, cache: paneCache, factory: paneFactory,
                        onDrop: { [weak self, weak workspace] payload, target in
                            guard let self, let workspace else { return false }
                            return self.store.movePane(payload, to: workspace, onto: target)
                        })
                    workspaceControllers[workspace.id] = controller
                }
                controller.onSelectionChange = { [weak self] in self?.scheduleRefresh() }
                controller.onClosePane = { [weak self] pane in self?.closePane(pane) }
                workspaceController = controller
                setDrawingActive(false)
            }
            for controller in globalControllers.values { (controller as? PilotPanePresenting)?.updatePresentation(isActive: false, isSelected: false) }
            if let workspaceController {
                bodyController.setContent(workspaceController, retainWhileHidden: true)
                workspaceController.refresh(isActive: active)
            }
            setWindowTitle(Self.windowTitle(workspaceName: workspace.name, surface: surface))
        } else {
            workspaceController?.deactivate()
            workspaceController = nil
            setDrawingActive(false)
            if surface == .main, let mode = selectedGlobalMode {
                let controller = globalControllers[mode] ?? globalFactory(mode)
                if let controller {
                    globalControllers[mode] = controller
                    for (key, value) in globalControllers { (value as? PilotPanePresenting)?.updatePresentation(isActive: active && key == mode, isSelected: key == mode) }
                    bodyController.setContent(controller, retainWhileHidden: true)
                    (controller as? PilotPageTitleProviding)?.onPageTitleChange = { [weak self] in self?.refreshGlobalWindowTitle() }
                }
            } else {
                let empty = NSViewController()
                let targets = PinnedQuickJumpTarget.targets(in: store.workspaces)
                empty.view = WorkspaceChooserView(targets: targets, hasWorkspaces: !store.workspaces.isEmpty) { [weak self] row in
                    switch row.action {
                    case .selectWorkspace(let id): self?.select(.workspace(id))
                    case .createWorkspace: self?.presentNewWorkspace()
                    default: break
                    }
                }
                bodyController.setContent(empty)
            }
            refreshGlobalWindowTitle()
        }
        sidebarContainer?.sidebar.refresh()
        refreshInspector()
        refreshToolbar()
        onSelectionChange?(selectedWorkspace, selectedPane)
    }

    private var selectedGlobalMode: SidebarSelection? { store.activeSidebarFeature?.selection }

    private func observe() {
        guard windowVisible else { return }
        observedGeneration += 1
        let generation = observedGeneration
        withObservationTracking {
            _ = store.changeCount; _ = store.selectedWorkspaceID
            _ = store.isNotesMode; _ = store.isRemoteDesktopMode; _ = store.isDockerMode; _ = store.isAgenticUseMode; _ = store.isRunnersMode; _ = store.isMockupsMode; _ = store.isActivityMode
            _ = extensionController.selectedSourceID
            _ = PilotUIZoomController.shared.factor
            for workspace in store.workspaces + extensionController.mountedWorkspaces.map(\.workspace) {
                _ = workspace.name; _ = workspace.effectiveRootPath; _ = workspace.selectedPaneID
                _ = workspace.isInspectorPresented; _ = workspace.axis
                for pane in workspace.panes { _ = pane.id; _ = pane.kind; _ = pane.isCollapsed; _ = pane.sizeFraction; _ = pane.sortOrder; _ = pane.displayTitle }
            }
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.observedGeneration == generation else { return }
                self.scheduleRefresh()
            }
        }
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            guard self.windowVisible else { return }
            self.refresh()
            self.observe()
        }
    }

    /// Makes a rejected close actionable even when that editor was cached in
    /// a different workspace or its window had previously been closed.
    @discardableResult
    func revealPane(withID id: UUID) -> Bool {
        let sources: [(UUID, Workspace)] = surface == .main
            ? store.workspaces.map { ($0.id, $0) }
            : extensionController.mountedWorkspaces.map { ($0.sourceID, $0.workspace) }
        guard let (sourceID, workspace) = sources.first(where: { $0.1.panes.contains(where: { $0.id == id }) }),
              let pane = workspace.panes.first(where: { $0.id == id }) else { return false }
        store.selectWorkspace(sourceID)
        if pane.isCollapsed { workspace.expandPane(pane) }
        workspace.selectedPaneID = id
        showWindow(nil)
        refresh()
        focusSelectedPane()
        return true
    }

    func paneController(for pane: Pane) -> NSViewController {
        paneCache.controller(for: pane, rootPath: pane.workspace?.effectiveRootPath, factory: paneFactory)
    }

    var canCloseSelectedPane: Bool {
        if surface == .main, store.isNotesMode { return store.selectedNote != nil }
        if surface == .main, store.isRemoteDesktopMode { return store.selectedRemoteConnection != nil }
        guard let pane = selectedPane, let workspace = selectedWorkspace else { return false }
        return workspace.canClosePane(pane)
    }

    func closeSelectedPane() {
        if surface == .main, store.isNotesMode {
            if let notes = globalControllers[.notes] as? NotesViewController {
                notes.closeSelectedNote()
            } else if let note = store.selectedNote {
                store.requestCloseNote(note)
            }
            return
        }
        if surface == .main, store.isRemoteDesktopMode {
            if let connection = store.selectedRemoteConnection { store.requestCloseRemoteConnection(connection) }
            return
        }
        if let pane = selectedPane { closePane(pane) }
    }

    func closePane(_ pane: Pane) {
        guard let workspace = pane.workspace, workspace.canClosePane(pane) else { return }
        paneCache.prepareToClose(ids: [pane.id]) { [weak self, weak pane, weak workspace] allowed in
            guard allowed, let self, let pane, let workspace, workspace.panes.contains(where: { $0 === pane }) else { return }
            workspace.requestClosePane(pane, undoStack: closedPaneUndo) { [weak self] in
                self?.paneCache.validateCloseReadiness(ids: [pane.id]) ?? false
            }
            self.scheduleRefresh()
        }
    }

    func deleteWorkspace(_ workspace: Workspace) {
        let linked = extensionController.workspace(forSourceID: workspace.id)?.panes ?? []
        let ids = Set((workspace.panes + linked).map(\.id))
        paneCache.prepareToClose(ids: ids) { [weak self, weak workspace] allowed in
            guard allowed, let self, let workspace, self.store.workspaces.contains(where: { $0 === workspace }) else { return }
            self.store.requestDeleteWorkspace(workspace) { [weak self] in
                self?.paneCache.validateCloseReadiness(ids: ids) ?? false
            }
        }
    }

    func prepareForTermination(completion: @escaping @MainActor (Bool) -> Void) { paneCache.prepareToClose(completion: completion) }

    func presentNewWorkspace(groupID: UUID? = nil) {
        guard newWorkspaceSheet == nil, let window, window.attachedSheet == nil else { return }
        let sheet = NewWorkspaceSheet(finder: workspaceDirectoryFinder) { [weak self] directory in
            guard let self else { return }
            self.store.addWorkspace(directory: directory)
            if let groupID, let workspace = self.store.selectedWorkspace { self.store.moveWorkspace(workspace, toGroup: groupID) }
            self.refresh()
        }
        sheet.onDismiss = { [weak self] in self?.newWorkspaceSheet = nil }
        newWorkspaceSheet = sheet
        sheet.present(on: window)
    }

    func presentNewGroup() {
        TextPromptSheet.present(on: window, title: "New Workspace Group", label: "Group name", value: "", confirmTitle: "Create") { [weak self] name in
            guard let self else { return }
            self.store.workspaceGroups.add(name: name, workspaceIDs: self.store.unpinnedWorkspaceIDs)
            self.refresh()
        }
    }

    func toggleInspector() {
        guard let workspace = selectedWorkspace else { return }
        workspace.setInspectorPresented(!workspace.isInspectorPresented)
        refreshInspector(animated: true)
        refreshToolbar()
    }
    func toggleSidebar() {
        guard let sidebarItem else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            sidebarItem.isCollapsed.toggle()
        } else {
            sidebarItem.animator().isCollapsed.toggle()
        }
    }
    func toggleDrawing() { setDrawingActive(!isDrawingActive) }
    func setDrawingActive(_ enabled: Bool) {
        let enabled = enabled && selectedWorkspace != nil
        guard enabled != isDrawingActive else { return }
        if enabled {
            guard let overlay = overlayFactory?(), window?.contentView?.superview != nil else { return }
            drawingOverlay = overlay
            overlay.view.setAccessibilityIdentifier("cockpit.annotation-overlay")
            overlay.view.autoresizingMask = [.width, .height]
            layoutDrawingOverlay()
        } else {
            drawingOverlay?.view.removeFromSuperview()
            drawingOverlay = nil
        }
        isDrawingActive = enabled
        updateDrawingToolbarImage()
        if !enabled, windowVisible { focusSelectedPane() }
    }
    private func layoutDrawingOverlay() {
        guard let frame = window?.contentView?.superview else { return }
        // The full-size split view covers the captured window. Keep the ink
        // above its columns without registering it as another resizable pane.
        let split = splitController.splitView
        if let remote = remoteOverlayController?.view {
            if remote.superview !== split {
                split.arrangesAllSubviews = false
                split.addSubview(remote, positioned: .above, relativeTo: nil)
                remote.autoresizingMask = [.width, .height]
            }
            remote.frame = split.bounds
        }
        guard let overlay = drawingOverlay else { return }
        // Stay in this window (including its capture) and above native chrome.
        // A body child would stop at the sidebar, inspector, and toolbar edges.
        if overlay.view.superview !== frame {
            frame.addSubview(overlay.view, positioned: .above, relativeTo: nil)
        }
        overlay.view.frame = frame.bounds
    }
    func movePaneFocus(forward: Bool) {
        let workspaces = surface == .main ? store.workspaces.map { (sourceID: $0.id, workspace: $0) }
            : extensionController.mountedWorkspaces
        focusHistory.prune(keeping: Set(workspaces.flatMap { $0.workspace.panes.map(\.id) }))
        guard let target = focusHistory.move(forward: forward) else { return }
        for entry in workspaces {
            guard let pane = entry.workspace.panes.first(where: { $0.id == target }) else { continue }
            if pane.isCollapsed { entry.workspace.expandPane(pane) }
            entry.workspace.selectedPaneID = pane.id
            select(.workspace(entry.sourceID))
            return
        }
    }

    func focusSelectedPane() { workspaceController?.focusSelectedPane() }
    func cyclePane(by delta: Int) {
        guard let workspace = selectedWorkspace else { return }
        if delta > 0 { workspace.selectNextPane() } else { workspace.selectPreviousPane() }
        refresh(); focusSelectedPane()
    }

    private func refreshInspector(animated: Bool = false) {
        guard isWindowLoaded else { return }
        let workspace = selectedWorkspace
        let presented = workspace?.isInspectorPresented == true
        if let workspace, presented {
            let canUpdateWorkspace = inspectorController is InspectorViewController
            if inspectorController == nil || (lastInspectorWorkspaceID != workspace.id && !canUpdateWorkspace) {
                (inspectorController as? InspectorViewController)?.setPresentationActive(false)
                inspectorController?.view.removeFromSuperview(); inspectorController?.removeFromParent()
                inspectorController = inspectorFactory?(workspace)
                if let controller = inspectorController {
                    controller.view.removeFromSuperview(); controller.removeFromParent()
                    inspectorContainer.addChild(controller)
                    pinToSafeArea(controller.view, in: inspectorContainer.view)
                }
            }
            lastInspectorWorkspaceID = workspace.id
            (inspectorController as? InspectorViewController)?.update(workspace: workspace)
        }
        let collapsed = !presented || inspectorController == nil
        // Observation refreshes during a transition must not snap it to its end.
        if inspectorItem.isCollapsed != collapsed {
            if animated, windowVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                inspectorItem.animator().isCollapsed = collapsed
            } else {
                inspectorItem.isCollapsed = collapsed
            }
        }
        (inspectorController as? InspectorViewController)?.setPresentationActive(presented && windowVisible && window?.occlusionState.contains(.visible) == true)
    }

    private enum ToolbarID {
        static let sidebar = NSToolbarItem.Identifier.toggleSidebar
        static let newWorkspace = NSToolbarItem.Identifier("cockpit.new-workspace")
        static let feature = NSToolbarItem.Identifier("cockpit.feature")
        static let pageActions = NSToolbarItem.Identifier("cockpit.page-actions")
        static let launcher = NSToolbarItem.Identifier("cockpit.launcher")
        static let draw = NSToolbarItem.Identifier("cockpit.draw")
        static let inspector = NSToolbarItem.Identifier.toggleInspector
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let leading: [NSToolbarItem.Identifier] = surface == .main
            // New Workspace sits at the trailing edge of the sidebar's toolbar
            // region, beside the list it adds to. Past the divider it would trail
            // the window title and land against the centered controls instead.
            ? [ToolbarID.sidebar, .flexibleSpace, ToolbarID.newWorkspace, .sidebarTrackingSeparator] : []
        // The flexible space after the tracking separator keeps the pane
        // tools at the window's trailing edge while the inspector is open,
        // instead of at the inspector's leading edge.
        return leading + [.flexibleSpace, ToolbarID.feature, .flexibleSpace, ToolbarID.pageActions, .inspectorTrackingSeparator,
                          .flexibleSpace, ToolbarID.launcher, .space, ToolbarID.draw, ToolbarID.inspector]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if identifier == ToolbarID.launcher {
            let launcher: WorkspacePaneLauncher
            if flag, let existing = self.launcher {
                existing.workspace = selectedWorkspace
                launcher = existing
            } else {
                let created = WorkspacePaneLauncher(workspace: selectedWorkspace)
                created.onCreate = { [weak self] in
                    self?.refresh()
                    self?.observe()
                    self?.focusSelectedPane()
                }
                if flag { self.launcher = created }
                launcher = created
            }
            if flag, let cached = cachedLauncherItem, cached.toolbar == nil {
                return cached
            }
            let item = launcher.makeToolbarItem(identifier: identifier)
            if flag { cachedLauncherItem = item }
            return item
        }
        if flag, identifier == ToolbarID.draw, let cached = cachedDrawItem, cached.toolbar == nil {
            toolbarDraw = cached
            updateDrawingToolbarImage()
            return cached
        }
        if flag, identifier == ToolbarID.inspector, let cached = cachedInspectorItem, cached.toolbar == nil {
            return cached
        }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.target = self
        item.autovalidates = false
        item.isBordered = true
        switch identifier {
        case ToolbarID.feature:
            if flag { toolbarFeature = item }
            item.label = "Controls"
            item.view = flag ? emptyFeaturePlaceholder : NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 28))
            item.isHidden = true
        case ToolbarID.pageActions:
            if flag { toolbarPageActions = item }
            item.label = "Actions"
            item.view = flag ? emptyActionsPlaceholder : NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 28))
            item.isBordered = false
            item.isHidden = true
        case ToolbarID.sidebar:
            item.label = "Sidebar"
            item.image = PilotSymbolCache.image(named: "sidebar.left", accessibilityDescription: item.label)
            item.target = splitController
            item.action = #selector(NSSplitViewController.toggleSidebar(_:))
        case ToolbarID.newWorkspace:
            item.label = "New Workspace"
            item.image = PilotSymbolCache.image(named: "plus", accessibilityDescription: item.label)
            item.action = #selector(newToolbarWorkspace(_:))
        case ToolbarID.draw:
            if flag {
                toolbarDraw = item
                cachedDrawItem = item
            }
            item.label = "Annotate"
            item.image = isDrawingActive ? Self.drawActiveImage : Self.drawInactiveImage
            item.action = #selector(toggleToolbarDrawing(_:))
        case ToolbarID.inspector:
            if flag { cachedInspectorItem = item }
            item.label = "Inspector"
            item.image = PilotSymbolCache.image(named: "sidebar.trailing", accessibilityDescription: item.label)
            item.target = splitController
            item.action = #selector(NSSplitViewController.toggleInspector(_:))
        default: return nil
        }
        item.toolTip = item.label
        return item
    }

    /// The title while no workspace is selected: the global page's own title
    /// (a date range, say) ahead of the app name, or the app name alone.
    private func refreshGlobalWindowTitle() {
        guard isWindowLoaded, selectedWorkspace == nil else { return }
        guard surface == .main else { setWindowTitle(PilotWindowID.extendoTitle); return }
        let page = selectedGlobalMode.flatMap { globalControllers[$0] as? PilotPageTitleProviding }
        setWindowTitle(page?.pageTitle.map { $0 + " — Pilot" } ?? "Pilot", subtitle: page?.pageSubtitle ?? "")
    }

    private func setWindowTitle(_ title: String, subtitle: String = "") {
        guard let window else { return }
        if window.title != title { window.title = title }
        if window.subtitle != subtitle { window.subtitle = subtitle }
    }

    @objc private func newToolbarWorkspace(_ sender: Any?) { presentNewWorkspace() }
    @objc private func toggleToolbarDrawing(_ sender: Any?) { toggleDrawing() }

    private func refreshToolbar() {
        guard isWindowLoaded else { return }
        let showsPaneTools = selectedWorkspace != nil
        if let toolbar = window?.toolbar,
           let actionsIndex = toolbar.items.firstIndex(where: { $0.itemIdentifier == ToolbarID.pageActions }) {
            let regionStart = actionsIndex + 1
            let hasPaneTools = toolbar.items.contains { $0.itemIdentifier == ToolbarID.launcher }
            if showsPaneTools && !hasPaneTools {
                for identifier in [NSToolbarItem.Identifier.flexibleSpace, ToolbarID.launcher, .space, ToolbarID.draw, ToolbarID.inspector] {
                    toolbar.insertItem(withItemIdentifier: identifier, at: toolbar.items.count)
                }
            } else if hasPaneTools && !showsPaneTools {
                for index in (regionStart..<toolbar.items.count).reversed() { toolbar.removeItem(at: index) }
            }
            // Track the inspector divider only while it occupies horizontal space.
            // A collapsed inspector leaves the trailing tools in the content region.
            let tracksInspector = toolbar.items.dropFirst(regionStart).first?.itemIdentifier == .inspectorTrackingSeparator
            let needsTracking = showsPaneTools && selectedWorkspace?.isInspectorPresented == true && inspectorController != nil
            if needsTracking && !tracksInspector {
                toolbar.insertItem(withItemIdentifier: .inspectorTrackingSeparator, at: regionStart)
            } else if tracksInspector && !needsTracking {
                toolbar.removeItem(at: regionStart)
            }
        }
        if launcher?.workspace !== selectedWorkspace { launcher?.workspace = selectedWorkspace }
        let pane = selectedPane.flatMap { $0.isCollapsed ? nil : $0 }
        let mode = selectedGlobalMode
        if pane?.id != lastToolbarPaneID || pane?.kind != lastToolbarKind || mode != lastToolbarGlobalMode {
            lastToolbarPaneID = pane?.id; lastToolbarKind = pane?.kind
            lastToolbarGlobalMode = mode
            let page = mode.flatMap { globalControllers[$0] as? PilotPageToolbarProviding }
            let feature = page?.pageToolbarView ?? pane.flatMap { featureToolbarFactory?($0) }
            toolbarFeature?.view = feature ?? emptyFeaturePlaceholder
            // Grouped toolbars draw their own capsules; a shared bezel would merge them.
            toolbarFeature?.isBordered = !(feature is PilotSelfBezeledToolbar)
            toolbarFeature?.isEnabled = feature != nil
            // A page with only trailing actions supplies an empty group.
            toolbarFeature?.isHidden = feature == nil || (feature as? PilotToolbarGroups)?.arrangedSubviews.isEmpty == true
            toolbarFeature?.visibilityPriority = page == nil ? .standard : .high
            let actions = page?.pageToolbarTrailingView
            toolbarPageActions?.view = actions ?? emptyActionsPlaceholder
            toolbarPageActions?.isEnabled = actions != nil
            toolbarPageActions?.isHidden = actions == nil
            toolbarPageActions?.visibilityPriority = .high
        }
    }

    private func updateDrawingToolbarImage() {
        let target = isDrawingActive ? Self.drawActiveImage : Self.drawInactiveImage
        if toolbarDraw?.image !== target {
            toolbarDraw?.image = target
        }
    }

    private func installNotesKeyMonitor() {
        guard surface == .main, notesKeyMonitor == nil else { return }
        notesKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.window?.isKeyWindow == true,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
                  event.charactersIgnoringModifiers == "0",
                  self.store.isSidebarFeatureVisible(.notes) else { return event }
            self.store.toggleNotesMode(); self.refresh(); return nil
        }
    }

}

@MainActor
private final class PilotSplitViewController: NSSplitViewController {
    var onToggleInspector: (() -> Void)?

    // AppKit retargets the standard inspector toolbar item to its owning
    // split controller. Keep that native action tied to workspace persistence.
    override func toggleInspector(_ sender: Any?) { onToggleInspector?() }
}

@MainActor
private final class PilotWindowBodyController: NSViewController {
    private weak var content: NSViewController?
    private var retainedControllers: Set<ObjectIdentifier> = []
    private let contentHost = NSView()
    override func loadView() {
        // Native sidebar/inspector items own their glass. Keep live content
        // crisp and let split-view geometry reclaim collapsed columns directly.
        view = NSView()
        pinToSafeArea(contentHost, in: view)
    }
    func setContent(_ controller: NSViewController, retainWhileHidden: Bool = false) {
        loadViewIfNeeded()
        if retainWhileHidden { retainedControllers.insert(ObjectIdentifier(controller)) }
        guard content !== controller else { return }
        let replacingContent = content != nil
        if contentHost.bounds.isEmpty { view.layoutSubtreeIfNeeded() }
        if let old = content {
            if retainedControllers.contains(ObjectIdentifier(old)) {
                if let responder = view.window?.firstResponder as? NSView {
                    let fieldOwner = (responder as? NSTextView)?.delegate as? NSView
                    if responder.isDescendant(of: old.view) || fieldOwner?.isDescendant(of: old.view) == true {
                        view.window?.makeFirstResponder(nil)
                    }
                }
                old.view.isHidden = true
                // Cached pages keep their layout graph, but do not resize with
                // an unseen window. Their presentation subscriptions are paused
                // by the window controller before switching content.
                old.view.autoresizingMask = []
            } else {
                old.view.removeFromSuperview()
                old.removeFromParent()
            }
        }
        if controller.parent !== self {
            controller.view.removeFromSuperview()
            controller.removeFromParent()
            addChild(controller)
        }
        controller.view.frame = contentHost.bounds
        controller.view.autoresizingMask = [.width, .height]
        if controller.view.superview !== contentHost {
            contentHost.addSubview(controller.view, positioned: .below, relativeTo: nil)
        }
        controller.view.isHidden = false
        content = controller
        if replacingContent { PilotMotion.reveal(controller.view) }
    }
    func release(_ controller: NSViewController) {
        retainedControllers.remove(ObjectIdentifier(controller))
        guard content !== controller else { return }
        controller.view.removeFromSuperview()
        controller.removeFromParent()
    }

}

@MainActor
private final class PilotSidebarContainer: NSViewController {
    let sidebar: WorkspaceSidebarViewController
    let statusBar: PilotStatusBar
    init(store: WorkspaceStore, defaults: UserDefaults, isLive: Bool) {
        sidebar = WorkspaceSidebarViewController(store: store, defaults: defaults, isLive: isLive)
        statusBar = PilotStatusBar(isLive: isLive)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }
    override func loadView() {
        view = PilotPanelView()
        addChild(sidebar)
        let guide = view.safeAreaLayoutGuide
        let inset = PilotPageLayout.pageInsets.bottom
        sidebar.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(sidebar.view)
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusBar)
        NSLayoutConstraint.activate([
            sidebar.view.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            sidebar.view.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            sidebar.view.topAnchor.constraint(equalTo: guide.topAnchor),
            sidebar.view.bottomAnchor.constraint(equalTo: statusBar.topAnchor, constant: -inset),
            statusBar.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: inset),
            statusBar.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -inset),
            statusBar.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -inset),
            statusBar.heightAnchor.constraint(equalToConstant: PilotStatusBar.height),
        ])
    }
}

@MainActor
private func pinToSafeArea(_ child: NSView, in parent: NSView) {
    parent.addSubview(child)
    child.translatesAutoresizingMaskIntoConstraints = false
    let guide = parent.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
        child.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
        child.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
        child.topAnchor.constraint(equalTo: guide.topAnchor),
        child.bottomAnchor.constraint(equalTo: guide.bottomAnchor)
    ])
}

@MainActor
private final class PilotStatusBar: NSView {
    static let height: CGFloat = 42
    var statusItems: [PilotConnectionStatus] = [] { didSet { if oldValue != statusItems { rebuild() } } }
    var isRecording = false { didSet { if oldValue != isRecording { rebuild() } } }
    private var stack: NSStackView?
    private weak var awakeButton: NSView?
    private let surface = PilotGlassView(content: NSView(), cornerRadius: PilotStatusBar.height / 2)
    private var popover: NSPopover?
    private var awakeObservation: PilotObservation?
    private let isLive: Bool
    private var awakeController: AwakeSessionController? { isLive ? .shared : nil }

    init(isLive: Bool) {
        self.isLive = isLive
        super.init(frame: .zero)
        setAccessibilityIdentifier("sidebar.status-footer")
        shellPin(surface, to: self)
        rebuild()
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            if awakeObservation == nil { awakeObservation = PilotObservation(owner: self) { owner in _ = owner.awakeController?.isEnabled; owner.rebuild() } }
            awakeObservation?.start()
        } else { stop() }
    }
    func start() { awakeObservation?.start() }
    func stop() { awakeObservation?.stop(); popover?.close() }
    private func rebuild() {
        stack?.removeFromSuperview()
        let microphoneLabel = isRecording ? "Microphone recording" : "Microphone idle"
        let mic = ShellActionButton("", symbol: isRecording ? "waveform.circle.fill" : "waveform", perform: {})
        mic.perform = { [weak self, weak mic] in
            guard let self, let mic else { return }
            let controller = NSViewController()
            let content = shellStack([shellLabel("Microphone"), shellLabel(self.isRecording ? "Recording" : "Idle", secondary: true)])
            content.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
            content.setAccessibilityIdentifier("sidebar.microphone-popover")
            controller.view = content
            controller.preferredContentSize = NSSize(width: 220, height: 90)
            self.showPopover(from: mic, controller: controller)
        }
        mic.isBordered = false
        mic.contentTintColor = isRecording ? .systemRed : .secondaryLabelColor
        mic.toolTip = microphoneLabel
        mic.setAccessibilityLabel(microphoneLabel)
        mic.setAccessibilityIdentifier("sidebar.microphone-status")
        let awake = ShellActionButton("", symbol: "cup.and.heat.waves") { [weak self] in self?.showAwake() }
        awake.isBordered = false
        awake.isEnabled = isLive
        awake.contentTintColor = awakeController?.isEnabled == true ? .systemGreen : .secondaryLabelColor
        awake.toolTip = "Keep Awake"
        awake.setAccessibilityLabel("Keep Awake")
        awake.setAccessibilityIdentifier("sidebar.keep-awake-status")
        awakeButton = awake
        let local: [NSView] = [mic, awake]
        var devices: [NSView] = []
        for item in statusItems {
            let button = ShellActionButton("", symbol: item.symbol, perform: {})
            button.perform = { [weak self, weak button] in
                guard let self, let button else { return }
                self.showPopover(from: button, controller: self.statusController(item))
            }
            button.contentTintColor = item.isConnected ? .systemGreen : .secondaryLabelColor
            button.isBordered = false
            button.toolTip = item.name
            button.setAccessibilityLabel(item.name + ", " + (item.isConnected ? "connected" : "not connected"))
            devices.append(button)
        }
        for control in local + devices { control.widthAnchor.constraint(equalToConstant: 22).isActive = true }
        // This Mac's controls lead; paired companion devices trail.
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = shellStack([shellStack(local, orientation: .horizontal, spacing: 3), spacer,
                                shellStack(devices, orientation: .horizontal, spacing: 3)],
                               orientation: .horizontal, spacing: 8)
        stack.distribution = .fill
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        self.stack = stack
        shellPin(stack, to: surface.content)
    }
    private func statusController(_ item: PilotConnectionStatus) -> NSViewController {
        if let fleet = item.fleet { return DroneFleetStatusPopover(store: fleet) }
        let controller = NSViewController()
        let stack = shellStack([shellLabel(item.name), shellLabel(item.isConnected ? "Connected" : "Not connected", secondary: true), shellLabel(item.detail ?? "", secondary: true)])
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        controller.view = stack
        controller.preferredContentSize = NSSize(width: 280, height: 100)
        return controller
    }
    private func showAwake() {
        guard isLive, let button = awakeButton else { return }
        showPopover(from: button, controller: AwakeSessionDetailsViewController())
    }
    private func showPopover(from view: NSView, controller: NSViewController) {
        popover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        self.popover = popover
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
    }
}

@MainActor
private final class AwakeSessionDetailsViewController: NSViewController {
    private let controller = AwakeSessionController.shared
    private var observation: PilotObservation?
    private let status = shellLabel("", secondary: true)
    private let error = shellLabel("", secondary: true)
    private var checks: [NSButton] = []
    override func loadView() {
        let titles = ["Keep Awake", "Allow display sleep", "Allow system sleep when display is closed", "Allow screen saver after 45m of inactivity"]
        checks = titles.enumerated().map { index, title in
            let checkbox = NSButton(checkboxWithTitle: title, target: self, action: #selector(change(_:)))
            checkbox.tag = index
            return checkbox
        }
        let stack = shellStack([checks[0], status] + Array(checks.dropFirst()) + [error], spacing: 12)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        view = stack
        preferredContentSize = NSSize(width: 370, height: 220)
        observation = PilotObservation(owner: self) { owner in owner.refresh() }
    }
    override func viewDidAppear() { super.viewDidAppear(); observation?.start() }
    override func viewDidDisappear() { super.viewDidDisappear(); observation?.stop() }
    private func refresh() {
        let values = [controller.isEnabled, controller.allowDisplaySleep, controller.allowSystemSleepWhenDisplayClosed, controller.allowScreenSaverAfter45Minutes]
        for (index, value) in values.enumerated() { checks[index].state = value ? .on : .off }
        status.stringValue = controller.sessionStatus
        error.stringValue = controller.assertionError ?? ""
        error.isHidden = controller.assertionError == nil
    }
    @objc private func change(_ sender: NSButton) {
        let value = sender.state == .on
        switch sender.tag {
        case 0: controller.isEnabled = value
        case 1: controller.allowDisplaySleep = value
        case 2: controller.allowSystemSleepWhenDisplayClosed = value
        default: controller.allowScreenSaverAfter45Minutes = value
        }
    }
}

@MainActor
final class WorkspaceChooserView: NSView {
    private let heading = PilotUI.label("", role: .sectionTitle)
    private let list = NewTabPageView()
    private let hint = PilotUI.label("", size: 11, color: .tertiaryLabelColor)
    override var isFlipped: Bool { true }

    init(targets: [PinnedQuickJumpTarget], hasWorkspaces: Bool, activate: @escaping (NewTabRow) -> Void) {
        super.init(frame: .zero)
        heading.stringValue = hasWorkspaces ? "Select a Workspace" : "No Workspaces"
        heading.alignment = .center
        hint.alignment = .center
        hint.stringValue = targets.isEmpty ? (hasWorkspaces ? "Select a workspace in the sidebar." : "") : "Press ⌘ and a number to choose"
        var rows = targets.map { target in
            let shortcut = target.shortcutNumber <= PinnedQuickJumpTarget.highestShortcutNumber ? "⌘\(target.shortcutNumber)" : nil
            return NewTabRow(id: target.id.uuidString, title: target.name, symbol: "folder",
                             shortcut: shortcut, action: .selectWorkspace(target.id))
        }
        if !hasWorkspaces {
            rows.append(NewTabRow(id: "create-workspace", title: "New Workspace…", symbol: "folder.badge.plus", action: .createWorkspace))
        }
        list.update(rows: rows, message: nil, highlightedID: nil)
        list.onHover = { [weak list] id in list?.setHighlight(id) }
        list.onActivate = activate
        [heading, list, hint].forEach(addSubview)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        PilotCardStyle.fillColor.setFill()
        dirtyRect.fill()
    }

    override func layout() {
        super.layout()
        let width = PilotChooserLayout.width(in: bounds.width)
        let left = (bounds.width - width) / 2
        let titleHeight = heading.intrinsicContentSize.height
        let footerHeight = hint.stringValue.isEmpty ? 0 : hint.intrinsicContentSize.height + 16
        let chrome = titleHeight + 20 + footerHeight
        let height = min(list.preferredHeight(width: width), max(0, bounds.height - 24 - chrome))
        let top = max(12, (bounds.height - chrome - height) / 2)
        heading.frame = NSRect(x: left, y: top, width: width, height: titleHeight)
        // Full width: the list centers its rows and keeps its scroller at the pane edge.
        list.frame = NSRect(x: 0, y: heading.frame.maxY + 20, width: bounds.width, height: height)
        hint.frame = NSRect(x: left, y: list.frame.maxY + 16, width: width, height: max(0, footerHeight - 16))
    }
}
