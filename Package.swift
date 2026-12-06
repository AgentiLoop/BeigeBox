// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BeigeBox",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "BeigeBoxCore", targets: ["BeigeBoxCore"]),
        .executable(name: "BeigeBox", targets: ["BeigeBox"])
    ],
    targets: [
        .target(name: "BeigeBoxCore", swiftSettings: [.unsafeFlags(["-Ounchecked", "-enforce-exclusivity=unchecked"], .when(configuration: .release))]),
        .executableTarget(name: "BeigeBox", dependencies: ["BeigeBoxCore"]),
        .testTarget(name: "BeigeBoxCoreTests", dependencies: ["BeigeBoxCore"])
    ]
)
