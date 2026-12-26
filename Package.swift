// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Drone",
    platforms: [.macOS(.v15)],
    products: [.library(name: "DroneSupport", targets: ["DroneSupport"])],
    targets: [
        .target(name: "DroneSupport", path: "apple/Sources/DroneSupport",
                exclude: ["DroneBootstrapManifest.swift", "DroneControl.swift", "DroneControlChannel.swift", "DroneControlV2.swift",
                          "DroneEnvironmentPolicy.swift", "DroneEventBus.swift", "DroneHarnessCatalog.swift", "DroneKeychainSecrets.swift",
                          "DroneLaunchd.swift", "DroneMachineState.swift", "DroneTargetResolution.swift", "DroneTrustedControllers.swift"],
                sources: ["DronePaths.swift", "DroneLog.swift", "DroneVersion.swift", "DronePlatformPaths.swift", "DroneHostTelemetry.swift"]),
        .testTarget(name: "DroneSupportTests", dependencies: ["DroneSupport"]),
    ]
)
