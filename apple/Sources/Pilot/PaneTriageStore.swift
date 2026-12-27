import Foundation
import Observation

@Observable @MainActor
final class PaneTriageStore {
    static let shared = PaneTriageStore()
    private let defaults: UserDefaults
    private var muted: Set<UUID>
    private var markedUnread: Set<UUID>
    private var bells: Set<UUID> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        muted = Set((defaults.stringArray(forKey: "PilotMutedPanes") ?? []).compactMap(UUID.init(uuidString:)))
        markedUnread = Set((defaults.stringArray(forKey: "PilotUnreadPanes") ?? []).compactMap(UUID.init(uuidString:)))
    }

    func isMuted(_ id: UUID) -> Bool { muted.contains(id) }
    func isUnread(_ id: UUID) -> Bool { markedUnread.contains(id) || bells.contains(id) }

    func toggleMute(_ id: UUID) {
        if muted.remove(id) == nil { muted.insert(id) }
        defaults.set(muted.map(\.uuidString).sorted(), forKey: "PilotMutedPanes")
    }

    func markUnread(_ id: UUID) {
        guard markedUnread.insert(id).inserted else { return }
        saveUnread()
    }

    func bell(_ id: UUID, focused: Bool) {
        if !focused, !muted.contains(id) { bells.insert(id) }
    }

    func didFocus(_ pane: Pane) {
        bells.remove(pane.id)
        if markedUnread.remove(pane.id) != nil { saveUnread() }
        pane.resetBellCount()
    }

    func remove(_ id: UUID) {
        bells.remove(id)
        if markedUnread.remove(id) != nil { saveUnread() }
        if muted.remove(id) != nil { defaults.set(muted.map(\.uuidString).sorted(), forKey: "PilotMutedPanes") }
    }

    private func saveUnread() {
        defaults.set(markedUnread.map(\.uuidString).sorted(), forKey: "PilotUnreadPanes")
    }
}

struct PaneFocusHistory {
    private var visits: [UUID] = []
    // A nil cursor means every recorded visit has been removed.
    private var cursor: Int?

    mutating func visit(_ id: UUID) {
        if let cursor {
            guard visits[cursor] != id else { return }
            visits.removeSubrange((cursor + 1)..<visits.count)
        }
        visits.append(id)
        if visits.count > 128 { visits.removeFirst() }
        cursor = visits.count - 1
    }

    mutating func prune(keeping live: Set<UUID>) {
        guard let cursor, visits.contains(where: { !live.contains($0) }) else { return }
        let preceding = visits.prefix(cursor + 1).count(where: live.contains)
        visits.removeAll { !live.contains($0) }
        self.cursor = visits.isEmpty ? nil : max(0, preceding - 1)
    }

    mutating func move(forward: Bool) -> UUID? {
        guard let cursor else { return nil }
        let next = cursor + (forward ? 1 : -1)
        guard visits.indices.contains(next) else { return nil }
        self.cursor = next
        return visits[next]
    }
}
