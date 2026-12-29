import Foundation
import Observation
import WidgetKit

struct UsageProviderProjection {
    let id: String
    let name: String
    let state: ProviderState
    let updatedAt: Date?
}

enum DashboardProjection {
    static func actions(
        runs: [BuildWorkflowRun],
        fallbackUpdatedAt: Date?
    ) -> ActionsDashboardSnapshot {
        let updatedAt = runs.map(\.state.checkedAt).max()
            ?? fallbackUpdatedAt?.timeIntervalSince1970
            ?? 0
        return ActionsDashboardSnapshot(runs: runs, updatedAt: updatedAt)
    }

    static func usage(
        agenticSnapshot: AgenticUseSnapshot?,
        agenticUpdatedAt: Date?,
        providers: [UsageProviderProjection]
    ) -> UsageDashboardSnapshot {
        let summaries = providers.compactMap { provider -> UsageDashboardProviderSummary? in
            let planUsage = provider.state.displayedUsage
            let totals = agenticSnapshot?.providerTotals.first { $0.provider.rawValue == provider.id }
            guard planUsage != nil || totals != nil else { return nil }
            let window = planUsage?.windowsInDisplayOrder.first
            return UsageDashboardProviderSummary(
                id: provider.id,
                name: provider.name,
                estimatedCost: totals?.estimatedCost ?? 0,
                totalTokens: totals?.totalTokens ?? 0,
                planName: planUsage?.planLabel,
                plan: planUsage?.credits?.utilization.map {
                    UsageDashboardUtilization(
                        utilization: $0,
                        updatedAt: provider.updatedAt?.timeIntervalSince1970
                    )
                },
                windowName: window?.name,
                window: window.map {
                    UsageDashboardUtilization(
                        utilization: $0.utilization,
                        resetAt: $0.resetsAt?.timeIntervalSince1970,
                        updatedAt: provider.updatedAt?.timeIntervalSince1970
                    )
                }
            )
        }
        var freshnessDates = providers.compactMap(\.updatedAt)
        if let agenticDate = agenticUpdatedAt ?? agenticSnapshot?.interval.end {
            freshnessDates.append(agenticDate)
        }
        let updatedAt = freshnessDates.max()?.timeIntervalSince1970 ?? 0
        return UsageDashboardSnapshot(
            updatedAt: updatedAt,
            estimatedCost: agenticSnapshot?.totalCostUSD ?? 0,
            inputTokens: (agenticSnapshot?.stats.uncachedInputTokens ?? 0)
                + (agenticSnapshot?.stats.cacheWriteTokens ?? 0)
                + (agenticSnapshot?.stats.cachedInputTokens ?? 0),
            outputTokens: agenticSnapshot?.stats.outputTokens ?? 0,
            totalTokens: agenticSnapshot?.stats.processedTokens ?? 0,
            hasUnpricedModels: agenticSnapshot?.hasUnpricedModels ?? false,
            providers: summaries
        )
    }

    static func runners(
        scope: RunnerScope?,
        snapshot: RunnersStore.Snapshot?
    ) -> RunnersDashboardSnapshot? {
        guard let scope, scope.kind == .enterprise,
              let snapshot, let updatedAt = snapshot.updatedAt else { return nil }
        let runners = snapshot.runners
        var idleCount = 0
        var busyCount = 0
        var offlineCount = 0
        for runner in runners {
            switch runner.state {
            case .idle: idleCount += 1
            case .busy: busyCount += 1
            case .offline: offlineCount += 1
            }
        }
        return RunnersDashboardSnapshot(
            enterpriseID: scope.id,
            enterpriseName: scope.name,
            totalCount: runners.count,
            idleCount: idleCount,
            busyCount: busyCount,
            offlineCount: offlineCount,
            runners: runners.prefix(RunnersDashboardSnapshot.maxRunners).map {
                RunnersDashboardRunner(
                    id: $0.id,
                    name: $0.name,
                    operatingSystem: $0.platform,
                    status: $0.status,
                    busy: $0.busy
                )
            },
            updatedAt: updatedAt.timeIntervalSince1970
        )
    }
}

@MainActor
enum DashboardDeepLink {
    static func open(_ url: URL, store: WorkspaceStore) -> Bool {
        guard url.scheme?.lowercased() == "cockpit",
              let host = url.host()?.lowercased(),
              let family = DashboardFamily(rawValue: host) else { return false }
        switch family {
        case .actions:
            guard let workspace = store.selectedWorkspace ?? store.workspaces.first else { return false }
            store.selectWorkspace(workspace.id)
            workspace.setInspectorTab(.actions)
            workspace.setInspectorPresented(true)
        case .usage:
            store.enterAgenticUseMode()
        case .runners:
            store.enterRunnersMode()
        case .drones:
            _ = store.enterActivityMode()
        }
        return true
    }
}

@MainActor
final class DashboardPublisher {
    private let actionWatcher: WorkspaceActionWatcher
    private let usageStore: UsageStore
    private let agenticUsageStore: AgenticUsageStore
    private let droneStore: DroneStore?
    private let runnersStore: RunnersStore
    private let defaults: UserDefaults
    private let snapshotStore: DashboardSnapshotStore
    private let notificationCenter: NotificationCenter
    private let reloadTimelines: (DashboardFamily) -> Void

