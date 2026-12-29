import SwiftUI
import UIKit

enum WalkieVolumeHoldAction: Equatable, Sendable {
    case record(workspaceID: UUID?)
    case send(workspaceID: UUID?)

    init?(direction: VolumeDirection, selectedWorkspaceID: UUID?) {
        switch direction {
        case .down:
            self = .record(workspaceID: selectedWorkspaceID)
        case .up:
            self = .send(workspaceID: selectedWorkspaceID)
        case .none:
            return nil
        }
    }
}

/// Ignores in-flight Pilot snapshots for a brief window after Walkie switches
/// tabs locally so the swipeable panel pill and pager never flicker backward.
struct WalkieTabSelectionState {
    private var pendingWorkspaceID: UUID?
    private var pendingTabID: UUID?
    private var pendingUntil: Date?

    mutating func select(workspaceID: UUID, tabID: UUID, now: Date = Date()) {
        pendingWorkspaceID = workspaceID
        pendingTabID = tabID
        pendingUntil = now.addingTimeInterval(2)
    }

    mutating func apply(
        to workspaces: [WorkspaceSummary],
        now: Date = Date()
    ) -> [WorkspaceSummary] {
        guard let workspaceID = pendingWorkspaceID,
              let tabID = pendingTabID,
              let until = pendingUntil else {
            return workspaces
        }
        guard now < until,
              let index = workspaces.firstIndex(where: { $0.id == workspaceID }),
              workspaces[index].tabs.contains(where: { $0.id == tabID }) else {
            clear()
            return workspaces
        }
        if workspaces[index].selectedTabID == tabID {
            clear()
            return workspaces
        }
        var updated = workspaces
        updated[index].selectedTabID = tabID
        return updated
    }

    private mutating func clear() {
        pendingWorkspaceID = nil
        pendingTabID = nil
        pendingUntil = nil
    }
}

struct ContentView: View {
    let syncStore: WalkieSyncStore
    let watchDelegate: PhoneSessionDelegate
    let buildMonitor: BuildActivityController
    /// When true, the view seeds representative fixture content and skips
    /// the live sync/transcription setup so screenshots render without a
    /// Pilot peer. Passed once from `WalkieApp` to avoid repeated `UserDefaults`
    /// lookups during view evaluations.
    let demoMode: Bool

    @State private var dashboardActivities: DashboardActivityController?
    @State private var dashboard: WalkieDashboardModel
    @State private var showBuildMonitor = false
    @State private var showDashboard = false
    @State private var dashboardFamily = DashboardFamily.actions

    @State private var workspaces: [WorkspaceSummary] = []
    @State private var workspaceSections: [VolumeScrollSection<WorkspaceSummary>] = []
    @State private var selectedID: UUID?
    @State private var navigationPath: [UUID] = []
    @State private var drilledPaneID: UUID?
    @State private var workspaceDetail: WorkspaceDetailSnapshot?
    @State private var selectionState = WalkieWorkspaceSelectionState()
    @State private var tabSelectionState = WalkieTabSelectionState()
    @State private var volumeObserver = VolumeObserver()

    @State private var transcription: TranscriptionService
    @State private var walkie: WalkieTalkie
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showModelDownloadConfirmation = false
    @State private var showSpeechStorage = false
    @State private var companionPrompts: [CompanionInteractivePrompt] = []
    /// The error that sent the user to the storage sheet ("Manage Storage"),
    /// kept after the alert clears `modelErrorMessage` so the sheet can still
    /// say why the download stopped (FORM-4).
    @State private var storageErrorMessage: String?
    @AppStorage("transcription.allowRestrictedNetwork") private var allowRestrictedNetwork = false
    /// Auto-generated identity key, auto-exchanged with Pilot over the
    /// encrypted channel (issue #51). Deferred past Frame 1 so launch never
    /// blocks on Keychain IPC.
    @State private var secureIdentity: SecureIdentity?
    #if DEBUG
    /// Screenshot fixture for the pairing alert (`-demoScenario pairAlert`).
    @State private var demoPairingRequest: PeerSyncPairingRequest?
    #endif

    init(
        syncStore: WalkieSyncStore,
        watchDelegate: PhoneSessionDelegate,
        buildMonitor: BuildActivityController = BuildActivityController(),
        dashboardActivities: DashboardActivityController? = nil,
        demoMode: Bool = false
    ) {
        self.syncStore = syncStore
        self.watchDelegate = watchDelegate
        self.buildMonitor = buildMonitor
        self.demoMode = demoMode
        _dashboardActivities = State(initialValue: dashboardActivities)
        _dashboard = State(initialValue: WalkieDashboardModel(
            activities: dashboardActivities,
            deferInitialLoad: true,
            persistAsynchronously: true
        ))
        let transcription = TranscriptionService(deferInitialization: true)
        _transcription = State(initialValue: transcription)
        _walkie = State(initialValue: WalkieTalkie(
            start: {
                #if canImport(AVFAudio) && os(iOS)
                WalkieRecordingAudioSession.configureForRecording(activate: true)
                #endif
                return await transcription.start(allowRestrictedNetwork: $0)
            },
            finish: {
                await transcription.stop()
                return transcription.combinedText
            },
            send: { message in
                guard let service = syncStore.service else { return false }
                return await service.sendReliably(message)
            },
            isConnected: { syncStore.service?.isConnected == true },
            outboxStorageURL: demoMode ? nil : WalkieTalkie.defaultOutboxURL
        ))
    }

