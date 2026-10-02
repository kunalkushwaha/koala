// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "KoalaF09",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "koala-f09", targets: ["KoalaF09"])
  ],
  dependencies: [
    .package(path: "../F02"),
    .package(path: "../F06"),
  ],
  targets: [
    .target(
      name: "KoalaF09Core",
      dependencies: [
        .product(name: "KoalaF02Core", package: "F02"),
        .product(name: "KoalaF06Core", package: "F06"),
      ]
    ),
    .executableTarget(name: "KoalaF09", dependencies: ["KoalaF09Core"]),
    .testTarget(name: "KoalaF09CoreTests", dependencies: ["KoalaF09Core"]),
  ]
)
