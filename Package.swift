// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WallpaperLike",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "WallpaperLikeEngines", targets: ["WallpaperLikeEngines"]),
        .library(name: "WallpaperLikeCore", targets: ["WallpaperLikeCore"]),
        .executable(name: "WallpaperLike", targets: ["WallpaperLike"])
    ],
    targets: [
        .target(
            name: "WallpaperLikeEngines",
            path: "Engines",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("WebKit"),
                .linkedFramework("AppKit")
            ]
        ),
        .target(
            name: "WallpaperLikeCore",
            dependencies: ["WallpaperLikeEngines"],
            path: "Core",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("QuartzCore")
            ]
        ),
        .executableTarget(
            name: "WallpaperLike",
            dependencies: ["WallpaperLikeCore", "WallpaperLikeEngines"],
            path: "App",
            exclude: ["Resources"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "WallpaperLikeTests",
            dependencies: ["WallpaperLikeCore", "WallpaperLikeEngines"],
            path: "Tests"
        )
    ]
)
