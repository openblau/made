import Foundation

/// Per-pane run state kept outside SwiftData, like `TerminalFastCommandStore`,
/// so adding it does not migrate the versioned store.
enum TerminalRunTargetStore {
    private static let prefix = "terminal.runTarget."

    static func isSmart(paneID: UUID, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key("smart", paneID))
    }

    static func setSmart(_ smart: Bool, paneID: UUID, defaults: UserDefaults = .standard) {
        set(smart ? true : nil, forKey: key("smart", paneID), defaults: defaults)
    }

    /// The Drone that runs this terminal's commands. The terminal itself, and
    /// any agent in it, stays on this Mac.
    static func route(paneID: UUID, defaults: UserDefaults = .standard) -> (droneID: UUID, name: String)? {
        guard let saved = defaults.stringArray(forKey: key("route", paneID)), saved.count == 2,
              let id = UUID(uuidString: saved[0]) else { return nil }
        return (id, saved[1])
    }

    static func setRoute(_ route: (droneID: UUID, name: String)?, paneID: UUID, defaults: UserDefaults = .standard) {
        if let route { defaults.set([route.droneID.uuidString, route.name], forKey: key("route", paneID)) } else {
            defaults.removeObject(forKey: key("route", paneID))
        }
    }

    /// Workers replay a create that repeats a request ID, so a pane that comes
    /// back to a Drone needs a new ID to get a new shell. A pane that never
    /// moved keeps using its own ID.
    static func requestID(paneID: UUID, defaults: UserDefaults = .standard) -> UUID {
        defaults.string(forKey: key("request", paneID)).flatMap(UUID.init(uuidString:)) ?? paneID
    }

    static func renewRequestID(paneID: UUID, defaults: UserDefaults = .standard) {
        defaults.set(UUID().uuidString, forKey: key("request", paneID))
    }

    /// The pane left a local tmux session running when it moved to a Drone.
    static func hasParkedLocalSession(paneID: UUID, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key("parked", paneID))
    }

    static func setParkedLocalSession(_ parked: Bool, paneID: UUID, defaults: UserDefaults = .standard) {
        set(parked ? true : nil, forKey: key("parked", paneID), defaults: defaults)
    }

    static func remove(paneID: UUID, defaults: UserDefaults = .standard) {
        for name in ["smart", "route", "request", "parked"] { defaults.removeObject(forKey: key(name, paneID)) }
    }

    private static func set(_ value: Bool?, forKey key: String, defaults: UserDefaults) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    private static func key(_ name: String, _ paneID: UUID) -> String {
        prefix + name + "." + paneID.uuidString.lowercased()
    }
}
