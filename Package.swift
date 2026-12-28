// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacMira",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MacMiraCore", targets: ["MacMiraCore"]),
        .executable(name: "MacMiraApp", targets: ["MacMiraApp"]),
        .executable(name: "macmira-cli", targets: ["macmira-cli"]),
    ],
    targets: [
        .target(
            name: "MacMiraVirtualDisplay",
            path: "Sources/MacMiraVirtualDisplay",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Foundation"),
            ]
        ),
        .target(
            name: "MacMiraCore",
            dependencies: ["MacMiraVirtualDisplay"],
            path: "Sources/MacMiraCore",
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "MacMiraApp",
            dependencies: ["MacMiraCore"],
            path: "Sources/MacMiraApp",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("ScreenCaptureKit"),
            ]
        ),
        .executableTarget(
            name: "macmira-cli",
            dependencies: ["MacMiraCore"],
            path: "Sources/macmira-cli"
        ),
        .testTarget(
            name: "MacMiraCoreTests",
            dependencies: ["MacMiraCore"],
            path: "Tests/MacMiraCoreTests"
        ),
    ]
)
