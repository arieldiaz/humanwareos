// swift-tools-version:6.0
// HumanwareKit: the capture client, durable offline capture queue, and thread
// feed shared by the HumanwareOS iOS app (app, share extension, App Intent) and
// the macOS menu bar app. Foundation only; tests use Swift Testing.
// Run tests with surfaces/shared/swift-test.sh surfaces/shared/HumanwareKit.
import PackageDescription

let package = Package(
    name: "HumanwareKit",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "HumanwareKit", targets: ["HumanwareKit"]),
    ],
    targets: [
        .target(name: "HumanwareKit"),
        .testTarget(name: "HumanwareKitTests", dependencies: ["HumanwareKit"]),
    ]
)
