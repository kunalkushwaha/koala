// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Koala",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "koala-harness", targets: ["KoalaHarness"]),
        .library(name: "KoalaCore", targets: ["KoalaCore"]),
        .executable(name: "koala-state-fixture", targets: ["KoalaStateFixture"]),
    ],
    targets: [
        .target(
            name: "KoalaCore",
            resources: [.copy("Resources/state-v1.sql")]
        ),
        .executableTarget(
            name: "KoalaHarness",
            path: "Sources/KoalaHarness"
        ),
        .executableTarget(
            name: "KoalaStateFixture",
            dependencies: ["KoalaCore"]
        ),
        .testTarget(
            name: "KoalaHarnessTests",
            dependencies: ["KoalaHarness"],
            path: "Tests/KoalaHarnessTests"
        ),
        .testTarget(
            name: "KoalaCoreTests",
            dependencies: ["KoalaCore"]
        ),
    ]
)
