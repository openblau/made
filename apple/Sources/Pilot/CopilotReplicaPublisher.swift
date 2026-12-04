import AppKit

/// Publishes Pilot's workspaces, inbox and inspector lists to a paired
/// Copilot, and applies the commands it sends back. Only runs while a
/// Copilot is authenticated on FrameLink.
///
/// Pilot is the source of truth. A command names workspaces and panes by
/// identifier; each is looked up in the live store and ignored if it is gone.
@MainActor
final class CopilotReplicaPublisher {
    private let store: WorkspaceStore
    private let send: (FrameLink.Packet) -> Void
    /// The sidebar's tracker, and whether the sidebar is polling it right now.
    private let jobTracker: () -> (tracker: AgentJobTracker, isPolled: Bool)?
    private let terminalView: (UUID) -> GhosttyMetalView?
    private let branches = WorkspaceBranchStore()
    private let gitStore = RepositoryStore()
    private let tasksStore = GitHubTasksStore()

    private var timer: Timer?
    private var lastState: CopilotSync.State?
    private var lastInspector: CopilotSync.Inspector?
    private var subscription: (workspaceID: UUID, tab: CopilotSync.InspectorTab)?
    private var lastJobPoll = Date.distantPast

    /// How often state is rebuilt and, if it changed, sent.
    static let publishInterval: TimeInterval = 1
    /// Matches the sidebar's own agent poll.
    static let jobPollInterval: TimeInterval = 2

    init(store: WorkspaceStore,
         send: @escaping (FrameLink.Packet) -> Void,
         jobTracker: @escaping () -> (tracker: AgentJobTracker, isPolled: Bool)?,
         terminalView: @escaping (UUID) -> GhosttyMetalView?) {
        self.store = store
        self.send = send
        self.jobTracker = jobTracker
        self.terminalView = terminalView
    }

    var isRunning: Bool { timer != nil }

