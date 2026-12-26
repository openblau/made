import Foundation
import Observation

extension Notification.Name {
    static let droneCopyProgressDidChange = Notification.Name("droneCopyProgressDidChange")
}

/// How much of a project has reached a Drone.
struct DroneCopyProgress: Equatable, Sendable {
    var sent = 0
    var total: Int
    var started = ContinuousClock.now

    var bytesPerSecond: Double?

    /// 100 is left for the moment the files are in place.
    var percent: Int { total > 0 ? min(99, sent * 100 / total) : 99 }

    /// Bytes a second, once there is enough to go by.
    func speed(at now: ContinuousClock.Instant = .now) -> Double? {
        let seconds = (now - started) / .seconds(1)
        guard seconds >= 0.5, sent > 0 else { return nil }
        return bytesPerSecond ?? Double(sent) / seconds
    }

    func summary(at now: ContinuousClock.Instant = .now) -> String {
        func size(_ bytes: Double) -> String {
            if bytes >= 1e9 { return String(format: "%.1f GB", bytes / 1e9) }
            if bytes >= 1e6 { return String(format: "%.0f MB", bytes / 1e6) }
            if bytes >= 1e3 { return String(format: "%.0f KB", bytes / 1e3) }
            return "\(Int(bytes.rounded())) B"
        }
        var text = "\(percent)% of \(size(Double(total)))"
        guard let speed = speed(at: now), speed > 0 else { return text }
        text += ", \(size(speed))/s"
        let left = Double(max(0, total - sent)) / speed
        if left >= 90 { text += ", about \(Int((left / 60).rounded(.up))) min left" } else if left >= 1 { text += ", about \(Int(left.rounded(.up))) s left" }
        return text
    }
}

@Observable @MainActor
final class DroneTransferCenter {
    static let shared = DroneTransferCenter()

    struct ID: Hashable, Sendable {
        let transferID: UUID
        let droneID: UUID

        init(droneID: UUID, transferID: UUID = UUID()) {
            self.droneID = droneID
            self.transferID = transferID
        }
    }

    enum Kind: String, Sendable { case project, sync, harvest, upload, copy }

    struct Entry: Identifiable, Sendable {
        let id: ID
        let kind: Kind
        let root: String
        var progress: DroneCopyProgress
        fileprivate var sampledAt: ContinuousClock.Instant
    }

    private(set) var active: [ID: Entry] = [:]
    @ObservationIgnored private var cancellations: [ID: @Sendable () -> Void] = [:]

    func track<Value: Sendable>(
        id: ID, kind: Kind, root: String, total: Int,
        operation: @escaping @Sendable (@escaping @Sendable (Int, Int) -> Void) async throws -> Value
    ) async throws -> Value {
        let (samples, writer) = AsyncStream<(Int, Int)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task { try await operation { writer.yield(($0, $1)) } }
        begin(id, kind: kind, root: root, total: total) { task.cancel() }
        let observer = Task {
            for await (sent, total) in samples { update(id, sent: sent, total: total) }
        }
        defer { writer.finish(); observer.cancel(); finish(id) }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func begin(_ id: ID, kind: Kind, root: String, total: Int, cancel: @escaping @Sendable () -> Void) {
        let now = ContinuousClock.now
        active[id] = Entry(id: id, kind: kind, root: root, progress: DroneCopyProgress(total: total, started: now), sampledAt: now)
        cancellations[id] = cancel
        notify()
    }

    func update(_ id: ID, sent: Int, total: Int, at now: ContinuousClock.Instant = .now) {
        guard var entry = active[id] else { return }
        let elapsed = (now - entry.sampledAt) / .seconds(1)
        guard elapsed >= 0.1 || sent == total || entry.progress.total != total else { return }
        let bytes = min(max(0, sent), max(0, total))
        if elapsed > 0, bytes >= entry.progress.sent {
            let rate = Double(bytes - entry.progress.sent) / elapsed
            let previous = entry.progress.bytesPerSecond ?? rate
            entry.progress.bytesPerSecond = previous + (1 - exp(-elapsed / 2)) * (rate - previous)
        } else {
            entry.progress.bytesPerSecond = nil
        }
        entry.progress.sent = bytes
        entry.progress.total = total
        entry.sampledAt = now
        active[id] = entry
        notify()
    }

    func cancel(_ id: ID) { cancellations[id]?() }

    func finish(_ id: ID) {
        cancellations.removeValue(forKey: id)
        if active.removeValue(forKey: id) != nil { notify() }
    }

    func activeCount(droneID: UUID?, folder: String?) -> Int {
        active.values.count { entry in
            (droneID == nil || droneID == entry.id.droneID) &&
                (folder.map { $0 == entry.root || $0.hasPrefix(entry.root + "/") } ?? true)
        }
    }

    func entry(droneID: UUID?, folder: String?) -> Entry? {
        guard let droneID, let folder else { return nil }
        return active.values.filter {
            $0.progress.total > 0 && $0.id.droneID == droneID && ($0.root == folder || folder.hasPrefix($0.root + "/"))
        }.max { $0.progress.started < $1.progress.started }
    }

    func progress(droneID: UUID?, folder: String?) -> DroneCopyProgress? {
        entry(droneID: droneID, folder: folder)?.progress
    }

    private func notify() {
        NotificationCenter.default.post(name: .droneCopyProgressDidChange, object: nil)
    }
}
