import SwiftUI
import UIKit

/// Starts peer discovery/connection immediately at launch off `@MainActor`,
/// strictly gated on `isProtectedDataAvailable` so locked-device wakes never
/// touch or poison Keychain (#560).
@MainActor
final class CopilotLaunchPrewarmer {
    private let isProtectedDataAvailable: @MainActor () -> Bool
    private let notificationCenter: NotificationCenter
    private let startLink: @MainActor () -> Void
    private var protectedDataObserver: (any NSObjectProtocol)?
    private(set) var didStart = false

    init(
        isProtectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
        notificationCenter: NotificationCenter = .default,
        startLink: @escaping @MainActor () -> Void
    ) {
        self.isProtectedDataAvailable = isProtectedDataAvailable
        self.notificationCenter = notificationCenter
        self.startLink = startLink
    }

    isolated deinit {
        if let observer = protectedDataObserver {
            notificationCenter.removeObserver(observer)
        }
    }

    func startIfAllowed() {
        guard !didStart else { return }
        if isProtectedDataAvailable() {
            didStart = true
            if let observer = protectedDataObserver {
                notificationCenter.removeObserver(observer)
                protectedDataObserver = nil
            }
            startLink()
            return
        }
        guard protectedDataObserver == nil else { return }
        protectedDataObserver = notificationCenter.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.startIfAllowed()
            }
        }
    }
}

@main
final class CopilotAppDelegate: UIResponder, UIApplicationDelegate {
    /// The paired, encrypted link to Pilot. One per process: FrameLink is
    /// one-to-one, so every scene shares it. Mirroring is disabled before the
    /// link ever starts.
    static let link = MirrorModel(wantsMirroring: false)
    static let store = CopilotStore(
        link: link,
        deferInitialCacheLoad: true,
        persistenceDebounce: .milliseconds(300)
    )
    static let launchPrewarmer = CopilotLaunchPrewarmer {
        link.start()
    }
    private static var didStartAfterFirstFrame = false

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        StartupBenchmarkProbe.shared.mark("did_finish_launching")
        if !Self.link.isDemoMode {
            // `MirrorModel.start()` creates `FrameReceiver` off `@MainActor`,
            // overlapping peer discovery with window setup once unlocked.
            Self.launchPrewarmer.startIfAllowed()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(restoreWindowIfNeeded),
                                               name: UIScene.willEnterForegroundNotification, object: nil)
        return true
    }

    /// An upgrade from the SwiftUI app can restore a saved scene with its
    /// previous delegate. UIKit skips configurationForConnecting on restore,
    /// leaving that session without a window for the new split controller.
    @objc private func restoreWindowIfNeeded(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene,
              scene.session.role == .windowApplication,
              !(scene.delegate is CopilotSceneDelegate),
              !scene.windows.contains(where: { $0.rootViewController != nil }) else { return }
        let delegate = CopilotSceneDelegate()
        scene.delegate = delegate
        delegate.installWindow(in: scene)
    }

    /// Starts cached state hydration and ensures the encrypted Pilot link is
    /// started (if not already pre-warmed at launch) after the first frame commits.
    static func startAfterFirstFrame() {
        guard !didStartAfterFirstFrame else { return }
        didStartAfterFirstFrame = true
        store.loadCachedStateIfNeeded()
        if link.isDemoMode {
            link.start()
        } else {
            launchPrewarmer.startIfAllowed()
        }
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Copilot", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = CopilotSceneDelegate.self
        return configuration
    }
}

final class CopilotSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var root: CopilotSplitViewController?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        installWindow(in: scene)
        if let url = connectionOptions.urlContexts.first?.url { root?.open(url) }
    }

    fileprivate func installWindow(in scene: UIWindowScene) {
        let store = CopilotAppDelegate.store
        StartupBenchmarkProbe.shared.mark("store_ready")
        let root = CopilotSplitViewController(store: store)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window
        self.root = root
        StartupBenchmarkProbe.shared.mark("window_created")
        StartupBenchmarkProbe.shared.markFirstFrame(app: "Copilot")
        DispatchQueue.main.async {
            CopilotAppDelegate.startAfterFirstFrame()
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        root?.open(url)
    }

    func sceneWillResignActive(_ scene: UIScene) {
        CopilotAppDelegate.store.flushPersistence()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        CopilotAppDelegate.store.flushPersistence()
    }
}

