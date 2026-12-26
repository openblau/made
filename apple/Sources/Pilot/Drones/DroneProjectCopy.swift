import Foundation
import os

extension Notification.Name {
    /// A project's first copy, or another large one, moved on or finished.
    static let droneCopyProgressDidChange = Notification.Name("droneCopyProgressDidChange")
}

@MainActor
protocol DroneTransferActivityReporting {
    func activeCount(drone: String?, folder: String?) -> Int
}

/// The large copies under way now, for the Run On menu.
@MainActor
final class DroneCopyStatus: DroneTransferActivityReporting {
    static let shared = DroneCopyStatus()

    private struct Key: Hashable { var drone: String, root: String }
    private var active: [Key: DroneCopyProgress] = [:]

    func set(_ progress: DroneCopyProgress?, drone: String, root: String) {
        let key = Key(drone: drone, root: root)
        let previous = active[key]
        active[key] = progress
        // Every message on a fast network would redraw the toolbar constantly.
        guard previous?.percent != progress?.percent else { return }
        NotificationCenter.default.post(name: .droneCopyProgressDidChange, object: nil)
    }

    func activeCount(drone: String?, folder: String?) -> Int {
        active.keys.count { key in
            (drone == nil || drone == key.drone) && (folder == nil || folder == key.root || folder?.hasPrefix(key.root + "/") == true)
        }
    }

    func progress(drone: String?, folder: String?) -> DroneCopyProgress? {
        guard let drone, let folder else { return nil }
        return active.first { $0.key.drone == drone && (folder == $0.key.root || folder.hasPrefix($0.key.root + "/")) }?.value
    }
}

/// One project on one Drone, shared by every pane that works on it there.
actor DroneProjectCopy {
    typealias Place = (folder: String, changes: DroneProjectSync.Changes)

    /// Smaller amounts are not worth a progress message, nor a wait for Smart.
    static let largeBytes = 64 * 1_048_576
    private static let reportedBytes = 8 * 1_048_576

    private let sync: DroneProjectSync
    private let shell: DroneShell
    nonisolated let root: String
    private let onProgress: @Sendable (DroneCopyProgress?) -> Void
    private let current = OSAllocatedUnfairLock<DroneCopyProgress?>(initialState: nil)
    private var folder: String?
    private var environment: (values: [Data], date: ContinuousClock.Instant)?
    private var isSyncing = false
    private var isFilling = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(sync: DroneProjectSync, shell: DroneShell, root: String, onProgress: @escaping @Sendable (DroneCopyProgress?) -> Void = { _ in }) {
        self.sync = sync
        self.shell = shell
        self.root = root
        self.onProgress = onProgress
    }

    /// The large copy under way, if there is one.
    nonisolated var progress: DroneCopyProgress? { current.withLock { $0 } }

    /// Updates the copy for one more command and returns its folder there, or
    /// nil when more than `limit` would have to be sent first.
    func begin(limit: Int? = nil) async throws -> Place? {
        if limit != nil, isFilling || progress != nil { return nil }
        do {
            return try await exclusively { try await $0.update(limit: limit) }
        } catch DroneProjectSync.Failure.tooLarge { return nil }
    }

    /// Brings back what the command changed. Always follows `begin`.
    func end() async throws -> DroneProjectSync.Changes {
        try await exclusively { try await $0.sync.pull() }
    }

    /// Sends the project ahead of the commands that will need it.
    func fill() async {
        guard !isFilling else { return }
        isFilling = true
        defer { isFilling = false }
        _ = try? await exclusively { try await $0.update(limit: nil) }
    }

    private func update(limit: Int?) async throws -> Place {
        defer { report(nil) }
        let changes = try await sync.update(limit: limit) { [weak self] in if $0.total >= Self.reportedBytes { self?.report($0) } }
        if folder == nil {
            let answer = try await shell.text("cd \(DroneShellCommand.quoted(sync.folder)) && pwd -P")
            guard answer.hasPrefix("/"), !answer.contains("\n") else { throw DroneProjectSync.Failure.copyFailed(String(answer.prefix(300))) }
            folder = answer
        }
        return (folder ?? "", changes)
    }

    private nonisolated func report(_ progress: DroneCopyProgress?) {
        let changed = current.withLock { value -> Bool in
            defer { value = progress }
            return value != progress
        }
        if changed { onProgress(progress) }
    }

    /// The Drone user's own login environment. It is kept in memory only.
    func loginEnvironment() async -> [Data] {
        if let environment, ContinuousClock.now - environment.date < .seconds(600) { return environment.values }
        let output = try? await shell.output(CommandRouteTools.loginEnvironment, limit: 262_144, timeout: .seconds(15))
        let values = (output ?? Data()).split(separator: 0).prefix(4_096).map { Data($0) }
        if !values.isEmpty { environment = (values, .now) }
        return values
    }

    /// One at a time, and always to the end: a command that is stopped while
    /// it waits must not throw away a copy that others wait for as well.
    private func exclusively<Value: Sendable>(_ body: @escaping @Sendable (isolated DroneProjectCopy) async throws -> Value) async throws -> Value {
        while isSyncing { await withCheckedContinuation { waiting.append($0) } }
        isSyncing = true
        defer {
            isSyncing = false
            let next = waiting
            waiting = []
            next.forEach { $0.resume() }
        }
        return try await Task { try await body(self) }.value
    }
}
