// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SSHTunnelCore",
    platforms: [.macOS(.v13)],
    products: [.library(name: "TunnelCore", targets: ["TunnelCore"])],
    targets: [
        .target(name: "TunnelCore", path: "Core"),
        .testTarget(name: "TunnelCoreTests", dependencies: ["TunnelCore"], path: "Tests")
    ]
)
