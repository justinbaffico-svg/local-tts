// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LocalTTS",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "LocalTTSCore"),
        .target(name: "LocalTTSUI", dependencies: ["LocalTTSCore"]),
        .executableTarget(name: "LocalTTSApp", dependencies: ["LocalTTSUI", "LocalTTSCore"]),
        .executableTarget(name: "LocalTTSBench", dependencies: ["LocalTTSCore"]),
        .executableTarget(name: "LocalTTSCLI", dependencies: ["LocalTTSCore"]),
        .testTarget(name: "LocalTTSCoreTests", dependencies: ["LocalTTSCore", "LocalTTSUI"]),
    ]
)
