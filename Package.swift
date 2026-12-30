// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TwinSync",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SyncCore", targets: ["SyncCore"]),
        .executable(name: "TwinSync", targets: ["TwinSync"]),
        .executable(name: "TwinBridge", targets: ["TwinBridge"])
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")
    ],
    targets: [
        .target(name: "SyncCore"),
        .executableTarget(name: "TwinSync", dependencies: [
            "SyncCore", .product(name: "Sparkle", package: "Sparkle")
        ], linkerSettings: [
            .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
        ]),
        .executableTarget(name: "TwinBridge", dependencies: ["SyncCore"]),
        .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore"]),
        .testTarget(name: "TwinSyncTests", dependencies: ["TwinSync", "SyncCore"])
    ],
    swiftLanguageModes: [.v5]
)
