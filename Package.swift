// swift-tools-version: 6.2
// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi

import PackageDescription

let package = Package(
    name: "spfk-audio-nodes",
    defaultLocalization: "en",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(
            name: "SPFKAudioNodes",
            targets: ["SPFKAudioNodes", "SPFKAudioNodesC"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/ryanfrancesconi/spfk-audio-base", from: "1.6.1"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-au-host", from: "1.2.3"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-tempo", from: "1.2.5"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-utils", from: "1.6.1"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-base", from: "1.19.1"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-testing", from: "1.1.0"),
        .package(url: "https://github.com/apple/swift-numerics", from: "1.1.1"),
    ],
    targets: [
        .target(
            name: "SPFKAudioNodes",
            dependencies: [
                .product(name: "SPFKAudioBase", package: "spfk-audio-base"),
                .product(name: "SPFKAUHost", package: "spfk-au-host"),
                .product(name: "SPFKUtils", package: "spfk-utils"),
                .targetItem(name: "SPFKAudioNodesC", condition: nil),
            ],
            resources: [
                .copy("Resources/Metronome"),
            ]
        ),
        .target(
            name: "SPFKAudioNodesC",
            dependencies: [
                .product(name: "SPFKAudioBaseC", package: "spfk-audio-base"),
                .product(name: "SPFKTimePitchKernel", package: "spfk-tempo"),
            ],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include_private"),
            ],
            cxxSettings: [
                .headerSearchPath("include_private"),
            ]
        ),
        .testTarget(
            name: "SPFKAudioNodesTests",
            dependencies: [
                .targetItem(name: "SPFKAudioNodes", condition: nil),
                .targetItem(name: "SPFKAudioNodesC", condition: nil),
                .product(name: "SPFKTempo", package: "spfk-tempo"),
                .product(name: "SPFKTesting", package: "spfk-testing"),
                .product(name: "SPFKBaseTesting", package: "spfk-base"),
                .product(name: "Numerics", package: "swift-numerics"),
            ],
        ),
    ],
    cxxLanguageStandard: .cxx20
)
