// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SafeShareSpike",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "SafeShareSpike", path: "Sources/SafeShareSpike")
    ]
)