/// Sidebar | workspace | inspector. The sidebar and inspector show and hide
/// on their own here; Pilot's columns are not involved.
@MainActor
final class CopilotSplitViewController: UISplitViewController, UISplitViewControllerDelegate {
    private let store: CopilotStore
    private let sidebar: CopilotSidebarViewController
    private let workspace: CopilotWorkspaceViewController
    private let inspector: CopilotInspectorViewController
    private var hasCompactController = false
    private var hasAppliedInitialInspectorVisibility = false
    private var presentedPairingRequestID: UUID?
    private var observer: (any NSObjectProtocol)?

    private static let inspectorVisibleKey = "kneeboard.inspectorVisible"

    init(store: CopilotStore) {
        self.store = store
        sidebar = CopilotSidebarViewController(store: store)
        workspace = CopilotWorkspaceViewController(store: store)
        inspector = CopilotInspectorViewController(store: store)
        super.init(style: .doubleColumn)
        delegate = self
        preferredDisplayMode = .oneBesideSecondary
        preferredSplitBehavior = .tile
        minimumPrimaryColumnWidth = 240
        maximumPrimaryColumnWidth = 380
        minimumInspectorColumnWidth = 300
        maximumInspectorColumnWidth = 440
        preferredInspectorColumnWidth = 340
        setViewController(UINavigationController(rootViewController: sidebar), for: .primary)
        setViewController(UINavigationController(rootViewController: workspace), for: .secondary)
        setViewController(UINavigationController(rootViewController: inspector), for: .inspector)
        // Configure initial inspector visibility before first layout rather
        // than triggering a second layout pass in viewDidAppear.
        if Self.wantsInspectorVisible {
            show(.inspector)
        }
        workspace.onToggleInspector = { [weak self] in self?.toggleInspector() }
        sidebar.onPresentSettings = { [weak self] in self?.presentSettings() }
        sidebar.onPresentDashboard = { [weak self] in self?.presentDashboard(.actions) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    isolated deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private static var wantsInspectorVisible: Bool {
        UserDefaults.standard.object(forKey: inspectorVisibleKey) as? Bool ?? true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "kneeboard.root"
        if traitCollection.horizontalSizeClass == .compact || isCollapsed {
            installCompactViewControllerIfNeeded()
        }
        observer = NotificationCenter.default.addObserver(forName: CopilotStore.didChange, object: store, queue: .main) { [weak self] notification in
            let changes = CopilotStore.changes(from: notification)
            MainActor.assumeIsolated { self?.storeChanged(changes) }
        }
        storeChanged([.appearance, .pairing])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if traitCollection.horizontalSizeClass == .compact || isCollapsed {
            installCompactViewControllerIfNeeded()
        }
        if !hasAppliedInitialInspectorVisibility {
            hasAppliedInitialInspectorVisibility = true
            if Self.wantsInspectorVisible, !isCollapsed, !isInspectorVisible {
                show(.inspector)
            }
        }
        applyAppearance()
        applyInspectorVisibility()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncInspectorVisibility()
        if store.link.pairingRequest != nil {
            presentPairingRequestIfNeeded()
        }
    }

    override func willTransition(to newCollection: UITraitCollection, with coordinator: any UIViewControllerTransitionCoordinator) {
        if newCollection.horizontalSizeClass == .compact {
            installCompactViewControllerIfNeeded()
        }
        super.willTransition(to: newCollection, with: coordinator)
    }

    var isInspectorVisible: Bool { !isCollapsed && viewController(for: .inspector)?.viewIfLoaded?.window != nil }

    /// Lazily builds the compact sidebar navigation stack only when the scene
    /// actually enters a compact width, avoiding an unused VC hierarchy on
    /// regular full-screen iPad launches.
    private func installCompactViewControllerIfNeeded() {
        guard !hasCompactController else { return }
        hasCompactController = true
        let compactSidebar = CopilotSidebarViewController(store: store, isCompact: true)
        compactSidebar.onPresentSettings = { [weak self] in self?.presentSettings() }
        compactSidebar.onPresentDashboard = { [weak self] in self?.presentDashboard(.actions) }
        setViewController(UINavigationController(rootViewController: compactSidebar), for: .compact)
    }

    private func toggleInspector() {
        let show = !isInspectorVisible
        UserDefaults.standard.set(show, forKey: Self.inspectorVisibleKey)
        if show { self.show(.inspector) } else { hide(.inspector) }
        syncInspectorVisibility()
    }

    /// Tells the store once the column transition has settled.
    private func syncInspectorVisibility() {
        guard let coordinator = transitionCoordinator else { applyInspectorVisibility(); return }
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.applyInspectorVisibility() }
    }

    private func applyInspectorVisibility() {
        // The inspector reports its own visibility to the store as it
        // appears and disappears; this only keeps the toolbar button honest.
        workspace.setInspectorVisible(isInspectorVisible)
    }

    func splitViewController(
        _ svc: UISplitViewController,
        topColumnForCollapsingToProposedTopColumn proposedTopColumn: UISplitViewController.Column
    ) -> UISplitViewController.Column {
        installCompactViewControllerIfNeeded()
        return proposedTopColumn
    }

    func splitViewController(_ svc: UISplitViewController, didShow column: UISplitViewController.Column) {
        if column == .inspector { applyInspectorVisibility() }
    }

    func splitViewController(_ svc: UISplitViewController, didHide column: UISplitViewController.Column) {
        if column == .inspector { applyInspectorVisibility() }
    }

    func splitViewControllerDidCollapse(_ svc: UISplitViewController) { applyInspectorVisibility() }
    func splitViewControllerDidExpand(_ svc: UISplitViewController) { applyInspectorVisibility() }

    private func storeChanged(_ changes: CopilotStore.Change) {
        if changes.contains(.appearance) {
            applyAppearance()
        }
        if changes.contains(.pairing) {
            presentPairingRequestIfNeeded()
        }
    }

    private func applyAppearance() {
        // While connected, follow Pilot's light or dark appearance.
        let style: UIUserInterfaceStyle = switch store.link.pilotColorScheme {
        case .dark?: .dark
        case .light?: .light
        default: .unspecified
        }
        if view.window?.overrideUserInterfaceStyle != style {
            view.window?.overrideUserInterfaceStyle = style
        }
    }

    // MARK: - Pairing

    /// First contact or a changed key needs an explicit decision on the
    /// fingerprint; dismissing the alert any other way rejects.
    private func presentPairingRequestIfNeeded() {
        guard let request = store.link.pairingRequest else {
            if presentedPairingRequestID != nil, presentedViewController is UIAlertController { dismiss(animated: true) }
            presentedPairingRequestID = nil
            return
        }
        guard presentedPairingRequestID != request.id, view.window != nil else { return }
        if let presentedViewController { presentedViewController.dismiss(animated: false) }
        presentedPairingRequestID = request.id
        let alert = UIAlertController(
            title: request.isKeyChange ? "Trust New Pilot Identity?" : "Pair with Pilot?",
            message: "Verify this fingerprint on Pilot before approving:\n\n\(request.fingerprint)",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Reject", style: .cancel) { [store] _ in
            store.link.resolvePairingRequest(approved: false)
        })
        alert.addAction(UIAlertAction(title: request.isKeyChange ? "Trust New Key" : "Pair", style: .default) { [store] _ in
            store.link.resolvePairingRequest(approved: true)
        })
        alert.view.accessibilityIdentifier = "kneeboard.pairing"
        present(alert, animated: true)
    }

