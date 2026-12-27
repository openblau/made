import Foundation

/// Placement happens on Pilot before a copy starts. A slow sync must count as
/// work immediately, even before the next worker heartbeat or shell launch.
struct SmartCommandPool {
    private struct Key: Hashable {
        let root: String
        let child: Int?
    }

    private struct Assignment {
        let key: Key
        let pane: UUID
        let drone: UUID
    }

    private struct Hint {
        let pane: UUID
        let child: Int
        let command: Int
        let time: Date
    }

    private var active: [UUID: Assignment] = [:]
    private var recent: [Key: (drone: UUID, time: Date)] = [:]
    private var hints: [Hint] = []

    /// ACP announces tool calls, but only the shell wrapper is authorized to
    /// execute them. Keep a short-lived fingerprint to associate the two.
    mutating func observe(pane: UUID, child: String, command: String, now: Date = Date()) {
        guard !command.isEmpty, command.utf8.count <= 65_536 else { return }
        if hints.count >= 256 { hints.removeFirst() }
        hints.append(Hint(pane: pane, child: child.hashValue, command: DroneShellCommand.quoted(command).hashValue, time: now))
    }

    mutating func child(for command: String, pane: UUID, now: Date = Date()) -> Int? {
        hints.removeAll { now.timeIntervalSince($0.time) > 60 }
        guard !hints.isEmpty, let prefix = command.range(of: "&& eval "),
              let suffix = command.range(of: " < /dev/null && pwd -P", options: .backwards),
              prefix.upperBound < suffix.lowerBound else { return nil }
        let fingerprint = String(command[prefix.upperBound..<suffix.lowerBound]).hashValue
        guard let index = hints.firstIndex(where: { $0.pane == pane && $0.command == fingerprint }) else { return nil }
        return hints.remove(at: index).child
    }

    func drones(for pane: UUID) -> Set<UUID> {
        Set(active.values.filter { $0.pane == pane }.map(\.drone))
    }

    /// Separate worktrees and child sessions keep their build caches. Shell
    /// wrappers without child IDs can still spread overlapping tool calls.
    mutating func reserve(
        _ token: UUID, pane: UUID, root: String, child: Int?, isTerminal: Bool,
        home: UUID, candidates: [DroneSmartCandidate], now: Date = Date()
    ) -> DroneSmartCandidate? {
        recent = recent.filter { now.timeIntervalSince($0.value.time) < 600 }
        let key = Key(root: root, child: child)
        let counts = Dictionary(grouping: active.values, by: \.drone).mapValues(\.count)
        let available = candidates.filter {
            $0.isConnected && $0.status != .draining && ($0.availableSlots ?? 1) > 0
                && counts[$0.id, default: 0] < ($0.maxSlots ?? .max)
        }
        let preferred = recent[key]?.drone ?? active.values.first { $0.key == key }?.drone
        let assigned = Set(active.values.filter { $0.key.root == root }.map(\.drone))
        let spare = available.filter { !assigned.contains($0.id) }
        let choices = isTerminal || spare.isEmpty ? available : spare
        let cached = choices.first { $0.id == preferred }
        let held = Dictionary(grouping: recent.values, by: \.drone).mapValues(\.count)
        let ranked = choices.map { candidate in
            var value = candidate
            value.jobs = max(value.jobs, counts[value.id, default: 0])
            value.assignments = held[value.id, default: 0]
            value.isHome = value.id == home
            return value
        }
        guard let pick = cached ?? DroneSmartCandidate.choose(from: ranked) else { return nil }
        active[token] = Assignment(key: key, pane: pane, drone: pick.id)
        if !assigned.contains(where: { $0 == preferred }) {
            recent[key] = (pick.id, now)
        }
        if recent.count > 256, let oldest = recent.min(by: { $0.value.time < $1.value.time })?.key {
            recent.removeValue(forKey: oldest)
        }
        return pick
    }

    mutating func restore(_ token: UUID, command: RoutedCommand) {
        active[token] = Assignment(key: Key(root: command.root, child: nil), pane: command.paneID, drone: command.droneID)
    }

    @discardableResult
    mutating func release(_ token: UUID, now: Date = Date()) -> Bool {
        guard let assignment = active.removeValue(forKey: token) else { return false }
        if recent[assignment.key]?.drone == assignment.drone { recent[assignment.key]?.time = now }
        return true
    }

    mutating func forget(pane: UUID) { hints.removeAll { $0.pane == pane } }
}
