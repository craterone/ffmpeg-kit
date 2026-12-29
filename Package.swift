// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FFmpegKit",
    platforms: [
        .iOS(.v18)
    ],
    products: [
        .library(
            name: "FFmpegKit",
            targets: ["FFmpegKit"]
        )
    ],
    targets: [
        .binaryTarget(
            name: "FFmpegKit",
            path: "output/FFmpegKit.xcframework"
        )
    ]
)
