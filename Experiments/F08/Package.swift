// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "KoalaF08",
  platforms: [.macOS(.v26)],
  products: [
    .library(name: "KoalaF08Core", targets: ["KoalaF08Core"]),
    .executable(name: "koala-f08", targets: ["KoalaF08"]),
  ],
  dependencies: [
    .package(path: "../F02"),
    .package(path: "../F06"),
    .package(url: "https://github.com/apple/containerization.git", exact: "0.47.0"),
  ],
  targets: [
    .target(
      name: "KoalaF08Core",
      dependencies: [
        .product(name: "KoalaF02Core", package: "F02"),
        .product(name: "KoalaF06Core", package: "F06"),
        .product(name: "Containerization", package: "containerization"),
        .product(name: "ContainerizationArchive", package: "containerization"),
        .product(name: "ContainerizationEXT4", package: "containerization"),
        .product(name: "ContainerizationOCI", package: "containerization"),
      ]
    ),
    .executableTarget(
      name: "KoalaF08",
      dependencies: [
        "KoalaF08Core",
        .product(name: "KoalaF02Core", package: "F02"),
        .product(name: "KoalaF06Core", package: "F06"),
      ]
    ),
    .testTarget(
      name: "KoalaF08CoreTests",
      dependencies: [
        "KoalaF08Core",
        .product(name: "Containerization", package: "containerization"),
      ]),
  ]
)
