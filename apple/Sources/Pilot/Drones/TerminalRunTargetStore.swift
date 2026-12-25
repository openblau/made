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
        for name in ["smart", "request", "parked"] { defaults.removeObject(forKey: key(name, paneID)) }
    }

    private static func set(_ value: Bool?, forKey key: String, defaults: UserDefaults) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    private static func key(_ name: String, _ paneID: UUID) -> String {
        prefix + name + "." + paneID.uuidString.lowercased()
    }
}
