// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "KoalaF05",
  platforms: [.macOS(.v26)],
  products: [.executable(name: "koala-f05", targets: ["KoalaF05"])],
  dependencies: [.package(path: "../F02")],
  targets: [
    .target(
      name: "KoalaF05Core",
      dependencies: [.product(name: "KoalaF02Core", package: "F02")]
    ),
    .executableTarget(
      name: "KoalaF05",
      dependencies: ["KoalaF05Core", .product(name: "KoalaF02Core", package: "F02")]
    ),
    .testTarget(
      name: "KoalaF05CoreTests",
      dependencies: ["KoalaF05Core", .product(name: "KoalaF02Core", package: "F02")]
    ),
  ]
)
