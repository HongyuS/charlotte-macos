// swift-tools-version: 6.4
// SPDX-License-Identifier: GPL-3.0-only

import PackageDescription

let package = Package(
    name: "CharlotteMedia",
    platforms: [
        .macOS(.v27),
    ],
    products: [
        .library(
            name: "CharlotteMedia",
            targets: ["CharlotteMedia"]
        ),
    ],
    targets: [
        .target(
            name: "CharlotteMedia",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "CharlotteMediaTests",
            dependencies: ["CharlotteMedia"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
