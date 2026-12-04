// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "ApproovWebViewCookie",
    platforms: [.iOS(.v15)],
    products: [
        // The library. It gets its Custom JWTs from the Approov SDK, and re-exports the publisher module.
        .library(name: "ApproovWebViewCookieSDK", targets: ["ApproovWebViewCookieSDK"]),
    ],
    dependencies: [
        .package(url: "https://github.com/approov/approov-ios-sdk.git", from: "3.5.3"),
    ],
    targets: [
        // The publisher, without the SDK, so that its unit tests run without the Approov framework.
        .target(name: "ApproovWebViewCookie", linkerSettings: [.linkedFramework("WebKit")]),
        .target(name: "ApproovWebViewCookieSDK", dependencies: ["ApproovWebViewCookie", .product(name: "Approov", package: "approov-ios-sdk")]),
        .testTarget(name: "ApproovWebViewCookieTests", dependencies: ["ApproovWebViewCookie"], path: "Testing/UnitTests/ApproovWebViewCookieTests"),
        .testTarget(name: "ApproovWebViewCookieSDKTests", dependencies: ["ApproovWebViewCookieSDK"], path: "Testing/UnitTests/ApproovWebViewCookieSDKTests"),
    ]
)