    // MARK: - Sheets and links

    /// `kneeboard://actions|usage|runners`, from the widgets and Live Activities.
    func open(_ url: URL) {
        guard let route = CopilotDashboardRoute(url: url) else { return }
        presentDashboard(route.family)
    }

    private func presentSettings() {
        let settings = UIHostingController(rootView: SettingsScreen())
        // Copilot shows just the About section. Leave the full form sheet
        // available for accessibility sizes, where values may wrap.
        if !traitCollection.preferredContentSizeCategory.isAccessibilityCategory {
            let height = UIFontMetrics.default.scaledValue(for: 300, compatibleWith: traitCollection)
            settings.preferredContentSize = CGSize(width: 480, height: max(300, height))
        }
        presentSheet(settings)
    }

    private func presentDashboard(_ family: DashboardFamily) {
        presentSheet(UIHostingController(rootView: CopilotDashboardSheet(link: store.link, family: family)))
    }

    private func presentSheet(_ controller: UIViewController) {
        guard store.link.pairingRequest == nil else { return }
        if let presentedViewController { presentedViewController.dismiss(animated: false) }
        controller.modalPresentationStyle = .formSheet
        present(controller, animated: true)
    }
}

/// Hosts the widget and Live Activity dashboards, which stay SwiftUI because
/// they share their views with the widget extension.
private struct CopilotDashboardSheet: View {
    let link: MirrorModel
    @State var family: DashboardFamily

    var body: some View {
        CopilotDashboardView(mirror: link, selectedFamily: $family)
    }
}
