// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Glide",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "GlideCore", targets: ["GlideCore"]),
        .executable(name: "glide", targets: ["glide"]),
        .executable(name: "GlideApp", targets: ["GlideApp"]),
    ],
    dependencies: [
        // Opt out of TTS, Diarizer, and NemoTextProcessing on Swift 6.2+ for a smaller, faster-loading binary.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.7", traits: []),
    ],
    targets: [
        .target(
            name: "GlideCore",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Security"),
                .linkedFramework("Speech"),
                .linkedFramework("Vision"),
                .linkedFramework("Carbon"),
                .linkedFramework("Network"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("IOKit"),
            ]
        ),
        .executableTarget(
            name: "glide",
            dependencies: ["GlideCore"]
        ),
        .executableTarget(
            name: "GlideApp",
            dependencies: ["GlideCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .executableTarget(
            name: "GlideSelfTest",
            dependencies: ["GlideCore"],
            path: "Tests/GlideSelfTest"
        ),
    ]
)
