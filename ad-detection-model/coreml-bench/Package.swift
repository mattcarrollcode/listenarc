// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "coreml-bench",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "coreml-bench", targets: ["coreml-bench"]),
    ],
    targets: [
        .executableTarget(name: "coreml-bench"),
    ]
)
