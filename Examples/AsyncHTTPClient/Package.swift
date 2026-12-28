// swift-tools-version: 6.0
import PackageDescription

// A streaming AsyncHTTPClient transport for immich-sdk-swift. It lives in its own package so apps that use only the
// `Immich` library never fetch SwiftNIO and AsyncHTTPClient. Copy Sources/ImmichAsyncHTTPClient into your app, or
// depend on this directory by path.
let package = Package(
    name: "ImmichAsyncHTTPClient",
    platforms: [.macOS(.v13), .iOS(.v16), .tvOS(.v16), .watchOS(.v9), .visionOS(.v1)],
    products: [
        .library(name: "ImmichAsyncHTTPClient", targets: ["ImmichAsyncHTTPClient"]),
    ],
    dependencies: [
        // In your own Package.swift use the URL instead:
        // .package(url: "https://github.com/happyx94/immich-sdk-swift", from: "0.1.14"),
        .package(name: "immich-sdk-swift", path: "../.."),
        .package(url: "https://github.com/swift-server/async-http-client", from: "1.33.1"),
        .package(url: "https://github.com/apple/swift-openapi-runtime", from: "1.11.0"),
        .package(url: "https://github.com/apple/swift-http-types", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-nio", from: "2.81.0"),
    ],
    targets: [
        .target(
            name: "ImmichAsyncHTTPClient",
            dependencies: [
                .product(name: "Immich", package: "immich-sdk-swift"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ]
        ),
        .testTarget(
            name: "ImmichAsyncHTTPClientTests",
            dependencies: [
                "ImmichAsyncHTTPClient",
                .product(name: "Immich", package: "immich-sdk-swift"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
