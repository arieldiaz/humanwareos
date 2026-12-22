// swift-tools-version:6.0
// HumanwareKit: the capture client, device pairing and enrollment and their Keychain
// items, durable offline capture queue and its background delivery,
// thread feed, the voice recording engine, and the Watch's own delivery,
// shared by the HumanwareOS iOS app (app, share extension, App Intent), the
// watchOS app and the macOS menu bar app.
// Foundation, AVFAudio, CryptoKit and Security only; tests use Swift Testing.
// Run tests with surfaces/shared/swift-test.sh surfaces/shared/HumanwareKit.
import PackageDescription

let package = Package(
    name: "HumanwareKit",
    platforms: [.iOS(.v17), .macOS(.v14), .watchOS(.v10)],
    products: [
        .library(name: "HumanwareKit", targets: ["HumanwareKit"]),
    ],
    targets: [
        .target(name: "HumanwareKit"),
        // Synthetic stereo audio whose tone steps every second, for the kill tests.
        .target(name: "SyntheticAudio", path: "Tests/SyntheticAudio"),
        // A recording process the kill tests start and SIGKILL. It feeds synthetic
        // audio through the same writer and store the app uses.
        .executableTarget(name: "RecordingKillHelper", dependencies: ["HumanwareKit", "SyntheticAudio"],
                          path: "Tests/RecordingKillHelper"),
        .testTarget(name: "HumanwareKitTests", dependencies: ["HumanwareKit", "SyntheticAudio", "RecordingKillHelper"]),
    ]
)
