// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "KoalaF06",
  platforms: [.macOS(.v26)],
  products: [
    .library(name: "KoalaF06Core", targets: ["KoalaF06Core"]),
    .executable(name: "koala-f06", targets: ["KoalaF06"]),
  ],
  dependencies: [
    .package(path: "../F02"),
    .package(url: "https://github.com/apple/containerization.git", exact: "0.47.0"),
  ],
  targets: [
    .target(
      name: "KoalaF06Core",
      dependencies: [
        .product(name: "KoalaF02Core", package: "F02"),
        .product(name: "Containerization", package: "containerization"),
        .product(name: "ContainerizationExtras", package: "containerization"),
      ]
    ),
    .executableTarget(
      name: "KoalaF06",
      dependencies: ["KoalaF06Core", .product(name: "KoalaF02Core", package: "F02")]
    ),
    .testTarget(name: "KoalaF06CoreTests", dependencies: ["KoalaF06Core"]),
  ]
)
