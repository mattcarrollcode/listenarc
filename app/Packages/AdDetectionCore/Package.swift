// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AdDetectionCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "AdDetectionCore", targets: ["AdDetectionCore"]),
        .executable(name: "ad-engine-replay", targets: ["AdEngineReplay"]),
        .executable(name: "ad-quality-replay", targets: ["AdQualityReplay"]),
    ],
    targets: [
        .target(name: "AdDetectionCore"),
        .executableTarget(
            name: "AdEngineReplay",
            dependencies: ["AdDetectionCore"]),
        .executableTarget(name: "AdQualityReplay", dependencies: ["AdDetectionCore"]),
        .testTarget(
            name: "AdDetectionCoreTests",
            dependencies: ["AdDetectionCore", "AdEngineReplay"]),
    ])
