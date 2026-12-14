// swift-tools-version: 6.0
import PackageDescription
import Foundation

// Vendored whisper.cpp lives beside this manifest. Resolve it from #filePath so the
// package works no matter where it is checked out, without hardcoding /Users/...
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let vendorLib = packageDir + "/vendor/install/lib"

// Static link order matters: whisper depends on ggml, ggml on its backends.
let whisperLink: [LinkerSetting] = [
    .unsafeFlags([
        "-L\(vendorLib)",
        "-lwhisper",
        "-lggml",
        "-lggml-base",
        "-lggml-cpu",
        "-lggml-metal",
        "-lc++",
    ]),
    .linkedFramework("Accelerate"),
    .linkedFramework("Metal"),
    .linkedFramework("MetalKit"),
    .linkedFramework("Foundation"),
    .linkedFramework("CoreAudio"),
    .linkedFramework("AudioToolbox"),
    .linkedFramework("AVFoundation"),
]

let package = Package(
    name: "Kulak",
    // 14.2 is where AudioHardwareCreateProcessTap landed. Anything older cannot
    // capture per-process audio without a virtual device, which we refuse to install.
    platforms: [.macOS("14.2")],
    products: [
        .library(name: "KulakCore", targets: ["KulakCore"]),
        .executable(name: "kulak", targets: ["kulak"]),
        .executable(name: "KulakApp", targets: ["KulakApp"]),
    ],
    targets: [
        .target(
            name: "CWhisper",
            publicHeadersPath: "include"
        ),
        .target(
            name: "KulakCore",
            dependencies: ["CWhisper"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: whisperLink
        ),
        .executableTarget(
            name: "kulak",
            dependencies: ["KulakCore"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: whisperLink
        ),
        .executableTarget(
            name: "KulakApp",
            dependencies: ["KulakCore"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: whisperLink
        ),
        .testTarget(
            name: "KulakCoreTests",
            dependencies: ["KulakCore"],
            resources: [.copy("Fixtures")],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: whisperLink
        ),
    ]
)
