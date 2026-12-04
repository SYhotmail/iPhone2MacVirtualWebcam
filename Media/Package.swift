// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Media",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "Media",
            targets: ["Media"]
        ),
    ],
    dependencies: [
        // libwebrtc M150 with remote-audio renderers and audio-device-module control (Phase 0 spike).
        .package(url: "https://github.com/livekit/webrtc-xcframework.git", exact: "150.7871.10"),
        .package(path: "../Transport"),
    ],
    targets: [
        .target(
            name: "Media",
            dependencies: [
                .product(name: "LiveKitWebRTC", package: "webrtc-xcframework"),
                "Transport",
            ]
        ),
        .testTarget(
            name: "MediaTests",
            dependencies: ["Media"]
        ),
    ]
)
