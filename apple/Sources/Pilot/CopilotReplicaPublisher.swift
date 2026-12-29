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
    private struct CachedTaskTimestamp {
        let createdAtEpoch: Double?
        let initialAge: String
    }

    private let store: WorkspaceStore
    private let send: (FrameLink.Packet) -> Void
    private let terminalView: (UUID) -> GhosttyMetalView?
    private let branches = WorkspaceBranchStore()
    private let gitStore = RepositoryStore()
    private let tasksStore = GitHubTasksStore()

    private(set) var isRunning = false
    private var safetyTimer: Timer?
    private var debounceTask: Task<Void, Never>?
    private var lastState: CopilotSync.State?
    private var stateLogID = UUID()
    private var stateRevision: UInt64 = 0
    private var lastInspector: CopilotSync.Inspector?
    private var subscription: (workspaceID: UUID, tab: CopilotSync.InspectorTab)?

    private var observationGeneration = 0
    private var stateDirty = true
    private var actionsDirty = true
    private var tasksDirty = true
    private var pullRequestsDirty = true
    private var knownWorkspaceIDs: Set<UUID> = []
    private var cachedBranchTargets: [WorkspaceBranchStore.Target] = []
    private var lastBranchesRefreshAt: TimeInterval = 0

    private var cachedRepoName: String?
    private var cachedActions: CopilotSync.Listing<CopilotSync.ActionRun> = .init()
    private var cachedTasks: CopilotSync.Listing<CopilotSync.Issue> = .init()
    private var cachedPullRequests: CopilotSync.Listing<CopilotSync.PullRequest> = .init()
    private var taskTimestampCache: [String: CachedTaskTimestamp] = [:]

    /// Debounce window coalescing burst `@Observable` mutations into one delta.
    static let debounceInterval: Duration = .milliseconds(180)
    /// Slow safety reconcile for non-observable state (branch refresh & choosing panes).
    static let safetyReconcileInterval: TimeInterval = 15
    /// Matches `WorkspaceBranchStore`'s refresh cadence.
    private static let branchRefreshInterval: TimeInterval = 20
    private static let maxCachedTaskTimestamps = 256

    init(store: WorkspaceStore,
         send: @escaping (FrameLink.Packet) -> Void,
         terminalView: @escaping (UUID) -> GhosttyMetalView?) {
        self.store = store
        self.send = send
        self.terminalView = terminalView
    }

    isolated deinit {
        debounceTask?.cancel()
        safetyTimer?.invalidate()
    }

    /// A Copilot authenticated: send a fresh full snapshot, then push
    /// observation-driven debounced deltas.
    func start() {
        lastState = nil
        stateLogID = UUID()
        stateRevision = 0
        lastInspector = nil
        observationGeneration += 1
        stateDirty = true
        actionsDirty = true
        tasksDirty = true
        pullRequestsDirty = true
        debounceTask?.cancel()
        debounceTask = nil
        if !isRunning {
            isRunning = true
            safetyTimer = Timer.scheduledTimer(withTimeInterval: Self.safetyReconcileInterval, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.safetyReconcile()
                }
            }
        }
        publish()
    }

    func stop() {
        isRunning = false
        debounceTask?.cancel()
        debounceTask = nil
        safetyTimer?.invalidate()
        safetyTimer = nil
        observationGeneration += 1
        lastState = nil
        stateRevision = 0
        lastInspector = nil
        stateDirty = true
        actionsDirty = true
        tasksDirty = true
        pullRequestsDirty = true
        knownWorkspaceIDs.removeAll()
        cachedBranchTargets.removeAll()
        lastBranchesRefreshAt = 0
        cachedRepoName = nil
        cachedActions = .init()
        cachedTasks = .init()
        cachedPullRequests = .init()
        taskTimestampCache.removeAll()
        setSubscription(nil)
        branches.stop()
    }

    // MARK: - Publishing

    func promptsChanged() { stateDirty = true; if isRunning { publishImmediately() } }

    private func scheduleDebouncedPublish() {
        guard isRunning, debounceTask == nil else { return }
        let generation = observationGeneration
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.debounceInterval)
            guard let self, !Task.isCancelled, self.isRunning, self.observationGeneration == generation else { return }
            self.debounceTask = nil
            self.publish()
        }
    }

    private func publishImmediately() {
        debounceTask?.cancel()
        debounceTask = nil
        publish()
    }

    private func safetyReconcile() {
        guard isRunning else { return }
        let now = Date().timeIntervalSinceReferenceDate
        if !cachedBranchTargets.isEmpty, now - lastBranchesRefreshAt >= Self.branchRefreshInterval {
            lastBranchesRefreshAt = now
            branches.refresh(cachedBranchTargets)
        }
        // Reconcile any non-observable state (such as `isChoosingMode`) at 15 s
        // cadence instead of blindly rebuilding every second.
        if store.workspaces.contains(where: { $0.panes.contains(where: \.isChoosingMode) }) {
            stateDirty = true
        }
        if stateDirty || actionsDirty || tasksDirty || pullRequestsDirty {
            publish()
        }
    }

    private func publish() {
        guard isRunning else { return }
        let now = Date().timeIntervalSinceReferenceDate
        if stateDirty || lastState == nil {
            rebuildState(now: now)
        } else if !cachedBranchTargets.isEmpty, now - lastBranchesRefreshAt >= Self.branchRefreshInterval {
            lastBranchesRefreshAt = now
            branches.refresh(cachedBranchTargets)
        }

        if let subscription {
            if knownWorkspaceIDs.contains(subscription.workspaceID) {
                publishInspectorIfNeeded(workspaceID: subscription.workspaceID)
            } else {
                setSubscription(nil)
            }
        }
    }

    private func rebuildState(now: TimeInterval) {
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
                jobs: store.agentJobs.jobs
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.observationGeneration == generation else { return }
                self.stateDirty = true
                self.scheduleDebouncedPublish()
            }
        }

        knownWorkspaceIDs = Set(workspaces.map(\.id))
        cachedBranchTargets = workspaces.compactMap { workspace in
            workspace.effectiveRootPath.map { WorkspaceBranchStore.Target(id: workspace.id, rootPath: $0) }
        }
        lastBranchesRefreshAt = now
        branches.refresh(cachedBranchTargets)

        // Avoid resending when only Pilot's selected workspace changed
        // (Copilot maintains its own workspace selection once initialized).
        let prompts = CompanionPromptCoordinator.shared.pending
        if let previous = lastState,
           (previous.prompts ?? []) == prompts,
           previous.workspaces == built.workspaces,
           previous.sidebar == built.sidebar,
           previous.jobs == built.jobs {
            return
        }

        let nextRevision = stateRevision &+ 1
        let fullState = CopilotSync.State(
            workspaces: built.workspaces,
            sidebar: built.sidebar,
            jobs: built.jobs,
            cockpitWorkspaceID: store.selectedWorkspaceID,
            prompts: prompts.isEmpty ? nil : prompts,
            revision: nextRevision,
            stateLogID: stateLogID
        )

        if let previous = lastState {
            let deltaPacket = CopilotSync.State.makeDelta(
                from: previous,
                to: fullState,
                baseRevision: stateRevision,
                nextRevision: nextRevision,
                stateLogID: stateLogID
            )
            lastState = fullState
            stateRevision = nextRevision
            send(.kneeboardState(deltaPacket))
        } else {
            lastState = fullState
            stateRevision = nextRevision
            send(.kneeboardState(fullState))
        }
    }

    private func publishInspectorIfNeeded(workspaceID: UUID) {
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
                    self.scheduleDebouncedPublish()
                }
            }
        }
        if tasksDirty || lastInspector == nil {
            tasksDirty = false
            withObservationTracking {
                cachedTasks = Self.tasksListing(from: tasksStore) { task in
                    self.cachedTaskTimestamp(for: task)
                }
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning, self.observationGeneration == generation else { return }
                    self.tasksDirty = true
                    self.scheduleDebouncedPublish()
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
                    self.scheduleDebouncedPublish()
                }
            }
        }

        let fullInspector = CopilotSync.Inspector(
            workspaceID: workspaceID,
            repositoryName: cachedRepoName,
            actions: cachedActions,
            tasks: cachedTasks,
            pullRequests: cachedPullRequests
        )
        guard fullInspector != lastInspector else { return }

        if let previous = lastInspector, previous.workspaceID == workspaceID {
            var changedSections: [CopilotSync.InspectorSection] = []
            if fullInspector.actions != previous.actions { changedSections.append(.actions) }
            if fullInspector.tasks != previous.tasks { changedSections.append(.tasks) }
            if fullInspector.pullRequests != previous.pullRequests { changedSections.append(.pullRequests) }

            lastInspector = fullInspector
            if !changedSections.isEmpty, changedSections.count < CopilotSync.InspectorSection.allCases.count {
                let partial = CopilotSync.Inspector(
                    workspaceID: workspaceID,
                    repositoryName: cachedRepoName,
                    actions: changedSections.contains(.actions) ? cachedActions : .init(),
                    tasks: changedSections.contains(.tasks) ? cachedTasks : .init(),
                    pullRequests: changedSections.contains(.pullRequests) ? cachedPullRequests : .init(),
                    sections: changedSections
                )
                send(.kneeboardInspector(partial))
                return
            }
            send(.kneeboardInspector(fullInspector))
            return
        }

        lastInspector = fullInspector
        send(.kneeboardInspector(fullInspector))
    }

    private func cachedTaskTimestamp(for task: GitHubTask) -> CachedTaskTimestamp {
        let createdAt = task.createdAt
        guard !createdAt.isEmpty else {
            return CachedTaskTimestamp(createdAtEpoch: nil, initialAge: "")
        }
        if let cached = taskTimestampCache[createdAt] {
            return cached
        }
        if taskTimestampCache.count >= Self.maxCachedTaskTimestamps {
            taskTimestampCache.removeAll(keepingCapacity: true)
        }
        let parsed = RelativeTime.parseISODate(createdAt)
        let entry = CachedTaskTimestamp(
            createdAtEpoch: parsed?.timeIntervalSince1970,
            initialAge: parsed.map(RelativeTime.string(from:)) ?? createdAt
        )
        taskTimestampCache[createdAt] = entry
        return entry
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
            guard known.contains(job.workspaceID) || job.fleetWorkspace != nil else { return nil }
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
                since: job.since.timeIntervalSince1970, droneName: job.droneName, failed: job.state == .failed ? true : nil, harvestReady: job.harvestReady ? true : nil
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
        let origin = WalkiePaneSnapshotBuilder.droneOrigin(for: pane)
        return CopilotSync.Pane(
            id: pane.id, kind: kind, title: pane.isChoosingMode ? "New Tab" : pane.displayTitle,
            detail: pane.isChoosingMode ? nil : detail,
            isCollapsed: pane.isCollapsed, sizeFraction: pane.sizeFraction > 0 ? pane.sizeFraction : nil, droneName: origin?.name, droneStatus: origin?.status
        )
    }

    static func inspector(workspaceID: UUID, git: RepositoryStore, tasks: GitHubTasksStore) -> CopilotSync.Inspector {
        CopilotSync.Inspector(
            workspaceID: workspaceID,
            repositoryName: git.repoPath.isEmpty ? nil : git.repositoryName,
            actions: actionsListing(from: git),
            tasks: tasksListing(from: tasks) { task in
                let parsed = task.createdAt.isEmpty ? nil : RelativeTime.parseISODate(task.createdAt)
                return CachedTaskTimestamp(
                    createdAtEpoch: parsed?.timeIntervalSince1970,
                    initialAge: task.age
                )
            },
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
        timestamp: (GitHubTask) -> CachedTaskTimestamp
    ) -> CopilotSync.Listing<CopilotSync.Issue> {
        .init(
            rows: tasks.tasks.prefix(CopilotSync.maxInspectorRows).map {
                let stamp = timestamp($0)
                return CopilotSync.Issue(
                    number: $0.number, title: $0.title, url: $0.url,
                    assignees: $0.assignees.map(\.login), age: stamp.initialAge,
                    createdAt: stamp.createdAtEpoch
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
        case .replyToPrompt(let id, let option):
            _ = CompanionPromptCoordinator.shared.respond(id: id, option: option)
        case .setMirroring, .droneAction:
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
        case .requestFullState:
            lastState = nil
            stateDirty = true
        case .markJobSeen(let paneID):
            store.agentJobs.markSeen(paneID)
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
        publishImmediately()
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
            taskTimestampCache.removeAll()
            // A workspace without a repository still gets an (empty) answer.
            if let next, workspace(next.workspaceID) != nil {
                gitStore.repoPath = ""
            } else {
                subscription = nil
            }
            return
        }
        if root != previousRepoPath {
            taskTimestampCache.removeAll()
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
