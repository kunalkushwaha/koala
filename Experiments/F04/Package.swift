// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "KoalaF04",
  platforms: [.macOS(.v26)],
  products: [.executable(name: "koala-f04", targets: ["KoalaF04"])],
  dependencies: [.package(path: "../F02")],
  targets: [
    .target(name: "KoalaF04Core"),
    .executableTarget(
      name: "KoalaF04",
      dependencies: [
        "KoalaF04Core",
        .product(name: "KoalaF02Core", package: "F02"),
      ]
    ),
    .testTarget(name: "KoalaF04CoreTests", dependencies: ["KoalaF04Core"]),
  ]
)
