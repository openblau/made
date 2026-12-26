import AppKit
@testable import Pilot

/// The same split view, sidebar, toolbar, inspector and pane slots as Pilot.
/// Only engine contents and service responses are fixtures. Keep the shell
/// inactive so capture cannot start a terminal, poll git, or connect to a peer.
@MainActor
final class SnapshotWorkbench {
    let shell: PilotWindowController
    let window: NSWindow
    let view: NSView

    init(scene: SnapshotScene, fixtures: SnapshotFixtures, size: NSSize = NSSize(width: 1440, height: 960),
         appearance: NSAppearance.Name = .aqua) throws {
        // Each window installs its toolbar during initialization. Seed its
        // selection before AppKit asks for items from the shared fixture store.
        let selection: SidebarSelection
        if let page = scene.selection {
            selection = page
            if let feature = SidebarFeature(page) { fixtures.workspace.enterMode(feature) }
        } else {
            guard let workspace = fixtures.workspace.workspaces.first(where: { $0.name == scene.title }) else {
                throw SnapshotError.renderFailed("Missing workspace for \(scene.rawValue)")
            }
            Self.preparePanes(scene, in: workspace)
            selection = .workspace(workspace.id)
            fixtures.workspace.selectWorkspace(workspace.id)
        }
        if scene == .activity, let workspace = fixtures.workspace.selectedWorkspace {
            let observations = workspace.sortedPanes.enumerated().map { index, pane in
                AgentJobObservation(paneID: pane.id, workspaceID: workspace.id, title: index == 0 ? "Run Orbit tests" : "Review changes",
                                    agentName: index == 0 ? "Drone" : "Claude", signal: index == 0 ? .working : .blocked("Review requested"))
            }
            fixtures.workspace.agentJobs.ingest(observations, focusedPaneID: nil)
        }
        shell = PilotWindowController(
            store: fixtures.workspace, extensionController: ExtensionWorkspaceController(modelContext: fixtures.container.mainContext),
            surface: .main, defaults: fixtures.defaults, isLive: false, paneCache: PilotPaneControllerCache(),
            paneFactory: { pane, _ in Self.paneController(pane, scene: scene) },
            globalFactory: { Self.page($0, fixtures: fixtures) })
        guard let window = shell.window, let frame = window.contentView?.superview else {
            throw SnapshotError.renderFailed("Missing Pilot window")
        }
        self.window = window
        view = frame
        window.appearance = NSAppearance(named: appearance)
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
        window.ignoresMouseEvents = true
        shell.inspectorFactory = { workspace in
            InspectorViewController(workspace: workspace, usageStore: fixtures.usage,
                                    gitStore: fixtures.repository, tasksStore: fixtures.tasks,
                                    defaults: fixtures.defaults, isLive: false)
        }
        // Mount the destination before installing toolbar providers. Their
        // didSet refreshes must not rebuild the previous scene's toolbar.
        shell.select(selection)
        shell.featureToolbarFactory = { [weak shell] pane in
            if pane.kind == .browser, let state = pane.browserState { return BrowserToolbarView(state: state) }
            if pane.kind == .terminal { return TerminalFastCommandToolbarView(pane: pane) }
            if pane.kind == .agentChat { return (shell?.paneController(for: pane) as? AgentChatPaneViewController)?.makeToolbarView() }
            return nil
        }
        frame.layoutSubtreeIfNeeded()
    }

    func close() {
        window.toolbar = nil
        window.close()
        shell.paneCache.closeAll()
    }

    private static func preparePanes(_ scene: SnapshotScene, in workspace: Workspace) {
        let kinds: [PaneKind] = switch scene {
        case .editor: [.editor, .terminal]
        case .browser: [.terminal, .browser]
        case .device: [.browser, .device]
        default: [.terminal, .terminal]
        }
        if workspace.sortedPanes.map(\.kind) != kinds {
            workspace.panes = kinds.enumerated().map { index, kind in
                let pane = Pane(kind: kind, sortOrder: index)
                pane.browserState?.title = "Orbit"
                pane.browserState?.urlText = "http://localhost:3000"
                pane.editorState?.filePath = "Sources/Projects.swift"
                return pane
            }
        }
        let panes = workspace.sortedPanes
        workspace.selectedPaneID = panes.first(where: { $0.kind == .browser })?.id ?? panes.first?.id
        workspace.frontmostTerminalPaneID = panes.first(where: { $0.kind == .terminal })?.id
        workspace.isInspectorPresented = scene.inspector != nil
        workspace.inspectorTab = scene.inspector ?? .actions
    }

