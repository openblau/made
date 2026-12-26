import Foundation
import Observation

/// Publishes Pilot's workspaces, inbox and inspector lists to a paired
/// Copilot, and applies the commands it sends back. Only runs while a
/// Copilot is authenticated on FrameLink.
///
/// Pilot is the source of truth. A command names workspaces and panes by
/// identifier; each is looked up in the live store and ignored if it is gone.
@MainActor
final class CopilotReplicaPublisher {
    private struct CachedTaskAge {
        let date: Date?
        var formatted: String
        var formattedAt: TimeInterval
    }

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

    private var observationGeneration = 0
    private var stateDirty = true
    private var actionsDirty = true
    private var tasksDirty = true
    private var pullRequestsDirty = true
    private var hasChoosingPanes = false
    private var hadJobTracker = false
    private var knownWorkspaceIDs: Set<UUID> = []
    private var cachedBranchTargets: [WorkspaceBranchStore.Target] = []
    private var lastBranchesRefreshAt: TimeInterval = 0

    private var cachedRepoName: String?
    private var cachedActions: CopilotSync.Listing<CopilotSync.ActionRun> = .init()
    private var cachedTasks: CopilotSync.Listing<CopilotSync.Issue> = .init()
    private var cachedPullRequests: CopilotSync.Listing<CopilotSync.PullRequest> = .init()
    private var taskAgeCache: [String: CachedTaskAge] = [:]
    private var lastTaskAgeRefreshAt: TimeInterval = 0

