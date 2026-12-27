import Foundation
import os

/// One project on one Drone, shared by every pane that works on it there.
actor DroneProjectCopy {
    struct Place: Sendable {
        let folder: String
        let changes: DroneProjectSync.Changes
        var setup = DroneProjectSetup.Environment()
    }

    private let installing = OSAllocatedUnfairLock(initialState: false)
    nonisolated var isInstalling: Bool { installing.withLock { $0 } }

    /// Smaller amounts are not worth a progress message, nor a wait for Smart.
    static let largeBytes = 64 * 1_048_576
    private static let maintenanceSyncThreshold = 20
    private static let maintenanceCooldown: Duration = .seconds(600)
    private static let idleMaintenanceDelay: Duration = .seconds(30)

    let sync: DroneProjectSync
    private let shell: DroneShell
    nonisolated let root: String
    nonisolated var relativeCopyFolder: String { sync.folder }
    private let droneID: UUID
    private let current = OSAllocatedUnfairLock<DroneCopyProgress?>(initialState: nil)
    private var readers: Set<UUID>
    private var batchRemoteDirty = false
    private var folder: String?
    private var environment: (values: [Data], date: ContinuousClock.Instant)?
    private var isSyncing = false
    private var isFilling = false
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    private var syncsSinceMaintenance = 0
    private var lastMaintenanceAt: ContinuousClock.Instant?
    private var maintenanceTask: Task<Void, Never>?

    init(sync: DroneProjectSync, shell: DroneShell, root: String, droneID: UUID, restored: [UUID: String]) {
        readers = Set(restored.keys)
        folder = Set(restored.values).count == 1 ? restored.values.first : nil
        self.sync = sync
        self.shell = shell
        self.root = root
        self.droneID = droneID
    }

    var isIdle: Bool { readers.isEmpty && !isSyncing && !isFilling }

    /// The large copy under way, if there is one.
    nonisolated var progress: DroneCopyProgress? { current.withLock { $0 } }

    func stop() async {
        maintenanceTask?.cancel()
        maintenanceTask = nil
        await sync.stopWatcher()
    }

    /// Updates the copy for one more command and returns its folder there, or
    /// nil when more than `limit` would have to be sent first.
    func begin(token: UUID, limit: Int? = nil, relative: String = "", requireNode: Bool = false) async throws -> Place? {
        if limit != nil, isFilling || progress != nil { return nil }
        maintenanceTask?.cancel()
        maintenanceTask = nil
        do {
            return try await exclusively { copy in
                var place: Place
                if copy.readers.isEmpty {
                    copy.batchRemoteDirty = false
                    place = try await copy.update(limit: limit)
                } else {
                    // Overlapping commands share the live checkout. Resetting its tree
                    // here would remove files or change inputs of a running sibling.
                    guard let folder = copy.folder else { throw DroneProjectSync.Failure.copyFailed("The active checkout could not be identified.") }
                    place = Place(folder: folder, changes: .init())
                }
                copy.readers.insert(token)
                let directory = URL(fileURLWithPath: copy.root)
                if requireNode || DroneProjectSetup.needsSetup(at: directory, relative: relative) {
                    copy.installing.withLock { $0 = true }
                    defer { copy.installing.withLock { $0 = false } }
                    place.setup = try await DroneProjectSetup.prepare(shell: copy.shell, folder: place.folder,
                                                                     relative: relative, requireNode: requireNode)
                }
                return place
            }
        } catch DroneProjectSync.Failure.tooLarge { return nil }
    }

    /// Brings back what the command changed. Always follows `begin`.
    /// When `remoteGeneration` matches the clean baseline for every reader in the batch,
    /// skips `sync.pull()` with zero git spawns.
    func end(token: UUID, remoteGeneration: UInt64? = nil, requireSyncedWorkspace: Bool = false) async throws -> DroneProjectSync.Changes {
        try await exclusively { copy in
            guard copy.readers.remove(token) != nil else { return DroneProjectSync.Changes() }
            let cleanGen = await copy.sync.lastRemoteGeneration
            if remoteGeneration == nil || cleanGen == nil || remoteGeneration != cleanGen {
                copy.batchRemoteDirty = true
            }
            guard copy.readers.isEmpty else { return DroneProjectSync.Changes() }
            let changes: DroneProjectSync.Changes
            if copy.batchRemoteDirty {
                changes = try await copy.sync.pull(requireSyncedWorkspace: requireSyncedWorkspace)
            } else {
                changes = try await copy.sync.pull(remoteGeneration: remoteGeneration, requireSyncedWorkspace: requireSyncedWorkspace)
            }
            copy.scheduleIdleMaintenanceIfNeeded()
            return changes
        }
    }

    func removeSyncedWorkspace() async throws { try await exclusively { try await $0.sync.removeCopy() } }

    /// Sends the project ahead of the commands that will need it.
    func fill() async {
        guard !isFilling else { return }
        isFilling = true
        defer { isFilling = false }
        _ = try? await exclusively { copy in
            if copy.readers.isEmpty { _ = try await copy.update(limit: nil) }
        }
    }

    /// Runs bounded `git maintenance run --auto` / `git gc --auto` when the copy is idle.
    func runIdleMaintenanceIfNeeded(force: Bool = false) async {
        guard readers.isEmpty else { return }
        if !force {
            guard syncsSinceMaintenance >= Self.maintenanceSyncThreshold else { return }
            if let last = lastMaintenanceAt, ContinuousClock.now - last < Self.maintenanceCooldown { return }
        }
        _ = try? await exclusively { copy in
            guard copy.readers.isEmpty else { return }
            await copy.sync.runMaintenance()
            copy.syncsSinceMaintenance = 0
            copy.lastMaintenanceAt = .now
        }
    }

    private func scheduleIdleMaintenanceIfNeeded() {
        guard syncsSinceMaintenance >= Self.maintenanceSyncThreshold else { return }
        if let last = lastMaintenanceAt, ContinuousClock.now - last < Self.maintenanceCooldown { return }
        maintenanceTask?.cancel()
        maintenanceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleMaintenanceDelay)
            guard !Task.isCancelled else { return }
            await self?.runIdleMaintenanceIfNeeded()
        }
    }

    private func update(limit: Int?) async throws -> Place {
        defer { report(nil) }
        let changes = try await DroneTransferCenter.shared.track(id: .init(droneID: droneID), kind: .project, root: root, total: 0) { [sync, self] update in
            try await sync.update(limit: limit) { progress in
                self.report(progress)
                update(progress.sent, progress.total)
            }
        }
        syncsSinceMaintenance += 1
        if folder == nil {
            if let cached = await sync.lastSyncedCanonicalFolder {
                folder = cached
            } else {
                let answer = try await shell.text("cd \(DroneShellCommand.quoted(sync.folder)) && pwd -P")
                guard answer.hasPrefix("/"), !answer.contains("\n") else { throw DroneProjectSync.Failure.copyFailed(String(answer.prefix(300))) }
                folder = answer
            }
        }
        return Place(folder: folder ?? "", changes: changes)
    }

    private nonisolated func report(_ progress: DroneCopyProgress?) {
        current.withLock { $0 = progress }
    }

    /// The Drone user's own login environment. It is kept in memory only.
    func loginEnvironment() async -> [Data] {
        if let environment, ContinuousClock.now - environment.date < .seconds(600) { return environment.values }
        let values = await Self.loginEnvironment(shell)
        if !values.isEmpty { environment = (values, .now) }
        return values
    }

    static func loginEnvironment(_ shell: DroneShell) async -> [Data] {
        let output = try? await shell.output(CommandRouteTools.loginEnvironment, limit: 262_144, timeout: .seconds(15))
        return (output ?? Data()).split(separator: 0).prefix(4_096).map { Data($0) }
    }

    /// One at a time with cooperative cancellation while waiting or running,
    /// preserving any already-committed checkpoint on the Drone.
    private func exclusively<Value: Sendable>(_ body: @escaping @Sendable (isolated DroneProjectCopy) async throws -> Value) async throws -> Value {
        while isSyncing {
            try Task.checkCancellation()
            let token = UUID()
            try await withTaskCancellationHandler {
                try await waitForSyncSlot(token: token)
            } onCancel: {
                Task { await self.cancelWaiter(token) }
            }
        }
        try Task.checkCancellation()
        isSyncing = true
        defer {
            isSyncing = false
            let next = waiting
            waiting = []
            next.forEach { $0.continuation.resume() }
        }
        return try await body(self)
    }

    private func waitForSyncSlot(token: UUID) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
            } else if !isSyncing {
                continuation.resume()
            } else {
                waiting.append((token, continuation))
            }
        }
    }

    private func cancelWaiter(_ token: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == token }) else { return }
        let entry = waiting.remove(at: index)
        entry.continuation.resume(throwing: CancellationError())
    }
}
