// swift-tools-version:5.10
// Swift 5 language mode: AVFoundation delegates and Vision callbacks predate strict concurrency.
import PackageDescription

let package = Package(
    name: "SorceryScan",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "SorceryScan",
            path: "Sources/SorceryScan",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(name: "SorceryScanTests", dependencies: ["SorceryScan"], path: "Tests/SorceryScanTests"),
    ]
)
