// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "transcribe",
  platforms: [.macOS(.v26)],
  targets: [
    .executableTarget(
      name: "transcribe",
      path: "Sources/transcribe",
      swiftSettings: [.swiftLanguageMode(.v5)]
    )
  ]
)
