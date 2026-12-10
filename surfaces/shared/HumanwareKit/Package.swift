// swift-tools-version:6.0
// HumanwareKit: the capture client, durable offline capture queue, thread
// feed, the voice recording engine, and the Watch-to-phone relay, shared by the
// HumanwareOS iOS app (app, share extension, App Intent) and the watchOS app.
// Foundation, AVFAudio and CryptoKit only; tests use Swift Testing.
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
