// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "My-Sound",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "CAtomicAudio", targets: ["CAtomicAudio"]),
        .library(name: "MySoundCore", targets: ["MySoundCore"]),
        .library(name: "AudioEngine", targets: ["AudioEngine"]),
        .library(name: "Bridge", targets: ["Bridge"]),
        .library(name: "UI", targets: ["UI"]),
        .executable(name: "MySoundApp", targets: ["MySoundApp"])
    ],
    targets: [
        .target(
            name: "CAtomicAudio",
            path: "Sources/CAtomicAudio",
            publicHeadersPath: "include"
        ),
        .target(
            name: "MySoundCore",
            path: "Sources/MySoundCore"
        ),
        .target(
            name: "AudioEngine",
            dependencies: ["MySoundCore", "CAtomicAudio"],
            path: "Sources/AudioEngine"
        ),
        .target(
            name: "Bridge",
            dependencies: ["MySoundCore"],
            path: "Sources/Bridge"
        ),
        .target(
            name: "UI",
            dependencies: ["MySoundCore"],
            path: "Sources/UI"
        ),
        .executableTarget(
            name: "MySoundApp",
            dependencies: ["MySoundCore", "AudioEngine", "Bridge", "UI"],
            path: "Sources/MySoundApp"
        ),
        .testTarget(
            name: "MySoundCoreTests",
            dependencies: ["MySoundCore"],
            path: "Tests/MySoundCoreTests"
        ),
        .testTarget(
            name: "AudioEngineTests",
            dependencies: ["AudioEngine", "MySoundCore", "CAtomicAudio"],
            path: "Tests/AudioEngineTests"
        ),
        .testTarget(
            name: "BridgeTests",
            dependencies: ["Bridge", "MySoundCore"],
            path: "Tests/BridgeTests"
        ),
        .testTarget(
            name: "UITests",
            dependencies: ["UI", "MySoundCore", "AudioEngine", "Bridge"],
            path: "Tests/UITests"
        )
    ]
)
