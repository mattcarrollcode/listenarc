// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "goldentest",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "goldentest", path: "Sources/goldentest")]
)
