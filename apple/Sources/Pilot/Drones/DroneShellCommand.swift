import Foundation

/// Text for a shell on a Drone.
enum DroneShellCommand {
    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}
