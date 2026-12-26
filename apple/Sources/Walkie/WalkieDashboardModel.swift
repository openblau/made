import Observation
import WidgetKit

/// Runs App Group container resolution and dashboard snapshot disk I/O off
/// `@MainActor` so launch and workspace syncs never block UI rendering.
private actor DashboardPersistenceWorker {
    private var store: DashboardSnapshotStore?
    private let appGroup: String

    init(store: DashboardSnapshotStore?, appGroup: String) {
        self.store = store
        self.appGroup = appGroup
    }

    private func resolvedStore() -> DashboardSnapshotStore {
        if let store { return store }
        let created = DashboardSnapshotStore(appGroup: appGroup)
        store = created
        return created
    }

    func readAll() -> (
        actions: ActionsDashboardSnapshot?,
        usage: UsageDashboardSnapshot?,
        runners: RunnersDashboardSnapshot?,
        drones: DronesDashboardSnapshot?
    ) {
        let activeStore = resolvedStore()
        return (
            activeStore.read(ActionsDashboardSnapshot.self, for: .actions),
            activeStore.read(UsageDashboardSnapshot.self, for: .usage),
            activeStore.read(RunnersDashboardSnapshot.self, for: .runners),
            activeStore.read(DronesDashboardSnapshot.self, for: .drones)
        )
    }

    func persistBatch(
        actions: ActionsDashboardSnapshot?,
        usage: UsageDashboardSnapshot?,
        runners: RunnersDashboardSnapshot?,
        drones: DronesDashboardSnapshot? = nil
    ) -> (written: [DashboardFamily], failed: Bool) {
        let activeStore = resolvedStore()
        var written: [DashboardFamily] = []
        var failed = false

        if let actions {
            do {
                if try activeStore.writeIfChanged(actions, for: .actions) {
                    written.append(.actions)
                }
            } catch {
                failed = true
            }
        }
        if let usage {
            do {
                if try activeStore.writeIfChanged(usage, for: .usage) {
                    written.append(.usage)
                }
            } catch {
                failed = true
            }
        }
        if let runners {
            do {
                if try activeStore.writeIfChanged(runners, for: .runners) {
                    written.append(.runners)
                }
            } catch {
                failed = true
            }
        }
        if let drones {
            do {
                if try activeStore.writeIfChanged(drones, for: .drones) {
                    written.append(.drones)
                }
            } catch {
                failed = true
            }
        }
        return (written, failed)
    }
}

@MainActor
@Observable
final class WalkieDashboardModel {
    static let appGroup = "group.app.blau.copilot"

    private static let persistenceErrorMessage =
        "Some dashboard data could not be saved for relaunch. Last-good data remains available."

    private(set) var actions: ActionsDashboardSnapshot?
    private(set) var usage: UsageDashboardSnapshot?
    private(set) var runners: RunnersDashboardSnapshot?
    private(set) var drones: DronesDashboardSnapshot?
    private(set) var persistenceError: String?

    @ObservationIgnored private var store: DashboardSnapshotStore?
    @ObservationIgnored private let persistenceWorker: DashboardPersistenceWorker
    @ObservationIgnored private let persistAsynchronously: Bool
    @ObservationIgnored private weak var activities: DashboardActivityController?
    @ObservationIgnored private let reloadTimeline: (DashboardFamily) -> Void
    @ObservationIgnored private var hasLoadedInitialSnapshots = false
    @ObservationIgnored private var initialLoadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingPersistActions: ActionsDashboardSnapshot?
    @ObservationIgnored private var pendingPersistUsage: UsageDashboardSnapshot?
    @ObservationIgnored private var pendingPersistRunners: RunnersDashboardSnapshot?
    @ObservationIgnored private var pendingPersistDrones: DronesDashboardSnapshot?
    @ObservationIgnored private var persistTask: Task<Void, Never>?

