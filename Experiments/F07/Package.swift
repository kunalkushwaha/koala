// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "KoalaF07",
  platforms: [.macOS(.v26)],
  products: [
    .library(name: "KoalaF07Core", targets: ["KoalaF07Core"]),
    .executable(name: "koala-f07", targets: ["KoalaF07"]),
  ],
  dependencies: [
    .package(path: "../F02"),
    .package(path: "../F06"),
    .package(url: "https://github.com/apple/containerization.git", exact: "0.47.0"),
  ],
  targets: [
    .target(
      name: "KoalaF07Core",
      dependencies: [
        .product(name: "KoalaF02Core", package: "F02"),
        .product(name: "KoalaF06Core", package: "F06"),
        .product(name: "Containerization", package: "containerization"),
      ]
    ),
    .executableTarget(
      name: "KoalaF07",
      dependencies: [
        "KoalaF07Core",
        .product(name: "KoalaF02Core", package: "F02"),
        .product(name: "KoalaF06Core", package: "F06"),
      ]
    ),
    .testTarget(name: "KoalaF07CoreTests", dependencies: ["KoalaF07Core"]),
  ]
)
