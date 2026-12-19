// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "MemoryHarnessSeeders",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../../../../apps/mac"),
    ],
    targets: [
        .executableTarget(
            name: "SessionSeeder",
            dependencies: [.product(name: "RunirSources", package: "mac")]
        ),
        .executableTarget(
            name: "DesktopSeeder",
            dependencies: [.product(name: "MinniCore", package: "mac")]
        ),
    ]
)
