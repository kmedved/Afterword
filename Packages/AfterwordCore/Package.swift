// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AfterwordCore",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .watchOS(.v11)
    ],
    products: [
        .library(
            name: "AfterwordCore",
            targets: ["AfterwordCore"]
        )
    ],
    targets: [
        .target(
            name: "AfterwordCore"
        ),
        .testTarget(
            name: "AfterwordCoreTests",
            dependencies: ["AfterwordCore"]
        )
    ]
)
