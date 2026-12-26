#if os(Linux)
import Foundation
import Glibc

struct DronePlatformPaths {
    let root: URL
    let configuration: URL
    let state: URL
    let runtime: URL
    let userUnit: URL
    let hasHostPartition: Bool

    init(home: URL, environment: [String: String], override: URL?, machineID: String? = nil) {
        func directory(_ key: String, _ fallback: URL) -> URL {
            guard let path = environment[key], path.hasPrefix("/"), !path.contains("\0") else { return fallback }
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        let configHome = directory("XDG_CONFIG_HOME", home.appendingPathComponent(".config"))
        let stateHome = directory("XDG_STATE_HOME", home.appendingPathComponent(".local/state"))
        let dataHome = directory("XDG_DATA_HOME", home.appendingPathComponent(".local/share"))
        let runtimeHome = directory("XDG_RUNTIME_DIR", URL(fileURLWithPath: "/run/user/" + String(getuid())))
        let id = (machineID ?? (try? String(contentsOfFile: "/etc/machine-id", encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let valid = id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } && id.contains { $0 != "0" }
        hasHostPartition = override != nil || valid
        let partition = valid ? id : "unavailable"
        root = override ?? dataHome.appendingPathComponent("blau-drone")
        state = override?.appendingPathComponent("state") ?? stateHome.appendingPathComponent("blau-drone").appendingPathComponent(partition)
        configuration = override?.appendingPathComponent("config") ?? configHome.appendingPathComponent("blau-drone").appendingPathComponent(partition)
        runtime = override?.appendingPathComponent("run") ?? runtimeHome.appendingPathComponent("blau-drone")
        userUnit = (override ?? configHome).appendingPathComponent("systemd/user/blau-drone.service")
    }
}
#endif
