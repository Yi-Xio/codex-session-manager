// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SessionCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "SessionCore", targets: ["SessionCore"])],
    targets: [
        .target(name: "SessionCore"),
        .testTarget(name: "SessionCoreTests", dependencies: ["SessionCore"])
    ]
)
