// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FastCapture",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "CUVCFrame", targets: ["CUVCFrame"]),
        .library(name: "FastCaptureCore", targets: ["FastCaptureCore"]),
        .executable(name: "FastCapture", targets: ["FastCaptureApp"]),
        .executable(name: "FastCaptureUSBHelper", targets: ["FastCaptureUSBHelper"])
    ],
    targets: [
        .target(
            name: "CUVCFrame",
            path: "Sources/CUVCFrame",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-std=c11", "-Wall", "-Wextra"])
            ]
        ),
        .executableTarget(
            name: "FastCaptureUSBHelper",
            dependencies: ["CUVCFrame"],
            path: "Sources/FastCaptureUSBHelper",
            cSettings: [
                .unsafeFlags(["-fobjc-arc", "-Wall", "-Wextra"])
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("IOUSBHost")
            ]
        ),
        .target(
            name: "FastCaptureCore",
            dependencies: ["CUVCFrame"],
            path: "Sources/FastCaptureCore",
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("IOKit"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "FastCaptureApp",
            dependencies: ["FastCaptureCore"],
            path: "Sources/FastCaptureApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore")
            ]
        ),
        .testTarget(
            name: "CUVCFrameTests",
            dependencies: ["CUVCFrame"],
            path: "Tests/CUVCFrameTests"
        ),
        .testTarget(
            name: "FastCaptureCoreTests",
            dependencies: ["FastCaptureCore", "CUVCFrame"],
            path: "Tests/FastCaptureCoreTests"
        )
    ]
)
