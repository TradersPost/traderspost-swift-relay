// swift-tools-version:6.0

import PackageDescription

let package = Package(
    name: "traderspost-swift-relay",
    platforms: [.macOS(.v14)],
    products: [.library(name: "TradersPostRelay", targets: ["TradersPostRelay"])],
    dependencies: [
        .package(url: "https://github.com/TradersPost/traderspost-swift-sdk", .upToNextMinor(from: "0.7.0")),
        .package(url: "https://github.com/hummingbird-project/hummingbird", from: "2.15.0"),
        .package(url: "https://github.com/apple/swift-nio", from: "2.81.0"),
        .package(url: "https://github.com/swift-server/async-http-client", from: "1.24.0"),
        .package(url: "https://github.com/apple/swift-crypto", "3.0.0"..<"6.0.0"),
        // These come with the ones above, and are here because the code names them too.
        .package(url: "https://github.com/apple/swift-nio-extras", from: "1.24.0"),
        .package(url: "https://github.com/apple/swift-http-types", from: "1.3.0"),
        .package(url: "https://github.com/apple/swift-log", from: "1.6.0"),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle", from: "2.6.0"),
    ],
    targets: [
        .target(
            name: "TradersPostRelay",
            dependencies: [
                .product(name: "TradersPost", package: "traderspost-swift-sdk"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdCore", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOFoundationCompat", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
                .product(name: "NIOHTTPTypes", package: "swift-nio-extras"),
                .product(name: "NIOHTTPTypesHTTP1", package: "swift-nio-extras"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
            ],
            swiftSettings: strict
        ),
        .testTarget(
            name: "TradersPostRelayTests",
            dependencies: ["TradersPostRelay", .product(name: "NIOPosix", package: "swift-nio")],
            swiftSettings: strict
        ),
    ]
)

/// Swift 6 already refuses data races. This one asks to write `any` where a protocol is used as a type.
var strict: [SwiftSetting] { [.enableUpcomingFeature("ExistentialAny")] }
