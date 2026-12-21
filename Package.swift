// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "hold-to-dictate",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "HoldToDictate", targets: ["HoldToDictate"]),
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "1.2.0"),
    ],
    targets: [
        // All app logic lives here so it is unit-testable.
        .target(
            name: "VoiceInputCore",
            dependencies: [.product(name: "WhisperKit", package: "WhisperKit")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Thin executable: main.swift only. Bundled into HoldToDictate.app by Scripts/build-app.sh.
        .executableTarget(
            name: "HoldToDictate",
            dependencies: ["VoiceInputCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "VoiceInputCoreTests",
            dependencies: ["VoiceInputCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
