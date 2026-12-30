import Darwin
import Foundation
import Observation

/// The local replica of Pilot's workspaces, inbox and inspector lists,
/// plus everything that is Copilot's own: which workspace, pane and
/// inspector section are showing, and which groups are collapsed. Pilot's
/// selection never moves Copilot's, and the reverse.
///
/// The last state from Pilot is kept on disk so the lists are still here
/// while the Mac is unreachable.
@MainActor
final class CopilotStore {
    enum ListMode: String { case workspaces, inbox }

    /// Granular domains carried on `didChange` notifications so each column
    /// only re-renders when state it actually displays changed.
    struct Change: OptionSet, Sendable {
        let rawValue: UInt

        static let state = Change(rawValue: 1 << 0)
        static let selection = Change(rawValue: 1 << 1)
        static let listMode = Change(rawValue: 1 << 2)
        static let inspector = Change(rawValue: 1 << 3)
        static let inspectorTab = Change(rawValue: 1 << 4)
        static let connection = Change(rawValue: 1 << 5)
        static let usage = Change(rawValue: 1 << 6)
        static let appearance = Change(rawValue: 1 << 7)
        static let pairing = Change(rawValue: 1 << 8)
        static let statusText = Change(rawValue: 1 << 9)

        static let all: Change = [
            .state, .selection, .listMode, .inspector, .inspectorTab,
            .connection, .usage, .appearance, .pairing, .statusText,
        ]
    }

    nonisolated static let didChange = Notification.Name("CopilotStore.didChange")
    nonisolated static let changeKey = "change"

    nonisolated static func changes(from notification: Notification) -> Change {
        (notification.userInfo?[changeKey] as? Change) ?? .all
    }

    let link: MirrorModel
    private let defaults: UserDefaults
    private let cacheURL: URL?
    private let persistenceDebounce: Duration?
    private let persistenceWriter = CopilotStatePersistenceWriter()

    private(set) var state = CopilotSync.State()
    private(set) var inspector: CopilotSync.Inspector?
    private(set) var isConnected = false
    private(set) var usage: UsageDashboardSnapshot?

    /// O(1) indexed views over `state`, rebuilt atomically when `state` changes.
    private(set) var workspacesByID: [UUID: CopilotSync.Workspace] = [:]
    private(set) var jobsByPaneID: [UUID: CopilotSync.Job] = [:]
    private(set) var groupNamesByID: [UUID: String] = [:]
    private(set) var pinnedWorkspaces: [CopilotSync.Workspace] = []
    private(set) var jobsByState: [CopilotSync.JobState: [CopilotSync.Job]] = [:]
    private(set) var attentionCount = 0

    private(set) var selectedWorkspaceID: UUID?
    private(set) var listMode: ListMode
    private(set) var inspectorTab: CopilotSync.InspectorTab
    private(set) var collapsedGroups: Set<UUID>
    private var selectedPanes: [UUID: UUID] = [:]
    /// Whether the inspector column is on screen, so Pilot only polls
    /// GitHub for a list someone is reading.
    private(set) var isInspectorVisible = false

    private var lastPairingRequestID: UUID?
    private var lastPilotAppearanceDark: Bool?
    private var lastStatusText: String
    private var lastPersistedState: CopilotSync.State?
    private var pendingPersistState: CopilotSync.State?
    private var persistDebounceTask: Task<Void, Never>?
    private var cacheLoadTask: Task<Void, Never>?
    private var needsDeferredCacheLoad: Bool
    private var hasReceivedLiveState = false
    private var createdSyncCacheDirectory = false

    private enum Key {
        static let workspace = "kneeboard.selectedWorkspace"
        static let listMode = "kneeboard.listMode"
        static let inspectorTab = "kneeboard.inspectorTab"
        static let collapsedGroups = "kneeboard.collapsedGroups"
    }

