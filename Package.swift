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
        ),
        // Out-of-process on-demand downloadable extension helpers (NOT bundled inside SnipZL.app)
        .executable(
            name: "snipzl-ocr-helper",
            targets: ["SnipZLOCRHelper"]
        ),
        .executable(
            name: "snipzl-translate-helper",
            targets: ["SnipZLTranslateHelper"]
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
                .linkedFramework("CoreText"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "SnipZL",
            dependencies: ["SnipZLCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVKit"),
                .linkedFramework("Translation"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .executableTarget(
            name: "SnipZLOCRHelper",
            dependencies: ["SnipZLCore"],
            linkerSettings: [
                .linkedFramework("Vision"),
                .linkedFramework("ImageIO")
            ]
        ),
        .executableTarget(
            name: "SnipZLTranslateHelper",
            dependencies: ["SnipZLCore"],
            linkerSettings: [
                .linkedFramework("Translation"),
                .linkedFramework("NaturalLanguage")
            ]
        ),
        .testTarget(
            name: "SnipZLCoreTests",
            dependencies: ["SnipZLCore"]
        )
    ]
)
