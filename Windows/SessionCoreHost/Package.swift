// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SessionCoreHost",
    dependencies: [.package(path: "../../Core")],
    targets: [
        .executableTarget(name: "SessionCoreHost", dependencies: [.product(name: "SessionCore", package: "core")])
    ]
)
