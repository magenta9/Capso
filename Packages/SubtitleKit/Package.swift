// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SubtitleKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SubtitleKit", targets: ["SubtitleKit"]),
    ],
    dependencies: [
        .package(path: "../CaptureKit"),
        .package(path: "../SharedKit"),
    ],
    targets: [
        .target(name: "SubtitleKit", dependencies: ["CaptureKit", "SharedKit"]),
        .testTarget(name: "SubtitleKitTests", dependencies: ["SubtitleKit", "SharedKit"]),
    ]
)
