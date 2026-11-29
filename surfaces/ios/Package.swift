// swift-tools-version:6.0
// The HumanwareOS iOS app's sources as a Swift package, so everything that is
// not iOS-only compiles and is tested on macOS with `swift build` and
// `swift test`. The Xcode project generated from project.yml compiles the same
// files for iOS; the package is the check, not the product. See README.md.
import PackageDescription

let package = Package(
    name: "HumanwareIOS",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "HumanwareShared", targets: ["HumanwareShared"]),
    ],
    dependencies: [
        .package(path: "../shared/HumanwareKit"),
    ],
    targets: [
        // Configuration, credentials and the shared queue: used by the app and both extensions.
        .target(name: "HumanwareShared", dependencies: ["HumanwareKit"]),
        // The app's screens, stores and App Intents. Xcode compiles this folder straight into the app target.
        .target(name: "HumanwareApp", dependencies: ["HumanwareShared", "HumanwareKit"]),
        // The share sheet. Xcode compiles this folder into the share extension.
        .target(name: "HumanwareShareSheet", dependencies: ["HumanwareShared", "HumanwareKit"], path: "ShareExtension",
                exclude: ["Info.plist", "ShareExtension.entitlements"]),
        .testTarget(name: "HumanwareSharedTests", dependencies: ["HumanwareShared", "HumanwareKit"]),
    ]
)
