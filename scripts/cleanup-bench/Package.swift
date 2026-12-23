// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AfterwordCleanupBench",
    platforms: [
        .macOS("26.0")
    ],
    dependencies: [
        .package(path: "../../Packages/AfterwordCore")
    ],
    targets: [
        .executableTarget(
            name: "AfterwordCleanupBench",
            dependencies: [
                .product(name: "AfterwordCore", package: "AfterwordCore")
            ],
            path: "Sources"
        )
    ]
)
