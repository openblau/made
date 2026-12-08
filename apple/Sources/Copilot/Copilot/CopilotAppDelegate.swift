import SwiftUI
import UIKit

@main
final class CopilotAppDelegate: UIResponder, UIApplicationDelegate {
    /// The paired, encrypted link to Pilot. One per process: FrameLink is
    /// one-to-one, so every scene shares it.
    static let link = MirrorModel()
    static let store = CopilotStore(link: link)

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        StartupBenchmarkProbe.shared.mark("did_finish_launching")
        Self.link.start()
        return true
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
        if let url = connectionOptions.urlContexts.first?.url { root.open(url) }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        root?.open(url)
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
    private var presentedPairingRequestID: UUID?
    private var observer: NSObjectProtocol?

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
        // A compact window shows one column at a time, starting on the list.
        setViewController(UINavigationController(rootViewController: CopilotSidebarViewController(store: store, isCompact: true)),
                          for: .compact)
        workspace.onToggleInspector = { [weak self] in self?.toggleInspector() }
        sidebar.onPresentSettings = { [weak self] in self?.presentSettings() }
        sidebar.onPresentDashboard = { [weak self] in self?.presentDashboard(.actions) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.accessibilityIdentifier = "kneeboard.root"
        observer = NotificationCenter.default.addObserver(forName: CopilotStore.didChange, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.storeChanged() }
        }
        storeChanged()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let wantsInspector = UserDefaults.standard.object(forKey: Self.inspectorVisibleKey) as? Bool ?? true
        if wantsInspector, !isCollapsed { show(.inspector) }
        syncInspectorVisibility()
        storeChanged()
    }

    var isInspectorVisible: Bool { !isCollapsed && viewController(for: .inspector)?.viewIfLoaded?.window != nil }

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

    func splitViewController(_ svc: UISplitViewController, didShow column: UISplitViewController.Column) {
        if column == .inspector { applyInspectorVisibility() }
    }

    func splitViewController(_ svc: UISplitViewController, didHide column: UISplitViewController.Column) {
        if column == .inspector { applyInspectorVisibility() }
    }

    func splitViewControllerDidCollapse(_ svc: UISplitViewController) { applyInspectorVisibility() }
    func splitViewControllerDidExpand(_ svc: UISplitViewController) { applyInspectorVisibility() }

    private func storeChanged() {
        // While connected, follow Pilot's light or dark appearance.
        let style: UIUserInterfaceStyle = switch store.link.pilotColorScheme {
        case .dark?: .dark
        case .light?: .light
        default: .unspecified
        }
        if view.window?.overrideUserInterfaceStyle != style { view.window?.overrideUserInterfaceStyle = style }
        presentPairingRequestIfNeeded()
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
        presentSheet(UIHostingController(rootView: SettingsScreen()))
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
