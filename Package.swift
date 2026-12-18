// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ScreenAssistant",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ReadingCore"),
        .executableTarget(name: "ScreenAssistant", dependencies: ["ReadingCore"]),
        .testTarget(name: "ReadingCoreTests", dependencies: ["ReadingCore"])
    ]
)