    init(
        link: MirrorModel,
        defaults: UserDefaults = .standard,
        cacheURL: URL? = CopilotStore.defaultCacheURL,
        deferInitialCacheLoad: Bool = false,
        persistenceDebounce: Duration? = nil
    ) {
        self.link = link
        self.defaults = defaults
        self.cacheURL = cacheURL
        self.persistenceDebounce = persistenceDebounce
        lastStatusText = link.statusText
        lastPairingRequestID = link.pairingRequest?.id
        lastPilotAppearanceDark = link.pilotAppearanceDark
        selectedWorkspaceID = defaults.string(forKey: Key.workspace).flatMap(UUID.init(uuidString:))
        listMode = defaults.string(forKey: Key.listMode).flatMap(ListMode.init(rawValue:)) ?? .workspaces
        inspectorTab = defaults.string(forKey: Key.inspectorTab).flatMap(CopilotSync.InspectorTab.init(rawValue:)) ?? .actions
        collapsedGroups = Set((defaults.stringArray(forKey: Key.collapsedGroups) ?? []).compactMap(UUID.init(uuidString:)))

        if link.isDemoMode {
            needsDeferredCacheLoad = false
            state = CopilotDemo.state
            isConnected = link.isDemoConnected
            usage = CopilotDemo.usage
            rebuildIndices()
            selectedWorkspaceID = state.workspaces.first?.id
            inspector = CopilotDemo.inspector(for: selectedWorkspaceID)
            reconcileSelection()
        } else if deferInitialCacheLoad, cacheURL != nil {
            // Defer disk read until after first frame without clobbering the
            // saved workspace selection before cached workspaces arrive.
            needsDeferredCacheLoad = true
        } else {
            needsDeferredCacheLoad = false
            if let cacheURL, let cached = Self.loadCachedStateSync(from: cacheURL) {
                state = cached
                lastPersistedState = cached
                rebuildIndices()
            }
            reconcileSelection()
        }

        link.wantsMirroring = false
        link.onCopilotState = { [weak self] in self?.apply($0) }
        link.onCopilotInspector = { [weak self] in self?.apply($0) }
        link.onCopilotSessionStarted = { [weak self] in self?.sendSubscription() }
        observeLink(postChanges: false)
    }

    isolated deinit {
        persistDebounceTask?.cancel()
        cacheLoadTask?.cancel()
    }