    /// How often state is checked and, if dirty and changed, sent.
    static let publishInterval: TimeInterval = 1
    /// Matches the sidebar's own agent poll.
    static let jobPollInterval: TimeInterval = 2
    /// Matches `WorkspaceBranchStore`'s refresh cadence.
    private static let branchRefreshInterval: TimeInterval = 20
    /// Refresh cached relative issue ages without re-parsing ISO timestamps every second.
    private static let taskAgeRefreshInterval: TimeInterval = 30
    private static let maxCachedTaskAges = 256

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
        observationGeneration += 1
        stateDirty = true
        actionsDirty = true
        tasksDirty = true
        pullRequestsDirty = true
        guard timer == nil else { publish(); return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.publishInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.publish() }
        }
        publish()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        observationGeneration += 1
        lastState = nil
        lastInspector = nil
        stateDirty = true
        actionsDirty = true
        tasksDirty = true
        pullRequestsDirty = true
        hasChoosingPanes = false
        hadJobTracker = false
        knownWorkspaceIDs.removeAll()
        cachedBranchTargets.removeAll()
        lastBranchesRefreshAt = 0
        cachedRepoName = nil
        cachedActions = .init()
        cachedTasks = .init()
        cachedPullRequests = .init()
        taskAgeCache.removeAll()
        lastTaskAgeRefreshAt = 0
        setSubscription(nil)
        branches.stop()
    }

    // MARK: - Publishing

    private func publish() {
        guard isRunning else { return }
        let now = Date().timeIntervalSinceReferenceDate
        pollJobsIfNeeded()

        let trackerPair = jobTracker()
        let hasTracker = trackerPair != nil
        if hasTracker != hadJobTracker {
            hadJobTracker = hasTracker
            stateDirty = true
        }

        if stateDirty || hasChoosingPanes || lastState == nil {
            rebuildState(now: now, tracker: trackerPair?.tracker)
        } else if !cachedBranchTargets.isEmpty, now - lastBranchesRefreshAt >= Self.branchRefreshInterval {
            lastBranchesRefreshAt = now
            branches.refresh(cachedBranchTargets)
        }

        if let subscription {
            if knownWorkspaceIDs.contains(subscription.workspaceID) {
                publishInspectorIfNeeded(workspaceID: subscription.workspaceID, now: now)
            } else {
                setSubscription(nil)
            }
        }
    }

    private func rebuildState(now: TimeInterval, tracker: AgentJobTracker?) {
        let generation = observationGeneration
        stateDirty = false
        var workspaces: [Workspace] = []
        var built: (
            workspaces: [CopilotSync.Workspace],
            sidebar: [CopilotSync.SidebarItem],
            jobs: [CopilotSync.Job]
        ) = ([], [], [])

        withObservationTracking {
            workspaces = store.workspaces
            built = Self.stateComponents(
                workspaces: workspaces,
                store: store,
                branches: branches.branches,
                jobs: tracker?.jobs ?? []
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.observationGeneration == generation else { return }
                self.stateDirty = true
            }
        }

        knownWorkspaceIDs = Set(workspaces.map(\.id))
        hasChoosingPanes = workspaces.contains { $0.panes.contains(where: \.isChoosingMode) }
        cachedBranchTargets = workspaces.compactMap { workspace in
            workspace.effectiveRootPath.map { WorkspaceBranchStore.Target(id: workspace.id, rootPath: $0) }
        }
        lastBranchesRefreshAt = now
        branches.refresh(cachedBranchTargets)

        // Avoid resending full State when only Pilot's selected workspace changed
        // (Copilot maintains its own workspace selection once initialized).
        if let previous = lastState,
           previous.workspaces == built.workspaces,
           previous.sidebar == built.sidebar,
           previous.jobs == built.jobs {
            return
        }

        let state = CopilotSync.State(
            workspaces: built.workspaces,
            sidebar: built.sidebar,
            jobs: built.jobs,
            cockpitWorkspaceID: store.selectedWorkspaceID
        )
        lastState = state
        send(.kneeboardState(state))
    }

    private func publishInspectorIfNeeded(workspaceID: UUID, now: TimeInterval) {
        if !cachedTasks.rows.isEmpty, now - lastTaskAgeRefreshAt >= Self.taskAgeRefreshInterval {
            tasksDirty = true
        }
        guard actionsDirty || tasksDirty || pullRequestsDirty || lastInspector == nil else { return }

        let generation = observationGeneration
        if actionsDirty || lastInspector == nil {
            actionsDirty = false
            withObservationTracking {
                cachedRepoName = gitStore.repoPath.isEmpty ? nil : gitStore.repositoryName
                cachedActions = Self.actionsListing(from: gitStore)
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.observationGeneration == generation else { return }
                    self.actionsDirty = true
                }
            }
        }
        if tasksDirty || lastInspector == nil {
            tasksDirty = false
            lastTaskAgeRefreshAt = now
            withObservationTracking {
                cachedTasks = Self.tasksListing(from: tasksStore) { task in
                    self.cachedTaskAge(for: task, now: now)
                }
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.observationGeneration == generation else { return }
                    self.tasksDirty = true
                }
            }
        }
        if pullRequestsDirty || lastInspector == nil {
            pullRequestsDirty = false
            withObservationTracking {
                cachedRepoName = gitStore.repoPath.isEmpty ? nil : gitStore.repositoryName
                cachedPullRequests = Self.pullRequestsListing(from: gitStore)
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.observationGeneration == generation else { return }
                    self.pullRequestsDirty = true
                }
            }
        }

        let inspector = CopilotSync.Inspector(
            workspaceID: workspaceID,
            repositoryName: cachedRepoName,
            actions: cachedActions,
            tasks: cachedTasks,
            pullRequests: cachedPullRequests
        )
        if inspector != lastInspector {
            lastInspector = inspector
            send(.kneeboardInspector(inspector))
        }
    }

    private func cachedTaskAge(for task: GitHubTask, now: TimeInterval) -> String {
        let createdAt = task.createdAt
        guard !createdAt.isEmpty else { return "" }
        if var cached = taskAgeCache[createdAt] {
            if now - cached.formattedAt >= Self.taskAgeRefreshInterval, let date = cached.date {
                cached.formatted = RelativeTime.string(from: date)
                cached.formattedAt = now
                taskAgeCache[createdAt] = cached
            }
            return cached.formatted
        }
        if taskAgeCache.count >= Self.maxCachedTaskAges {
            taskAgeCache.removeAll(keepingCapacity: true)
        }
        let parsed = RelativeTime.parseISODate(createdAt)
        let formatted = parsed.map(RelativeTime.string(from:)) ?? createdAt
        taskAgeCache[createdAt] = CachedTaskAge(date: parsed, formatted: formatted, formattedAt: now)
        return formatted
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
        let built = stateComponents(workspaces: workspaces, store: store, branches: branches, jobs: jobs)
        return CopilotSync.State(
            workspaces: built.workspaces,
            sidebar: built.sidebar,
            jobs: built.jobs,
            cockpitWorkspaceID: store.selectedWorkspaceID
        )
    }

    private static func stateComponents(
        workspaces: [Workspace],
        store: WorkspaceStore,
        branches: [UUID: String],
        jobs: [AgentJob]
    ) -> (workspaces: [CopilotSync.Workspace], sidebar: [CopilotSync.SidebarItem], jobs: [CopilotSync.Job]) {
        var known = Set<UUID>()
        known.reserveCapacity(workspaces.count)
        var unpinnedIDs: [UUID] = []
        unpinnedIDs.reserveCapacity(workspaces.count)
        var replicas: [CopilotSync.Workspace] = []
        replicas.reserveCapacity(workspaces.count)

        for workspace in workspaces {
            known.insert(workspace.id)
            if !workspace.isPinned {
                unpinnedIDs.append(workspace.id)
            }
            replicas.append(CopilotSync.Workspace(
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
            ))
        }

        let sidebar: [CopilotSync.SidebarItem] = store.workspaceGroups.items(workspaceIDs: unpinnedIDs).compactMap { item in
            switch item {
            case .workspace(let id):
                return known.contains(id) ? .workspace(id) : nil
            case .group(let id):
                guard let group = store.workspaceGroups.group(id) else { return nil }
                return .group(CopilotSync.Group(
                    id: group.id,
                    name: group.name,
                    workspaceIDs: group.workspaceIDs.filter(known.contains)
                ))
            }
        }
        let jobReplicas = jobs.compactMap { job -> CopilotSync.Job? in
            guard known.contains(job.workspaceID) else { return nil }
            let state: CopilotSync.JobState = switch job.state {
            case .waiting, .idle, .failed: .waiting
            case .working: .working
            case .completed: .completed
            }
            return CopilotSync.Job(
                paneID: job.paneID,
                workspaceID: job.workspaceID,
                title: job.title,
                agentName: job.agentName,
                state: state,
                blocker: job.blocker,
                since: job.since.timeIntervalSince1970
            )
        }
        return (replicas, sidebar, jobReplicas)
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
            actions: actionsListing(from: git),
            tasks: tasksListing(from: tasks, age: \.age),
            pullRequests: pullRequestsListing(from: git)
        )
    }

    private static func actionsListing(from git: RepositoryStore) -> CopilotSync.Listing<CopilotSync.ActionRun> {
        .init(
            rows: git.actions.prefix(CopilotSync.maxInspectorRows).map {
                CopilotSync.ActionRun(
                    id: $0.id, name: $0.name, title: $0.displayTitle, branch: $0.headBranch,
                    status: $0.status, conclusion: $0.conclusion, duration: $0.duration,
                    elapsed: $0.elapsed, url: $0.url, actor: $0.actor
                )
            },
            isLoading: git.isLoadingWorkflowRuns,
            hasLoaded: git.hasLoadedWorkflowRuns,
            error: git.workflowError
        )
    }

    private static func tasksListing(
        from tasks: GitHubTasksStore,
        age: (GitHubTask) -> String
    ) -> CopilotSync.Listing<CopilotSync.Issue> {
        .init(
            rows: tasks.tasks.prefix(CopilotSync.maxInspectorRows).map {
                CopilotSync.Issue(
                    number: $0.number, title: $0.title, url: $0.url,
                    assignees: $0.assignees.map(\.login), age: age($0)
                )
            },
            isLoading: tasks.isLoading,
            hasLoaded: !tasks.isLoading,
            error: tasks.errorMessage
        )
    }

    private static func pullRequestsListing(from git: RepositoryStore) -> CopilotSync.Listing<CopilotSync.PullRequest> {
        .init(
            rows: git.pullRequests.prefix(CopilotSync.maxInspectorRows).map {
                CopilotSync.PullRequest(
                    number: $0.id, title: $0.title, url: $0.url, state: $0.state, isDraft: $0.isDraft,
                    author: $0.author, branch: $0.headBranch, elapsed: $0.elapsed
                )
            },
            isLoading: git.isLoading,
            hasLoaded: git.hasLoadedPullRequests,
            error: git.pullRequestError
        )
    }

    // MARK: - Commands

    /// Applies a command from Copilot. `setMirroring` is handled by the
    /// app, which owns the screen mirror.
    func handle(_ command: CopilotSync.Command) {
        guard isRunning else { return }
        switch command {
        case .setMirroring:
            return
        case .subscribeInspector(let workspaceID, let tab):
            setSubscription(workspaceID.map { ($0, tab) })
        case .refreshInspector:
            guard let subscription else { return }
            switch subscription.tab {
            case .actions:
                gitStore.fetchWorkflowRuns(policy: .manual)
                actionsDirty = true
            case .tasks:
                tasksStore.refresh()
                tasksDirty = true
            case .pullRequests:
                gitStore.fetchPullRequests(policy: .manual)
                pullRequestsDirty = true
            case .usage:
                return
            }
        case .markJobSeen(let paneID):
            jobTracker()?.tracker.markSeen(paneID)
            stateDirty = true
        case .setPinned(let workspaceID, let isPinned):
            guard let workspace = workspace(workspaceID), workspace.isPinned != isPinned else { return }
            store.togglePin(workspace)
            stateDirty = true
        case .renameWorkspace(let workspaceID, let name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let workspace = workspace(workspaceID), !trimmed.isEmpty, workspace.name != trimmed else { return }
            workspace.name = trimmed
            _ = workspace.modelContext?.saveReporting()
            stateDirty = true
        case .addPane(let workspaceID, let kind):
            guard let workspace = workspace(workspaceID), kind.canBeAddedRemotely,
                  workspace.panes.count < CopilotSync.maxPanesPerWorkspace,
                  let paneKind = PaneKind(rawValue: kind.rawValue) else { return }
            workspace.addPane(kind: paneKind, side: .right)
            stateDirty = true
        case .closePane(let workspaceID, let paneID):
            guard let workspace = workspace(workspaceID),
                  let pane = workspace.panes.first(where: { $0.id == paneID }) else { return }
            workspace.requestClosePane(pane)
            stateDirty = true
        case .sendIssuePrompt(let workspaceID, let number):
            guard let terminal = workspace(workspaceID)?.frontmostTerminalPane.flatMap({ terminalView($0.id) }) else { return }
            terminal.pasteText(Self.issuePrompt(number: number))
            terminal.sendEnter()
            return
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
        let previousRepoPath = gitStore.repoPath
        subscription = next
        lastInspector = nil
        actionsDirty = true
        tasksDirty = true
        pullRequestsDirty = true
        cachedActions = .init()
        cachedTasks = .init()
        cachedPullRequests = .init()

        guard let next, let root = workspace(next.workspaceID)?.effectiveRootPath, !root.isEmpty else {
            gitStore.stopWatching()
            tasksStore.load(directory: nil)
            taskAgeCache.removeAll()
            lastTaskAgeRefreshAt = 0
            // A workspace without a repository still gets an (empty) answer.
            if let next, workspace(next.workspaceID) != nil {
                gitStore.repoPath = ""
            } else {
                subscription = nil
            }
            return
        }
        if root != previousRepoPath {
            taskAgeCache.removeAll()
            lastTaskAgeRefreshAt = 0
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