    private var isRunning = false
    private var observationGeneration = 0
    private var usageObservationGeneration = 0
    private var suppressEnvelopeNotification = false
    private var sharingObserver: NSObjectProtocol?
    private var initializedFamilies: Set<DashboardFamily> = []
    private var persistedActions: ActionsDashboardSnapshot?
    private var persistedUsage: UsageDashboardSnapshot?
    private var persistedRunners: RunnersDashboardSnapshot?

    private(set) var envelope = DashboardSnapshotEnvelope()
    var onEnvelopeChange: ((DashboardSnapshotEnvelope) -> Void)?
    /// Notified whenever any family's snapshot updates so Walkie sync can
    /// react without polling on a 1 Hz timer.
    var onAnyFamilyChanged: (() -> Void)?

    init(
        actionWatcher: WorkspaceActionWatcher,
        usageStore: UsageStore,
        agenticUsageStore: AgenticUsageStore,
        runnersStore: RunnersStore,
        droneStore: DroneStore? = nil,
        defaults: UserDefaults = .standard,
        snapshotStore: DashboardSnapshotStore = DashboardSnapshotStore(appGroup: DashboardSnapshotStore.pilotAppGroup),
        notificationCenter: NotificationCenter = .default,
        reloadTimelines: @escaping (DashboardFamily) -> Void = { family in
            let kind = switch family {
            case .actions: DashboardWidgetKind.actions
            case .usage: DashboardWidgetKind.usage
            case .runners: DashboardWidgetKind.runners
            case .drones: DashboardWidgetKind.drones
            }
            WidgetCenter.shared.reloadTimelines(ofKind: kind)
        }
    ) {
        self.actionWatcher = actionWatcher
        self.usageStore = usageStore
        self.agenticUsageStore = agenticUsageStore
        self.runnersStore = runnersStore
        self.droneStore = droneStore
        self.defaults = defaults
        self.snapshotStore = snapshotStore
        self.notificationCenter = notificationCenter
        self.reloadTimelines = reloadTimelines
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        sharingObserver = notificationCenter.addObserver(
            forName: UsageDashboardSharing.changedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleUsageSharingChanged() }
        }
        let previousEnvelope = envelope
        suppressEnvelopeNotification = true
        observeActions()
        observeUsage()
        observeRunners()
        observeDrones()
        suppressEnvelopeNotification = false
        emitChangedFamilies(from: previousEnvelope, to: envelope)
    }

    func stop() {
        isRunning = false
        observationGeneration += 1
        usageObservationGeneration += 1
        if let sharingObserver {
            notificationCenter.removeObserver(sharingObserver)
        }
        sharingObserver = nil
    }

    private func handleUsageSharingChanged() {
        if isRunning {
            usageObservationGeneration += 1
            observeUsage()
        } else {
            publishUsage()
        }
    }

    private func observeActions() {
        let generation = observationGeneration
        withObservationTracking {
            publishActions()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.observationGeneration == generation else { return }
                self.observeActions()
            }
        }
    }

    private func observeUsage() {
        let generation = observationGeneration
        let usageGeneration = usageObservationGeneration
        if UsageDashboardSharing.isEnabled(defaults: defaults) {
            withObservationTracking {
                publishUsage()
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.isRunning,
                          self.observationGeneration == generation,
                          self.usageObservationGeneration == usageGeneration else { return }
                    self.observeUsage()
                }
            }
        } else {
            publishUsage()
        }
    }

    private func observeRunners() {
        let generation = observationGeneration
        withObservationTracking {
            publishRunners()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.observationGeneration == generation else { return }
                self.observeRunners()
            }
        }
    }
    private func observeDrones() {
        let generation = observationGeneration
        withObservationTracking {
            publishDrones()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.observationGeneration == generation else { return }
                self.observeDrones()
            }
        }
    }

    func republish() {
        onEnvelopeChange?(envelope)
    }

    func publish() {
        let previousEnvelope = envelope
        suppressEnvelopeNotification = true
        publishActions()
        publishUsage()
        publishRunners()
        suppressEnvelopeNotification = false
        emitChangedFamilies(from: previousEnvelope, to: envelope)
    }

    private func emitChangedFamilies(
        from previous: DashboardSnapshotEnvelope,
        to current: DashboardSnapshotEnvelope
    ) {
        guard current != previous else { return }
        let delta = DashboardSnapshotEnvelope(
            actions: current.actions != previous.actions ? current.actions : nil,
            usage: current.usage != previous.usage ? current.usage : nil,
            runners: current.runners != previous.runners ? current.runners : nil,
            drones: current.drones != previous.drones ? current.drones : nil
        )
        onEnvelopeChange?(delta)
        onAnyFamilyChanged?()
    }

    private func publishActions() {
        let nextActions = DashboardProjection.actions(
            runs: actionWatcher.recentRuns,
            fallbackUpdatedAt: actionWatcher.lastSuccessfulFetchAt
        )
        if !initializedFamilies.contains(.actions) || persistedActions != nextActions,
           persistValue(nextActions, for: .actions) {
            persistedActions = nextActions
            initializedFamilies.insert(.actions)
        }
        guard nextActions != envelope.actions else { return }
        envelope = DashboardSnapshotEnvelope(
            actions: nextActions,
            usage: envelope.usage,
            runners: envelope.runners, drones: envelope.drones
        )
        if !suppressEnvelopeNotification {
            onEnvelopeChange?(DashboardSnapshotEnvelope(actions: nextActions))
            onAnyFamilyChanged?()
        }
    }

    private func publishUsage() {
        let nextUsage: UsageDashboardSnapshot? = UsageDashboardSharing.isEnabled(defaults: defaults)
            ? DashboardProjection.usage(
                agenticSnapshot: agenticUsageStore.snapshot,
                agenticUpdatedAt: agenticUsageStore.lastUpdatedAt,
                providers: usageStore.dashboardProviders
            )
            : nil
        if !initializedFamilies.contains(.usage) || persistedUsage != nextUsage,
           persistValue(nextUsage, for: .usage) {
            persistedUsage = nextUsage
            initializedFamilies.insert(.usage)
        }
        guard nextUsage != envelope.usage else { return }
        envelope = DashboardSnapshotEnvelope(
            actions: envelope.actions,
            usage: nextUsage,
            runners: envelope.runners, drones: envelope.drones
        )
        if !suppressEnvelopeNotification {
            onEnvelopeChange?(DashboardSnapshotEnvelope(usage: nextUsage))
            onAnyFamilyChanged?()
        }
    }

    private func publishDrones() {
        guard let droneStore else { return }
        var counts: [DronesDashboardSnapshot.Status: Int] = [:]
        var rows: [DronesDashboardSnapshot.Row] = []
        var activeJobs = 0
        var readyHarvests: [UUID: UUID] = [:]
        for job in droneStore.availableHarvests.keys.sorted() {
            if let owner = droneStore.harvestOrigins[job], readyHarvests[owner] == nil { readyHarvests[owner] = UUID(uuidString: job) }
        }
        for record in droneStore.records {
            let state: DronesDashboardSnapshot.Status
            switch droneStore.states[record.id] {
            case .paused: state = .paused
            case .connected:
                let jobs = droneStore.fleetRunningJobs(on: record.id) ?? (droneStore.activeJobIDs[record.id] == nil ? 0 : 1)
                activeJobs += max(0, jobs)
                switch droneStore.machineStatuses[record.id] {
                case .draining: state = .draining
                case .busy, .syncing: state = .working
                default: state = jobs > 0 ? .working : .online
                }
            default: state = .offline
            }
            counts[state, default: 0] += 1
            if rows.count < DronesDashboardSnapshot.maxRows { rows.append(.init(id: record.id, name: record.name, status: state, readyHarvestID: readyHarvests[record.id])) }
        }
        func snapshot(_ stamp: Double) -> DronesDashboardSnapshot {
            .init(online: counts[.online, default: 0] + counts[.working, default: 0] + counts[.draining, default: 0],
                  working: counts[.working, default: 0], draining: counts[.draining, default: 0], paused: counts[.paused, default: 0],
                  offline: counts[.offline, default: 0], activeJobs: activeJobs, readyHarvests: droneStore.availableHarvests.count, rows: rows, updatedAt: stamp)
        }
        guard envelope.drones != snapshot(envelope.drones?.updatedAt ?? 0) else { return }
        let next = snapshot(Date().timeIntervalSince1970)
        guard persistValue(next, for: .drones) else { return }
        envelope = DashboardSnapshotEnvelope(actions: envelope.actions, usage: envelope.usage, runners: envelope.runners, drones: next)
        if !suppressEnvelopeNotification {
            onEnvelopeChange?(DashboardSnapshotEnvelope(drones: next))
            onAnyFamilyChanged?()
        }
    }

    private func publishRunners() {
        let nextRunners = runnersStore.dashboardSnapshot
        if !initializedFamilies.contains(.runners) || persistedRunners != nextRunners,
           persistValue(nextRunners, for: .runners) {
            persistedRunners = nextRunners
            initializedFamilies.insert(.runners)
        }
        guard nextRunners != envelope.runners else { return }
        envelope = DashboardSnapshotEnvelope(
            actions: envelope.actions,
            usage: envelope.usage,
            runners: nextRunners, drones: envelope.drones
        )
        if !suppressEnvelopeNotification {
            onEnvelopeChange?(DashboardSnapshotEnvelope(runners: nextRunners))
            onAnyFamilyChanged?()
        }
    }

    private func persistValue<Snapshot: Encodable>(_ snapshot: Snapshot?, for family: DashboardFamily) -> Bool {
        do {
            let changed: Bool
            if let snapshot {
                changed = try snapshotStore.writeIfChanged(snapshot, for: family)
            } else {
                changed = try snapshotStore.clearIfPresent(family)
            }
            if changed {
                reloadTimelines(family)
            }
            return true
        } catch {
            return false
        }
    }
}
