// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Fanato",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "AtoUpdates", targets: ["AtoUpdates"]),
        .library(name: "FanatoCore", targets: ["FanatoCore"]),
        .executable(name: "Fanato", targets: ["Fanato"]),
        .executable(name: "FanatoHelper", targets: ["FanatoHelper"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
    ],
    targets: [
        .target(name: "AtoUpdates", dependencies: [.product(name: "Sparkle", package: "Sparkle")]),
        .target(name: "FanatoCore"),
        .executableTarget(name: "Fanato", dependencies: ["FanatoCore", "AtoUpdates"]),
        .executableTarget(name: "FanatoHelper", dependencies: ["FanatoCore"]),
        .testTarget(name: "FanatoCoreTests", dependencies: ["FanatoCore", "Fanato", "FanatoHelper"]),
        .testTarget(name: "AtoUpdatesTests", dependencies: ["AtoUpdates"]),
    ]
)
