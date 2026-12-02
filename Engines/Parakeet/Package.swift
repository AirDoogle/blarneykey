// swift-tools-version:6.0
import PackageDescription

// The Parakeet engine lives in its own package so the app itself keeps building with
// no external dependencies and no network. setup-parakeet.sh builds this once.
let package = Package(
    name: "BlarneyKeyParakeet",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5")
    ],
    targets: [
        .executableTarget(
            name: "blarneykey-parakeet",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