    init(
        store: DashboardSnapshotStore? = nil,
        activities: DashboardActivityController? = nil,
        deferInitialLoad: Bool = false,
        persistAsynchronously: Bool = false,
        reloadTimeline: @escaping (DashboardFamily) -> Void = { family in
            let kind: String
            switch family {
            case .actions: kind = DashboardWidgetKind.actions
            case .usage: kind = DashboardWidgetKind.usage
            case .runners: kind = DashboardWidgetKind.runners
            case .drones: kind = DashboardWidgetKind.drones
            }
            WidgetCenter.shared.reloadTimelines(ofKind: kind)
        }
    ) {
        self.activities = activities
        self.reloadTimeline = reloadTimeline
        self.persistAsynchronously = persistAsynchronously
        if deferInitialLoad {
            self.store = store
            self.persistenceWorker = DashboardPersistenceWorker(store: store, appGroup: Self.appGroup)
        } else {
            let resolvedStore = store ?? DashboardSnapshotStore(appGroup: Self.appGroup)
            self.store = resolvedStore
            self.persistenceWorker = DashboardPersistenceWorker(store: resolvedStore, appGroup: Self.appGroup)
            actions = resolvedStore.read(ActionsDashboardSnapshot.self, for: .actions)
            usage = resolvedStore.read(UsageDashboardSnapshot.self, for: .usage)
            runners = resolvedStore.read(RunnersDashboardSnapshot.self, for: .runners)
            drones = resolvedStore.read(DronesDashboardSnapshot.self, for: .drones)
            hasLoadedInitialSnapshots = true
        }
    }

    func attachActivities(_ activities: DashboardActivityController) {
        self.activities = activities
        updateActivities(for: DashboardFamily.allCases)
    }

    func loadInitialSnapshotsIfNeeded() {
        guard !hasLoadedInitialSnapshots, initialLoadTask == nil else { return }
        let worker = persistenceWorker
        initialLoadTask = Task { [weak self] in
            let loaded = await worker.readAll()
            guard let self else { return }
            self.initialLoadTask = nil
            self.hasLoadedInitialSnapshots = true
            var restoredFamilies: [DashboardFamily] = []
            if self.actions == nil, let loadedActions = loaded.actions {
                self.actions = loadedActions
                restoredFamilies.append(.actions)
            }
            if self.usage == nil, let loadedUsage = loaded.usage {
                self.usage = loadedUsage
                restoredFamilies.append(.usage)
            }
            if self.runners == nil, let loadedRunners = loaded.runners {
                self.runners = loadedRunners
                restoredFamilies.append(.runners)
            }
            if self.drones == nil, let loadedDrones = loaded.drones {
                self.drones = loadedDrones
                restoredFamilies.append(.drones)
            }
            if !restoredFamilies.isEmpty {
                self.updateActivities(for: restoredFamilies)
            }
        }
    }

    func receive(
        actions: ActionsDashboardSnapshot?,
        usage: UsageDashboardSnapshot?,
        runners: RunnersDashboardSnapshot?,
        drones: DronesDashboardSnapshot? = nil
    ) {
        var changed: [DashboardFamily] = []
        var changedActions: ActionsDashboardSnapshot?
        var changedUsage: UsageDashboardSnapshot?
        var changedRunners: RunnersDashboardSnapshot?
        var changedDrones: DronesDashboardSnapshot?

        if let actions, actions != self.actions {
            self.actions = actions
            changed.append(.actions)
            changedActions = actions
        }
        if let usage, usage != self.usage {
            self.usage = usage
            changed.append(.usage)
            changedUsage = usage
        }
        if let runners, runners != self.runners {
            self.runners = runners
            changed.append(.runners)
            changedRunners = runners
        }
        if let drones, drones != self.drones {
            self.drones = drones
            changed.append(.drones)
            changedDrones = drones
        }

        guard !changed.isEmpty else { return }

        if persistAsynchronously {
            enqueueBackgroundPersist(
                actions: changedActions,
                usage: changedUsage,
                runners: changedRunners, drones: changedDrones
            )
            updateActivities(for: changed)
            return
        }

        let activeStore = resolvedSyncStore()
        var written: [DashboardFamily] = []
        var persistenceFailed = false

        if let changedActions {
            switch persistSync(changedActions, for: .actions, in: activeStore) {
            case .wrote: written.append(.actions)
            case .unchanged: break
            case .failed: persistenceFailed = true
            }
        }
        if let changedUsage {
            switch persistSync(changedUsage, for: .usage, in: activeStore) {
            case .wrote: written.append(.usage)
            case .unchanged: break
            case .failed: persistenceFailed = true
            }
        }
        if let changedRunners {
            switch persistSync(changedRunners, for: .runners, in: activeStore) {
            case .wrote: written.append(.runners)
            case .unchanged: break
            case .failed: persistenceFailed = true
            }
        }
        if let changedDrones {
            switch persistSync(changedDrones, for: .drones, in: activeStore) {
            case .wrote: written.append(.drones)
            case .unchanged: break
            case .failed: persistenceFailed = true
            }
        }

        persistenceError = persistenceFailed ? Self.persistenceErrorMessage : nil
        written.forEach(reloadTimeline)
        updateActivities(for: changed)
    }

