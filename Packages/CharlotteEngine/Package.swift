// swift-tools-version: 6.4
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import PackageDescription

let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let repositoryRoot = packageDirectory
    .deletingLastPathComponent()
    .deletingLastPathComponent()

// Locate prebuilt Rust animated name-card static library (`libcharlotte_cards.a`) relative to the repository root.
let rustCardLibraryDirectory: String? = {
    let candidates = [
        repositoryRoot.appendingPathComponent("Rust/charlotte-cards/target/release", isDirectory: true),
        repositoryRoot.appendingPathComponent("Rust/charlotte-cards/target/aarch64-apple-darwin/release", isDirectory: true),
        repositoryRoot.appendingPathComponent("Rust/charlotte-cards/target/debug", isDirectory: true),
    ]
    let fm = FileManager.default
    for dir in candidates {
        let libPath = dir.appendingPathComponent("libcharlotte_cards.a", isDirectory: false).path
        if fm.fileExists(atPath: libPath) {
            return dir.path
        }
    }
    return nil
}()

// Locate optional prebuilt HarfBuzzSubset.xcframework slice when fetched into `Vendor/`.
let harfBuzzSlice: (sliceDir: String, headersDir: String)? = {
    let xcfwDir = repositoryRoot.appendingPathComponent("Vendor/HarfBuzzSubset.xcframework", isDirectory: true)
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(at: xcfwDir, includingPropertiesForKeys: [.isDirectoryKey]) else {
        return nil
    }
    for entry in entries where entry.lastPathComponent.hasPrefix("macos-") {
        let libPath = entry.appendingPathComponent("libHarfBuzzSubset.a", isDirectory: false).path
        let headersDir = entry.appendingPathComponent("Headers", isDirectory: true)
        let subsetHeader = headersDir.appendingPathComponent("hb-subset.h", isDirectory: false).path
        if fm.fileExists(atPath: libPath), fm.fileExists(atPath: subsetHeader) {
            return (entry.path, headersDir.path)
        }
    }
    return nil
}()

var engineSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
]
var engineLinkerSettings: [LinkerSetting] = []
var testSwiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
]
var harfBuzzCSettings: [CSetting] = []
var harfBuzzLinkerSettings: [LinkerSetting] = []

if let rustLibDir = rustCardLibraryDirectory {
    engineSwiftSettings.append(.define("CHARLOTTE_HAS_RUST_CARDS"))
    testSwiftSettings.append(.define("CHARLOTTE_HAS_RUST_CARDS"))
    engineLinkerSettings.append(.unsafeFlags(["-L\(rustLibDir)"]))
    engineLinkerSettings.append(.linkedLibrary("charlotte_cards"))
}

if let hb = harfBuzzSlice {
    engineSwiftSettings.append(.define("CHARLOTTE_HAS_HARFBUZZ_SUBSET"))
    testSwiftSettings.append(.define("CHARLOTTE_HAS_HARFBUZZ_SUBSET"))
    harfBuzzCSettings.append(.define("CHARLOTTE_HAS_HARFBUZZ_SUBSET"))
    harfBuzzCSettings.append(.unsafeFlags(["-I\(hb.headersDir)"]))
    harfBuzzLinkerSettings.append(.unsafeFlags(["-L\(hb.sliceDir)"]))
    harfBuzzLinkerSettings.append(.linkedLibrary("HarfBuzzSubset"))
    harfBuzzLinkerSettings.append(.linkedLibrary("c++"))
}

let package = Package(
    name: "CharlotteEngine",
    platforms: [
        .macOS(.v27),
    ],
    products: [
        .library(
            name: "CharlotteEngine",
            targets: ["CharlotteEngine"]
        ),
        .executable(
            name: "charlotte-cli",
            targets: ["charlotte-cli"]
        ),
    ],
    dependencies: [
        .package(path: "../CharlotteMedia"),
        .package(path: "../CharlotteResources"),
        .package(path: "../CharlotteGPU"),
    ],
    targets: [
        .target(
            name: "CCharlotteCards",
            path: "Sources/CCharlotteCards",
            publicHeadersPath: "include"
        ),
        .target(
            name: "CHarfBuzzBridge",
            path: "Sources/CHarfBuzzBridge",
            publicHeadersPath: "include",
            cSettings: harfBuzzCSettings,
            linkerSettings: harfBuzzLinkerSettings
        ),
        .target(
            name: "CharlotteEngine",
            dependencies: [
                "CCharlotteCards",
                "CHarfBuzzBridge",
                .product(name: "CharlotteMedia", package: "CharlotteMedia"),
                .product(name: "CharlotteResources", package: "CharlotteResources"),
                .product(name: "CharlotteGPU", package: "CharlotteGPU"),
            ],
            path: "Sources/CharlotteEngine",
            swiftSettings: engineSwiftSettings,
            linkerSettings: engineLinkerSettings
        ),
        .executableTarget(
            name: "charlotte-cli",
            dependencies: [
                "CharlotteEngine",
                .product(name: "CharlotteMedia", package: "CharlotteMedia"),
                .product(name: "CharlotteResources", package: "CharlotteResources"),
            ],
            path: "Sources/charlotte-cli",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "CharlotteEngineTests",
            dependencies: [
                "CharlotteEngine",
                "CCharlotteCards",
                .product(name: "CharlotteMedia", package: "CharlotteMedia"),
                .product(name: "CharlotteResources", package: "CharlotteResources"),
            ],
            path: "Tests/CharlotteEngineTests",
            swiftSettings: testSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
