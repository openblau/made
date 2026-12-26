import Foundation

public enum DroneVersion {
    /// Always major.minor.patch, as the release and Homebrew tooling requires.
    public static let marketing: String = {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              version.wholeMatch(of: /(0|[1-9]\d*)(\.(0|[1-9]\d*)){2}/) != nil else { return "1.0.0" }
        return version
    }()
    public static let build = "1"
    public static let protocolVersion: UInt16 = 1
    public static let control = 1

    public static var report: String {
        "drone \(marketing) (\(build)); protocol \(protocolVersion); execution opt-in"
    }
}

public enum DroneWorkerError: Error, Equatable, Sendable {
    case invalidArguments
    case invalidInstallation
    case invalidResponse
    case launchdUnavailable
    case notInstalled
    case operationFailed
    case rollbackFailed
    case processTimedOut
    case unsafeFile
    case unsupportedControlVersion
}

enum DroneOperationalState: String, Codable, Sendable {
    case stopped
    case disabled
    case paired
    case listening
    case unhealthy
    case incompatible
}
