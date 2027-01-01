// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LeafCore",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "LeafCore",
            targets: ["LeafCore"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.7.0")
    ],
    targets: [
        .target(
            name: "LeafCore",
            dependencies: [
                .product(name: "Markdown", package: "swift-markdown")
            ]
        ),
        .testTarget(
            name: "LeafCoreTests",
            dependencies: ["LeafCore"],
            resources: [
                .copy("Fixtures")
            ]
        )
    ]
)
