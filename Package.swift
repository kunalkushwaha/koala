// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Koala",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "koala-harness", targets: ["KoalaHarness"]),
        .library(name: "KoalaCore", targets: ["KoalaCore"]),
        .library(name: "KoalaAPI", targets: ["KoalaAPI"]),
        .executable(name: "koala-state-fixture", targets: ["KoalaStateFixture"]),
        .executable(name: "koala-api-fixture", targets: ["KoalaAPIFixture"]),
    ],
    targets: [
        .target(
            name: "KoalaCore",
            resources: [.copy("Resources/state-v1.sql")]
        ),
        .target(
            name: "KoalaAPI",
            dependencies: ["KoalaCore"]
        ),
        .executableTarget(
            name: "KoalaHarness",
            path: "Sources/KoalaHarness"
        ),
        .executableTarget(
            name: "KoalaStateFixture",
            dependencies: ["KoalaCore"]
        ),
        .executableTarget(
            name: "KoalaAPIFixture",
            dependencies: ["KoalaAPI", "KoalaCore"]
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
        .testTarget(
            name: "KoalaAPITests",
            dependencies: ["KoalaAPI", "KoalaCore"]
        ),
    ]
)
