import Foundation
import Observation
import UIKit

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

    static let didChange = Notification.Name("CopilotStore.didChange")

    let link: MirrorModel
    private let defaults: UserDefaults
    private let cacheURL: URL?

    private(set) var state = CopilotSync.State()
    private(set) var inspector: CopilotSync.Inspector?
    private(set) var isConnected = false
    private(set) var usage: UsageDashboardSnapshot?

    private(set) var selectedWorkspaceID: UUID?
    private(set) var listMode: ListMode
    private(set) var inspectorTab: CopilotSync.InspectorTab
    private(set) var collapsedGroups: Set<UUID>
    private var selectedPanes: [UUID: UUID] = [:]
    /// Whether the inspector column is on screen, so Pilot only polls
    /// GitHub for a list someone is reading.
    private(set) var isInspectorVisible = false

    private enum Key {
        static let workspace = "kneeboard.selectedWorkspace"
        static let listMode = "kneeboard.listMode"
        static let inspectorTab = "kneeboard.inspectorTab"
        static let collapsedGroups = "kneeboard.collapsedGroups"
    }

    init(link: MirrorModel, defaults: UserDefaults = .standard, cacheURL: URL? = CopilotStore.defaultCacheURL) {
        self.link = link
        self.defaults = defaults
        self.cacheURL = cacheURL
        selectedWorkspaceID = defaults.string(forKey: Key.workspace).flatMap(UUID.init(uuidString:))
        listMode = defaults.string(forKey: Key.listMode).flatMap(ListMode.init(rawValue:)) ?? .workspaces
        inspectorTab = defaults.string(forKey: Key.inspectorTab).flatMap(CopilotSync.InspectorTab.init(rawValue:)) ?? .actions
        collapsedGroups = Set((defaults.stringArray(forKey: Key.collapsedGroups) ?? []).compactMap(UUID.init(uuidString:)))

        if link.isDemoMode {
            state = CopilotDemo.state
            isConnected = link.isDemoConnected
            selectedWorkspaceID = state.workspaces.first?.id
            inspector = CopilotDemo.inspector(for: selectedWorkspaceID)
        } else if let cacheURL, let data = try? Data(contentsOf: cacheURL), let cached = CopilotSync.decodeState(data) {
            state = cached
        }
        reconcileSelection()

        link.wantsMirroring = false
        link.onCopilotState = { [weak self] in self?.apply($0) }
        link.onCopilotInspector = { [weak self] in self?.apply($0) }
        link.onCopilotSessionStarted = { [weak self] in self?.sendSubscription() }
        observeLink()
    }

    static var defaultCacheURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("kneeboard-state.json")
    }

    // MARK: - Derived

    var selectedWorkspace: CopilotSync.Workspace? { state.workspace(selectedWorkspaceID) }
    var pinnedWorkspaces: [CopilotSync.Workspace] { state.workspaces.filter(\.isPinned) }

    func selectedPaneID(in workspace: CopilotSync.Workspace) -> UUID? {
        if let local = selectedPanes[workspace.id], workspace.panes.contains(where: { $0.id == local }) { return local }
        return workspace.selectedPaneID ?? workspace.panes.first?.id
    }

    func job(forPane paneID: UUID) -> CopilotSync.Job? { state.jobs.first { $0.paneID == paneID } }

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
        changed()
    }

    func selectPane(_ paneID: UUID, in workspaceID: UUID) {
        guard selectedPanes[workspaceID] != paneID else { return }
        selectedPanes[workspaceID] = paneID
        changed()
    }

    func setListMode(_ mode: ListMode) {
        guard mode != listMode else { return }
        listMode = mode
        defaults.set(mode.rawValue, forKey: Key.listMode)
        changed()
    }

    func setInspectorTab(_ tab: CopilotSync.InspectorTab) {
        guard tab != inspectorTab else { return }
        inspectorTab = tab
        defaults.set(tab.rawValue, forKey: Key.inspectorTab)
        sendSubscription()
        changed()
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

    /// Opens a job's pane and tells Pilot it has been looked at.
    func open(_ job: CopilotSync.Job) {
        selectPane(job.paneID, in: job.workspaceID)
        selectWorkspace(job.workspaceID)
        link.sendCommand(.markJobSeen(paneID: job.paneID))
    }

    // MARK: - Commands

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

    private func apply(_ next: CopilotSync.State) {
        guard next != state else { return }
        let hadSelection = selectedWorkspace != nil
        state = next
        reconcileSelection()
        if hadSelection != (selectedWorkspace != nil) { sendSubscription() }
        persist(next)
        changed()
    }

    private func apply(_ next: CopilotSync.Inspector) {
        guard next != inspector else { return }
        inspector = next
        changed()
    }

    /// Keeps the selection on a workspace that still exists.
    private func reconcileSelection() {
        if state.workspace(selectedWorkspaceID) == nil {
            selectedWorkspaceID = state.workspace(state.cockpitWorkspaceID)?.id ?? state.workspaces.first?.id
            defaults.set(selectedWorkspaceID?.uuidString, forKey: Key.workspace)
        }
        let known = Set(state.workspaces.map(\.id))
        selectedPanes = selectedPanes.filter { known.contains($0.key) }
    }

    private func persist(_ state: CopilotSync.State) {
        guard let cacheURL, let data = CopilotSync.encode(state) else { return }
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Mirrors the link's observable connection and usage values, re-arming
    /// after every change.
    private func observeLink() {
        withObservationTracking {
            let connected = link.isDemoMode ? link.isDemoConnected : link.isPilotConnected
            let usage = link.isDemoMode ? CopilotDemo.usage : link.dashboardSnapshots.usage
            _ = link.pairingRequest
            _ = link.pilotColorScheme
            _ = link.statusText
            if connected != isConnected || usage != self.usage {
                isConnected = connected
                self.usage = usage
                if !connected { inspector = nil }
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeLink()
                self?.changed()
            }
        }
    }

    private func changed() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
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
