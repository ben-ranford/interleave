// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "InterleaveMac",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "InterleaveMac", targets: ["InterleaveMac"])],
    targets: [
        .executableTarget(name: "InterleaveMac"),
        .testTarget(name: "InterleaveMacTests", dependencies: ["InterleaveMac"]),
    ]
)
