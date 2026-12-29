// swift-tools-version: 6.0
import PackageDescription

// The extraction's CMake build selects SIMD files per architecture. SwiftPM cannot do that for a
// universal target, so Whisp uses AEC3's portable implementations on both Apple Silicon and Intel.
let aec3ArchitectureExcludes = [
    "vendor/src/audio_processing/aec3/adaptive_fir_filter_avx2.cc",
    "vendor/src/audio_processing/aec3/adaptive_fir_filter_erl_avx2.cc",
    "vendor/src/audio_processing/aec3/fft_data_avx2.cc",
    "vendor/src/audio_processing/aec3/matched_filter_avx2.cc",
    "vendor/src/audio_processing/aec3/vector_math_avx2.cc",
    "vendor/src/audio_processing/resampler/sinc_resampler_neon.cc",
    "vendor/src/audio_processing/resampler/sinc_resampler_sse.cc",
    "vendor/src/common_audio/third_party/ooura/fft_size_128/ooura_fft_neon.cc",
    "vendor/src/common_audio/third_party/ooura/fft_size_128/ooura_fft_sse2.cc",
]

// Whisp — SPM core (all logic, headlessly testable). The macOS .app shell lives in App/
// and consumes these products. Swift 6 language mode (default at tools 6.0) → strict concurrency.
let package = Package(
    name: "Whisp",
    platforms: [.macOS("26.0")], // the minimum supported macOS version is 26
    products: [
        .library(name: "WhispCore", targets: ["WhispCore"]),
        .library(name: "WhispAudio", targets: ["WhispAudio"]),
        .library(name: "WhispASR", targets: ["WhispASR"]),
        .library(name: "WhispInput", targets: ["WhispInput"]),
        .library(name: "WhispPlatform", targets: ["WhispPlatform"]),
        .library(name: "WhispLLM", targets: ["WhispLLM"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.14.8"),
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "1.0.0"),
        .package(url: "https://github.com/exPHAT/SwiftWhisper.git", branch: "master"),
        // Added per phase:
        // P4 input: .package(url: "https://github.com/tmandry/AXSwift.git", from: "0.3.0"),
        // P10:      .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.2"),
        //           .package(url: "https://github.com/sindresorhus/LaunchAtLogin-Modern", from: "1.0.0"),
        //           .package(url: "https://github.com/marmelroy/Zip", from: "2.1.0"),
        //           .package(url: "https://github.com/apple/swift-atomics", from: "1.2.0"),
    ],
    targets: [
        .target(name: "WhispPlatform"),
        .target(name: "WhispLLM"),
        .target(
            name: "WhispAEC3",
            exclude: ["vendor/LICENSE", "vendor/UPSTREAM.md"] + aec3ArchitectureExcludes,
            publicHeadersPath: "include",
            cxxSettings: [
                .define("WEBRTC_MAC"),
                .define("WEBRTC_POSIX"),
                .headerSearchPath("vendor/src"),
                .headerSearchPath("vendor/src/api"),
                .headerSearchPath("vendor/src/base"),
                .headerSearchPath("vendor/src/base/jsoncpp/include"),
                .headerSearchPath("vendor/src/base/rtc_base"),
                .headerSearchPath("vendor/src/base/system_wrappers/include"),
                .headerSearchPath("vendor/src/audio_processing"),
                .headerSearchPath("vendor/src/audio_processing/aec3"),
                .headerSearchPath("vendor/src/audio_processing/include"),
                .headerSearchPath("vendor/src/audio_processing/logging"),
                .headerSearchPath("vendor/src/audio_processing/resampler"),
                .headerSearchPath("vendor/src/audio_processing/utility"),
                .headerSearchPath("vendor/src/absl"),
                .headerSearchPath("vendor/src/common_audio"),
                .headerSearchPath("vendor/src/common_audio/third_party/ooura/fft_size_128"),
                .headerSearchPath("vendor/src/rtc_base/experiments"),
                .headerSearchPath("support"),
                .unsafeFlags([
                    "-include", "WhispAEC3PortableArch.h",
                    "-Wno-deprecated-declarations", "-Wno-deprecated-volatile",
                    "-Wno-shorten-64-to-32",
                ]),
            ],
            linkerSettings: [.linkedFramework("CoreFoundation")]
        ),
        .target(name: "WhispAudio", dependencies: ["WhispPlatform", "WhispAEC3"]),
        .target(name: "WhispInput", dependencies: ["WhispPlatform"]),
        // Telegram's tinyasr, built from its Rust source by Vendor/TinyASR/build.sh.
        .binaryTarget(name: "CTinyASR", path: "Vendor/TinyASR/CTinyASR.xcframework"),
        .target(
            name: "WhispASR",
            dependencies: [
                "WhispAudio", "WhispPlatform", "CTinyASR",
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "SwiftWhisper", package: "SwiftWhisper"),
            ],
            resources: [.copy("Resources/tinyasr")]),
        .target(
            name: "WhispCore",
            dependencies: ["WhispAudio", "WhispASR", "WhispInput", "WhispPlatform", "WhispLLM"]
        ),
        .testTarget(
            name: "WhispCoreTests",
            dependencies: ["WhispCore", "WhispAudio", "WhispASR", "WhispInput", "WhispPlatform"]),
        .testTarget(name: "WhispAudioTests", dependencies: ["WhispAudio"]),
        .testTarget(name: "WhispASRTests", dependencies: ["WhispASR", "WhispAudio"]),
        .testTarget(name: "WhispInputTests", dependencies: ["WhispInput"]),
        .testTarget(name: "WhispLLMTests", dependencies: ["WhispLLM"]),
    ],
    cxxLanguageStandard: .cxx20
)
