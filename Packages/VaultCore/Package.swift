// swift-tools-version: 6.0
// SPDX-License-Identifier: GPL-3.0-or-later

import PackageDescription

let package = Package(
    name: "VaultCore",
    platforms: [
        .iOS(.v18),
        .macOS("26.0"),
    ],
    products: [
        .library(name: "VaultCore", targets: ["VaultCore"]),
        .executable(name: "darko-recover", targets: ["darko-recover"]),
    ],
    dependencies: [
        // Pinned to an exact commit: the last tagged release (0.9.1) is from 2020,
        // and this commit bundles libsodium 1.0.22. See SECURITY.md for how to
        // verify Clibsodium.xcframework.
        .package(
            url: "https://github.com/jedisct1/swift-sodium.git",
            revision: "19d6edbb70bce36891993518cd399a043153007a"
        ),
    ],
    targets: [
        .target(
            name: "VaultCore",
            dependencies: [
                .product(name: "Clibsodium", package: "swift-sodium"),
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .executableTarget(
            name: "darko-recover",
            dependencies: ["VaultCore"]
        ),
        .testTarget(
            name: "VaultCoreTests",
            dependencies: ["VaultCore", "darko-recover"],
            resources: [
                .copy("Fixtures"),
            ]
        ),
    ]
)
