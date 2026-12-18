// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Ammo",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "UsageKit", targets: ["UsageKit"]),
        .executable(name: "ammo-companion", targets: ["AmmoCompanion"]),
        .executable(name: "ammo-harness", targets: ["AmmoHarness"]),
    ],
    targets: [
        .target(name: "UsageKit"),
        .target(name: "AmmoCompanionCore", dependencies: ["UsageKit"]),
        .executableTarget(name: "AmmoCompanion", dependencies: ["UsageKit", "AmmoCompanionCore"]),
        .executableTarget(name: "AmmoHarness", dependencies: ["UsageKit", "AmmoCompanionCore"]),
        .testTarget(name: "AmmoCompanionTests", dependencies: ["UsageKit", "AmmoCompanionCore"]),
        .testTarget(
            name: "UsageKitTests",
            dependencies: ["UsageKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
