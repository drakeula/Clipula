// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Clipula",
    platforms: [.macOS(.v15)],
    targets: [.executableTarget(name: "Clipula", path: "Sources", swiftSettings: [.swiftLanguageMode(.v5)])]
)
