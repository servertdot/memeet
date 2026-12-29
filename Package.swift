// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let libDir = "\(packageDir)/lib"

let package = Package(
    name: "MeMeet",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MeMeetCore", targets: ["MeMeetCore"]),
        .executable(name: "MeMeet", targets: ["MeMeet"])
    ],
    targets: [
        .target(
            name: "CTinyASR",
            path: "Sources/CTinyASR",
            publicHeadersPath: "include",
            linkerSettings: [
                .unsafeFlags(["-L\(libDir)", "-ltinyasr"])
            ]
        ),
        .target(
            name: "MeMeetCore",
            dependencies: ["CTinyASR"],
            path: "Sources/MeMeetCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreML"),
                .linkedFramework("Security"),
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("Accelerate"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreMedia")
            ]
        ),
        .executableTarget(
            name: "MeMeet",
            dependencies: ["MeMeetCore"],
            path: "Sources/MeMeet",
            resources: [
                .copy("Resources/AppIcon.icns")
            ]
        ),
        .testTarget(
            name: "MeMeetTests",
            dependencies: ["MeMeetCore"],
            path: "Tests/MeMeetTests"
        )
    ],
    swiftLanguageModes: [.v5]
)
