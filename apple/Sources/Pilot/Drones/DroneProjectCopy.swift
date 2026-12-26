import Foundation
import os

/// One project on one Drone, shared by every pane that works on it there.
actor DroneProjectCopy {
    typealias Place = (folder: String, changes: DroneProjectSync.Changes)

    /// Smaller amounts are not worth a progress message, nor a wait for Smart.
    static let largeBytes = 64 * 1_048_576

    private let sync: DroneProjectSync
    private let shell: DroneShell
    nonisolated let root: String
    private let droneID: UUID
    private let current = OSAllocatedUnfairLock<DroneCopyProgress?>(initialState: nil)
    private var readers: Set<UUID>
    private var folder: String?
    private var environment: (values: [Data], date: ContinuousClock.Instant)?
    private var isSyncing = false
    private var isFilling = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(sync: DroneProjectSync, shell: DroneShell, root: String, droneID: UUID, restored: [UUID: String]) {
        readers = Set(restored.keys)
        folder = Set(restored.values).count == 1 ? restored.values.first : nil
        self.sync = sync
        self.shell = shell
        self.root = root
        self.droneID = droneID
    }

    /// The large copy under way, if there is one.
    nonisolated var progress: DroneCopyProgress? { current.withLock { $0 } }

    /// Updates the copy for one more command and returns its folder there, or
    /// nil when more than `limit` would have to be sent first.
    func begin(token: UUID, limit: Int? = nil) async throws -> Place? {
        if limit != nil, isFilling || progress != nil { return nil }
        do {
            return try await exclusively { copy in
                let place: Place
                if copy.readers.isEmpty {
                    place = try await copy.update(limit: limit)
                } else {
                    // Overlapping commands share the live checkout. Resetting its tree
                    // here would remove files or change inputs of a running sibling.
                    guard let folder = copy.folder else { throw DroneProjectSync.Failure.copyFailed("The active checkout could not be identified.") }
                    place = (folder, DroneProjectSync.Changes())
                }
                copy.readers.insert(token)
                return place
            }
        } catch DroneProjectSync.Failure.tooLarge { return nil }
    }

    /// Brings back what the command changed. Always follows `begin`.
    func end(token: UUID) async throws -> DroneProjectSync.Changes {
        try await exclusively { copy in
            guard copy.readers.remove(token) != nil, copy.readers.isEmpty else { return DroneProjectSync.Changes() }
            return try await copy.sync.pull()
        }
    }

    /// Sends the project ahead of the commands that will need it.
    func fill() async {
        guard !isFilling else { return }
        isFilling = true
        defer { isFilling = false }
        _ = try? await exclusively { copy in
            if copy.readers.isEmpty { _ = try await copy.update(limit: nil) }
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
        if folder == nil {
            let answer = try await shell.text("cd \(DroneShellCommand.quoted(sync.folder)) && pwd -P")
            guard answer.hasPrefix("/"), !answer.contains("\n") else { throw DroneProjectSync.Failure.copyFailed(String(answer.prefix(300))) }
            folder = answer
        }
        return (folder ?? "", changes)
    }

    private nonisolated func report(_ progress: DroneCopyProgress?) {
        current.withLock { $0 = progress }
    }

    /// The Drone user's own login environment. It is kept in memory only.
    func loginEnvironment() async -> [Data] {
        if let environment, ContinuousClock.now - environment.date < .seconds(600) { return environment.values }
        let output = try? await shell.output(CommandRouteTools.loginEnvironment, limit: 262_144, timeout: .seconds(15))
        let values = (output ?? Data()).split(separator: 0).prefix(4_096).compactMap { field -> Data? in
            guard let delimiter = field.firstIndex(of: 61),
                  let name = String(data: field[..<delimiter], encoding: .utf8),
                  DroneEnvironmentPolicy.allowedStandardEnvironmentNames.contains(name) else { return nil }
            return Data(field)
        }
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
