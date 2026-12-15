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
        ),
        .executable(
            name: "afterword",
            targets: ["AfterwordCLI"]
        ),
        .executable(
            name: "afterword-import",
            targets: ["AfterwordImportCLI"]
        )
    ],
    targets: [
        .target(
            name: "AfterwordCore"
        ),
        .executableTarget(
            name: "AfterwordCLI",
            dependencies: ["AfterwordCore"]
        ),
        .executableTarget(
            name: "AfterwordImportCLI",
            dependencies: ["AfterwordCore"]
        ),
        .testTarget(
            name: "AfterwordCoreTests",
            dependencies: ["AfterwordCore"]
        )
    ]
)