    private var syncService: PeerSyncService? { syncStore.service }

    /// In demo mode we treat the peer as connected so the populated
    /// workspace list and trackpad inset render. The live `isConnected`
    /// is untouched on the normal path.
    private var isPeerConnected: Bool {
        (demoMode && !WalkieDemoScenario.forcesDisconnected) || syncService?.isConnected == true
    }

    private var activeWorkspaceID: UUID? {
        navigationPath.last ?? selectedID
    }

    /// The pending pairing approval: the live request, or in DEBUG demo
    /// builds a fixture request so the alert can be reviewed without a peer.
    private var pairingRequest: PeerSyncPairingRequest? {
        #if DEBUG
        if let demoPairingRequest { return demoPairingRequest }
        #endif
        return syncService?.pairingRequest
    }

    private func resolvePairingRequest(approved: Bool) {
        #if DEBUG
        // A fixture prompt only dismisses itself. It must never resolve a
        // live request whose fingerprint it was hiding (as in Pilot).
        if demoPairingRequest != nil { demoPairingRequest = nil; return }
        #endif
        syncService?.resolvePairingRequest(approved: approved)
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            mainContent
                .panelBackground()
                .navigationTitle("Workspaces")
                .navigationBarTitleDisplayMode(.inline)
                // Connecting swaps the placeholder for the list: crossfade it.
                // Keyed on emptiness, never on `workspaces` (it syncs each second).
                .animation(LiquidGlassMetrics.stateChange, value: isPeerConnected)
                .animation(LiquidGlassMetrics.stateChange, value: workspaces.isEmpty)
                .toolbar {
                    deviceToolbar
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Dashboard", systemImage: "square.grid.2x2") {
                            _ = ensureDashboardActivities()
                            showDashboard = true
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Builds", systemImage: "hammer") { showBuildMonitor = true }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    // Root-only deck: rises when Pilot connects and disappears
                    // completely once pushed into a project screen.
                    VStack(spacing: 0) { trackpadInset }
                        .animation(LiquidGlassMetrics.spring, value: isPeerConnected)
                }
                .safeAreaInset(edge: .top) {
                    if let prompt = companionPrompts.first, isPeerConnected { companionPromptCard(prompt) }
                    WalkieTopInsetView(
                        transcription: transcription,
                        walkie: walkie,
                        demoMode: demoMode,
                        onCancelLoad: cancelModelLoad
                    )
                }
                .navigationDestination(for: UUID.self) { workspaceID in
                    if let workspace = workspaces.first(where: { $0.id == workspaceID }) {
                        WorkspaceDetailView(
                            workspace: workspace,
                            detailSnapshot: workspaceDetail?.workspaceID == workspaceID ? workspaceDetail : nil,
                            isPeerConnected: isPeerConnected,
                            transcription: transcription,
                            walkie: walkie,
                            demoMode: demoMode,
                            selectedPaneID: $drilledPaneID,
                            onSelectPane: { paneID in
                                selectTab(workspaceID: workspaceID, tabID: paneID)
                            },
                            onCancelLoad: cancelModelLoad
                        )
                    } else {
                        ContentUnavailableView(
                            "Workspace Closed",
                            systemImage: "rectangle.on.rectangle.slash",
                            description: Text("This workspace is no longer open in Pilot.")
                                .foregroundStyle(LegibleSecondaryText.color)
                        )
                        .navigationTitle("Workspace")
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
        }
        .overlay {
            // Keep volume-button observation alive across push/pop so
            // hold-to-talk dictation works both at root and inside projects.
            VolumeHiderView { volumeView in
                volumeObserver.attach(volumeView: volumeView)
            }
        }
        .environment(secureIdentity)
        .background {
            SpeechErrorAlertHost(
                transcription: transcription,
                allowRestrictedNetwork: $allowRestrictedNetwork,
                storageErrorMessage: $storageErrorMessage,
                showSpeechStorage: $showSpeechStorage,
                onPrepareSpeechModel: prepareSpeechModel
            )
        }
        .sheet(isPresented: $showBuildMonitor) {
            BuildMonitorView(monitor: buildMonitor, connected: isPeerConnected)
        }
        .sheet(isPresented: $showDashboard) {
            if let activities = dashboardActivities {
                WalkieDashboardView(
                    model: dashboard,
                    activities: activities,
                    connected: isPeerConnected,
                    selectedFamily: $dashboardFamily,
                    performDroneAction: { action in syncService?.sendOrQueue(.droneAction(action)) }
                )
            }
        }
        .onOpenURL { url in
            switch WalkieDeepLink(url: url) {
            case .build:
                showDashboard = false
                showBuildMonitor = true
            case .dashboard(let family):
                dashboardFamily = family
                showBuildMonitor = false
                _ = ensureDashboardActivities()
                showDashboard = true
            case nil:
                break
            }
        }
        .task {
            configureVolumeObserver()
            if demoMode {
                seedDemoState()
                return
            }
            await StartupBenchmarkProbe.waitForFirstFrameCommit()
            guard !Task.isCancelled else { return }
            await startLiveServices()
        }
        .onChange(of: volumeObserver.tapEventID) {
            handleVolumeTaps(volumeObserver.consumeTapDirections())
        }
        .onChange(of: walkie.rearmToken) {
            if scenePhase == .active {
                volumeObserver.rearm()
            }
        }
        .onChange(of: navigationPath) { _, nextPath in
            let observedID = nextPath.last
            if let observedID {
                if selectedID != observedID {
                    selectedID = observedID
                    selectionState.select(observedID)
                    syncService?.send(.selectWorkspace(SelectWorkspace(workspaceID: observedID)))
                }
                if let workspace = workspaces.first(where: { $0.id == observedID }) {
                    drilledPaneID = workspace.selectedTabID ?? workspace.tabs.first?.id
                }
            } else {
                drilledPaneID = nil
                if !demoMode {
                    workspaceDetail = nil
                }
            }
            if !demoMode {
                syncService?.send(.observeWorkspace(ObserveWorkspace(
                    workspaceID: observedID,
                    focusedPaneID: drilledPaneID
                )))
            }
        }
        .onChange(of: drilledPaneID) { _, nextPaneID in
            guard !demoMode, let observedID = navigationPath.last else { return }
            syncService?.send(.observeWorkspace(ObserveWorkspace(
                workspaceID: observedID,
                focusedPaneID: nextPaneID
            )))
        }
        .onChange(of: watchDelegate.isWatchReachable) {
            sendDeviceStatus()
        }
        .onChange(of: syncService?.isConnected ?? false) { _, connected in
            if !connected { companionPrompts.removeAll() }
            watchDelegate.updatePilotConnected(connected)
            guard connected else {
                // Keep any active foreground hold-to-talk recording alive across
                // transient Wi-Fi drops so its finalized transcript queues cleanly.
                walkie.connectionLost()
                return
            }
            sendDeviceStatus()
            buildMonitor.connected()
            let identity = ensureSecureIdentity()
            identity.refreshPeer()
            identity.announce()
            Task {
                _ = await walkie.flushOutbox()
            }
            if let observedID = navigationPath.last {
                syncService?.send(.observeWorkspace(ObserveWorkspace(
                    workspaceID: observedID,
                    focusedPaneID: drilledPaneID
                )))
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase != .active {
                walkie.interrupt()
                volumeObserver.stop()
            } else {
                volumeObserver.start()
                if !demoMode {
                    buildMonitor.connected()
                    if dashboardActivities != nil {
                        dashboard.restoreActivities()
                    }
                }
            }
        }
        .onDisappear {
            walkie.interrupt()
            volumeObserver.stop()
        }
        .alert("Download On-Device Speech?", isPresented: $showModelDownloadConfirmation) {
            Button("Not Now", role: .cancel) {}
            Button("Download on Wi-Fi", role: .confirm) {
                prepareSpeechModel(allowRestrictedNetwork: false)
            }
            .keyboardShortcut(.defaultAction)
            Button("Use Cellular") {
                allowRestrictedNetwork = true
                prepareSpeechModel(allowRestrictedNetwork: true)
            }
        } message: {
            Text("On-device transcription uses Apple Speech (\(transcription.localeDisplayName)). iOS downloads the model once and keeps it on this iPhone. After it finishes, hold Volume Down again to record.")
        }
        .sheet(isPresented: $showSpeechStorage, onDismiss: { storageErrorMessage = nil }) {
            SpeechModelStorageView(
                transcription: transcription,
                errorMessage: $storageErrorMessage,
                onCancelLoad: cancelModelLoad
            )
        }
        .alert(
            pairingRequest?.isKeyChange == true
                ? "Trust New Pilot Identity?"
                : "Pair with Pilot?",
            isPresented: Binding(
                get: { pairingRequest != nil },
                set: { if !$0 { resolvePairingRequest(approved: false) } }
            )
        ) {
            Button("Reject", role: .cancel) {
                resolvePairingRequest(approved: false)
            }
            Button(pairingRequest?.isKeyChange == true ? "Trust New Key" : "Pair") {
                resolvePairingRequest(approved: true)
            }
        } message: {
            let request = pairingRequest
            Text("Verify this fingerprint on \(request?.displayName ?? "the other device") before approving:\n\n\(request?.fingerprint ?? "")")
        }
    }

    private func configureVolumeObserver() {
        volumeObserver.onHoldStart = { direction in
            switch WalkieVolumeHoldAction(direction: direction, selectedWorkspaceID: activeWorkspaceID) {
            case .record(let workspaceID):
                if transcription.isModelLoaded || transcription.hasCachedModel {
                    walkie.beginRecording(workspaceID: workspaceID, allowRestrictedNetwork: allowRestrictedNetwork)
                } else {
                    walkie.recordingUnavailable(workspaceID: workspaceID)
                    showModelDownloadConfirmation = true
                }
            case .send(let workspaceID):
                walkie.execute(workspaceID: workspaceID)
            case nil:
                break
            }
        }
        volumeObserver.onHoldEnd = { direction in
            guard direction == .down else { return }
            walkie.endRecording()
        }
        if scenePhase == .active {
            volumeObserver.start()
        }
    }

    private func handleVolumeTaps(_ directions: [VolumeDirection]) {
        guard !directions.isEmpty else { return }
        if let workspaceID = navigationPath.last,
           let workspace = workspaces.first(where: { $0.id == workspaceID }) {
            let tabs = workspace.tabs
            guard !tabs.isEmpty else { return }
            var currentIndex = drilledPaneID.flatMap { id in
                tabs.firstIndex(where: { $0.id == id })
            } ?? tabs.firstIndex(where: { $0.id == workspace.selectedTabID })
            var finalIndex: Int?
            for direction in directions {
                guard let next = VolumeListNavigation.nextIndex(
                    from: currentIndex,
                    direction: direction,
                    itemCount: tabs.count
                ) else { continue }
                currentIndex = next
                finalIndex = next
            }
            guard let targetIndex = finalIndex else { return }
            let targetTab = tabs[targetIndex]
            if drilledPaneID != targetTab.id {
                drilledPaneID = targetTab.id
                selectTab(workspaceID: workspaceID, tabID: targetTab.id)
            }
            return
        }

        let items = workspaceSections.flatMap(\.items)
        guard !items.isEmpty else { return }
        var currentIndex = selectedID.flatMap { id in
            items.firstIndex(where: { $0.id == id })
        }
        var finalIndex: Int?
        for direction in directions {
            guard let newIndex = VolumeListNavigation.nextIndex(
                from: currentIndex,
                direction: direction,
                itemCount: items.count
            ) else { continue }
            currentIndex = newIndex
            finalIndex = newIndex
        }
        guard let targetIndex = finalIndex else { return }
        let target = items[targetIndex]
        if selectedID != target.id {
            selectedID = target.id
            selectionState.select(target.id)
            syncService?.send(.selectWorkspace(SelectWorkspace(workspaceID: target.id)))
        }
    }

    @discardableResult
    private func ensureDashboardActivities() -> DashboardActivityController {
        if let existing = dashboardActivities { return existing }
        let created = DashboardActivityController(urlScheme: "walkie")
        dashboardActivities = created
        dashboard.attachActivities(created)
        return created
    }

    @discardableResult
    private func ensureSecureIdentity() -> SecureIdentity {
        if let existing = secureIdentity { return existing }
        let created = SecureIdentity(role: .copilot)
        secureIdentity = created
        return created
    }

    private func startLiveServices() async {
        dashboard.loadInitialSnapshotsIfNeeded()
        _ = ensureDashboardActivities()
        let identity = ensureSecureIdentity()
        let service = await syncStore.ensureServiceAsync() ?? syncStore.ensureService()
        watchDelegate.attachSyncService(service)
        watchDelegate.dictationEnterHandler = { [walkie] in
            await MainActor.run {
                walkie.hasActiveDictationSession
            } ? await walkie.executeReliably(workspaceID: nil) : nil
        }
        setupSync(service: service, identity: identity)
        transcription.refreshCachedModelStateIfNeeded()
        if service.isConnected {
            _ = await walkie.flushOutbox()
        }
    }

    /// Shared by the banner's Cancel and the storage sheet's, which covers
    /// the banner: a walkie cycle waiting on the model ends with the load.
    private func cancelModelLoad() {
        transcription.cancelModelLoad()
        walkie.interrupt()
    }

    @ViewBuilder
    private var mainContent: some View {
        if !isPeerConnected && workspaces.isEmpty {
            ContentUnavailableView {
                Label("Looking for Pilot…", systemImage: "antenna.radiowaves.left.and.right")
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
            } description: {
                Text("Make sure Pilot is running on your Mac.")
                    .foregroundStyle(LegibleSecondaryText.color)
            }
        } else if workspaces.isEmpty {
            ContentUnavailableView(
                "No Workspaces",
                systemImage: "rectangle.on.rectangle.slash",
                description: Text("Create a workspace in Pilot.")
                    .foregroundStyle(LegibleSecondaryText.color)
            )
        } else {
            workspaceList
        }
    }

    private var workspaceList: some View {
        VolumeScrollListView(
            sections: workspaceSections,
            selectedID: $selectedID,
            onHighlightChanged: { workspace in
                selectionState.select(workspace.id)
                syncService?.send(.selectWorkspace(SelectWorkspace(workspaceID: workspace.id)))
            },
            onRowTap: { workspace in
                openWorkspace(workspace)
            },
            externalVolumeObserver: volumeObserver,
            rearmToken: walkie.rearmToken
        ) { workspace, isHighlighted in
            workspaceRow(workspace, isHighlighted: isHighlighted)
        }
    }

    private func openWorkspace(_ workspace: WorkspaceSummary) {
        selectedID = workspace.id
        selectionState.select(workspace.id)
        syncService?.send(.selectWorkspace(SelectWorkspace(workspaceID: workspace.id)))
        drilledPaneID = workspace.selectedTabID ?? workspace.tabs.first?.id
        navigationPath = [workspace.id]
    }

    private func selectTab(workspaceID: UUID, tabID: UUID) {
        tabSelectionState.select(workspaceID: workspaceID, tabID: tabID)
        if let index = workspaces.firstIndex(where: { $0.id == workspaceID }) {
            var updated = workspaces
            updated[index].selectedTabID = tabID
            updateWorkspaces(updated)
        }
        syncService?.send(.selectTab(SelectTab(workspaceID: workspaceID, tabID: tabID)))
    }

    private func prepareSpeechModel(allowRestrictedNetwork: Bool) {
        Task {
            _ = await transcription.loadModel(allowRestrictedNetwork: allowRestrictedNetwork)
        }
    }

    @ViewBuilder
    private func workspaceRow(_ workspace: WorkspaceSummary, isHighlighted: Bool) -> some View {
        let activeTab = workspace.tabs.first(where: \.isActive)
        let subtitle = workspaceSubtitle(for: workspace, activeTab: activeTab)
        HStack(spacing: LiquidGlassMetrics.Spacing.small) {
            Image(systemName: activeTab?.systemImageName ?? "square.stack.3d.up")
                .font(.body.weight(.medium))
                .foregroundStyle(isHighlighted ? Color.white : .accentColor)
                .frame(width: 36, height: 36)
                .background(isHighlighted ? LegibleAccent.color : Color.accentColor.opacity(0.1),
                            in: RoundedRectangle(cornerRadius: LiquidGlassMetrics.Radius.field, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.xxSmall) {
                Text(workspace.name)
                    .font(.body.weight(isHighlighted ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle {
                    HStack(spacing: 6) {
                        if activeTab != nil {
                            Circle()
                                .fill(.green)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(LegibleSecondaryText.color)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: LiquidGlassMetrics.Spacing.xSmall)
            if workspace.badgeCount > 0 {
                Text("\(workspace.badgeCount)")
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, LiquidGlassMetrics.Spacing.xSmall)
                    .padding(.vertical, 2)
                    .background(.red, in: Capsule())
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, LiquidGlassMetrics.Spacing.xxSmall)
        .accessibilityHint("Opens project screens")
    }

    private func workspaceSubtitle(for workspace: WorkspaceSummary, activeTab: TabSummary?) -> String? {
        guard !workspace.tabs.isEmpty else { return nil }
        if let activeTab {
            let label = activeTab.subtitle ?? activeTab.title
            let status = activeTab.statusText ?? "Active"
            let extraCount = workspace.tabs.count - 1
            if extraCount > 0 {
                return "\(label) · \(status) · \(workspace.tabs.count) screens"
            }
            return "\(label) · \(status)"
        }
        let previewNames = workspace.tabs.prefix(3).map { $0.subtitle ?? $0.title }
        if workspace.tabs.count > 3 {
            return previewNames.joined(separator: " · ") + " +\(workspace.tabs.count - 3)"
        }
        return previewNames.joined(separator: " · ")
    }

    private func updateWorkspaces(_ next: [WorkspaceSummary]) {
        guard workspaces != next else { return }
        workspaces = next
        workspaceSections = Self.buildWorkspaceSections(from: next)
    }

    private static func buildWorkspaceSections(
        from workspaces: [WorkspaceSummary]
    ) -> [VolumeScrollSection<WorkspaceSummary>] {
        var pinned: [WorkspaceSummary] = []
        var unpinned: [WorkspaceSummary] = []
        for workspace in workspaces {
            if workspace.isPinned {
                pinned.append(workspace)
            } else {
                unpinned.append(workspace)
            }
        }
        var sections: [VolumeScrollSection<WorkspaceSummary>] = []
        sections.reserveCapacity(2)
        if !pinned.isEmpty {
            sections.append(VolumeScrollSection(id: "pinned", title: "Pinned", items: pinned))
        }
        if !unpinned.isEmpty {
            sections.append(VolumeScrollSection(id: "workspaces", title: "Workspaces", items: unpinned))
        }
        return sections
    }

    @ToolbarContentBuilder
    private var deviceToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            SettingsButton()
        }
        ToolbarItem(placement: .topBarLeading) {
            Button("Speech Storage", systemImage: "waveform.badge.magnifyingglass") {
                transcription.refreshCachedModelState()
                showSpeechStorage = true
            }
        }
        ToolbarItem(placement: .principal) {
            HStack(spacing: LiquidGlassMetrics.Spacing.small) {
                DeviceStatusToolbarIconsView(
                    watchDelegate: watchDelegate,
                    isPeerConnected: isPeerConnected,
                    demoMode: demoMode
                )
            }
            .font(.subheadline.weight(.medium))
        }
    }

    @ViewBuilder
    private var trackpadInset: some View {
        if isPeerConnected {
            GlassEffectContainer(spacing: LiquidGlassMetrics.Spacing.small) {
                VStack(spacing: LiquidGlassMetrics.Spacing.small) {
                    SwipeablePanelSwitcherBar(workspace: selectedWorkspace) { workspaceID, tabID in
                        selectTab(workspaceID: workspaceID, tabID: tabID)
                    }
                    TrackpadView(syncService: syncService)
                }
            }
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func companionPromptCard(_ prompt: CompanionInteractivePrompt) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(prompt.title).font(.headline)
            if let host = prompt.droneName { Label(host, systemImage: "server.rack").font(.caption) }
            Text(prompt.detail).font(.subheadline)
            Menu("Respond") {
                ForEach(prompt.options.indices, id: \.self) { index in
                    Button(prompt.options[index]) {
                        guard isPeerConnected, prompt.expiresAt > Date().timeIntervalSince1970 else { return }
                        syncService?.send(.interactivePromptReply(id: prompt.id, option: index))
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: prompt.id) {
            do { try await Task.sleep(for: .seconds(max(0, prompt.expiresAt - Date().timeIntervalSince1970))) } catch { return }
            companionPrompts.removeAll { $0.id == prompt.id }
        }
    }

    private var selectedWorkspace: WorkspaceSummary? {
        workspaces.first { $0.id == selectedID }
    }

    private var localDeviceStatus: DeviceStatus {
        DeviceStatus(
            isWatchConnected: demoMode ? true : watchDelegate.isWatchReachable
        )
    }

    private func setupSync(service: PeerSyncService, identity: SecureIdentity) {
        buildMonitor.send = { service.send($0) }
        buildMonitor.restore()
        identity.send = { service.send($0) }
        service.onReceive = { message in
            switch message {
            case .workspaceState(let state):
                let mergedWorkspaces = tabSelectionState.apply(to: state.workspaces)
                updateWorkspaces(mergedWorkspaces)
                let nextSelectedID = selectionState.receive(state)
                if navigationPath.isEmpty, selectedID != nextSelectedID {
                    selectedID = nextSelectedID
                }
                if let workflowRuns = state.workflowRuns {
                    buildMonitor.receive(workflowRuns)
                }
                dashboard.receive(
                    actions: state.actionsDashboard,
                    usage: state.usageDashboard,
                    runners: state.runnersDashboard,
                    drones: state.dronesDashboard
                )
            case .interactivePrompt(let prompt):
                guard prompt.isWithinBounds, prompt.expiresAt > Date().timeIntervalSince1970, companionPrompts.count < 32,
                      !companionPrompts.contains(where: { $0.id == prompt.id }) else { return }
                companionPrompts.append(prompt)
            case .interactivePromptDismissed(let id): companionPrompts.removeAll { $0.id == id }
            case .interactivePromptReply, .droneAction: break
            case .workspaceDetail(let snapshot):
                if navigationPath.last == snapshot.workspaceID {
                    let merged = Self.mergeWorkspaceDetail(existing: workspaceDetail, incoming: snapshot)
                    workspaceDetail = merged
                    if drilledPaneID == nil
                        || !merged.panes.contains(where: { $0.id == drilledPaneID }) {
                        drilledPaneID = merged.selectedPaneID ?? merged.panes.first?.id
                    }
                }
            case .buildRunUpdate(let run):
                buildMonitor.receive(run)
            case .deviceKey(let announce):
                identity.receive(announce)
            case .selectWorkspace, .selectTab, .observeWorkspace, .deviceStatus, .mouseMove, .mouseScroll, .mouseClick,
                 .voiceRecord, .transcribedSpeech, .terminalInput, .executeTranscript, .followBuild, .unfollowBuild:
                break
            }
        }
        service.startIfNeeded()
    }

    private static func mergeWorkspaceDetail(
        existing: WorkspaceDetailSnapshot?,
        incoming: WorkspaceDetailSnapshot
    ) -> WorkspaceDetailSnapshot {
        guard incoming.isDelta == true,
              let existing,
              existing.workspaceID == incoming.workspaceID else {
            return WorkspaceDetailSnapshot(
                workspaceID: incoming.workspaceID,
                workspaceName: incoming.workspaceName,
                selectedPaneID: incoming.selectedPaneID,
                panes: incoming.panes
            )
        }
        let updatesByID = Dictionary(uniqueKeysWithValues: incoming.panes.map { ($0.id, $0) })
        var mergedPanes = existing.panes.map { updatesByID[$0.id] ?? $0 }
        let existingIDs = Set(existing.panes.map(\.id))
        for pane in incoming.panes where !existingIDs.contains(pane.id) {
            mergedPanes.append(pane)
        }
        return WorkspaceDetailSnapshot(
            workspaceID: incoming.workspaceID,
            workspaceName: incoming.workspaceName,
            selectedPaneID: incoming.selectedPaneID,
            panes: mergedPanes
        )
    }

    /// Populates the workspace list and detail snapshots with representative
    /// fixture content for screenshots/UITests.
    private func seedDemoState() {
        let terminalID = UUID()
        let agentChatID = UUID()
        let browserID = UUID()
        let editorID = UUID()
        let madeID = UUID()

        let demoTabs: [TabSummary] = [
            TabSummary(
                id: terminalID,
                title: "Terminal",
                systemImageName: "terminal",
                kind: .terminal,
                subtitle: "Claude",
                statusText: "Working",
                isActive: true
            ),
            TabSummary(
                id: agentChatID,
                title: "Agent Chat",
                systemImageName: "bubble.left.and.text.bubble.right",
                kind: .agentChat,
                subtitle: "Codex",
                statusText: "Ready",
                isActive: false
            ),
            TabSummary(
                id: browserID,
                title: "Browser",
                systemImageName: "safari",
                kind: .browser,
                subtitle: "localhost:4321",
                statusText: "WebKit"
            ),
            TabSummary(
                id: editorID,
                title: "Editor",
                systemImageName: "curlybraces",
                kind: .editor,
                subtitle: "ContentView.swift",
                statusText: "~/Developer/made"
            ),
        ]
        let webTabs: [TabSummary] = [
            TabSummary(
                id: UUID(),
                title: "Terminal",
                systemImageName: "terminal",
                kind: .terminal,
                subtitle: "bun dev",
                statusText: "Running bun",
                isActive: true
            ),
            TabSummary(
                id: UUID(),
                title: "Browser",
                systemImageName: "safari",
                kind: .browser,
                subtitle: "blau.app"
            ),
        ]
        let demo: [WorkspaceSummary] = [
            WorkspaceSummary(
                id: madeID,
                name: "made",
                isPinned: true,
                badgeCount: 0,
                tabs: demoTabs,
                selectedTabID: terminalID
            ),
            WorkspaceSummary(id: UUID(), name: "web", badgeCount: 2, tabs: webTabs, selectedTabID: webTabs.first?.id),
            WorkspaceSummary(id: UUID(), name: "infra", badgeCount: 0),
            WorkspaceSummary(id: UUID(), name: "api", badgeCount: 5),
        ]
        updateWorkspaces(demo)
        selectedID = madeID
        workspaceDetail = WorkspaceDetailSnapshot(
            workspaceID: madeID,
            workspaceName: "made",
            selectedPaneID: terminalID,
            panes: [
                PaneSnapshot(
                    id: terminalID,
                    kind: .terminal,
                    title: "Terminal",
                    systemImageName: "terminal",
                    subtitle: "Claude",
                    statusText: "Working",
                    isActive: true,
                    terminalText: """
                    $ claude
                    ● Running SharedTests on iPhone Simulator…
                      ✔ SyncMessage Encoding (18 tests)
                      ✔ Walkie recording and delivery (16 tests)
                      ✔ Transcription model lifecycle (19 tests)
                    ▸ Updating Walkie navigation and live pane pager…
                    """,
                    location: "~/Developer/openblau/src/made",
                    agentName: "Claude"
                ),
                PaneSnapshot(
                    id: agentChatID,
                    kind: .agentChat,
                    title: "Agent Chat",
                    systemImageName: "bubble.left.and.text.bubble.right",
                    subtitle: "Codex",
                    statusText: "Ready",
                    isActive: false,
                    location: "~/Developer/openblau/src/made",
                    agentName: "Codex",
                    agentMessages: [
                        WalkieAgentMessage(id: "1", role: .user, body: "Switch Walkie to Apple SpeechAnalyzer and add live pane previews."),
                        WalkieAgentMessage(id: "2", role: .tool, title: "Edited TranscriptionService.swift", body: "Replaced FluidAudio with SpeechAnalyzer + SpeechTranscriber"),
                        WalkieAgentMessage(id: "3", role: .assistant, body: "Done — Walkie now streams directly through Apple's on-device SpeechAnalyzer with .spokenAudio capture and syncs live terminal and Agent Chat views."),
                    ]
                ),
                PaneSnapshot(
                    id: browserID,
                    kind: .browser,
                    title: "Browser",
                    systemImageName: "safari",
                    subtitle: "Made — Pilot Preview",
                    statusText: "WebKit",
                    urlString: "http://localhost:4321"
                ),
                PaneSnapshot(
                    id: editorID,
                    kind: .editor,
                    title: "Editor",
                    systemImageName: "curlybraces",
                    subtitle: "ContentView.swift",
                    statusText: "~/Developer/made/apple/Sources/Walkie",
                    location: "~/Developer/made/apple/Sources/Walkie/ContentView.swift",
                    editorText: """
                    struct ContentView: View {
                        @State private var navigationPath: [UUID] = []
                        @State private var workspaceDetail: WorkspaceDetailSnapshot?
                    }
                    """
                ),
            ]
        )
        #if DEBUG
        if let scenario = WalkieDemoScenario.current { applyDemoScenario(scenario) }
        #endif
    }

    #if DEBUG
    /// Puts the real views into one fixture state for screenshot review.
    /// Reached only through `-demoMode YES -demoScenario <name>`.
    private func applyDemoScenario(_ scenario: WalkieDemoScenario) {
        let transcript = "Run the release checklist and open a pull request for the widget fixes"
        switch scenario {
        case .searching, .noWorkspaces:
            updateWorkspaces([])
            selectedID = nil
        case .disconnected:
            break
        case .projectDetail:
            if let first = workspaces.first {
                navigationPath = [first.id]
                drilledPaneID = first.selectedTabID ?? first.tabs.first?.id
            }
        case .preparing:
            walkie.applyDemoState(phase: .preparing)
        case .listening:
            walkie.applyDemoState(phase: .recording)
        case .recording:
            transcription.partialText = transcript
            walkie.applyDemoState(phase: .recording)
        case .finishing:
            transcription.partialText = transcript
            walkie.applyDemoState(phase: .finishing)
        case .sent:
            walkie.applyDemoState(
                phase: .idle,
                transcript: transcript,
                statusMessage: "Sent to Pilot. Hold Volume Up to execute."
            )
        case .modelLoading:
            transcription.isModelLoading = true
            transcription.modelLoadingFraction = 0.42
            transcription.isLoadingFromCache = false
            transcription.modelLoadingProgress = "Downloading speech model… 42%"
        case .modelLoadingCached:
            transcription.isModelLoading = true
            transcription.modelLoadingFraction = nil
            transcription.isLoadingFromCache = true
            transcription.modelLoadingProgress = "Preparing on-device speech…"
            transcription.applyDemoStoredModel(installed: true)
        case .storageSheetError:
            storageErrorMessage = "The speech-model download stopped because the network became "
                + "unavailable or restricted."
            showSpeechStorage = true
        case .downloadAlert:
            showModelDownloadConfirmation = true
        case .transcriptionError:
            transcription.modelErrorMessage = "The speech-model download stopped because the network became "
                + "unavailable or restricted. Connect to Wi-Fi or choose Use Cellular to retry."
        case .pairAlert, .keyChangeAlert:
            demoPairingRequest = PeerSyncPairingRequest(
                id: UUID(),
                displayName: "Studio Mac",
                fingerprint: "3F:A9:12:C7:5E:08:B4:D1",
                isKeyChange: scenario == .keyChangeAlert
            )
        case .storageError:
            dashboard.applyDemoPersistenceError()
        case .activityError:
            ensureDashboardActivities().applyDemoActivitiesDisabledError()
        }
    }
    #endif

    private func sendDeviceStatus() {
        guard !demoMode else { return }
        syncService?.send(.deviceStatus(localDeviceStatus))
    }
}

/// DEBUG-only fixture states for screenshot review. Honored only together
/// with `-demoMode YES` (`-demoScenario <name>`); release builds always see
/// `nil`, so their behavior is unchanged.
enum WalkieDemoScenario: String {
    case searching, noWorkspaces, disconnected, projectDetail
    case preparing, listening, recording, finishing, sent
    case modelLoading, modelLoadingCached, storageSheetError
    case downloadAlert, transcriptionError, pairAlert, keyChangeAlert
    case storageError, activityError

    static var current: WalkieDemoScenario? {
        #if DEBUG
        guard UserDefaults.standard.bool(forKey: "demoMode") else { return nil }
        return UserDefaults.standard.string(forKey: "demoScenario").flatMap(Self.init(rawValue:))
        #else
        return nil
        #endif
    }

    static var forcesDisconnected: Bool {
        current == .searching || current == .disconnected
    }

    static var showsWalkieHUD: Bool {
        switch current {
        case .preparing, .listening, .recording, .finishing, .sent: true
        default: false
        }
    }
}

#Preview {
    ContentView(
        syncStore: WalkieSyncStore(service: PeerSyncService(role: .browser, displayName: "Preview")),
        watchDelegate: PhoneSessionDelegate(),
        dashboardActivities: DashboardActivityController(urlScheme: "walkie"),
        demoMode: true
    )
}
