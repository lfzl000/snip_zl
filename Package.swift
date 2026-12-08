// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SnipZL",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "SnipZLCore",
            targets: ["SnipZLCore"]
        ),
        .executable(
            name: "SnipZL",
            targets: ["SnipZL"]
        )
    ],
    dependencies: [],
    targets: [
        .target(
            name: "SnipZLCore",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("CryptoKit")
            ]
        ),
        .executableTarget(
            name: "SnipZL",
            dependencies: ["SnipZLCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .testTarget(
            name: "SnipZLCoreTests",
            dependencies: ["SnipZLCore"]
        )
    ]
)
