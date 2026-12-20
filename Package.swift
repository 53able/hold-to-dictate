// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "voice-input",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "VoiceInput", targets: ["VoiceInput"]),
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
        // Thin executable: main.swift only. Bundled into VoiceInput.app by Scripts/build-app.sh.
        .executableTarget(
            name: "VoiceInput",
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
