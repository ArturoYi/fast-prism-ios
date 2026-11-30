// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "fast-prism-ios",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(name: "FastDownload", targets: ["FastDownload"]),
        .library(name: "FastDownloadCore", targets: ["FastDownloadCore"]),
        .library(name: "FastDownloadEngine", targets: ["FastDownloadEngine"]),
        .library(name: "AlbumCleaner", targets: ["AlbumCleaner"]),
        .library(name: "AlbumCleanerStorage", targets: ["AlbumCleanerStorage"]),
        .library(name: "AlbumCleanerScan", targets: ["AlbumCleanerScan"]),
    ],
    targets: [
        .target(
            name: "FastDownloadCore",
            path: "FastDownload/Sources/FastDownloadCore"
        ),
        .target(
            name: "FastDownloadEngine",
            dependencies: ["FastDownloadCore"],
            path: "FastDownload/Sources/FastDownloadEngine"
        ),
        .target(
            name: "FastDownload",
            dependencies: ["FastDownloadCore", "FastDownloadEngine"],
            path: "FastDownload/Sources/FastDownload"
        ),
        .testTarget(
            name: "FastDownloadTests",
            dependencies: ["FastDownload", "FastDownloadEngine", "FastDownloadCore"],
            path: "FastDownload/Tests"
        ),
        .target(
            name: "AlbumCleanerStorage",
            path: "AlbumCleaner/Sources/AlbumCleanerStorage"
        ),
        .target(
            name: "AlbumCleanerScan",
            dependencies: ["AlbumCleanerStorage"],
            path: "AlbumCleaner/Sources/AlbumCleanerScan"
        ),
        .target(
            name: "AlbumCleaner",
            dependencies: ["AlbumCleanerStorage", "AlbumCleanerScan"],
            path: "AlbumCleaner/Sources/AlbumCleaner"
        ),
        .testTarget(
            name: "AlbumCleanerTests",
            dependencies: ["AlbumCleaner", "AlbumCleanerStorage", "AlbumCleanerScan"],
            path: "AlbumCleaner/Tests"
        ),
    ]
)
