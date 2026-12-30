import AppKit
import OSLog
import Sparkle
import SwiftData
import UserNotifications

/// Services and persistent sessions outlive their native windows.
@MainActor
final class PilotApp {
    private static let cachedHostDisplayNameKey = "pilot.cachedHostDisplayName"
    private var fleetCoordinator: PilotFleetCoordinator?
    private static let updaterLogger = Logger(subsystem: "app.blau.pilot", category: "Updater")

    let modelContainer: ModelContainer
    let preferences: UserDefaults
    let isIsolated: Bool
    private var _updaterController: SPUStandardUpdaterController?
    var updaterController: SPUStandardUpdaterController {
        if let _updaterController { return _updaterController }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        _updaterController = controller
        return controller
    }
    let setupProgress: SetupProgress
    let store: WorkspaceStore
    private lazy var activityAlerts = PilotActivityAlerts(defaults: preferences)
    private var activityTimer: Timer?
    let extensionWorkspaceController: ExtensionWorkspaceController
    private var cachedDisplayName: String
    private var hostNameResolutionTask: Task<String, Never>?
    private var _syncService: PeerSyncService?
    var syncService: PeerSyncService {
        if let _syncService { return _syncService }
        let service = PeerSyncService(role: .advertiser, displayName: cachedDisplayName,
                                      usesEphemeralIdentity: isIsolated)
        _syncService = service
        return service
    }
    let headphoneDetector = HeadphoneDetector()
    private var _frameSender: FrameSender?
    var frameSender: FrameSender {
        if let _frameSender { return _frameSender }
        let sender = FrameSender(usesEphemeralIdentity: isIsolated)
        _frameSender = sender
        return sender
    }
    private var _screenMirror: ScreenMirror?
    var hasInitializedScreenMirror: Bool { _screenMirror != nil }
    var screenMirror: ScreenMirror {
        if let _screenMirror { return _screenMirror }
        let mirror = ScreenMirror(sender: frameSender)
        mirror.setMainWindowID(mainWindowID)
        mirror.onClientConnected = { [weak self] in
            guard let self, self.companionsEnabled else { return }
            self.republishDashboardsForCopilot()
        }
        _screenMirror = mirror
        return mirror
    }
    let remoteInkModel = RemoteInkModel()
    private var _actionWatcher: WorkspaceActionWatcher?
    var actionWatcher: WorkspaceActionWatcher {
        if let _actionWatcher { return _actionWatcher }
        let watcher = WorkspaceActionWatcher()
        _actionWatcher = watcher
        return watcher
    }
    private var _usageStore: UsageStore?
    var usageStore: UsageStore {
        if let _usageStore { return _usageStore }
        let store = UsageStore(defaults: preferences)
        _usageStore = store
        return store
    }
    /// GitHub's public Actions status, shared by every window's inspector.
    let githubStatusStore = GitHubStatusStore()
    private var _agenticUseStore: AgenticUsageStore?
    var agenticUseStore: AgenticUsageStore {
        if let _agenticUseStore { return _agenticUseStore }
        let store = AgenticUsageStore(defaults: preferences)
        _agenticUseStore = store
        return store
    }
    private var _runnersStore: RunnersStore?
    var runnersStore: RunnersStore {
        if let _runnersStore { return _runnersStore }
        let store = RunnersStore(defaults: preferences)
        _runnersStore = store
        return store
    }
    private var _droneStore: DroneStore?
    var droneStore: DroneStore {
        if let _droneStore { return _droneStore }
        let store: DroneStore = isIsolated ? .isolated() : .shared
        _droneStore = store
        return store
    }
    private var _dashboardPublisher: DashboardPublisher?
    var dashboardPublisher: DashboardPublisher {
        if let _dashboardPublisher { return _dashboardPublisher }
        let publisher: DashboardPublisher
        if isIsolated {
            let fixtureDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("pilot-fixture-dashboard-\(UUID().uuidString)", isDirectory: true)
            publisher = DashboardPublisher(
                actionWatcher: actionWatcher, usageStore: usageStore,
                agenticUsageStore: agenticUseStore, runnersStore: runnersStore, droneStore: droneStore,
                defaults: preferences,
                snapshotStore: DashboardSnapshotStore(directory: fixtureDirectory),
                reloadTimelines: { _ in }
            )
        } else {
            publisher = DashboardPublisher(
                actionWatcher: actionWatcher, usageStore: usageStore,
                agenticUsageStore: agenticUseStore, runnersStore: runnersStore, droneStore: droneStore,
                defaults: preferences
            )
        }
        publisher.onEnvelopeChange = { [weak self] in self?._frameSender?.send(.dashboard($0)) }
        _dashboardPublisher = publisher
        return publisher
    }
    private(set) lazy var kneeboardPublisher = CopilotReplicaPublisher(
        store: store,
        send: { [weak self] in self?.frameSender.send($0) },
        terminalView: { [weak self] in self?.terminalView(for: $0) }
    )
    /// True once a connected Copilot requests the mirror via `.setMirroring(true)`.
    private var kneeboardWantsMirror = false
    let buildPush = BuildPushCoordinator()
    private var _secureIdentity: SecureIdentity?
    var secureIdentity: SecureIdentity {
        if let _secureIdentity { return _secureIdentity }
        let identity = SecureIdentity(role: .pilot, isolated: isIsolated)
        _secureIdentity = identity
        return identity
    }
    let pairingPrompts = PairingPromptCoordinator()
    var peerDeviceStatus = DeviceStatus()
    lazy var walkieDeliveryQueue = PilotWalkieDeliveryQueue(delivery: walkieDelivery)
    var walkieInput: PilotWalkieInputState { walkieDeliveryQueue.state }
    var plotterClientCount = 0
    var plotterPairingRequest: FrameLinkPairingRequest?
    var mainWindowID: CGWindowID?
    var extensionWindowID: CGWindowID?
    var lastRemoteInputSurface: WorkspacePaneSurface = .main
    var didSetupSync = false
    var didStartServices = false
    private var didSchedulePostLaunch = false
    private var postLaunchTask: Task<Void, Never>?
    var syncTimer: Timer?
    var walkieSyncDebounceTask: Task<Void, Never>?
    var walkieSyncObservationGeneration = 0
    var walkieLastBroadcast = WalkieBroadcastSnapshot()
    var observedWalkieWorkspaceID: UUID?
    var observedWalkieFocusedPaneID: UUID?
    var lastWalkieDetailSnapshot: WorkspaceDetailSnapshot?
    var walkieDetailTask: Task<Void, Never>?
    var walkieDetailTimer: Timer?
    var walkieDetailGeneration = 0
    var mainWindow: PilotWindowController?
    var extensionWindow: PilotWindowController?
    private var settingsWindow: NSWindowController?
    private var setupWindow: NSWindowController?
    private var messagingWindow: NSWindowController?
    private var menuController: PilotMenuController?
    private var globalControllers: [SidebarSelection: NSViewController] = [:]
    private var observation: PilotObservation?
    private var notificationTokens: [NSObjectProtocol] = []
    private var lastCompanionsEnabled = false
    private var lastPeerConnected = false
    private var presentedWalkieID: UUID?
    private var presentedCopilotID: UUID?
    private var appearanceReporter: AppearanceReporter?
    private var lastAudioDescription = ""
    private var pendingSaveFailure: String?
    private var saveFailureAlert: NSAlert?
    #if DEBUG
    private var demoWalkiePairing = DemoReviewFixture.walkiePairingRequest()
    private var demoCopilotPairing = DemoReviewFixture.plotterPairingRequest()
    #endif
    var companionsEnabled: Bool { preferences.bool(forKey: SetupProgress.companionsKey) }

