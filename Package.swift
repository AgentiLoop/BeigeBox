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
        .systemLibrary(name: "CSlirp", pkgConfig: "slirp", providers: [.brew(["libslirp", "pkgconf"])]),
        .target(name: "BeigeBoxCore", dependencies: ["CSlirp"], swiftSettings: [.unsafeFlags(["-Ounchecked", "-enforce-exclusivity=unchecked"], .when(configuration: .release))]),
        // ioctl(2) is variadic and cannot be called from Swift; CPacket is a one-function C shim.
        .target(name: "CPacket"),
        .executableTarget(name: "BeigeBox", dependencies: ["BeigeBoxCore", "CPacket"]),
        .testTarget(name: "BeigeBoxCoreTests", dependencies: ["BeigeBoxCore"])
    ]
)
