// swift-tools-version: 6.0
import PackageDescription

#if os(Linux)
let linuxProducts: [Product] = [.executable(name: "droned", targets: ["Droned"]), .executable(name: "drone", targets: ["DroneCLI"])]
let linuxTargets: [Target] = [
    .testTarget(name: "DronePOSIXTests", dependencies: ["DronePOSIX"]),
    .executableTarget(name: "Droned", dependencies: ["DroneCore", "DroneSupport"], path: "packaging/linux/Droned"),
    .executableTarget(name: "DroneCLI", dependencies: ["DroneSupport"], path: "packaging/linux/DroneCLI"),
]
#else
let linuxProducts: [Product] = []
let linuxTargets: [Target] = []
#endif

let package = Package(
    name: "Drone",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DroneSupport", targets: ["DroneSupport"]),
        .library(name: "DroneCore", targets: ["DroneCore"]),
    ] + linuxProducts,
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.15.1"),
    ],
    targets: [
        .target(name: "DroneSupport", dependencies: [.target(name: "DronePOSIX", condition: .when(platforms: [.linux])), .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))], path: "apple/Sources/DroneSupport",
                exclude: ["DroneBootstrapManifest.swift", "DroneControl.swift", "DroneControlChannel.swift",
                          "DroneEnvironmentPolicy.swift", "DroneEventBus.swift", "DroneHarnessCatalog.swift", "DroneKeychainSecrets.swift",
                          "DroneLaunchd.swift", "DroneMachineState.swift", "DroneTargetResolution.swift", "DroneTrustedControllers.swift"],
                sources: ["DroneLinuxControl.swift", "DroneLinuxJobs.swift", "DroneControlV2.swift", "DronePaths.swift", "DroneLog.swift", "DroneVersion.swift", "DronePlatformPaths.swift", "DroneHostTelemetry.swift"]),
        .target(name: "DronePOSIX", path: "packaging/linux/DronePOSIX"),
        .target(name: "DroneCore", dependencies: [.target(name: "DronePOSIX", condition: .when(platforms: [.linux])), .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))],
                path: "apple/Sources/Shared/SecureChannel",
                exclude: ["ActiveConnection.swift", "ConnectionState.swift", "DeviceIdentity.swift", "ReliableMessenger.swift", "SecureChannelCore.swift",
                          "SecureChannelDeadline.swift", "SecureChannelResponder.swift", "SecureIdentity.swift", "SecurePairingStore.swift", "SignalingClient.swift"],
                sources: ["CryptoCore.swift", "NoiseIKHandshake.swift", "PacketCodec.swift", "ReplayWindow.swift"]),
        .testTarget(name: "DroneCoreTests", dependencies: ["DroneCore", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))]),
        .testTarget(name: "DroneSupportTests", dependencies: ["DroneSupport"]),
    ] + linuxTargets
)
