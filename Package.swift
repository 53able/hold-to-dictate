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
        // Domain + Application: no external dependencies (no WhisperKit, no AppKit).
        .target(
            name: "DictationCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Adapters + UI: concrete implementations of the DictationCore ports.
        .target(
            name: "VoiceInputCore",
            dependencies: [
                "DictationCore",
                .product(name: "WhisperKit", package: "WhisperKit"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Thin executable: main.swift only. Bundled into HoldToDictate.app by Scripts/build_app.py.
        .executableTarget(
            name: "HoldToDictate",
            dependencies: ["VoiceInputCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "VoiceInputCoreTests",
            dependencies: ["DictationCore", "VoiceInputCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
