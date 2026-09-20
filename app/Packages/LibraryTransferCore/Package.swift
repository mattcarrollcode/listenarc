// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LibraryTransferCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "LibraryTransferCore", targets: ["LibraryTransferCore"])],
    targets: [
        .target(name: "LibraryTransferCore"),
        .testTarget(name: "LibraryTransferCoreTests", dependencies: ["LibraryTransferCore"])
    ])