    /// A Copilot authenticated: send everything, then keep it current.
    func start() {
        lastState = nil
        lastInspector = nil
        guard timer == nil else { publish(); return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.publishInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.publish() }
        }
        publish()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        lastState = nil
        lastInspector = nil
        setSubscription(nil)
        branches.stop()
    }

    // MARK: - Publishing

    private func publish() {
        guard isRunning else { return }
        let workspaces = store.workspaces
        branches.refresh(workspaces.compactMap { workspace in
            workspace.effectiveRootPath.map { WorkspaceBranchStore.Target(id: workspace.id, rootPath: $0) }
        })
        pollJobsIfNeeded()

        let state = Self.state(store: store, branches: branches.branches, jobs: jobTracker()?.tracker.jobs ?? [])
        if state != lastState {
            lastState = state
            send(.kneeboardState(state))
        }
        if let subscription, workspaces.contains(where: { $0.id == subscription.workspaceID }) {
            let inspector = Self.inspector(workspaceID: subscription.workspaceID, git: gitStore, tasks: tasksStore)
            if inspector != lastInspector {
                lastInspector = inspector
                send(.kneeboardInspector(inspector))
            }
        } else if subscription != nil {
            setSubscription(nil)
        }
    }

    /// The sidebar only polls agents while Pilot is frontmost with its
    /// sidebar showing; the Inbox on Copilot must stay live regardless.
    private func pollJobsIfNeeded() {
        guard let jobs = jobTracker(), !jobs.isPolled,
              Date().timeIntervalSince(lastJobPoll) >= Self.jobPollInterval else { return }
        lastJobPoll = Date()
        jobs.tracker.refresh(store: store)
    }

    static func state(store: WorkspaceStore, branches: [UUID: String], jobs: [AgentJob]) -> CopilotSync.State {
        let workspaces = store.workspaces
        let known = Set(workspaces.map(\.id))
        let replicas = workspaces.map { workspace in
            CopilotSync.Workspace(
                id: workspace.id,
                name: workspace.name,
                isPinned: workspace.isPinned,
                branch: branches[workspace.id],
                badgeCount: workspace.badgeCount,
                openTaskCount: store.openTaskCounts[workspace.id] ?? 0,
                hasRepository: workspace.effectiveRootPath != nil,
                axis: workspace.axis == .horizontal ? .horizontal : .vertical,
                panes: workspace.sortedPanes.map(pane),
                selectedPaneID: workspace.selectedPaneID
            )
        }
        let sidebar: [CopilotSync.SidebarItem] = store.workspaceGroups.items(workspaceIDs: store.unpinnedWorkspaceIDs).compactMap { item in
            switch item {
            case .workspace(let id):
                return known.contains(id) ? .workspace(id) : nil
            case .group(let id):
                guard let group = store.workspaceGroups.group(id) else { return nil }
                return .group(CopilotSync.Group(id: group.id, name: group.name,
                                                  workspaceIDs: group.workspaceIDs.filter(known.contains)))
            }
        }
        let jobReplicas = jobs.filter { known.contains($0.workspaceID) }.map { job in
            CopilotSync.Job(
                paneID: job.paneID, workspaceID: job.workspaceID, title: job.title, agentName: job.agentName,
                state: {
                    switch job.state {
                    case .waiting: .waiting
                    case .working: .working
                    case .completed: .completed
                    }
                }(),
                blocker: job.blocker, since: job.since.timeIntervalSince1970
            )
        }
        return CopilotSync.State(workspaces: replicas, sidebar: sidebar, jobs: jobReplicas,
                                   cockpitWorkspaceID: store.selectedWorkspaceID)
    }

    private static func pane(_ pane: Pane) -> CopilotSync.Pane {
        let kind: CopilotSync.PaneKind = pane.isChoosingMode ? .newTab : CopilotSync.PaneKind(rawValue: pane.kind.rawValue) ?? .other
        let detail: String? = switch pane.kind {
        case .terminal, .agentChat: pane.currentDirectory
        case .browser: pane.browserState?.urlText
        case .editor: pane.editorState?.filePath
        default: nil
        }
        return CopilotSync.Pane(
            id: pane.id, kind: kind, title: pane.isChoosingMode ? "New Tab" : pane.displayTitle,
            detail: pane.isChoosingMode ? nil : detail,
            isCollapsed: pane.isCollapsed, sizeFraction: pane.sizeFraction > 0 ? pane.sizeFraction : nil
        )
    }

    static func inspector(workspaceID: UUID, git: RepositoryStore, tasks: GitHubTasksStore) -> CopilotSync.Inspector {
        CopilotSync.Inspector(
            workspaceID: workspaceID,
            repositoryName: git.repoPath.isEmpty ? nil : git.repositoryName,
            actions: .init(rows: git.actions.map {
                CopilotSync.ActionRun(id: $0.id, name: $0.name, title: $0.displayTitle, branch: $0.headBranch,
                                        status: $0.status, conclusion: $0.conclusion, duration: $0.duration,
                                        elapsed: $0.elapsed, url: $0.url, actor: $0.actor)
            }, isLoading: git.isLoadingWorkflowRuns, hasLoaded: git.hasLoadedWorkflowRuns, error: git.workflowError),
            tasks: .init(rows: tasks.tasks.map {
                CopilotSync.Issue(number: $0.number, title: $0.title, url: $0.url,
                                    assignees: $0.assignees.map(\.login), age: $0.age)
            }, isLoading: tasks.isLoading, hasLoaded: !tasks.isLoading, error: tasks.errorMessage),
            pullRequests: .init(rows: git.pullRequests.map {
                CopilotSync.PullRequest(number: $0.id, title: $0.title, url: $0.url, state: $0.state, isDraft: $0.isDraft,
                                          author: $0.author, branch: $0.headBranch, elapsed: $0.elapsed)
            }, isLoading: git.isLoading, hasLoaded: git.hasLoadedPullRequests, error: git.pullRequestError)
        )
    }

    // MARK: - Commands

    /// Applies a command from Copilot. `setMirroring` is handled by the
    /// app, which owns the screen mirror.
    func handle(_ command: CopilotSync.Command) {
        guard isRunning else { return }
        switch command {
        case .setMirroring:
            break
        case .subscribeInspector(let workspaceID, let tab):
            setSubscription(workspaceID.map { ($0, tab) })
        case .refreshInspector:
            guard subscription != nil else { return }
            gitStore.fetchAll(policy: .manual)
            tasksStore.refresh()
        case .markJobSeen(let paneID):
            jobTracker()?.tracker.markSeen(paneID)
        case .setPinned(let workspaceID, let isPinned):
            guard let workspace = workspace(workspaceID), workspace.isPinned != isPinned else { return }
            store.togglePin(workspace)
        case .renameWorkspace(let workspaceID, let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let workspace = workspace(workspaceID), !trimmed.isEmpty, workspace.name != trimmed else { return }
            workspace.name = trimmed
            _ = workspace.modelContext?.saveReporting()
        case .addPane(let workspaceID, let kind):
            guard let workspace = workspace(workspaceID), kind.canBeAddedRemotely,
                  workspace.panes.count < CopilotSync.maxPanesPerWorkspace,
                  let paneKind = PaneKind(rawValue: kind.rawValue) else { return }
            workspace.addPane(kind: paneKind, side: .right)
        case .closePane(let workspaceID, let paneID):
            guard let workspace = workspace(workspaceID),
                  let pane = workspace.panes.first(where: { $0.id == paneID }) else { return }
            workspace.requestClosePane(pane)
        case .sendIssuePrompt(let workspaceID, let number):
            guard let terminal = workspace(workspaceID)?.frontmostTerminalPane.flatMap({ terminalView($0.id) }) else { return }
            terminal.pasteText(Self.issuePrompt(number: number))
            terminal.sendEnter()
        }
        publish()
    }

    static func issuePrompt(number: Int) -> String {
        "Implement GitHub issue #\(number). "
            + "Read it first with `gh issue view \(number)`, then build and apply the fix. "
            + "When you open the pull request, include `fixes #\(number)` in the commit "
            + "message so merging auto-closes the issue."
    }

    private func workspace(_ id: UUID) -> Workspace? {
        store.workspaces.first { $0.id == id }
    }

    private func setSubscription(_ next: (workspaceID: UUID, tab: CopilotSync.InspectorTab)?) {
        subscription = next
        lastInspector = nil
        guard let next, let root = workspace(next.workspaceID)?.effectiveRootPath, !root.isEmpty else {
            gitStore.stopWatching()
            tasksStore.load(directory: nil)
            // A workspace without a repository still gets an (empty) answer.
            if let next, workspace(next.workspaceID) != nil {
                gitStore.repoPath = ""
            } else {
                subscription = nil
            }
            return
        }
        let tab: InspectorTab = switch next.tab {
        case .actions: .actions
        case .tasks: .tasks
        case .pullRequests: .pullRequests
        case .usage: .usage
        }
        gitStore.startWatching(directory: root, visibleTab: tab)
        tasksStore.load(directory: root, isVisible: tab == .tasks)
    }
}
