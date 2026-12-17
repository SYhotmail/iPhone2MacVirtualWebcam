// swift-tools-version: 6.0

import PackageDescription

/// Recording and streaming of what the phone sends to the Mac: one native encode into fragmented-MP4
/// segments, written to a file, served as HLS, and forwarded through FFmpeg.
let package = Package(
    name: "Recording",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "Recording",
            targets: ["Recording"]
        ),
    ],
    targets: [
        .target(name: "Recording"),
        .testTarget(
            name: "RecordingTests",
            dependencies: ["Recording"]
        ),
    ]
)
