// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Fanato",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "FanatoCore", targets: ["FanatoCore"]),
        .executable(name: "Fanato", targets: ["Fanato"]),
        .executable(name: "FanatoHelper", targets: ["FanatoHelper"]),
    ],
    targets: [
        .target(name: "FanatoCore"),
        .executableTarget(name: "Fanato", dependencies: ["FanatoCore"]),
        .executableTarget(name: "FanatoHelper", dependencies: ["FanatoCore"]),
        .testTarget(name: "FanatoCoreTests", dependencies: ["FanatoCore", "Fanato", "FanatoHelper"]),
    ]
)
