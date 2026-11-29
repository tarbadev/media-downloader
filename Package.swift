// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MediaDownloader",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MediaDownloader", targets: ["MediaDownloaderApp"]),
    ],
    targets: [
        // Everything testable: yt-dlp/ffmpeg commands, output parsing, progress, conversion, updates…
        .target(name: "MediaDownloaderCore"),
        // The SwiftUI app: views and the glue between them and the core.
        .executableTarget(name: "MediaDownloaderApp", dependencies: ["MediaDownloaderCore"]),
        // Helpers shared by the test targets (temp folders, media inspection with AVFoundation…).
        .target(name: "TestSupport", dependencies: ["MediaDownloaderCore"], path: "Tests/TestSupport"),
        .testTarget(name: "MediaDownloaderCoreTests", dependencies: ["MediaDownloaderCore", "TestSupport"]),
        // Drive the built .app (APP_PATH) through real downloads and updates.
        .testTarget(name: "EndToEndTests", dependencies: ["MediaDownloaderCore", "TestSupport"]),
    ]
)
