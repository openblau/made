enum DroneVersion {
    /// Always major.minor.patch, as the release and Homebrew tooling requires.
    static let marketing = "0.0.8"
    static let build = "1"
    static let protocolVersion: UInt16 = 1
    static let control = 1
    static let controlV2 = 2
    static let controlAPIRevision = "2026-12-01"
    static let controlV2Capabilities: [String] = [
        "control.v2",
        "events.v1",
        "schema.v1",
        "targets.v1",
        "capture.v1",
        "send.v1",
        "jobs.run.v1",
    ]

    static var report: String {
        "drone \(marketing) (\(build)); protocol \(protocolVersion); execution opt-in"
    }
}

enum DroneWorkerError: Error, Equatable {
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
