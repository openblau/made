import SwiftUI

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
    @State private var selectionState = WalkieWorkspaceSelectionState()
    @State private var transcription: TranscriptionService
    @State private var walkie: WalkieTalkie
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showModelDownloadConfirmation = false
    @State private var showSpeechStorage = false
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
            start: { await transcription.start(allowRestrictedNetwork: $0) },
            finish: {
                await transcription.stop()
                return transcription.combinedText
            },
            send: { message in
                guard let service = syncStore.service else { return false }
                return await service.sendReliably(message)
            },
            isConnected: { syncStore.service?.isConnected == true }
        ))
    }

    private var syncService: PeerSyncService? { syncStore.service }

    /// In demo mode we treat the peer as connected so the populated
    /// workspace list and trackpad inset render. The live `isConnected`
    /// is untouched on the normal path.
    private var isPeerConnected: Bool {
        (demoMode && !WalkieDemoScenario.forcesDisconnected) || syncService?.isConnected == true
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
        NavigationStack {
            mainContent
            .panelBackground()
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
                // Mirrors the top inset: the controls rise from the bottom
                // edge when Pilot connects and leave the same way.
                VStack(spacing: 0) { trackpadInset }
                    .animation(LiquidGlassMetrics.spring, value: isPeerConnected)
            }
            .safeAreaInset(edge: .top) {
                // Below the toolbar, never over it: isolated subviews own
                // download progress and live transcript observation so ticks
                // never re-evaluate root ContentView, the list, or trackpad.
                WalkieTopInsetView(
                    transcription: transcription,
                    walkie: walkie,
                    demoMode: demoMode,
                    onCancelLoad: cancelModelLoad
                )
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
                    selectedFamily: $dashboardFamily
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
            if demoMode {
                seedDemoState()
                return
            }
            await StartupBenchmarkProbe.waitForFirstFrameCommit()
            guard !Task.isCancelled else { return }
            startLiveServices()
        }
        .onChange(of: watchDelegate.isWatchReachable) {
            sendDeviceStatus()
        }
        .onChange(of: syncService?.isConnected ?? false) { _, connected in
            watchDelegate.updatePilotConnected(connected)
            guard connected else {
                walkie.interrupt()
                return
            }
            sendDeviceStatus()
            buildMonitor.connected()
            let identity = ensureSecureIdentity()
            identity.refreshPeer()
            // Confirm the already-approved pin to the authenticated peer.
            identity.announce()
        }
        .onChange(of: scenePhase) {
            if scenePhase != .active { walkie.interrupt() }
            if scenePhase == .active, !demoMode {
                buildMonitor.connected()
                if dashboardActivities != nil {
                    dashboard.restoreActivities()
                }
            }
        }
        .onDisappear { walkie.interrupt() }
        .alert("Download Speech Model?", isPresented: $showModelDownloadConfirmation) {
            Button("Not Now", role: .cancel) {
            }
            // The recommended path is the alert's one emphasized action (BTN-1).
            Button("Download on Wi-Fi", role: .confirm) {
                prepareSpeechModel(allowRestrictedNetwork: false)
            }
            .keyboardShortcut(.defaultAction)
            Button("Use Cellular") {
                allowRestrictedNetwork = true
                prepareSpeechModel(allowRestrictedNetwork: true)
            }
        } message: {
            Text("On-device transcription requires Parakeet v3 Ultra (about 630 MB). It is downloaded only once and cached on this iPhone. After it finishes, hold Volume Down again to record.")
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

    private func startLiveServices() {
        dashboard.loadInitialSnapshotsIfNeeded()
        _ = ensureDashboardActivities()
        let identity = ensureSecureIdentity()
        let service = syncStore.ensureService()
        watchDelegate.syncService = service
        watchDelegate.updatePilotConnected(service.isConnected)
        setupSync(service: service, identity: identity)
        transcription.refreshCachedModelStateIfNeeded()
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
            // The pulsing antenna is the one loading motion, as in
            // Copilot's Searching overlay; a spinner beside it competed
            // with it (MOT-3, MOT-5).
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
            onVolumeHoldStart: { direction in
                switch WalkieVolumeHoldAction(direction: direction, selectedWorkspaceID: selectedID) {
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
            },
            onVolumeHoldEnd: { direction in
                guard direction == .down else { return }
                walkie.endRecording()
            },
            rearmToken: walkie.rearmToken
        ) { workspace, isHighlighted in
            workspaceRow(workspace, isHighlighted: isHighlighted)
        }
    }

    private func prepareSpeechModel(allowRestrictedNetwork: Bool) {
        Task {
            _ = await transcription.loadModel(allowRestrictedNetwork: allowRestrictedNetwork)
        }
    }

    @ViewBuilder
    private func workspaceRow(_ workspace: WorkspaceSummary, isHighlighted: Bool) -> some View {
        let activeTab = workspace.tabs.first { $0.id == workspace.selectedTabID } ?? workspace.tabs.first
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
                    .lineLimit(1)
                if let activeTab {
                    Text(activeTab.title)
                        .font(.caption)
                        .foregroundStyle(LegibleSecondaryText.color)
                        .lineLimit(1)
                }
            }
            Spacer()
            // Count sits trailing, like system list badges, so names share
            // one leading edge and counts share one trailing edge.
            if workspace.badgeCount > 0 {
                Text("\(workspace.badgeCount)")
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, LiquidGlassMetrics.Spacing.xSmall)
                    .padding(.vertical, 2)
                    .background(.red, in: Capsule())
            }
        }
        .padding(.vertical, LiquidGlassMetrics.Spacing.xxSmall)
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
        // "•••" settings entry, top-left.
        ToolbarItem(placement: .topBarLeading) {
            SettingsButton()
        }
        ToolbarItem(placement: .topBarLeading) {
            // Titled like its neighbors; the toolbar shows the symbol only
            // and the title stays the VoiceOver name.
            Button("Speech Model Storage", systemImage: "waveform.badge.magnifyingglass") {
                transcription.refreshCachedModelStateIfNeeded()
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
                    // Always rendered (fixed height) so the bottom doesn't flash
                    // in/out as workspace state syncs each second; degrades to a
                    // disabled state when the selection has no tabs.
                    TabSwitcherBar(workspace: selectedWorkspace) { workspaceID, tabID in
                        syncService?.send(.selectTab(SelectTab(workspaceID: workspaceID, tabID: tabID)))
                    }
                    TrackpadView(syncService: syncService)
                }
            }
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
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
                updateWorkspaces(state.workspaces)
                let nextSelectedID = selectionState.receive(state)
                if selectedID != nextSelectedID {
                    selectedID = nextSelectedID
                }
                buildMonitor.receive(state.workflowRuns ?? [])
                dashboard.receive(
                    actions: state.actionsDashboard,
                    usage: state.usageDashboard,
                    runners: state.runnersDashboard
                )
            case .buildRunUpdate(let run):
                buildMonitor.receive(run)
            case .deviceKey(let announce):
                identity.receive(announce)
            case .selectWorkspace, .selectTab, .deviceStatus, .mouseMove, .mouseClick,
                 .voiceRecord, .transcribedSpeech, .terminalInput, .executeTranscript, .followBuild, .unfollowBuild:
                break
            }
        }
        service.start()
    }

    /// Populates the workspace list with representative fixture content
    /// for screenshots/UITests. No network, no transcription model load.
    private func seedDemoState() {
        let demoTabs: [TabSummary] = [
            TabSummary(id: UUID(), title: "Terminal 1", systemImageName: "terminal"),
            TabSummary(id: UUID(), title: "Terminal 2", systemImageName: "terminal"),
            TabSummary(id: UUID(), title: "Browser", systemImageName: "safari")
        ]
        let demo: [WorkspaceSummary] = [
            WorkspaceSummary(id: UUID(), name: "made", isPinned: true, badgeCount: 0,
                             tabs: demoTabs, selectedTabID: demoTabs.first?.id),
            WorkspaceSummary(id: UUID(), name: "web", badgeCount: 2),
            WorkspaceSummary(id: UUID(), name: "infra", badgeCount: 0),
            WorkspaceSummary(id: UUID(), name: "api", badgeCount: 5)
        ]
        updateWorkspaces(demo)
        selectedID = demo.first?.id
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
            transcription.modelLoadingProgress = "Loading cached speech model…"
            // A cached load has a stored model; without this the sheet's
            // Stored row reads "Not downloaded" beside it.
            transcription.applyDemoStoredModel(bytes: 632_000_000)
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

/// Isolates high-frequency download progress and live transcript observation
/// from root `ContentView` so ticks never re-evaluate the workspace list,
/// `TabSwitcherBar`, or `TrackpadView`.
private struct WalkieTopInsetView: View {
    let transcription: TranscriptionService
    let walkie: WalkieTalkie
    let demoMode: Bool
    let onCancelLoad: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ModelLoadingBannerView(
                transcription: transcription,
                onCancelLoad: onCancelLoad
            )
            WalkieStatusHUDView(
                walkie: walkie,
                transcription: transcription,
                demoMode: demoMode
            )
        }
    }
}