    init(isolated: Bool = false) {
        isIsolated = isolated
        preferences = isolated ? UserDefaults(suiteName: "app.blau.pilot.fixture.\(UUID().uuidString)")! : .standard
        setupProgress = SetupProgress(defaults: preferences, bypass: isolated)
        cachedDisplayName = Self.fastFallbackDisplayName(defaults: preferences)
        if isolated {
            modelContainer = try! PilotPersistence.openInMemoryStore()
        } else {
            PilotPersistence.yieldToExistingInstanceIfNeeded()
            let url = PilotPersistence.persistentStoreURL()
            do {
                modelContainer = try PilotPersistence.openStore(at: url)
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "Saved workspaces could not be opened"
                alert.informativeText = "Your workspace database has been kept in place. Pilot will quit so it can be recovered.\n\n\(error.localizedDescription)"
                alert.addButton(withTitle: "Quit")
                alert.addButton(withTitle: "Show Database in Finder")
                if alert.runModal() == .alertSecondButtonReturn {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                exit(EXIT_FAILURE)
            }
        }
        store = WorkspaceStore(modelContext: modelContainer.mainContext,
                               workspaceGroups: WorkspaceGroups(defaults: preferences), defaults: preferences)
        StartupBenchmarkProbe.shared.mark("store_ready")
        let workspaceStore = store
        extensionWorkspaceController = ExtensionWorkspaceController(
            modelContext: modelContainer.mainContext,
            onMembershipChange: { workspaceStore.extensionWorkspaceMembershipDidChange() })
        if isolated {
            store.isNotesMode = true
            store.selectedNote?.body = "# Pilot native fixture\n\nThis note uses an isolated in-memory store.\n\n- [ ] Verify native editing\n- [x] Preserve the user's workspace\n"
        }
        if UserDefaults.standard.bool(forKey: "demoMode") { store.seedDemoWorkspacesIfNeeded() }
    }

    private static func fastFallbackDisplayName(defaults: UserDefaults) -> String {
        if let cached = defaults.string(forKey: cachedHostDisplayNameKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !cached.isEmpty {
            return cached
        }
        let host = ProcessInfo.processInfo.hostName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty {
            if host.lowercased().hasSuffix(".local") {
                let stripped = String(host.dropLast(6))
                if !stripped.isEmpty { return stripped }
            }
            return host
        }
        return "Mac"
    }

    private func resolveHostDisplayNameIfNeeded() async -> String {
        if let task = hostNameResolutionTask {
            return await task.value
        }
        let fallback = cachedDisplayName
        let task = Task.detached(priority: .utility) { () -> String in
            let resolved = Host.current().localizedName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (resolved?.isEmpty == false ? resolved! : fallback)
        }
        hostNameResolutionTask = task
        let resolved = await task.value
        cachedDisplayName = resolved
        if !isIsolated {
            preferences.set(resolved, forKey: Self.cachedHostDisplayNameKey)
        }
        return resolved
    }

    private func fleetObservations() -> [AgentJobObservation] {
        let workspaceByKey = store.workspaces.reduce(into: [String: Workspace]()) { result, workspace in
            guard let path = workspace.effectiveRootPath else { return }
            let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
            result[DroneEnvironmentPolicy.workspaceUUID(canonical).uuidString.lowercased()] = workspace
        }
        var result: [AgentJobObservation] = []
        var included: Set<UUID> = []
        for job in fleetCoordinator?.activity ?? [] {
            let workspace = workspaceByKey[job.workspaceKey.lowercased()]
            let state: AgentJobObservation.Signal = switch job.state {
            case "failed": .failed("Drone job failed")
            case "cancelled": .inactive
            case "done": .finished
            default: .working
            }
            result.append(AgentJobObservation(paneID: job.id, workspaceID: workspace?.id ?? DroneEnvironmentPolicy.workspaceUUID(job.workspaceKey),
                title: job.title, agentName: job.harvestReady ? "Harvest ready" : "Drone", signal: state, fleetWorkspace: job.directory.lastPathComponent,
                droneName: droneStore.records.first { $0.id == job.droneID }?.name, harvestReady: job.harvestReady))
            included.insert(job.id)
        }
        for artifact in droneStore.availableHarvests.values {
            let id = UUID(uuidString: artifact.jobId) ?? DroneEnvironmentPolicy.workspaceUUID("harvest:" + artifact.jobId)
            guard included.insert(id).inserted else { continue }
            let workspace = workspaceByKey[artifact.workspaceId.lowercased()]
            result.append(AgentJobObservation(paneID: id, workspaceID: workspace?.id ?? DroneEnvironmentPolicy.workspaceUUID(artifact.workspaceId),
                title: "Harvest ready", agentName: "Drone", signal: .finished, fleetWorkspace: workspace?.name ?? artifact.workspaceId,
                droneName: droneStore.records.first { $0.id == droneStore.harvestOrigins[artifact.jobId] }?.name, harvestReady: true))
        }
        return result
    }

    private func startActivityMonitoring() {
        guard !isIsolated, activityTimer == nil else { return }
        store.agentJobs.fleetObservations = { [weak self] in self?.fleetObservations() ?? [] }
        activityAlerts.openPane = { [weak self] workspaceID, paneID in
            guard let self else { return }
            self.showMain()
            if self.mainWindow?.revealPane(withID: paneID) == true || self.extensionWindow?.revealPane(withID: paneID) == true {
                self.store.agentJobs.markSeen(paneID)
                return
            }
            guard self.store.agentJobs.jobs.contains(where: { $0.paneID == paneID && $0.workspaceID == workspaceID }) else { return }
            self.mainWindow?.select(.activity)
            (self.globalController(for: .activity) as? WorkspaceSidebarViewController)?.openJob(paneID)
        }
        UNUserNotificationCenter.current().delegate = activityAlerts
        activityTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let focused = NSApp.isActive && self.activeWindowController?.window?.isKeyWindow == true ? self.activeWindowController?.selectedPane?.id : nil
                self.store.agentJobs.refresh(store: self.store, focusedPaneID: focused)
                self.activityAlerts.update(self.store.agentJobs.jobs, focused: focused)
            }
        }
    }

