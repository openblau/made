import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif
#if canImport(DronePOSIX)
import DronePOSIX
#endif

/// User-session linger status reported by `loginctl` on Linux so `drone doctor`
/// can warn when SSH logout would tear down `$XDG_RUNTIME_DIR`.
public enum DroneLingerStatus: Equatable, Sendable {
    case enabled
    case disabled(user: String)
    case unavailable
    case notApplicable

    public var renderedLine: String {
        switch self {
        case .enabled:
            return "linger=yes"
        case .disabled(let user):
            return "linger=no (run: loginctl enable-linger \(user))"
        case .unavailable:
            return "linger=unavailable"
        case .notApplicable:
            return "linger=not_applicable"
        }
    }

    public var isHealthy: Bool {
        switch self {
        case .enabled, .notApplicable:
            return true
        case .disabled, .unavailable:
            return false
        }
    }
}

/// Result of running a service-manager command (`systemctl`, `loginctl`, `launchctl`).
public struct DroneServiceCommandResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String

    public init(exitCode: Int32, stdout: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
    }
}

/// Narrow OS adapter abstracting per-user service lifecycle between macOS
/// `launchd` and Linux `systemd --user` + socket activation + `sd_notify`.
public protocol DroneServiceManaging: Sendable {
    var isLoaded: Bool { get throws }
    func bootstrap() throws
    func start() throws
    func stop() throws
    func restart() throws
    func checkLingerStatus() -> DroneLingerStatus
    func notifyReady() throws
}

public extension DroneServiceManaging {
    func checkLingerStatus() -> DroneLingerStatus { .notApplicable }
    func notifyReady() throws {}
}

/// Per-user `systemd --user` service and socket-activation manager for Linux.
/// Strictly non-root (`--user` only), supports `sd_notify(READY=1)` readiness,
/// socket activation (`blau-drone.socket`), foreground mode, and `loginctl`
/// linger diagnostics.
public struct DroneSystemdServiceManager: DroneServiceManaging {
    public typealias CommandExecutor = @Sendable (_ executable: String, _ arguments: [String]) throws -> DroneServiceCommandResult

    public static let serviceUnitName = "blau-drone.service"
    public static let socketUnitName = "blau-drone.socket"

    public static let canonicalServiceUnit = """
    [Unit]
    Description=Drone worker
    Requires=blau-drone.socket
    After=blau-drone.socket

    [Service]
    Type=notify
    ExecStart=%h/.local/bin/droned --foreground
    NotifyAccess=main
    Restart=on-failure
    UMask=0077

    [Install]
    WantedBy=default.target
    """

    public static let canonicalSocketUnit = """
    [Unit]
    Description=Drone per-user control socket

    [Socket]
    ListenStream=%t/blau-drone/control.sock
    SocketMode=0600
    DirectoryMode=0700
    RemoveOnStop=yes

    [Install]
    WantedBy=sockets.target
    """

    public let systemctlPath: String
    public let loginctlPath: String
    public let uid: UInt32
    public let userName: String
    private let execute: CommandExecutor

    public init(
        systemctlPath: String = "/usr/bin/systemctl",
        loginctlPath: String = "/usr/bin/loginctl",
        uid: UInt32 = UInt32(getuid()),
        userName: String = NSUserName(),
        execute: @escaping CommandExecutor = DroneSystemdServiceManager.defaultExecute
    ) {
        self.systemctlPath = systemctlPath
        self.loginctlPath = loginctlPath
        self.uid = uid
        self.userName = userName
        self.execute = execute
    }

    public var isLoaded: Bool {
        get throws {
            let service = try execute(systemctlPath, ["--user", "is-active", "--quiet", Self.serviceUnitName])
            if service.exitCode == 0 { return true }
            let socket = try execute(systemctlPath, ["--user", "is-active", "--quiet", Self.socketUnitName])
            return socket.exitCode == 0
        }
    }

    public func bootstrap() throws {
        let reload = try execute(systemctlPath, ["--user", "daemon-reload"])
        guard reload.exitCode == 0 else { throw DroneWorkerError.operationFailed }
        let enable = try execute(systemctlPath, ["--user", "enable", "--now", Self.socketUnitName])
        guard enable.exitCode == 0 else { throw DroneWorkerError.operationFailed }
    }

    public func start() throws {
        let result = try execute(systemctlPath, ["--user", "start", Self.socketUnitName, Self.serviceUnitName])
        guard result.exitCode == 0 else { throw DroneWorkerError.operationFailed }
    }

    public func stop() throws {
        let result = try execute(systemctlPath, ["--user", "stop", Self.serviceUnitName, Self.socketUnitName])
        guard result.exitCode == 0 else { throw DroneWorkerError.operationFailed }
    }

    public func restart() throws {
        let result = try execute(systemctlPath, ["--user", "restart", Self.serviceUnitName])
        guard result.exitCode == 0 else { throw DroneWorkerError.operationFailed }
    }

    public func checkLingerStatus() -> DroneLingerStatus {
        guard let result = try? execute(loginctlPath, ["show-user", String(uid), "--property=Linger", "--value"]),
              result.exitCode == 0
        else {
            return .unavailable
        }
        switch result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "yes":
            return .enabled
        case "no":
            return .disabled(user: userName.isEmpty ? String(uid) : userName)
        default:
            return .unavailable
        }
    }

    public func notifyReady() throws {
        #if canImport(DronePOSIX)
        guard drone_notify_ready() == 0 else { throw DroneWorkerError.operationFailed }
        #endif
    }

    public static func defaultExecute(executable: String, arguments: [String]) throws -> DroneServiceCommandResult {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw DroneWorkerError.operationFailed
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return DroneServiceCommandResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: data, as: UTF8.self)
        )
    }
}
