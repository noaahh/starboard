// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "starboard",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Starboard", linkerSettings: [.linkedFramework("Carbon")]),
    ]
)
