// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Koala",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "koala-harness", targets: ["KoalaHarness"]),
    ],
    targets: [
        .executableTarget(
            name: "KoalaHarness",
            path: "Sources/KoalaHarness"
        ),
        .testTarget(
            name: "KoalaHarnessTests",
            dependencies: ["KoalaHarness"],
            path: "Tests/KoalaHarnessTests"
        ),
    ]
)
