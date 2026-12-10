// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HumanwareOS",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.5"),
    ],
    targets: [
        // Everything about time tracking that needs no AppKit: span logic, the
        // SQLite store, the settings file and CSV export. Tests run against it.
        .target(
            name: "TimeTracking",
            path: "Sources/TimeTracking"
        ),
        .executableTarget(
            name: "HumanwareOS",
            dependencies: [
                "TimeTracking",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/HumanwareOS"
        ),
        .testTarget(
            name: "TimeTrackingTests",
            dependencies: ["TimeTracking"],
            path: "Tests/TimeTrackingTests"
        ),
    ]
)
