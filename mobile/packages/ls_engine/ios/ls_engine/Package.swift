// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "ls_engine",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "ls-engine", targets: ["ls_engine"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        // RNNoise (speech noise reduction), shared with the Android engine.
        .target(
            name: "rnnoise",
            path: "Sources/rnnoise",
            exclude: ["COPYING", "README.md"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "ls_engine",
            dependencies: [
                "rnnoise",
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                .process("PrivacyInfo.xcprivacy")
            ]
        )
    ]
)