    #if DEBUG
    /// Screenshot fixture (`-demoMode YES -demoScenario storageError` only):
    /// shows the save-failure caution without breaking the app group.
    func applyDemoPersistenceError() {
        persistenceError = Self.persistenceErrorMessage
    }
    #endif

    func restoreActivities() {
        guard let activities else { return }
        activities.restore()
        updateActivities(for: DashboardFamily.allCases)
    }

    private enum SyncPersistOutcome {
        case wrote
        case unchanged
        case failed
    }

    private func resolvedSyncStore() -> DashboardSnapshotStore {
        if let store { return store }
        let created = DashboardSnapshotStore(appGroup: Self.appGroup)
        store = created
        return created
    }

    private func persistSync<Snapshot: Encodable>(
        _ snapshot: Snapshot,
        for family: DashboardFamily,
        in activeStore: DashboardSnapshotStore
    ) -> SyncPersistOutcome {
        do {
            return try activeStore.writeIfChanged(snapshot, for: family) ? .wrote : .unchanged
        } catch {
            return .failed
        }
    }

    private func enqueueBackgroundPersist(
        actions: ActionsDashboardSnapshot?,
        usage: UsageDashboardSnapshot?,
        runners: RunnersDashboardSnapshot?,
        drones: DronesDashboardSnapshot? = nil
    ) {
        if let actions { pendingPersistActions = actions }
        if let usage { pendingPersistUsage = usage }
        if let runners { pendingPersistRunners = runners }
        if let drones { pendingPersistDrones = drones }
        guard persistTask == nil else { return }
        let worker = persistenceWorker
        persistTask = Task { [weak self] in
            guard let self else { return }
            while self.pendingPersistActions != nil
                || self.pendingPersistUsage != nil
                || self.pendingPersistRunners != nil || self.pendingPersistDrones != nil {
                let batchActions = self.pendingPersistActions
                let batchUsage = self.pendingPersistUsage
                let batchRunners = self.pendingPersistRunners
                let batchDrones = self.pendingPersistDrones
                self.pendingPersistActions = nil
                self.pendingPersistUsage = nil
                self.pendingPersistRunners = nil
                self.pendingPersistDrones = nil

                let result = await worker.persistBatch(
                    actions: batchActions,
                    usage: batchUsage,
                    runners: batchRunners, drones: batchDrones
                )
                self.persistenceError = result.failed ? Self.persistenceErrorMessage : nil
                result.written.forEach(self.reloadTimeline)
            }
            self.persistTask = nil
        }
    }

    private func updateActivities(for families: [DashboardFamily]) {
        guard let activities, !activities.activeFamilies.isEmpty else { return }
        let actions = actions
        let usage = usage
        let runners = runners
        let drones = drones
        let activeFamilies = activities.activeFamilies
        let targets = families.filter { family in
            guard activeFamilies.contains(family) else { return false }
            switch family {
            case .actions: return actions != nil
            case .usage: return usage != nil
            case .runners: return runners != nil
            case .drones: return drones != nil
            }
        }
        guard !targets.isEmpty else { return }
        Task {
            for family in targets {
                switch family {
                case .actions:
                    if let actions { await activities.updateActions(actions) }
                case .usage:
                    if let usage { await activities.updateUsage(usage) }
                case .runners:
                    if let runners { await activities.updateRunners(runners) }
                case .drones:
                    if let drones { await activities.updateDrones(drones) }
                }
            }
        }
    }
}