    func start() {
        startActivityMonitoring()
        PilotPaneControllerCache.shared.onCloseValidationFailure = { [weak self] id in
            guard let self else { return }
            if self.mainWindow?.revealPane(withID: id) != true {
                self.showMain()
                _ = self.extensionWindow?.revealPane(withID: id)
            }
        }
        installMenus()
        installNotifications()
        if setupProgress.needsInitialSetup { showSetup() } else { showMain() }
        StartupBenchmarkProbe.shared.mark("window_created")
        observation = PilotObservation { [weak self] in self?.refreshObservedState() }
        observation?.start()
        #if DEBUG
        if DemoReviewFixture.flag("demoSecureMessaging") { showMessaging() }
        Task { await DemoReviewFixture.postPersistenceFailureOnce() }
        #endif
    }

    /// Defers auxiliary windows and background services until after the main
    /// window has rendered its first frame.
    func schedulePostFirstFrameStartup() {
        guard !didSchedulePostLaunch, !isIsolated, !setupProgress.needsInitialSetup,
              !UserDefaults.standard.bool(forKey: "demoMode") else { return }
        didSchedulePostLaunch = true
        postLaunchTask = Task { @MainActor [weak self] in
            await StartupBenchmarkProbe.waitForFirstFrameCommit()
            guard let self, !Task.isCancelled else { return }
            self.openDefaultExtensionWindowIfNeeded()
            _ = await self.resolveHostDisplayNameIfNeeded()
            guard !Task.isCancelled else { return }
            self.startServices()
            MobileDeviceCache.shared.warmUp()
        }
    }

