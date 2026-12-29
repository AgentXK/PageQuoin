// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LocalTeX",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "LocalTeX"),
        .testTarget(name: "LocalTeXTests", dependencies: ["LocalTeX"])
    ],
    swiftLanguageModes: [.v5]
)
