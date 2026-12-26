// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "watch_call",
  platforms: [
    .macOS("14.0")
  ],
  products: [
    .library(name: "watch-call", targets: ["watch_call"])
  ],
  dependencies: [
    .package(name: "FlutterFramework", path: "../FlutterFramework"),
    // Resolved by the Flutter tool to the flutter_webrtc plugin package.
    .package(name: "flutter_webrtc", path: "../flutter_webrtc"),
  ],
  targets: [
    .target(
      name: "watch_call",
      dependencies: [
        .product(name: "FlutterFramework", package: "FlutterFramework"),
        .product(name: "flutter-webrtc", package: "flutter_webrtc"),
        .product(name: "WebRTC", package: "flutter_webrtc"),
      ]
    )
  ]
)
