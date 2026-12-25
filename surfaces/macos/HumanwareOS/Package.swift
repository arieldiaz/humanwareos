// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HumanwareOS",
    // HumanwareKit's floor: its recorder and queue need macOS 14.
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.5"),
        .package(path: "../../shared/HumanwareKit"),
    ],
    targets: [
        // Everything about time tracking that needs no AppKit: span logic, the
        // SQLite store, the settings file and CSV export. Tests run against it.
        .target(
            name: "TimeTracking",
            path: "Sources/TimeTracking"
        ),
        // Notes and audio notes sent to capture intake through HumanwareKit,
        // this Mac's enrollment, and the audio-note shortcut. No AppKit.
        .target(
            name: "Capture",
            dependencies: [.product(name: "HumanwareKit", package: "HumanwareKit")],
            path: "Sources/Capture"
        ),
        .executableTarget(
            name: "HumanwareOS",
            dependencies: [
                "TimeTracking",
                "Capture",
                .product(name: "HumanwareKit", package: "HumanwareKit"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/HumanwareOS"
        ),
        .testTarget(
            name: "TimeTrackingTests",
            dependencies: ["TimeTracking"],
            path: "Tests/TimeTrackingTests"
        ),
        // The app target's own AppKit pieces, such as its Edit menu.
        .testTarget(
            name: "HumanwareOSTests",
            dependencies: ["HumanwareOS"],
            path: "Tests/HumanwareOSTests"
        ),
        .testTarget(
            name: "CaptureTests",
            dependencies: ["Capture", .product(name: "HumanwareKit", package: "HumanwareKit")],
            path: "Tests/CaptureTests"
        ),
    ]
)
