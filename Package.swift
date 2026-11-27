// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "DTelecomRTC",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "DTelecomRTC", targets: ["DTelecomRTC"]),
        .library(name: "DTelecomBroadcast", targets: ["DTelecomBroadcast"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.41.0"),
        .package(url: "https://github.com/livekit/webrtc-xcframework.git", exact: "150.7871.04"),
    ],
    targets: [
        .target(name: "DTelecomBroadcast"),
        .target(name: "DTelecomNative", dependencies: [
            .product(name: "LiveKitWebRTC", package: "webrtc-xcframework"),
        ], publicHeadersPath: "include"),
        .target(name: "DTelecomRTC", dependencies: [
            "DTelecomNative", "DTelecomBroadcast",
            .product(name: "SwiftProtobuf", package: "swift-protobuf"),
            .product(name: "LiveKitWebRTC", package: "webrtc-xcframework"),
        ], resources: [.copy("PrivacyInfo.xcprivacy")]),
        .testTarget(name: "DTelecomRTCTests", dependencies: ["DTelecomRTC"]),
    ]
)
