import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Narrow OS adapter resolving per-user Drone storage, configuration, runtime
/// socket, and service-unit paths for macOS (`~/Library/...`) and Linux
/// (XDG base directories + `/etc/machine-id` shared-home partitioning).
public struct DronePlatformPaths: Equatable, Sendable {
    public static let maxUnixSocketPathBytes = 104

    public let root: URL
    public let configuration: URL
    public let state: URL
    public let runtime: URL
    public let logs: URL
    public let userUnit: URL
    public let userSocketUnit: URL?
    public let hasHostPartition: Bool

    public init(home: URL, environment: [String: String], override: URL?, machineID: String? = nil) {
        #if os(Linux)
        self = Self.linux(home: home, environment: environment, override: override, machineID: machineID)
        #else
        self = Self.darwin(
            home: home,
            override: override,
            label: environment["BLAU_DRONE_LABEL"] ?? "app.blau.drone"
        )
        #endif
    }

    public static func linux(
        home: URL,
        environment: [String: String],
        override: URL?,
        machineID: String? = nil,
        uid: UInt32 = UInt32(getuid())
    ) -> DronePlatformPaths {
        func directory(_ key: String, _ fallback: URL) -> URL {
            guard let path = environment[key], path.hasPrefix("/"), !path.contains("\0") else { return fallback }
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        let configHome = directory("XDG_CONFIG_HOME", home.appendingPathComponent(".config", isDirectory: true))
        let stateHome = directory("XDG_STATE_HOME", home.appendingPathComponent(".local/state", isDirectory: true))
        let dataHome = directory("XDG_DATA_HOME", home.appendingPathComponent(".local/share", isDirectory: true))
        let runtimeHome = directory("XDG_RUNTIME_DIR", URL(fileURLWithPath: "/run/user/" + String(uid), isDirectory: true))
        let rawMachineID = machineID ?? Self.readSystemMachineID() ?? ""
        let normalizedID = rawMachineID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let valid = Self.isValidMachineID(normalizedID)
        let partition = valid ? normalizedID : "unavailable"
        let rootURL = override ?? dataHome.appendingPathComponent("blau-drone", isDirectory: true)
        let stateURL = override?.appendingPathComponent("state", isDirectory: true)
            ?? stateHome.appendingPathComponent("blau-drone", isDirectory: true)
            .appendingPathComponent(partition, isDirectory: true)
        let configURL = override?.appendingPathComponent("config", isDirectory: true)
            ?? configHome.appendingPathComponent("blau-drone", isDirectory: true)
            .appendingPathComponent(partition, isDirectory: true)
        let runtimeURL = override?.appendingPathComponent("run", isDirectory: true)
            ?? runtimeHome.appendingPathComponent("blau-drone", isDirectory: true)
        let logsURL = stateURL.appendingPathComponent("logs", isDirectory: true)
        let unitBase = override ?? configHome
        return DronePlatformPaths(
            root: rootURL,
            configuration: configURL,
            state: stateURL,
            runtime: runtimeURL,
            logs: logsURL,
            userUnit: unitBase.appendingPathComponent("systemd/user/blau-drone.service"),
            userSocketUnit: unitBase.appendingPathComponent("systemd/user/blau-drone.socket"),
            hasHostPartition: override != nil || valid
        )
    }

    public static func darwin(
        home: URL,
        override: URL?,
        label: String = "app.blau.drone"
    ) -> DronePlatformPaths {
        let rootURL = override ?? home
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent("app.blau.drone", isDirectory: true)
        let logsURL = override?.appendingPathComponent("logs", isDirectory: true) ?? home
            .appendingPathComponent("Library/Logs", isDirectory: true)
            .appendingPathComponent("app.blau.drone", isDirectory: true)
        let unitURL = override?
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist") ?? home
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
        return DronePlatformPaths(
            root: rootURL,
            configuration: rootURL.appendingPathComponent("config", isDirectory: true),
            state: rootURL.appendingPathComponent("state", isDirectory: true),
            runtime: rootURL.appendingPathComponent("run", isDirectory: true),
            logs: logsURL,
            userUnit: unitURL,
            userSocketUnit: nil,
            hasHostPartition: true
        )
    }

    public var controlSocket: URL {
        runtime.appendingPathComponent("control.sock")
    }

    public var hasValidControlSocketPathLength: Bool {
        controlSocket.path.utf8.count < Self.maxUnixSocketPathBytes
    }

    public static func isValidMachineID(_ normalized: String) -> Bool {
        normalized.utf8.count == 32
            && normalized.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
            && normalized.contains { $0 != "0" }
    }

    private static func readSystemMachineID() -> String? {
        #if os(Linux)
        if let content = try? String(contentsOfFile: "/etc/machine-id", encoding: .utf8) {
            return content
        }
        return try? String(contentsOfFile: "/var/lib/dbus/machine-id", encoding: .utf8)
        #else
        return nil
        #endif
    }

    private init(
        root: URL,
        configuration: URL,
        state: URL,
        runtime: URL,
        logs: URL,
        userUnit: URL,
        userSocketUnit: URL?,
        hasHostPartition: Bool
    ) {
        self.root = root
        self.configuration = configuration
        self.state = state
        self.runtime = runtime
        self.logs = logs
        self.userUnit = userUnit
        self.userSocketUnit = userSocketUnit
        self.hasHostPartition = hasHostPartition
    }
}
