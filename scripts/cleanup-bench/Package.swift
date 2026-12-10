// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "AfterwordCleanupBench",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        .package(path: "../../Packages/AfterwordCore")
    ],
    targets: [
        // Bench-only port of Hex's CleanupTaggerV3.1 runtime (MIT, anomalyco/hex
        // `ios/HEXMobile/CleanupV3`), to score it against Afterword's cleanup tiers.
        .target(
            name: "HexCleanupV3",
            path: "HexCleanupV3"
        ),
        .executableTarget(
            name: "AfterwordCleanupBench",
            dependencies: [
                .product(name: "AfterwordCore", package: "AfterwordCore"),
                "HexCleanupV3"
            ],
            path: "Sources"
        )
    ]
)
