// swift-tools-version:6.0

import PackageDescription

let package = Package(
    name: "example",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "traderspost-swift-relay", path: "..")],
    targets: [
        .executableTarget(
            name: "Example", dependencies: [.product(name: "TradersPostRelay", package: "traderspost-swift-relay")])
    ]
)
