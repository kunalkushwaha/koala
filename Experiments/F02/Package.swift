// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "KoalaF02",
  platforms: [.macOS(.v26)],
  products: [
    .library(name: "KoalaF02Core", targets: ["KoalaF02Core"]),
    .executable(name: "koala-f02", targets: ["KoalaF02"]),
  ],
  dependencies: [
    .package(
      url: "https://github.com/apple/containerization.git",
      exact: "0.47.0"
    ),
    .package(
      url: "https://github.com/apple/swift-system.git",
      exact: "1.6.4"
    ),
    .package(
      url: "https://github.com/apple/swift-nio.git",
      exact: "2.103.0"
    ),
  ],
  targets: [
    .target(
      name: "KoalaF02Core",
      dependencies: [
        .product(name: "Containerization", package: "containerization"),
        .product(name: "ContainerizationEXT4", package: "containerization"),
        .product(name: "ContainerizationExtras", package: "containerization"),
        .product(name: "ContainerizationOCI", package: "containerization"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "SystemPackage", package: "swift-system"),
      ]
    ),
    .executableTarget(
      name: "KoalaF02",
      dependencies: ["KoalaF02Core"]
    ),
    .testTarget(
      name: "KoalaF02CoreTests",
      dependencies: [
        "KoalaF02Core",
        .product(name: "Containerization", package: "containerization"),
        .product(name: "ContainerizationExtras", package: "containerization"),
      ]
    ),
  ]
)
