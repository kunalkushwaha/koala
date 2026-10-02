// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Koala",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "koala-harness", targets: ["KoalaHarness"]),
        .library(name: "KoalaCore", targets: ["KoalaCore"]),
        .library(name: "KoalaAPI", targets: ["KoalaAPI"]),
        .library(name: "KoalaImage", targets: ["KoalaImage"]),
        .executable(name: "koala-state-fixture", targets: ["KoalaStateFixture"]),
        .executable(name: "koala-api-fixture", targets: ["KoalaAPIFixture"]),
        .executable(name: "koala-image-fixture", targets: ["KoalaImageFixture"]),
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
        .target(
            name: "KoalaImage",
            dependencies: ["KoalaAPI", "KoalaCore"],
            linkerSettings: [.linkedFramework("Security")]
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
        .executableTarget(
            name: "KoalaImageFixture",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaImage"],
            linkerSettings: [.linkedFramework("Security")]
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
        .testTarget(
            name: "KoalaImageTests",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaImage"],
            linkerSettings: [.linkedFramework("Security")]
        ),
    ]
)
