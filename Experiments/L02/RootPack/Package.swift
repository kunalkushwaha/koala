// swift-tools-version: 6.2
// L02C2 (ADR 0006): the full root's Linux packing step. The same
// ContainerizationEXT4 calls as F08's F08ArtifactBuilder.prepare (the
// ext4 packing), from containerization 0.47.0 as F08 pins it.
import PackageDescription

let package = Package(
    name: "RootPack",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/apple/containerization.git", exact: "0.47.0"),
        .package(url: "https://github.com/apple/swift-system.git", from: "1.4.0"),
    ],
    targets: [
        .executableTarget(
            name: "RootPack",
            dependencies: [
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]),
    ]
)
