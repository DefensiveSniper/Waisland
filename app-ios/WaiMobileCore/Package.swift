// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "WaiMobileCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v18),
        .watchOS(.v11),
    ],
    products: [
        .library(name: "WaiMobileCore", targets: ["WaiMobileCore"]),
    ],
    targets: [
        .target(
            name: "WaiMobileCore",
            path: "Sources/WaiMobileCore"
        ),
        .testTarget(
            name: "WaiMobileCoreTests",
            dependencies: ["WaiMobileCore"],
            path: "Tests/WaiMobileCoreTests"
        ),
    ]
)
