// swift-tools-version: 6.0

import PackageDescription

// The everyday QWERTY + dictation keyboard shared by `Afterword-Keyboard` (the keyboard
// extension) and `Afterword-iPhone` (its in-app Keyboard Sandbox). It depends only on
// `AfterwordCore` and uses no API unavailable to app extensions, so it stays
// `APPLICATION_EXTENSION_API_ONLY`-safe. No WhisperKit, FluidAudio, or CloudKit here.
let package = Package(
    name: "AfterwordKeyboardKit",
    platforms: [
        .iOS(.v18)
    ],
    products: [
        .library(
            name: "AfterwordKeyboardKit",
            targets: ["AfterwordKeyboardKit"]
        )
    ],
    dependencies: [
        .package(path: "../AfterwordCore")
    ],
    targets: [
        .target(
            name: "AfterwordKeyboardKit",
            dependencies: [
                .product(name: "AfterwordCore", package: "AfterwordCore")
            ],
            resources: [
                // English typing model, swipe kinematics, spellings, valid words, emoji search
                // index, and the never-suggest list (adapted from MIT-licensed anomalyco/hex;
                // see THIRD_PARTY_NOTICES.md). Other languages' models are intentionally not bundled.
                .copy("Resources/en.hextm"),
                .copy("Resources/en.hxkg"),
                .copy("Resources/en.spellings"),
                .copy("Resources/en.valid"),
                // English proper-name capitalization shares for the typing policy's guards.
                .copy("Resources/en.names"),
                .copy("Resources/emoji-index-en.txt"),
                .copy("Resources/never-suggest.tsv"),
                // A copy of the repository's THIRD_PARTY_NOTICES.md, shipped with the data it
                // credits (a unit test keeps the two identical).
                .copy("Resources/THIRD_PARTY_NOTICES.md")
            ]
        ),
        .testTarget(
            name: "AfterwordKeyboardKitTests",
            dependencies: ["AfterwordKeyboardKit"],
            // Hex's CC0 typing-policy suites, read in place by `SmartAutocorrectTests`.
            exclude: ["TypingPolicySuites"]
        )
    ]
)
