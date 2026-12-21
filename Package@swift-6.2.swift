// swift-tools-version: 6.2
import PackageDescription

#if arch(arm64)
let fastJPEGSources = ["fjpeg_core.c", "fjpeg_huff.c", "fjpeg_neon.c", "fjpeg_huff_arm64.S"]
let fastJPEGExclude = ["LICENSE", "fjpeg_avx2.c", "fjpeg_avx512.c", "fjpeg_huff_x64.S"]
#else
let fastJPEGSources = ["fjpeg_core.c", "fjpeg_huff.c", "fjpeg_avx2.c", "fjpeg_avx512.c", "fjpeg_huff_x64.S"]
let fastJPEGExclude = ["LICENSE", "fjpeg_neon.c", "fjpeg_huff_arm64.S"]
#endif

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
            name: "CFastJPEG",
            path: "Sources/CFastJPEG",
            exclude: fastJPEGExclude,
            sources: fastJPEGSources,
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .headerSearchPath("include"),
            ]
        ),
        .target(
            name: "GlideCore",
            dependencies: [
                "CFastJPEG",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreML"),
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
        .executableTarget(
            name: "GlideBench",
            dependencies: ["GlideCore"],
            path: "Bench/GlideBench"
        ),
    ],
    cLanguageStandard: .c11
)
