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
        .executable(name: "koala-image-extractor", targets: ["KoalaImageExtractor"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", exact: "0.47.0"),
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.6.4"),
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
            dependencies: [
                "KoalaAPI", "KoalaCore",
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ],
            linkerSettings: [.linkedFramework("Security"), .linkedLibrary("z")]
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
        .executableTarget(
            name: "KoalaImageExtractor",
            dependencies: ["KoalaImage"]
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
