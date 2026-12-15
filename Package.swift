// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "mac-voice-dictation",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "VoiceDictation", targets: ["VoiceDictation"]),
        .library(name: "DictationCore", targets: ["DictationCore"]),
    ],
    targets: [
        // Headless logic, including the HTTP client with system certificate validation.
        .target(
            name: "DictationCore"
        ),
        // The AppKit menu-bar application. Depends on DictationCore for all the
        // logic that can be exercised without a UI.
        .executableTarget(
            name: "VoiceDictation",
            dependencies: ["DictationCore"]
        ),
        .testTarget(
            name: "DictationCoreTests",
            dependencies: ["DictationCore"]
        ),
    ]
)
