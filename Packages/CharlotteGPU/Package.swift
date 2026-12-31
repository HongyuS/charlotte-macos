// swift-tools-version: 6.4
// SPDX-License-Identifier: GPL-3.0-only

import PackageDescription

let package = Package(
    name: "CharlotteGPU",
    platforms: [
        .macOS(.v27),
    ],
    products: [
        .library(
            name: "CharlotteGPU",
            targets: ["CharlotteGPU"]
        ),
    ],
    dependencies: [
        .package(path: "../CharlotteMedia"),
    ],
    targets: [
        .target(
            name: "CharlotteGPU",
            dependencies: [
                .product(name: "CharlotteMedia", package: "CharlotteMedia"),
            ],
            resources: [
                .copy("Resources/Shaders"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "CharlotteGPUTests",
            dependencies: [
                "CharlotteGPU",
                .product(name: "CharlotteMedia", package: "CharlotteMedia"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
