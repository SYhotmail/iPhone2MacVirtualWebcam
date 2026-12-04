// swift-tools-version:5.9
// Phase 0 spike: throwaway. Two WebRTC peers in one macOS process, no devices.
import PackageDescription

let package = Package(
    name: "WebRTCLoopback",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "IOSSenderProbe", targets: ["IOSSenderProbe"])],
    dependencies: [
        .package(url: "https://github.com/livekit/webrtc-xcframework.git", exact: "150.7871.10"),
    ],
    targets: [
        // Compile-only check that the iOS sender's audio-session and capture APIs exist in the iOS slice.
        .target(
            name: "IOSSenderProbe",
            dependencies: [.product(name: "LiveKitWebRTC", package: "webrtc-xcframework")]
        ),
        .executableTarget(
            name: "WebRTCLoopback",
            dependencies: [.product(name: "LiveKitWebRTC", package: "webrtc-xcframework")]
        ),
    ]
)
