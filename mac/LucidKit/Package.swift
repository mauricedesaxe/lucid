// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LucidKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "LucidKit", targets: ["LucidKit"])
    ],
    targets: [
        .target(name: "LucidKit"),
        .testTarget(name: "LucidKitTests", dependencies: ["LucidKit"], resources: [.copy("Fixtures")]),
    ]
)
