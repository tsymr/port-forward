// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "PortForward",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "PortForward", targets: ["PortForward"]),
        .executable(name: "PortForwardAskPass", targets: ["PortForwardAskPass"])
    ],
    targets: [
        .target(
            name: "PortForwardShared",
            path: "PortForwardShared"
        ),
        .executableTarget(
            name: "PortForward",
            dependencies: ["PortForwardShared"],
            path: "PortForward",
            exclude: ["Assets.xcassets", "Info.plist"]
        ),
        .executableTarget(
            name: "PortForwardAskPass",
            dependencies: ["PortForwardShared"],
            path: "PortForwardAskPass"
        ),
        .testTarget(
            name: "PortForwardTests",
            dependencies: ["PortForward", "PortForwardShared"],
            path: "PortForwardTests"
        )
    ]
)
