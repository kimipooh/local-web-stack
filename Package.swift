// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LocalWebStack",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "LocalWebCore", targets: ["LocalWebCore"]),
        .executable(name: "localweb", targets: ["localweb"]),
        .executable(name: "LocalWebStack", targets: ["LocalWebStack"]),
    ],
    targets: [
        .target(name: "CLocalWeb"),
        .target(name: "LocalWebCore", dependencies: ["CLocalWeb"],
                resources: [.process("Resources")]),
        .executableTarget(name: "localweb", dependencies: ["LocalWebCore"]),
        .executableTarget(name: "LocalWebStack", dependencies: ["LocalWebCore"],
                          resources: [.process("Resources")]),
        .testTarget(name: "LocalWebCoreTests", dependencies: ["LocalWebCore", "localweb"]),
        .testTarget(name: "LocalWebStackTests", dependencies: ["LocalWebStack"]),
    ]
)
