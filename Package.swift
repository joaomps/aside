// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TraceClone",
    platforms: [.macOS("14.2")], // Core Audio process taps (CATapDescription) require 14.2+
    products: [
        .library(name: "TraceCore", targets: ["TraceCore"]),
        .executable(name: "TraceClone", targets: ["TraceCloneApp"]),
        .executable(name: "SmokeTest", targets: ["SmokeTest"]),
    ],
    dependencies: [
        // On-device ASR + speaker diarization (CoreML/ANE). v0.18.3.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.3"),
        // WhisperKit large-v3-turbo — "Best" accuracy transcript engine. v1.1.1.
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", from: "1.1.1"),
        // Global hotkeys, no Accessibility permission. v3 API uses `initial:`.
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", from: "3.1.0"),
    ],
    targets: [
        .target(
            name: "TraceCore",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "WhisperKit", package: "argmax-oss-swift"),
            ],
            path: "Sources/TraceCore"
        ),
        .executableTarget(
            name: "TraceCloneApp",
            dependencies: [
                "TraceCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
            ],
            path: "Sources/TraceCloneApp"
        ),
        .executableTarget(
            name: "SmokeTest",
            dependencies: ["TraceCore"],
            path: "Sources/SmokeTest"
        ),
    ]
)
