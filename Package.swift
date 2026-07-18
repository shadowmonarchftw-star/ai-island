// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AIIsland",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "AIIsland",
            path: "Sources/AIIsland"
        )
    ]
)