    static var defaultCacheURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("kneeboard-state.json")
    }

    /// Hydrates cached offline state off `@MainActor` after first frame.
    func loadCachedStateIfNeeded() {
        guard needsDeferredCacheLoad, let cacheURL, !hasReceivedLiveState else { return }
        needsDeferredCacheLoad = false
        cacheLoadTask = Task(priority: .userInitiated) { [weak self, persistenceWriter] in
            let cached = await persistenceWriter.load(from: cacheURL)
            guard let self, !Task.isCancelled, !self.hasReceivedLiveState else { return }
            self.cacheLoadTask = nil
            if let cached {
                self.state = cached
                self.lastPersistedState = cached
                self.rebuildIndices()
                self.reconcileSelection()
                self.changed([.state, .selection])
            } else {
                let previousSelection = self.selectedWorkspaceID
                self.reconcileSelection()
                if self.selectedWorkspaceID != previousSelection {
                    self.changed(.selection)
                }
            }
        }
    }

    /// Flushes any pending debounced state persistence off `@MainActor`.
    func flushPersistence() {
        persistDebounceTask?.cancel()
        persistDebounceTask = nil
        guard let cacheURL, let pending = pendingPersistState else { return }
        pendingPersistState = nil
        guard pending != lastPersistedState else { return }
        lastPersistedState = pending
        Task(priority: .utility) { [persistenceWriter] in
            await persistenceWriter.write(pending, to: cacheURL)
        }
    }

    // MARK: - Derived

    func workspace(_ id: UUID?) -> CopilotSync.Workspace? {
        id.flatMap { workspacesByID[$0] }
    }

    var selectedWorkspace: CopilotSync.Workspace? { workspace(selectedWorkspaceID) }

    func selectedPaneID(in workspace: CopilotSync.Workspace) -> UUID? {
        if let local = selectedPanes[workspace.id], workspace.panes.contains(where: { $0.id == local }) { return local }
        return workspace.selectedPaneID ?? workspace.panes.first?.id
    }

    func job(forPane paneID: UUID) -> CopilotSync.Job? { jobsByPaneID[paneID] }

    func groupName(_ id: UUID) -> String { groupNamesByID[id] ?? "Group" }

    /// The inspector lists, only when they belong to the selected workspace.
    var currentInspector: CopilotSync.Inspector? {
        inspector?.workspaceID == selectedWorkspaceID ? inspector : nil
    }

    // MARK: - Local selection

    func selectWorkspace(_ id: UUID?) {
        guard id != selectedWorkspaceID else { return }
        selectedWorkspaceID = id
        defaults.set(id?.uuidString, forKey: Key.workspace)
        sendSubscription()
        changed(.selection)
    }

    func selectPane(_ paneID: UUID, in workspaceID: UUID) {
        guard selectedPanes[workspaceID] != paneID else { return }
        selectedPanes[workspaceID] = paneID
        changed(.selection)
    }

    func setListMode(_ mode: ListMode) {
        guard mode != listMode else { return }
        listMode = mode
        defaults.set(mode.rawValue, forKey: Key.listMode)
        changed(.listMode)
    }

    func setInspectorTab(_ tab: CopilotSync.InspectorTab) {
        guard tab != inspectorTab else { return }
        inspectorTab = tab
        defaults.set(tab.rawValue, forKey: Key.inspectorTab)
        sendSubscription()
        changed(.inspectorTab)
    }

    func setInspectorVisible(_ visible: Bool) {
        guard visible != isInspectorVisible else { return }
        isInspectorVisible = visible
        sendSubscription()
    }

    func setGroup(_ id: UUID, collapsed: Bool) {
        guard collapsedGroups.contains(id) != collapsed else { return }
        if collapsed { collapsedGroups.insert(id) } else { collapsedGroups.remove(id) }
        defaults.set(collapsedGroups.map(\.uuidString).sorted(), forKey: Key.collapsedGroups)
    }

    /// Opens a job's pane and tells Pilot it has been looked at in a single
    /// state transition so UI columns render once.
    func open(_ job: CopilotSync.Job) {
        var didChange = false
        if selectedPanes[job.workspaceID] != job.paneID {
            selectedPanes[job.workspaceID] = job.paneID
            didChange = true
        }
        if selectedWorkspaceID != job.workspaceID {
            selectedWorkspaceID = job.workspaceID
            defaults.set(job.workspaceID.uuidString, forKey: Key.workspace)
            sendSubscription()
            didChange = true
        }
        if didChange { changed(.selection) }
        link.sendCommand(.markJobSeen(paneID: job.paneID))
    }

    // MARK: - Commands

    func respond(to prompt: CompanionInteractivePrompt, option: Int) {
        guard isConnected, state.prompts?.contains(prompt) == true, prompt.expiresAt > Date().timeIntervalSince1970,
              prompt.options.indices.contains(option) else { return }
        link.sendCommand(.replyToPrompt(id: prompt.id, option: option))
    }

    func refreshInspector() { link.sendCommand(.refreshInspector) }
    func setPinned(_ workspace: CopilotSync.Workspace, _ pinned: Bool) {
        link.sendCommand(.setPinned(workspaceID: workspace.id, isPinned: pinned))
    }

    /// Returns false when the name is empty or too long to send.
    @discardableResult
    func rename(_ workspace: CopilotSync.Workspace, to name: String) -> Bool {
        link.sendCommand(.renameWorkspace(workspaceID: workspace.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    func addPane(_ kind: CopilotSync.PaneKind, to workspace: CopilotSync.Workspace) {
        link.sendCommand(.addPane(workspaceID: workspace.id, kind: kind))
    }

    func closePane(_ pane: CopilotSync.Pane, in workspace: CopilotSync.Workspace) {
        link.sendCommand(.closePane(workspaceID: workspace.id, paneID: pane.id))
    }

    func sendIssuePrompt(_ issue: CopilotSync.Issue) {
        guard let selectedWorkspaceID else { return }
        link.sendCommand(.sendIssuePrompt(workspaceID: selectedWorkspaceID, issueNumber: issue.number))
    }

    private func sendSubscription() {
        let workspaceID = isInspectorVisible && inspectorTab != .usage ? selectedWorkspace?.id : nil
        link.sendCommand(.subscribeInspector(workspaceID: workspaceID, tab: inspectorTab))
    }

    // MARK: - Incoming

    private static let relativeAgeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        formatter.locale = .autoupdatingCurrent
        return formatter
    }()

    private func apply(_ incoming: CopilotSync.State) {
        hasReceivedLiveState = true
        needsDeferredCacheLoad = false
        cacheLoadTask?.cancel()
        cacheLoadTask = nil

        let resolved: CopilotSync.State
        if incoming.delta != nil {
            guard let merged = state.applying(incoming) else {
                // Revision or session-log mismatch: ask Pilot for a full state.
                link.sendCommand(.requestFullState)
                return
            }
            resolved = merged
        } else {
            resolved = incoming
        }

        guard resolved != state else { return }
        let previousSelection = selectedWorkspaceID
        let hadSelection = selectedWorkspace != nil
        state = resolved
        rebuildIndices()
        reconcileSelection()
        if hadSelection != (selectedWorkspace != nil) { sendSubscription() }
        let cache = CopilotSync.State(
            workspaces: resolved.workspaces,
            sidebar: resolved.sidebar,
            jobs: resolved.jobs,
            cockpitWorkspaceID: resolved.cockpitWorkspaceID
        )
        schedulePersist(cache)
        var delta: Change = .state
        if selectedWorkspaceID != previousSelection { delta.insert(.selection) }
        changed(delta)
    }

    private func apply(_ next: CopilotSync.Inspector) {
        let merged = inspector?.applying(next) ?? CopilotSync.Inspector(
            workspaceID: next.workspaceID,
            repositoryName: next.repositoryName,
            actions: next.actions,
            tasks: next.tasks,
            pullRequests: next.pullRequests,
            sections: nil
        )
        let localized = Self.formattingLocalAges(in: merged)
        guard localized != inspector else { return }
        inspector = localized
        changed(.inspector)
    }

    /// Formats relative ages locally on iPad whenever Pilot sent raw `createdAt`
    /// epochs, avoiding 30-second wire churn from Pilot.
    private static func formattingLocalAges(in inspector: CopilotSync.Inspector) -> CopilotSync.Inspector {
        guard inspector.tasks.rows.contains(where: { $0.createdAt != nil }) else { return inspector }
        let now = Date()
        let formattedRows = inspector.tasks.rows.map { issue -> CopilotSync.Issue in
            guard let createdAt = issue.createdAt else { return issue }
            let formatted = relativeAgeFormatter.localizedString(
                for: Date(timeIntervalSince1970: createdAt),
                relativeTo: now
            )
            return CopilotSync.Issue(
                number: issue.number,
                title: issue.title,
                url: issue.url,
                assignees: issue.assignees,
                age: formatted,
                createdAt: createdAt
            )
        }
        return CopilotSync.Inspector(
            workspaceID: inspector.workspaceID,
            repositoryName: inspector.repositoryName,
            actions: inspector.actions,
            tasks: .init(
                rows: formattedRows,
                isLoading: inspector.tasks.isLoading,
                hasLoaded: inspector.tasks.hasLoaded,
                error: inspector.tasks.error
            ),
            pullRequests: inspector.pullRequests,
            sections: nil
        )
    }

    private func rebuildIndices() {
        var nextWorkspaces = [UUID: CopilotSync.Workspace](minimumCapacity: state.workspaces.count)
        var nextPinned: [CopilotSync.Workspace] = []
        for workspace in state.workspaces {
            nextWorkspaces[workspace.id] = workspace
            if workspace.isPinned { nextPinned.append(workspace) }
        }
        workspacesByID = nextWorkspaces
        pinnedWorkspaces = nextPinned

        var nextGroups: [UUID: String] = [:]
        for item in state.sidebar {
            if case .group(let group) = item {
                nextGroups[group.id] = group.name
            }
        }
        groupNamesByID = nextGroups

        var nextJobs = [UUID: CopilotSync.Job](minimumCapacity: state.jobs.count)
        var groupedJobs: [CopilotSync.JobState: [CopilotSync.Job]] = [:]
        var attention = 0
        for job in state.jobs {
            if nextJobs[job.paneID] == nil { nextJobs[job.paneID] = job }
            groupedJobs[job.state, default: []].append(job)
            if job.needsAttention { attention += 1 }
        }
        jobsByPaneID = nextJobs
        jobsByState = groupedJobs
        attentionCount = attention
    }

    /// Keeps the selection on a workspace that still exists.
    private func reconcileSelection() {
        if workspace(selectedWorkspaceID) == nil {
            selectedWorkspaceID = workspace(state.cockpitWorkspaceID)?.id ?? state.workspaces.first?.id
            defaults.set(selectedWorkspaceID?.uuidString, forKey: Key.workspace)
        }
        if !selectedPanes.isEmpty {
            selectedPanes = selectedPanes.filter { workspacesByID[$0.key] != nil }
        }
    }

    private func schedulePersist(_ state: CopilotSync.State) {
        guard let cacheURL else { return }
        guard let debounce = persistenceDebounce else {
            guard state != lastPersistedState else { return }
            lastPersistedState = state
            guard let data = CopilotSync.encode(state) else { return }
            if !createdSyncCacheDirectory {
                try? FileManager.default.createDirectory(
                    at: cacheURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                createdSyncCacheDirectory = true
            }
            try? data.write(to: cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return
        }

        if state == lastPersistedState, pendingPersistState == nil { return }
        pendingPersistState = state
        persistDebounceTask?.cancel()
        persistDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard let self, !Task.isCancelled else { return }
            self.flushPersistence()
        }
    }

    private static func loadCachedStateSync(from url: URL) -> CopilotSync.State? {
        guard Self.cachedFileWithinBounds(at: url),
              let data = try? Data(contentsOf: url) else { return nil }
        return CopilotSync.decodeState(data)
    }

    nonisolated static func cachedFileWithinBounds(at url: URL) -> Bool {
        var st = stat()
        let rc = url.path.withCString { stat($0, &st) }
        return rc == 0
            && (st.st_mode & S_IFMT) == S_IFREG
            && st.st_size > 0
            && st.st_size <= Int64(CopilotSync.maxStateBytes)
    }

    /// Mirrors the link's observable connection, usage, appearance, pairing,
    /// and status values without observing unrelated dashboard families or
    /// broadcasting when nothing changed.
    private func observeLink(postChanges: Bool) {
        var delta: Change = []
        withObservationTracking {
            let connected = link.isDemoMode ? link.isDemoConnected : link.isPilotConnected
            let nextUsage = link.isDemoMode ? CopilotDemo.usage : link.usageSnapshot
            let pairingID = link.pairingRequest?.id
            let appearanceDark = link.pilotAppearanceDark
            let statusText = link.statusText

            if connected != isConnected {
                isConnected = connected
                if !connected {
                    inspector = nil
                    state = .init(workspaces: state.workspaces, sidebar: state.sidebar, jobs: state.jobs, cockpitWorkspaceID: state.cockpitWorkspaceID)
                }
                delta.insert(.connection)
            }
            if nextUsage != usage {
                usage = nextUsage
                delta.insert(.usage)
            }
            if pairingID != lastPairingRequestID {
                lastPairingRequestID = pairingID
                delta.insert(.pairing)
            }
            if appearanceDark != lastPilotAppearanceDark {
                lastPilotAppearanceDark = appearanceDark
                delta.insert(.appearance)
            }
            if statusText != lastStatusText {
                lastStatusText = statusText
                delta.insert(.statusText)
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeLink(postChanges: true)
            }
        }
        if postChanges, !delta.isEmpty {
            changed(delta)
        }
    }

    private func changed(_ change: Change) {
        NotificationCenter.default.post(name: Self.didChange, object: self, userInfo: [Self.changeKey: change])
    }
}

/// Serial background actor that encodes and atomically persists
/// `kneeboard-state.json` off `@MainActor`.
private actor CopilotStatePersistenceWriter {
    private var createdDirectories: Set<URL> = []

    func load(from url: URL) -> CopilotSync.State? {
        guard CopilotStore.cachedFileWithinBounds(at: url),
              let data = try? Data(contentsOf: url) else { return nil }
        return CopilotSync.decodeState(data)
    }

    func write(_ state: CopilotSync.State, to url: URL) {
        guard let data = CopilotSync.encode(state) else { return }
        let directory = url.deletingLastPathComponent()
        if !createdDirectories.contains(directory) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            createdDirectories.insert(directory)
        }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            createdDirectories.remove(directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }
}

/// Fixture content for `-demoMode YES` (screenshots and UI tests). No peer
/// is involved.
enum CopilotDemo {
    private static func id(_ value: UInt8) -> UUID {
        UUID(uuid: (0xD0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, value))
    }

    static let state: CopilotSync.State = {
        let made = CopilotSync.Workspace(
            id: id(1), name: "made", isPinned: true, branch: "main", badgeCount: 2, openTaskCount: 14,
            hasRepository: true, axis: .vertical,
            panes: [
                .init(id: id(11), kind: .agentChat, title: "Agent Chat", detail: "~/Developer/made", sizeFraction: 0.5),
                .init(id: id(12), kind: .terminal, title: "Terminal", detail: "~/Developer/made/apple", sizeFraction: 0.5),
            ], selectedPaneID: id(11)
        )
        let site = CopilotSync.Workspace(
            id: id(2), name: "blau.app", branch: "feat/pricing", openTaskCount: 3, hasRepository: true,
            panes: [
                .init(id: id(21), kind: .terminal, title: "Terminal", detail: "~/Developer/blau.app"),
                .init(id: id(22), kind: .browser, title: "localhost", detail: "http://localhost:4321"),
            ], selectedPaneID: id(21)
        )
        let relay = CopilotSync.Workspace(
            id: id(3), name: "rendezvous", branch: "main", hasRepository: true,
            panes: [.init(id: id(31), kind: .editor, title: "index.ts", detail: "workers/rendezvous/src/index.ts")],
            selectedPaneID: id(31)
        )
        let scratch = CopilotSync.Workspace(
            id: id(4), name: "scratch", panes: [.init(id: id(41), kind: .terminal, title: "Terminal", detail: "~")],
            selectedPaneID: id(41)
        )
        let now = Date().timeIntervalSince1970
        return CopilotSync.State(
            workspaces: [made, site, relay, scratch],
            sidebar: [.group(.init(id: id(90), name: "Web", workspaceIDs: [site.id, relay.id])), .workspace(scratch.id)],
            jobs: [
                .init(paneID: id(11), workspaceID: made.id, title: "Agent Chat", agentName: "Claude",
                      state: .waiting, blocker: "Needs approval", since: now - 90),
                .init(paneID: id(21), workspaceID: site.id, title: "Terminal", agentName: "Codex", state: .working, since: now - 400),
                .init(paneID: id(12), workspaceID: made.id, title: "Terminal", agentName: "Claude", state: .completed, since: now - 1_200),
            ],
            cockpitWorkspaceID: made.id
        )
    }()

    static func inspector(for workspaceID: UUID?) -> CopilotSync.Inspector? {
        guard let workspaceID else { return nil }
        return CopilotSync.Inspector(
            workspaceID: workspaceID, repositoryName: "made",
            actions: .init(rows: [
                .init(id: 1, name: "Apple CI", title: "fix: stabilize Pilot toolbar overflow", branch: "main",
                      status: "completed", conclusion: "success", duration: "8m 12s", elapsed: "2h ago", url: "", actor: "joe"),
                .init(id: 2, name: "Workers CI", title: "feat(usage): show credits beside plan usage", branch: "main",
                      status: "in_progress", conclusion: "", duration: "1m 40s", elapsed: "now", url: "", actor: "joe"),
                .init(id: 3, name: "Apple CI", title: "feat(browser): show local servers", branch: "feat/servers",
                      status: "completed", conclusion: "failure", duration: "6m 03s", elapsed: "1d ago", url: "", actor: "joe"),
            ], hasLoaded: true),
            tasks: .init(rows: [
                .init(number: 431, title: "Ink mirror drops strokes after a layout change", url: "", assignees: ["joe"], age: "3d ago"),
                .init(number: 437, title: "Removing a pane can roll back unrelated edits", url: "", assignees: [], age: "1w ago"),
            ], hasLoaded: true),
            pullRequests: .init(rows: [
                .init(number: 474, title: "fix: stabilize Pilot toolbar overflow during refresh", url: "", state: "MERGED",
                      isDraft: false, author: "joe", branch: "fix/toolbar", elapsed: "2h ago"),
                .init(number: 475, title: "feat(kneeboard): native workspace replica", url: "", state: "OPEN",
                      isDraft: true, author: "joe", branch: "feat/kneeboard", elapsed: "now"),
            ], hasLoaded: true)
        )
    }

    static let usage = UsageDashboardSnapshot(
        updatedAt: Date().timeIntervalSince1970, estimatedCost: 18.42, inputTokens: 9_200_000, outputTokens: 640_000,
        totalTokens: 9_840_000,
        providers: [
            .init(id: "claude", name: "Claude", estimatedCost: 12.10, totalTokens: 6_100_000, planName: "Max",
                  windowName: "5-hour", window: .init(utilization: 0.42, resetAt: Date().timeIntervalSince1970 + 5_400,
                                                     updatedAt: Date().timeIntervalSince1970)),
            .init(id: "codex", name: "Codex", estimatedCost: 6.32, totalTokens: 3_740_000, planName: "Pro",
                  windowName: "Weekly", window: .init(utilization: 0.18, resetAt: Date().timeIntervalSince1970 + 260_000,
                                                     updatedAt: Date().timeIntervalSince1970)),
        ]
    )
}