/// Floating download status with its Cancel control beside it: two sibling
/// glass shapes in one container, never glass stacked on glass.
private struct ModelLoadingBannerView: View {
    let transcription: TranscriptionService
    let onCancelLoad: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(spacing: 0) {
            if transcription.isModelLoading {
                bannerContent
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(LiquidGlassMetrics.spring, value: transcription.isModelLoading)
    }

    private var bannerContent: some View {
        // Container spacing below the stack gap: the two shapes render
        // together but stay distinct instead of blending into one blob.
        GlassEffectContainer(spacing: LiquidGlassMetrics.Spacing.xSmall) {
            if dynamicTypeSize.isAccessibilitySize {
                // Accessibility sizes: one column, so the status wraps by
                // words at full width and Cancel never hyphenates (TYPE-4).
                VStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                    VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.xSmall) {
                        progressIndicator
                        statusText
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(LiquidGlassMetrics.Spacing.medium)
                    .glassEffect(.regular, in: RoundedRectangle(
                        cornerRadius: LiquidGlassMetrics.Radius.panel, style: .continuous
                    ))
                    cancelButton(fullWidth: true)
                }
            } else {
                HStack(spacing: LiquidGlassMetrics.Spacing.small) {
                    HStack(spacing: LiquidGlassMetrics.Spacing.small) {
                        progressIndicator
                            .frame(width: transcription.modelLoadingFraction == nil ? nil : 56)
                        statusText
                        Spacer(minLength: 0)
                    }
                    // Capsule ends are half the height wide; the larger side
                    // inset keeps the progress bar off the curve.
                    .padding(.horizontal, LiquidGlassMetrics.Spacing.large)
                    .padding(.vertical, LiquidGlassMetrics.Spacing.xSmall)
                    .frame(maxHeight: .infinity)
                    .glassEffect(.regular, in: Capsule())

                    cancelButton(fullWidth: false)
                }
                // Both capsules take the taller one's height, so the status and
                // its Cancel read as one row of matching shapes (LAY-4).
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, LiquidGlassMetrics.Spacing.medium)
        .padding(.bottom, LiquidGlassMetrics.Spacing.xSmall)
    }

    @ViewBuilder
    private var progressIndicator: some View {
        if let fraction = transcription.modelLoadingFraction {
            ProgressView(value: fraction)
        } else {
            ProgressView()
        }
    }

    private var statusText: some View {
        Text(transcription.modelLoadingProgress)
            .font(.footnote)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func cancelButton(fullWidth: Bool) -> some View {
        Button(action: onCancelLoad) {
            // Full width below the status at accessibility sizes; beside it,
            // the label stretches to the status capsule's height.
            Text("Cancel")
                .frame(maxWidth: fullWidth ? .infinity : nil, maxHeight: fullWidth ? nil : .infinity)
        }
        .liquidGlassButtonStyle()
        .buttonBorderShape(.capsule)
    }
}

/// Isolates live walkie-talkie phase, status copy, and streaming transcript
/// updates into a lightweight subview so partial tokens only redraw this HUD.
private struct WalkieStatusHUDView: View {
    let walkie: WalkieTalkie
    let transcription: TranscriptionService
    let demoMode: Bool

    var body: some View {
        VStack(spacing: 0) {
            if !demoMode || WalkieDemoScenario.showsWalkieHUD,
               walkie.phase != .idle || walkie.statusMessage != nil {
                // The HUD panel and its Share button are sibling glass shapes in
                // one container, like the download banner and its Cancel: the
                // button gets real glass without stacking it on the panel's.
                GlassEffectContainer(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                    VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.xSmall) {
                        statusPanel
                        if walkie.phase == .idle, !walkie.transcript.isEmpty {
                            ShareLink("Copy or Share Transcript", item: walkie.transcript)
                                .font(.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                                .liquidGlassButtonStyle()
                                .buttonBorderShape(.capsule)
                                .controlSize(.small)
                        }
                    }
                }
                .padding(.horizontal, LiquidGlassMetrics.Spacing.medium)
                .padding(.bottom, LiquidGlassMetrics.Spacing.xSmall)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(LiquidGlassMetrics.spring, value: walkie.phase)
        // An idle status message alone also shows/hides the HUD.
        .animation(LiquidGlassMetrics.spring, value: walkie.statusMessage)
    }

    private var statusPanel: some View {
        VStack(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.xSmall) {
            Group {
                switch walkie.phase {
                case .preparing:
                    Label("Preparing microphone…", systemImage: "mic")
                case .recording:
                    // The pulsing red glyph carries the recording signal
                    // (COL-4); the footnote copy stays primary so it keeps
                    // contrast on the glass HUD (TYPE-3).
                    Label {
                        Text("Recording — release Volume Down to send")
                    } icon: {
                        Image(systemName: "mic.fill")
                            .foregroundStyle(.red)
                            .symbolEffect(.pulse, options: .repeating)
                    }
                case .finishing:
                    Label("Finishing transcription…", systemImage: "waveform")
                case .idle:
                    if let message = walkie.statusMessage { Text(message) }
                }
            }
            // Status lines wrap rather than truncate; under pressure the
            // transcript below gives up height first (TYPE-4).
            .fixedSize(horizontal: false, vertical: true)
            let text = walkie.displayedTranscript(liveText: transcription.combinedText)
            if !text.isEmpty || walkie.phase == .recording {
                WalkieTranscriptView(text: text, isRecording: walkie.phase == .recording)
            }
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(LiquidGlassMetrics.Spacing.medium)
        // Transient HUD floating over the list, not a full-bleed slab
        // under the (already glass) navigation bar.
        .glassEffect(.regular, in: RoundedRectangle(
            cornerRadius: LiquidGlassMetrics.Radius.panel, style: .continuous
        ))
    }
}

/// Isolates `transcription.modelErrorMessage` observation out of root `ContentView`.
private struct SpeechErrorAlertHost: View {
    let transcription: TranscriptionService
    @Binding var allowRestrictedNetwork: Bool
    @Binding var storageErrorMessage: String?
    @Binding var showSpeechStorage: Bool
    let onPrepareSpeechModel: (Bool) -> Void

    var body: some View {
        Color.clear
            .alert("Transcription Unavailable", isPresented: Binding(
                get: { transcription.modelErrorMessage != nil },
                set: { if !$0 { transcription.modelErrorMessage = nil } }
            )) {
                Button("Retry", role: .confirm) {
                    transcription.modelErrorMessage = nil
                    onPrepareSpeechModel(allowRestrictedNetwork)
                }
                .keyboardShortcut(.defaultAction)
                Button("Use Cellular") {
                    transcription.modelErrorMessage = nil
                    allowRestrictedNetwork = true
                    onPrepareSpeechModel(true)
                }
                Button("Manage Storage") {
                    storageErrorMessage = transcription.modelErrorMessage
                    transcription.modelErrorMessage = nil
                    showSpeechStorage = true
                }
                Button("Not Now", role: .cancel) { transcription.modelErrorMessage = nil }
            } message: {
                Text(transcription.modelErrorMessage ?? "")
            }
    }
}

/// Isolates `watchDelegate.isWatchReachable` observation so Watch reachability
/// flips only redraw the top-right status icons.
private struct DeviceStatusToolbarIconsView: View {
    let watchDelegate: PhoneSessionDelegate
    let isPeerConnected: Bool
    let demoMode: Bool

    private var connectedDevices: [ConnectedDevice] {
        ConnectedDeviceCatalog.devices(
            for: .copilot,
            peerConnected: isPeerConnected,
            deviceStatus: DeviceStatus(
                isWatchConnected: demoMode ? true : watchDelegate.isWatchReachable
            )
        )
    }

    var body: some View {
        ForEach(connectedDevices) { device in
            Image(systemName: device.kind.systemImageName)
                .symbolVariant(device.kind.usesFillVariant ? .fill : .none)
                .foregroundStyle(device.isConnected ? .green : .secondary)
                .accessibilityLabel(device.name ?? device.kind.displayName)
                .accessibilityValue(device.isConnected ? "Connected" : "Disconnected")
                .help(device.name ?? device.kind.displayName)
        }
    }
}

/// DEBUG-only fixture states for screenshot review. Honored only together
/// with `-demoMode YES` (`-demoScenario <name>`); release builds always see
/// `nil`, so their behavior is unchanged.
enum WalkieDemoScenario: String {
    case searching, noWorkspaces, disconnected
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

    /// Demo mode normally fakes a connected Pilot; these show the
    /// disconnected states instead.
    static var forcesDisconnected: Bool {
        current == .searching || current == .disconnected
    }

    /// Demo mode hides the walkie HUD unless a HUD fixture is selected.
    static var showsWalkieHUD: Bool {
        switch current {
        case .preparing, .listening, .recording, .finishing, .sent: true
        default: false
        }
    }
}

/// Which storage controls the speech sheet offers. While a load runs, the
/// sheet covers the main banner, so it offers that banner's Cancel instead
/// of download actions a tap would silently join.
struct SpeechStorageControls: Equatable {
    /// The Cancel title while a load runs, else `nil`.
    let cancelTitle: String?
    /// Remove Download, for a stored (possibly partial) or loaded model.
    let showsRemove: Bool
    let removeEnabled: Bool
    /// Download on Wi-Fi / Use Cellular: only with nothing stored and idle.
    let showsDownload: Bool

    /// `isCachedLoad` comes from the service's load preparation, not from a
    /// missing fraction: cancelling or an indeterminate download also clears
    /// the fraction, and must keep reading "Cancel Download".
    init(isLoading: Bool, isCachedLoad: Bool, hasStoredModel: Bool, isLoaded: Bool) {
        let stored = hasStoredModel || isLoaded
        cancelTitle = isLoading ? (isCachedLoad ? "Cancel Loading" : "Cancel Download") : nil
        showsRemove = stored
        removeEnabled = stored && !isLoading
        showsDownload = !stored && !isLoading
    }

    /// The live service error wins; otherwise the one carried in from the
    /// "Transcription Unavailable" alert.
    static func displayedError(service: String?, carried: String?) -> String? {
        service ?? carried
    }
}

private struct SpeechModelStorageView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var transcription: TranscriptionService
    /// The error carried in from "Manage Storage"; cleared by the next action.
    @Binding var errorMessage: String?
    let onCancelLoad: () -> Void

    private var controls: SpeechStorageControls {
        SpeechStorageControls(
            isLoading: transcription.isModelLoading,
            isCachedLoad: transcription.isLoadingFromCache,
            hasStoredModel: transcription.hasStoredModel,
            isLoaded: transcription.isModelLoaded
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let message = SpeechStorageControls.displayedError(
                        service: transcription.modelErrorMessage, carried: errorMessage
                    ) {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                            .font(.footnote)
                            // Separator starts at the glyph, like every other row.
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                    }
                    valueRow("Model", SpeechModelCache.displayName)
                    valueRow("Download size", SpeechModelCache.downloadSize)
                    valueRow("Stored", transcription.cachedModelSize)
                    if transcription.isModelLoading {
                        loadingRow
                    }
                    storageControls
                } header: {
                    Text("On-device Speech Model")
                        .foregroundStyle(LegibleSecondaryText.color)
                } footer: {
                    Text("The model stays on this iPhone and transcription audio is processed on-device.")
                        .foregroundStyle(LegibleSecondaryText.color)
                }
                Section {
                    Text("Parakeet Ultra by Moondream, based on NVIDIA Parakeet v3. Core ML conversion and quantization by Fluid Inference.")
                    Link("Model and attribution", destination: URL(string: "https://huggingface.co/FluidInference/parakeet-ultra-coreml")!)
                    Link("CC BY 4.0 license", destination: URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
                } header: {
                    Text("Model Credits")
                        .foregroundStyle(LegibleSecondaryText.color)
                }
            }
            .scrollContentBackground(.hidden)
            .panelBackground()
            .navigationTitle("Speech Storage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// A value row whose value stays secondary under its label but in the
    /// legible gray. Every secondary gray in this sheet measured under 4.5:1
    /// in light mode: values (138,138,142) 3.5:1 on the white row, section
    /// headers and footer (133,133,139) 3.3:1 on the grouped background, the
    /// loading status (127,127,127) 4.0:1 (TYPE-3).
    private func valueRow(_ title: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value).foregroundStyle(LegibleSecondaryText.color)
        }
    }

    /// Designed loading state while the sheet covers the main screen's
    /// download banner (MOT-5). Like the banner, it becomes one column at
    /// accessibility sizes so the status wraps by words at full width
    /// instead of squeezing beside a fixed-width bar (TYPE-4).
    private var loadingRow: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: LiquidGlassMetrics.Spacing.small))
            : AnyLayout(HStackLayout(spacing: LiquidGlassMetrics.Spacing.small))
        return layout {
            if let fraction = transcription.modelLoadingFraction {
                ProgressView(value: fraction)
                    .frame(width: dynamicTypeSize.isAccessibilitySize ? nil : 72)
            } else {
                ProgressView()
            }
            // Secondary under the row labels, in the legible gray (`valueRow`).
            Text(transcription.modelLoadingProgress)
                .font(.footnote)
                .foregroundStyle(LegibleSecondaryText.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        // The separator below starts under the bar or spinner, the row's
        // leading edge, not under the status text.
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
    }

    @ViewBuilder
    private var storageControls: some View {
        let controls = controls
        if let cancelTitle = controls.cancelTitle {
            // Plain, like the main banner's Cancel: stopping a download
            // keeps what is stored, so it is not destructive.
            Button(cancelTitle) {
                errorMessage = nil
                onCancelLoad()
            }
        }
        if controls.showsRemove {
            Button("Remove Download", role: .destructive) {
                errorMessage = nil
                Task { await transcription.removeCachedModel() }
            }
            .disabled(!controls.removeEnabled)
        }
        if controls.showsDownload {
            Button("Download on Wi-Fi") {
                errorMessage = nil
                Task { _ = await transcription.loadModel(allowRestrictedNetwork: false) }
            }
            Button("Use Cellular") {
                errorMessage = nil
                Task { _ = await transcription.loadModel(allowRestrictedNetwork: true) }
            }
        }
    }
}

/// Tab switcher above the trackpad: the left half is "previous", the right
/// half is "next" (big tap targets), with the active tab's name floating in
/// the middle. Tracks Pilot's selection as state syncs back.
private struct TabSwitcherBar: View {
    let workspace: WorkspaceSummary?
    /// (workspaceID, tabID)
    let onSelectTab: (UUID, UUID) -> Void

    /// Same feel as volume up/down list navigation (VolumeObserver.tapHaptic).
    /// Hoisted to a static instance so SwiftUI `body` evaluations never allocate
    /// a new `UIImpactFeedbackGenerator`.
    private static let selectHaptic = UIImpactFeedbackGenerator(style: .medium)

    /// A capsule of this height has the trackpad's corner radius
    /// (height / 2 = 32) so the pair reads as one control group.
    private let barHeight: CGFloat = 64

    private var tabs: [TabSummary] { workspace?.tabs ?? [] }

    private var currentIndex: Int {
        if let id = workspace?.selectedTabID,
           let i = tabs.firstIndex(where: { $0.id == id }) {
            return i
        }
        return 0
    }

    private var current: TabSummary? {
        tabs.indices.contains(currentIndex) ? tabs[currentIndex] : tabs.first
    }

    var body: some View {
        ZStack {
            // Two full-height tap halves drive prev/next.
            HStack(spacing: 0) {
                half(title: "Previous Tab", systemImage: "chevron.left", delta: -1, alignment: .leading)
                half(title: "Next Tab", systemImage: "chevron.right", delta: 1, alignment: .trailing)
            }
            // Centered label sits on top but passes touches through to the
            // halves below.
            centerLabel
                .padding(.horizontal, 56)
                .allowsHitTesting(false)
        }
        .frame(height: barHeight)
        // The halves are full rectangles (every point of the bar stays a
        // tap target); clipping to the capsule makes each pressed wash
        // exactly one half of the glass shape (concentric by construction,
        // LAY-4).
        .clipShape(Capsule())
        // Floating control: interactive Liquid Glass capsule (height 64,
        // radius 32 — the trackpad's radius) sharing the trackpad's
        // horizontal insets so the two controls line up as a pair.
        .glassEffect(.regular.interactive(), in: Capsule())
        .padding(.horizontal, LiquidGlassMetrics.Spacing.medium)
        // A fixed-height control: past AX1 the tab name truncated to a few
        // letters ("Termi…"), so its text stops growing there (TYPE-4).
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    @ViewBuilder
    private var centerLabel: some View {
        if let current {
            HStack(spacing: LiquidGlassMetrics.Spacing.xSmall) {
                Image(systemName: current.systemImageName)
                    .font(.subheadline)
                Text(current.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
            }
        } else {
            // Regular weight (a tab title is semibold) but primary color:
            // secondary on the glass bar measured about 2.9:1 (TYPE-3).
            Text("No tabs")
                .font(.callout)
        }
    }

    @ViewBuilder
    private func half(title: LocalizedStringKey, systemImage: String, delta: Int, alignment: Alignment) -> some View {
        let target = currentIndex + delta
        let enabled = tabs.indices.contains(target)
        Button {
            guard let workspace, tabs.indices.contains(target) else { return }
            Self.selectHaptic.impactOccurred()
            onSelectTab(workspace.id, tabs[target].id)
        } label: {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: alignment) {
                    Image(systemName: systemImage)
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, LiquidGlassMetrics.Spacing.xLarge)
                        // Monochrome on glass; tint is reserved for state (COL-4).
                        .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                }
        }
        // Each half is a segment of the glass capsule: a rectangular pressed
        // wash, clipped to the capsule by the bar, instead of a dead plain
        // style (BTN-5). A rounded wash here would also round the hit shape
        // and leave dead corners at the bar's center.
        .buttonStyle(.liquidGlassPressable(cornerRadius: 0))
        .disabled(!enabled)
        .accessibilityLabel(Text(title))
    }
}

#Preview {
    ContentView(
        syncStore: WalkieSyncStore(service: PeerSyncService(role: .browser, displayName: "Preview")),
        watchDelegate: PhoneSessionDelegate(),
        dashboardActivities: DashboardActivityController(urlScheme: "walkie")
    )
}

/// Keeps the newest words visible without expanding the workspace list inset.
struct WalkieTranscriptView: View {
    let text: String
    let isRecording: Bool
    @ScaledMetric(relativeTo: .body) private var scaledTranscriptHeight = 96.0

    /// About four lines by default; at accessibility sizes it stops at
    /// 160pt (three lines at AX3) so the HUD never pushes the list and the
    /// trackpad off screen or slides under the toolbar.
    private var transcriptHeight: CGFloat { min(scaledTranscriptHeight, 160) }

    var body: some View {
        if isRecording {
            // A stable box while words stream in, so the HUD never jitters.
            scrollingTranscript
                .frame(height: transcriptHeight)
        } else {
            // A finished transcript takes only the height it needs, up to
            // the same cap, so a short result leaves no empty band between
            // it and Share (LAY-1); a long one scrolls.
            CappedHeightLayout(maxHeight: transcriptHeight) {
                scrollingTranscript
            }
        }
    }

    private var transcriptText: some View {
        VStack(alignment: .leading, spacing: 0) {
            if text.isEmpty && isRecording {
                // A glyph, not a dimmed color, marks the placeholder:
                // secondary text on the glass HUD measured 2.9:1 (TYPE-3).
                Label {
                    Text("Listening…")
                } icon: {
                    Image(systemName: "waveform")
                        .symbolEffect(.variableColor.iterative, options: .repeating)
                }
            } else {
                Text(text)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("walkie.transcript")
            }
            Color.clear.frame(height: 1).id("transcriptEnd")
        }
        .font(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var scrollingTranscript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                transcriptText
            }
            .defaultScrollAnchor(.bottom)
            .defaultScrollAnchor(.top, for: .alignment)
            // Earlier words scrolled past the top fade out over a 8pt band
            // instead of a half-clipped line butting against the status
            // above. The matching top margin keeps unscrolled text clear of
            // the fade.
            .contentMargins(.top, LiquidGlassMetrics.Spacing.xSmall, for: .scrollContent)
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: LiquidGlassMetrics.Spacing.xSmall)
                    Color.black
                }
            }
            // The fade band sits in the HUD's existing 8pt gap above, so
            // the status-to-transcript spacing stays 8pt (LAY-5).
            .padding(.top, -LiquidGlassMetrics.Spacing.xSmall)
            .onChange(of: text) {
                proxy.scrollTo("transcriptEnd", anchor: .bottom)
            }
        }
    }
}

/// Sizes its single child to the child's ideal height, capped at `maxHeight`
/// (a scroll view's ideal height is its content's), and fills the offered
/// width.
private struct CappedHeightLayout: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let ideal = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let height = min(ideal.height, maxHeight, proposal.height ?? .infinity)
        return CGSize(width: proposal.width ?? ideal.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
