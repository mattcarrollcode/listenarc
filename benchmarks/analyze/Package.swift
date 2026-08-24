// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "analyze",
  platforms: [.macOS(.v26)],
  targets: [
    .executableTarget(
      name: "analyze",
      path: "Sources/analyze",
      swiftSettings: [.swiftLanguageMode(.v5)]
    )
  ]
)