    static func paneController(_ pane: Pane, scene: SnapshotScene) -> NSViewController {
        let controller = NSViewController()
        switch pane.kind {
        case .browser: controller.view = SnapshotWebPreview()
        case .editor: controller.view = SnapshotCode()
        case .device: controller.view = SnapshotDevice()
        default:
            let variant: SnapshotTerminal.Variant = scene == .editor ? .tests : pane.sortOrder == 0 ? .agent : .review
            controller.view = SnapshotTerminal(variant: variant)
        }
        return controller
    }

    private static func page(_ selection: SidebarSelection, fixtures: SnapshotFixtures) -> NSViewController? {
        switch selection {
        case .notes: return NotesViewController(store: fixtures.workspace, defaults: fixtures.defaults)
        case .docker: return DockerViewController(store: fixtures.docker, isLive: false)
        case .runners:
            fixtures.defaults.set("cards", forKey: "runners.layout")
            return RunnersViewController(store: fixtures.runners, defaults: fixtures.defaults, isLive: false)
        case .activity:
            return WorkspaceSidebarViewController(store: fixtures.workspace, defaults: fixtures.defaults, isLive: false, activityOnly: true)
        case .mockups:
            let studio = MockupsViewController(defaults: fixtures.defaults)
            studio.document.background = .gradient(MockupGradient.presets[5])
            studio.document.selectLayout(.angled)
            studio.document.screenshot = mockupScreen()
            return studio
        case .remoteDesktop:
            let controller = NSViewController()
            controller.view = SnapshotRemoteDesktop()
            return controller
        case .agenticUse:
            let range = NSSegmentedControl(labels: ["24h", "7d", "30d", "90d", "All"], trackingMode: .selectOne,
                                           target: nil, action: nil)
            range.selectedSegment = 2
            range.applyPilotGlassStyle()
            let header = SnapshotUI.stack(.horizontal, [
                SnapshotUI.label("Sep 24 – Oct 23", size: 12, weight: .medium, color: .secondaryLabelColor),
                SnapshotUI.spacer(), range,
            ], padding: 12)
            header.heightAnchor.constraint(equalToConstant: 44).isActive = true
            let dashboard = AgenticUseDashboard(snapshot: fixtures.history, pricingStatus: "Pricing reviewed Oct 23, 2026")
            let scroll = SnapshotDashboardScrollView(dashboard: dashboard)
            let content = SnapshotUI.stack(.vertical, [header, scroll], spacing: 0)
            SnapshotUI.expand([header, scroll], in: content)
            let controller = NSViewController()
            controller.view = NSView()
            SnapshotUI.pin(content, in: controller.view)
            return controller
        default: return nil
        }
    }

    private static func mockupScreen() -> NSImage? {
        let bounds = NSRect(x: 0, y: 0, width: 390, height: 844)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        let screen = SnapshotBackgroundView(color: .textBackgroundColor)
        window.contentView = screen
        let preview = SnapshotWebPreview(compact: true)
        preview.frame = bounds.insetBy(dx: 0, dy: 48)
        screen.addSubview(preview)
        screen.layoutSubtreeIfNeeded()
        guard let bitmap = screen.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        screen.cacheDisplay(in: bounds, to: bitmap)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(bitmap)
        return image
    }
}

/// Match the production analytics document sizing while keeping the capture's
/// date range and data deterministic.
final class SnapshotDashboardScrollView: NSScrollView {
    let dashboard: AgenticUseDashboard

    init(dashboard: AgenticUseDashboard) {
        self.dashboard = dashboard
        super.init(frame: .zero)
        hasVerticalScroller = true
        drawsBackground = false
        documentView = dashboard
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let width = contentSize.width
        dashboard.setFrameSize(NSSize(width: width, height: dashboard.contentHeight(for: width)))
        dashboard.needsLayout = true
    }
}
