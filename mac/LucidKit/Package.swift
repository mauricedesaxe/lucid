// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LucidKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "LucidKit", targets: ["LucidKit"])
    ],
    dependencies: [
        // ImageIO reads WebP but cannot write it; keyframes.webp is encoded with libwebp.
        .package(url: "https://github.com/SDWebImage/libwebp-Xcode.git", exact: "1.6.0")
    ],
    targets: [
        .target(name: "LucidKit", dependencies: [.product(name: "libwebp", package: "libwebp-Xcode")]),
        .testTarget(
            name: "LucidKitTests", dependencies: ["LucidKit"], resources: [.copy("Fixtures"), .copy("Goldens")]),
    ]
)