    var activeWindowController: PilotWindowController? {
        remoteInputSurface() == .main ? mainWindow : extensionWindow
    }

    var keyWindowController: PilotWindowController? {
        if mainWindow?.window?.isKeyWindow == true { return mainWindow }
        if extensionWindow?.window?.isKeyWindow == true { return extensionWindow }
        return nil
    }

    func showMain() {
        guard !setupProgress.needsInitialSetup else { showSetup(); return }
        if mainWindow == nil { mainWindow = makeWindow(surface: .main) }
        mainWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showInitialWindows() {
        openDefaultExtensionWindowIfNeeded()
        showMain()
    }

    private func openDefaultExtensionWindowIfNeeded() {
        guard !isIsolated, extensionWindow == nil,
              PilotWindowLaunchPolicy.opensByDefault(PilotWindowID.extendo) else { return }
        extensionWindow = makeWindow(surface: .extension)
        extensionWindow?.showWindow(nil)
        mainWindow?.window?.makeKeyAndOrderFront(nil)
    }

    func toggleExtendo() {
        guard !setupProgress.needsInitialSetup else { showSetup(); return }
        if extensionWindow == nil { extensionWindow = makeWindow(surface: .extension) }
        guard let controller = extensionWindow else { return }
        if controller.window?.isVisible == true { controller.window?.performClose(nil) } else {
            showMain()
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
        }
    }

    private func makeWindow(surface: WorkspacePaneSurface) -> PilotWindowController {
        let controller = PilotWindowController(
            store: store, extensionController: extensionWorkspaceController, surface: surface,
            defaults: preferences, isLive: !isIsolated,
            paneFactory: { [weak self] pane, path in self?.makePane(pane, rootPath: path) ?? NSViewController() },
            globalFactory: { [weak self] selection in self?.globalController(for: selection) })
        controller.onWindowActivate = { [weak self] in self?.lastRemoteInputSurface = surface }
        controller.onWindowIDChange = { [weak self] windowID in
            guard let self else { return }
            if surface == .main { mainWindowID = windowID; _screenMirror?.setMainWindowID(windowID) } else {
                extensionWindowID = windowID
                if windowID == nil, lastRemoteInputSurface == .extension { lastRemoteInputSurface = .main }
            }
            if windowID == nil { walkieDeliveryQueue.reset() }
        }
        controller.inspectorFactory = { [weak self] workspace in
            guard let self else { return nil }
            let inspector = InspectorViewController(workspace: workspace, usageStore: usageStore,
                statusStore: githubStatusStore, defaults: preferences, isLive: !isIsolated)
            inspector.onOpenUsageSettings = { [weak self] in self?.showSettings(section: SettingsTab.usage) }
            return inspector
        }
        controller.featureToolbarFactory = { [weak controller] pane in
            switch pane.kind {
            case .terminal:
                return TerminalFastCommandToolbarView(pane: pane)
            case .browser:
                guard let state = pane.browserState else { return nil }
                let toolbar = BrowserToolbarView(state: state)
                toolbar.onChooseSite = { [weak pane] in pane?.returnToSitePicker() }
                return toolbar
            case .device, .simulator, .android:
                return (controller?.paneController(for: pane) as? CapturePaneToolbarProviding)?.makeCaptureToolbarView()
            case .agentChat:
                return (controller?.paneController(for: pane) as? AgentChatPaneViewController)?.makeToolbarView()
            case .editor:
                return nil
            }
        }
        controller.overlayFactory = { [weak controller] in
            InkOverlayViewController(onDismiss: { [weak controller] in controller?.setDrawingActive(false) })
        }
        if surface == .main {
            controller.remoteOverlayController = RemoteInkOverlayViewController(model: remoteInkModel)
            let reporter = AppearanceReporter { [weak self] isDark in
                self?._frameSender?.send(.appearance(isDark: isDark))
            }
            controller.window?.contentView?.addSubview(reporter)
            appearanceReporter = reporter
        }
        return controller
    }

    private func makePane(_ pane: Pane, rootPath: String?) -> NSViewController {
        let select: () -> Void = { [weak pane] in
            guard let pane else { return }
            pane.workspace?.selectedPaneID = pane.id
        }
        switch pane.kind {
        case .terminal:
            let controller = TerminalPaneViewController(pane: pane)
            controller.onSelect = select
            return controller
        case .browser:
            PilotAppDelegate.ensureChromiumIntegrationInstalled()
            let controller = BrowserPaneViewController(pane: pane)
            controller.onSelect = select
            controller.targetTerminalPaneID = { [weak pane] in
                pane?.workspace?.frontmostTerminalPane?.id
            }
            return controller
        case .editor:
            let controller = EditorPaneViewController(pane: pane, rootPath: rootPath)
            controller.onSelect = select
            return controller
        case .agentChat:
            let controller = AgentChatPaneViewController(pane: pane, rootPath: rootPath)
            controller.onSelect = select
            return controller
        case .device:
            let controller = DevicePaneViewController(pane: pane)
            controller.onSelect = select
            return controller
        case .simulator:
            let controller = SimulatorPaneViewController(pane: pane)
            controller.onSelect = select
            return controller
        case .android:
            let controller = AndroidPaneViewController(pane: pane)
            controller.onSelect = select
            return controller
        }
    }

    private func globalController(for selection: SidebarSelection) -> NSViewController? {
        if let existing = globalControllers[selection] { return existing }
        let controller: NSViewController
        switch selection {
        case .activity:
            let activity = WorkspaceSidebarViewController(store: store, defaults: preferences, isLive: !isIsolated, activityOnly: true)
            activity.onSelect = { [weak self] selection in
                self?.mainWindow?.select(selection)
                self?.mainWindow?.focusSelectedPane()
            }
            controller = activity
        case .notes: controller = NotesViewController(store: store, defaults: preferences)
        case .remoteDesktop: controller = RemoteDesktopViewController(store: store, isLive: !isIsolated)
        case .docker: controller = DockerViewController(store: DockerStore(defaults: preferences), isLive: !isIsolated)
        case .agenticUse: controller = AgenticUseViewController(store: agenticUseStore, isLive: !isIsolated)
        case .runners: controller = RunnersViewController(store: runnersStore, defaults: preferences, isLive: !isIsolated)
        case .mockups: controller = MockupsViewController(defaults: preferences)
        case .workspace: return nil
        }
        globalControllers[selection] = controller
        return controller
    }

    func showSettings(section: String? = nil) {
        PilotAppDelegate.ensureChromiumIntegrationInstalled()
        if let section { preferences.set(section, forKey: SettingsTab.storageKey) }
        if settingsWindow == nil {
            settingsWindow = auxiliaryWindow(content: PilotSettingsViewController(
                updater: updaterController.updater, droneStore: droneStore, identity: secureIdentity,
                onOpenSetup: { [weak self] in self?.showSetup() },
                onOpenMessaging: { [weak self] in self?.showMessaging() }, defaults: preferences,
                sidebarVisibility: store.sidebarVisibility, runsLiveChecks: !isIsolated),
                title: "Settings", identifier: "settings", size: NSSize(width: 920, height: 680))
        }
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    func showSetup() {
        if setupWindow == nil {
            let content = SetupViewController(progress: setupProgress, updater: updaterController.updater,
                                              runsChecks: !isIsolated, defaults: preferences) { [weak self] directory in
                guard let self else { return }
                if let directory { store.addWorkspace(directory: directory) }
                setupProgress.finish()
                setupWindow?.close()
                showInitialWindows()
                startServices()
            }
            setupWindow = auxiliaryWindow(content: content, title: "Set Up Pilot", identifier: "setup",
                                          size: SetupViewController.windowSize)
        }
        setupWindow?.showWindow(nil)
        setupWindow?.window?.makeKeyAndOrderFront(nil)
    }

    func showMessaging() {
        if messagingWindow == nil {
            messagingWindow = auxiliaryWindow(content: PilotSecureMessagingViewController(defaults: preferences,
                loadsPairingSecrets: !isIsolated, localPublicKey: isIsolated ? "Fixture public key" : nil),
                title: "Secure Messaging", identifier: "secure-messaging", size: NSSize(width: 640, height: 540))
        }
        messagingWindow?.showWindow(nil)
        messagingWindow?.window?.makeKeyAndOrderFront(nil)
    }

    private func auxiliaryWindow(content: NSViewController, title: String, identifier: String, size: NSSize) -> NSWindowController {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = title
        window.identifier = NSUserInterfaceItemIdentifier(identifier)
        window.isReleasedWhenClosed = false
        window.contentViewController = content
        window.minSize = NSSize(width: min(size.width, 600), height: min(size.height, 400))
        if !isIsolated {
            window.setFrameAutosaveName("cockpit.\(identifier)")
            if !window.setFrameUsingName("cockpit.\(identifier)") { window.center() }
        } else { window.center() }
        return NSWindowController(window: window)
    }

    private func installMenus() {
        let menus = PilotMenuController(windowProvider: { [weak self] in self?.keyWindowController },
            showMain: { [weak self] in self?.showMain() }, toggleExtendo: { [weak self] in self?.toggleExtendo() },
            showSettings: { [weak self] in self?.showSettings() }, showSetup: { [weak self] in self?.showSetup() },
            checkForUpdates: { [weak self] in
                Task { @MainActor in
                    guard await PilotDevicePolicySnapshot.shared.current().allows("allow_auto_update") else { return }
                    self?.updaterController.updater.checkForUpdates()
                }
            },
            sidebarVisibility: store.sidebarVisibility)
        menus.copyAction = { [weak self] in self?.copyOrCaptureScreenshot() }
        menus.pasteAction = { [weak self] in self?.pasteIntoSelectedPane() }
        menus.cutAction = { [weak self] in self?.sendStandardEditAction(#selector(NSText.cut(_:))) }
        menus.isMobileDeviceConnected = { [weak self] in self?._syncService?.isConnected ?? false }
        menus.canCheckForUpdates = { [weak self] in
            guard let self else { return false }
            return !self.isIsolated && self.didStartServices && self.updaterController.updater.canCheckForUpdates && PilotDevicePolicySnapshot.shared.allows("allow_auto_update")
        }
        menus.install()
        menuController = menus
    }

    private func installNotifications() {
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshObservedState() }
        })
        notificationTokens.append(center.addObserver(forName: .cockpitUIZoomDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                GhosttyRuntime.updateUserZoomFactorIfInitialized(PilotUIZoomController.shared.factor)
            }
        })
        notificationTokens.append(center.addObserver(forName: .pilotSendIssuePrompt, object: nil, queue: .main) { [weak self] notification in
            let prompt = notification.userInfo?[BrowserAnnotate.promptUserInfoKey] as? String
            let hasTarget = BrowserAnnotate.hasCapturedTarget(in: notification.userInfo)
            let targetID = BrowserAnnotate.targetPaneID(in: notification.userInfo)
            MainActor.assumeIsolated {
                guard let self, let prompt else { return }
                let terminal = hasTarget ? self.terminalView(for: targetID) : self.activeTerminalView()
                guard let terminal else { NSSound.beep(); return }
                terminal.pasteText(prompt)
                terminal.sendEnter()
            }
        })
        notificationTokens.append(center.addObserver(forName: .pilotPersistenceSaveFailed, object: nil, queue: .main) { [weak self] notification in
            let message = notification.userInfo?["message"] as? String
            MainActor.assumeIsolated { self?.presentSaveFailure(message: message) }
        })
        notificationTokens.append(center.addObserver(forName: NSWindow.didEndSheetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.presentPendingSaveFailure() }
        })
    }

    private func presentSaveFailure(message: String?) {
        pendingSaveFailure = message ?? "Your changes remain in memory. Free disk space or fix permissions, then retry."
        presentPendingSaveFailure()
    }

    private func presentPendingSaveFailure() {
        guard saveFailureAlert == nil, let message = pendingSaveFailure else { return }
        guard let window = NSApp.keyWindow ?? activeWindowController?.window ?? setupWindow?.window,
              window.attachedSheet == nil, window.sheetParent == nil else { return }
        pendingSaveFailure = nil
        let alert = NSAlert()
        alert.messageText = "Changes could not be saved"
        alert.informativeText = message
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: "Cancel")
        saveFailureAlert = alert
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            self.saveFailureAlert = nil
            if response == .alertFirstButtonReturn {
                _ = self.modelContainer.mainContext.saveReporting(operation: "Retrying Pilot data save")
            }
            self.presentPendingSaveFailure()
        }
    }

    func commitPendingEdits() {
        (globalControllers[.notes] as? NotesViewController)?.commitPendingEdits()
    }

    func validateCloseReadiness() -> Bool {
        PilotPaneControllerCache.shared.validateCloseReadiness()
    }

    /// Runs on the final synchronous termination decision, after any async
    /// pane saves and browser shutdown, so later Notes edits are included.
    func saveForFinalTermination() -> Bool {
        guard validateCloseReadiness() else { return false }
        commitPendingEdits()
        return modelContainer.mainContext.saveReporting(operation: "Saving Pilot before quit")
    }

    func startServices() {
        guard !didStartServices, !setupProgress.needsInitialSetup, !isIsolated,
              !UserDefaults.standard.bool(forKey: "demoMode") else { return }
        didStartServices = true
        let fleet = PilotFleetCoordinator(store: droneStore)
        do {
            try fleet.start()
            fleetCoordinator = fleet
        } catch {
            Logger(subsystem: "app.blau.pilot", category: "drones").error("Could not start the local fleet socket")
        }
        PilotAppDelegate.ensureChromiumIntegrationInstalled()
        Task { @MainActor [weak self] in
            guard let self, await PilotDevicePolicySnapshot.shared.current().allows("allow_auto_update") else { return }
            do { try updaterController.updater.start() } catch {
                Self.updaterLogger.error("Failed to start Sparkle updater: \(error.localizedDescription, privacy: .public)")
            }
        }
        RepositoryPollingEnvironmentMonitor.shared.start()
        headphoneDetector.start()
        actionWatcher.start(store: store)
        usageStore.start()
        agenticUseStore.start()
        runnersStore.start()
        let activeDroneStore = droneStore
        activeDroneStore.start()
        if !isIsolated {
            CommandRouter.shared.workspaceStore = store
            do { try CommandRouter.shared.start() } catch {
                Logger(subsystem: "app.blau.pilot", category: "drones")
                    .error("Command routing could not start: \(error.localizedDescription, privacy: .public)")
            }
        }
        TerminalSessionProvider.shared.configure { [weak activeDroneStore] droneID in
            MainActor.assumeIsolated { activeDroneStore?.terminalClient(for: droneID) }
        }
        dashboardPublisher.start()
        buildPush.onUpdate = { [weak self] in self?._syncService?.send(.buildRunUpdate($0)) }
        lastCompanionsEnabled = companionsEnabled
        if companionsEnabled { configureAndStartCompanions() }
    }

    private func configureAndStartCompanions() {
        CompanionPromptCoordinator.shared.onChange = { [weak self] prompt, dismissed in
            guard let self, companionsEnabled else { return }
            kneeboardPublisher.promptsChanged()
            guard _syncService?.isConnected == true else { return }
            if let prompt { _syncService?.send(.interactivePrompt(prompt)) }
            if let dismissed { _syncService?.send(.interactivePromptDismissed(dismissed)) }
        }
        droneStore.pairingPromptChanged = { [weak self] request, dismissed in
            if let dismissed { CompanionPromptCoordinator.shared.dismiss(dismissed) }
            if let request, let self, companionsEnabled { sharePairingPrompt(request) }
        }
        for request in droneStore.pairingRequests.values { sharePairingPrompt(request) }
        let sender = frameSender
        bindCopilotFrameSender(sender)
        setupSync()
        sender.start()
        buildPush.restore()
        observation?.refresh()
    }

    func republishDashboardsForCopilot() {
        _dashboardPublisher?.republish()
    }

    /// Wires `FrameSender` callbacks directly onto `PilotApp` so native Copilot
    /// clients (`wantsMirroring == false`) receive initial dashboard snapshots
    /// without initializing the lazy `ScreenMirror` capture stack (#552).
    func bindCopilotFrameSender(_ sender: FrameSender) {
        guard sender.onClientCountChanged == nil else { return }
        sender.onClientCountChanged = { [weak self] clientCount in
            Task { @MainActor in
                guard let self, self.companionsEnabled else { return }
                let hadClients = self.plotterClientCount > 0
                self.plotterClientCount = clientCount
                if clientCount > 0, !hadClients {
                    if self.kneeboardWantsMirror { self.screenMirror.start() }
                    self.kneeboardPublisher.start()
                }
                if clientCount == 0, hadClients {
                    self._screenMirror?.stop()
                    self.kneeboardPublisher.stop()
                    self.kneeboardWantsMirror = false
                }
                self.refreshPresentations()
            }
        }
        sender.onClientConnected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.companionsEnabled else { return }
                self.republishDashboardsForCopilot()
            }
        }
        sender.onPairingRequestChanged = { [weak self] request in
            Task { @MainActor in self?.plotterPairingRequest = request; self?.refreshPairingPrompts() }
        }
        sender.onAnnotationMessage = { [weak self] sequence, message in
            Task { @MainActor in
                guard let self else { return }
                // Only acknowledge ink the model accepted within the
                // protocol's total stroke/point ceilings.
                guard self.remoteInkModel.handle(message) else { return }
                self.frameSender.sendAnnotationAck(sequence)
            }
        }
        remoteInkModel.onLocalEdit = { [weak self] in self?._frameSender?.sendAnnotation($0) }
        sender.onCopilotCommand = { [weak self] command in
            Task { @MainActor in
                guard let self, self.companionsEnabled else { return }
                if case .setMirroring(let enabled) = command {
                    self.kneeboardWantsMirror = enabled
                    if enabled, self.plotterClientCount > 0 { self.screenMirror.start() } else { self._screenMirror?.stop() }
                    return
                }
                if case .droneAction(let action) = command { self.handleCompanionDroneAction(action); return }
                self.kneeboardPublisher.handle(command)
            }
        }
    }

    private func refreshObservedState() {
        if didStartServices, companionsEnabled != lastCompanionsEnabled {
            lastCompanionsEnabled = companionsEnabled
            if companionsEnabled { configureAndStartCompanions() } else {
                buildPush.stop(); _syncService?.stop(); _frameSender?.stop(); _screenMirror?.stop()
                kneeboardPublisher.stop(); kneeboardWantsMirror = false
                plotterClientCount = 0; walkieDeliveryQueue.reset(); pairingPrompts.cancelAll()
            }
        }
        let peerConnected = _syncService?.isConnected ?? false
        if peerConnected != lastPeerConnected {
            lastPeerConnected = peerConnected
            if lastPeerConnected {
                for prompt in CompanionPromptCoordinator.shared.pending { _syncService?.send(.interactivePrompt(prompt)) }
                sendLocalDeviceStatus(); secureIdentity.refreshPeer(); secureIdentity.announce()
                handleWalkieConnected()
            } else {
                walkieDeliveryQueue.reset()
                handleWalkieDisconnected()
            }
        }
        let audioDescription = String(describing: headphoneDetector.audioOutput)
        if audioDescription != lastAudioDescription {
            lastAudioDescription = audioDescription
            if didStartServices, _syncService?.isConnected == true { sendLocalDeviceStatus() }
        }
        refreshPairingPrompts()
        refreshPresentations()
    }

    func refreshPresentations() {
        let audio = headphoneDetector.audioOutput
        var devices = [
            PilotConnectionStatus(name: "Walkie", symbol: "iphone", isConnected: _syncService?.isConnected ?? false, detail: _syncService?.statusText ?? "Idle"),
            PilotConnectionStatus(name: "Copilot", symbol: "ipad", isConnected: plotterClientCount > 0, detail: nil),
            PilotConnectionStatus(name: "Trigger", symbol: "applewatch", isConnected: peerDeviceStatus.isWatchConnected, detail: nil),
            PilotConnectionStatus(name: audio?.name ?? "Audio", symbol: audio?.kind.systemImageName ?? "headphones", isConnected: audio != nil, detail: nil)
        ]
        if let fleet = _droneStore, !fleet.records.isEmpty {
            let online = fleet.records.count { fleet.states[$0.id]?.isConnected == true }
            devices.append(PilotConnectionStatus(name: "Drone fleet", symbol: "server.rack", isConnected: online > 0,
                                                 detail: "\(online) of \(fleet.records.count) online", fleet: fleet))
        }
        mainWindow?.statusItems = devices
        extensionWindow?.statusItems = devices
        var isRecording = walkieInput.isRecording
        #if DEBUG
        isRecording = isRecording || DemoReviewFixture.flag("demoPeerRecording")
        #endif
        mainWindow?.isPeerRecording = isRecording
        extensionWindow?.isPeerRecording = isRecording
        appearanceReporter?.isConnected = plotterClientCount > 0
    }

    private func refreshPairingPrompts() {
        var walkie = _syncService?.pairingRequest
        var plotter = plotterPairingRequest
        #if DEBUG
        walkie = demoWalkiePairing ?? walkie
        plotter = demoCopilotPairing ?? plotter
        #endif
        let owner = [activeWindowController?.window, mainWindow?.window, extensionWindow?.window]
            .compactMap { $0 }.first { $0.isVisible }
        if presentedWalkieID != walkie?.id {
            if let previous = presentedWalkieID { pairingPrompts.cancel(id: previous) }
            presentedWalkieID = walkie?.id
            if let request = walkie {
                pairingPrompts.present(id: request.id, title: request.isKeyChange ? "Trust New Walkie Identity?" : "Pair with Walkie?",
                    message: "Verify this fingerprint on \(request.displayName) before approving:\n\n\(request.fingerprint)",
                    window: owner) { [weak self] approved in
                        guard let self, presentedWalkieID == request.id else { return }
                        #if DEBUG
                        if demoWalkiePairing?.id == request.id { demoWalkiePairing = nil; return }
                        #endif
                        guard _syncService?.pairingRequest?.id == request.id else { return }
                        _syncService?.resolvePairingRequest(approved: approved)
                    }
            }
        }
        if presentedCopilotID != plotter?.id {
            if let previous = presentedCopilotID { pairingPrompts.cancel(id: previous) }
            presentedCopilotID = plotter?.id
            if let request = plotter {
                pairingPrompts.present(id: request.id, title: request.isKeyChange ? "Trust New Copilot Identity?" : "Pair with Copilot?",
                    message: "Verify this fingerprint on \(request.displayName) before approving:\n\n\(request.fingerprint)",
                    window: owner) { [weak self] approved in
                        guard let self, presentedCopilotID == request.id else { return }
                        #if DEBUG
                        if demoCopilotPairing?.id == request.id { demoCopilotPairing = nil; return }
                        #endif
                        guard plotterPairingRequest?.id == request.id else { return }
                        _frameSender?.resolvePairingRequest(approved: approved)
                    }
            }
        }
    }

    func stop() {
        CommandRouter.shared.stop()
        ClosedPaneUndoStack.shared.discardAll()
        extensionWindow?.closedPaneUndo.discardAll()
        fleetCoordinator?.stop()
        fleetCoordinator = nil
        postLaunchTask?.cancel()
        postLaunchTask = nil
        hostNameResolutionTask?.cancel()
        hostNameResolutionTask = nil
        walkieDeliveryQueue.reset()
        observation?.stop()
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens.removeAll()
        syncTimer?.invalidate()
        syncTimer = nil
        walkieSyncDebounceTask?.cancel()
        walkieSyncDebounceTask = nil
        walkieDetailTask?.cancel()
        walkieDetailTask = nil
        walkieDetailTimer?.invalidate()
        walkieDetailTimer = nil
        pairingPrompts.shutdown()
        commitPendingEdits()
        (messagingWindow?.window?.contentViewController as? PilotSecureMessagingViewController)?.shutdown()
        guard didStartServices else { return }
        didStartServices = false
        buildPush.stop()
        _dashboardPublisher?.stop(); _actionWatcher?.stop(); _usageStore?.stop()
        _agenticUseStore?.stop(); _runnersStore?.stop(); _droneStore?.stop()
        headphoneDetector.stop(); _syncService?.stop(); _frameSender?.stop(); _screenMirror?.stop()
        _ = modelContainer.mainContext.saveReporting(operation: "Saving Pilot before quit")
    }
}
