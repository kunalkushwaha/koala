// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "KoalaF03",
  platforms: [.macOS(.v26)],
  products: [
    .executable(name: "koala-f03", targets: ["KoalaF03"])
  ],
  dependencies: [
    .package(path: "../F02")
  ],
  targets: [
    .target(
      name: "KoalaF03Core",
      dependencies: [
        .product(name: "KoalaF02Core", package: "F02")
      ]
    ),
    .executableTarget(
      name: "KoalaF03",
      dependencies: ["KoalaF03Core"]
    ),
    .testTarget(
      name: "KoalaF03CoreTests",
      dependencies: ["KoalaF03Core"]
    ),
  ]
)
