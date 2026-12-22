// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GitDot",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "GitDotCore", path: ".",
                exclude: ["build", "GitDot.xcodeproj", "Resources", "Finder", "Tests",
                          "App/GitDotApp.swift", "App/SnapshotStore.swift", "App/Info.plist",
                          "LICENSE", "README.md", "README.zh-CN.md"],
                sources: ["Shared/Engine.swift", "Shared/Exchange.swift", "App/Monitor.swift"]),
        .testTarget(name: "GitDotCoreTests", dependencies: ["GitDotCore"], path: "Tests")
    ],
    swiftLanguageModes: [.v5]
)
