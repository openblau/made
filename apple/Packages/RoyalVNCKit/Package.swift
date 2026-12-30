// swift-tools-version: 6.0

import PackageDescription

let swiftLanguageMode = SwiftLanguageMode.v5

let zTarget = Target.target(name: "Z", linkerSettings: [
    .linkedLibrary("z"),
])

let d3desTarget = Target.target(name: "d3des")

let package = Package(
    name: "RoyalVNCKit",
    platforms: [
        .macOS(.v11),
        .iOS(.v15),
        .macCatalyst(.v15),
        .tvOS(.v15),
        .visionOS(.v1),
    ],
    products: [
        .library(
            name: "RoyalVNCKit",
            type: .dynamic,
            targets: ["RoyalVNCKit"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/royalapplications/CryptoSwift.git", branch: "foundationessentials"),
        .package(url: "https://github.com/tayloraswift/swift-jpeg", from: "2.0.0"),
        .package(url: "https://github.com/tayloraswift/swift-png", from: "4.4.0"),
    ],
    targets: [
        .target(
            name: "RoyalVNCKitC"
        ),
        .target(
            name: "RoyalVNCKit",
            dependencies: [
                "RoyalVNCKitC",
                .byName(name: d3desTarget.name),
                .byName(name: zTarget.name),
                .byName(name: "CryptoSwift"),
                .product(name: "JPEG", package: "swift-jpeg", condition: .when(platforms: [.linux, .windows, .android])),
                .product(name: "PNG", package: "swift-png", condition: .when(platforms: [.linux, .windows, .android])),
            ],
            swiftSettings: [
                .swiftLanguageMode(swiftLanguageMode),
                .unsafeFlags([
                    "-enable-library-evolution",
                ]),
            ]
        ),
        d3desTarget,
        zTarget,
    ]
)
