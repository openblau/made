// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Drone",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DroneSupport", targets: ["DroneSupport"]),
        .library(name: "DroneCore", targets: ["DroneCore"]),
        .executable(name: "droned", targets: ["Droned"]),
        .executable(name: "drone", targets: ["DroneCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.15.1"),
    ],
    targets: [
        .target(
            name: "DronePOSIX",
            path: "packaging/linux/DronePOSIX"
        ),
        .target(
            name: "DroneSupport",
            dependencies: [
                .target(name: "DronePOSIX"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            path: "apple/Sources/DroneSupport",
            exclude: [
                "DevicePolicyCore.swift",
                "DroneControl.swift",
                "DroneControlChannel.swift",
                "DroneEventBus.swift",
                "DroneKeychainSecrets.swift",
                "DroneLaunchd.swift",
                "DroneMachineState.swift",
                "DroneTargetResolution.swift",
                "DroneTrustedControllers.swift",
                "PinnedPeerPublicKey.swift",
            ],
            sources: [
                "DroneBootstrapManifest.swift",
                "DroneControlV2.swift",
                "DroneEnvironmentPolicy.swift",
                "DroneHarnessCatalog.swift",
                "DroneHostTelemetry.swift",
                "DroneLinuxControl.swift",
                "DroneLinuxJobs.swift",
                "DroneLinuxProcess.swift",
                "DroneLinuxSecretStore.swift",
                "DroneLog.swift",
                "DronePaths.swift",
                "DronePlatformPaths.swift",
                "DronePlatformSocket.swift",
                "DroneServiceManaging.swift",
                "DroneVersion.swift",
            ]
        ),
        .target(
            name: "DroneCore",
            dependencies: [
                .target(name: "DronePOSIX"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            path: "apple/Sources/Shared/SecureChannel",
            exclude: [
                "ActiveConnection.swift",
                "CloudflareTunnelRuntime.swift",
                "ConnectionState.swift",
                "DeviceIdentity.swift",
                "NoiseWebSocketTransport.swift",
                "ReliableMessenger.swift",
                "SecureChannelCore.swift",
                "SecureChannelDeadline.swift",
                "SecureChannelResponder.swift",
                "SecureIdentity.swift",
                "SecurePairingStore.swift",
                "SignalingClient.swift",
                "SignedReachabilityHint.swift",
            ],
            sources: [
                "CryptoCore.swift",
                "DroneCoreAPI.swift",
                "NoiseIKHandshake.swift",
                "PacketCodec.swift",
                "ReplayWindow.swift",
            ]
        ),
        .target(
            name: "DroneWorker",
            dependencies: [
                "DroneCore",
                "DronePOSIX",
                "DroneSupport",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            path: "packaging/linux/DroneWorker"
        ),
        .executableTarget(
            name: "Droned",
            dependencies: ["DroneCore", "DroneSupport", "DroneWorker"],
            path: "packaging/linux/Droned"
        ),
        .executableTarget(
            name: "DroneCLI",
            dependencies: ["DroneSupport"],
            path: "packaging/linux/DroneCLI"
        ),
        .testTarget(
            name: "DroneCoreTests",
            dependencies: [
                "DroneCore",
                "DroneSupport",
                "DroneWorker",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ]
        ),
        .testTarget(
            name: "DroneSupportTests",
            dependencies: ["DroneSupport"]
        ),
        .testTarget(
            name: "DronePOSIXTests",
            dependencies: ["DronePOSIX", "DroneSupport"]
        ),
    ]
)
