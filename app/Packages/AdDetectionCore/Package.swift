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
    ],
    targets: [
        .target(name: "AdDetectionCore"),
        .testTarget(
            name: "AdDetectionCoreTests",
            dependencies: ["AdDetectionCore"],
            // The structure model parity fixture, read by path.
            exclude: ["Fixtures"]),
    ])
