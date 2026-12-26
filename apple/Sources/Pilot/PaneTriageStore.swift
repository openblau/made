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
