// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "CharlotteResources",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v27),
    ],
    products: [
        .library(
            name: "CharlotteResources",
            targets: ["CharlotteResources"]
        ),
    ],
    targets: [
        .target(
            name: "CharlotteResources",
            resources: [
                .copy("Resources"),
            ]
        ),
        .testTarget(
            name: "CharlotteResourcesTests",
            dependencies: ["CharlotteResources"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
