// swift-tools-version: 6.2
// L02B (ADR 0006): drives containerization's CHVirtualMachineManager the way
// Koala's worker drives VZ, to test Koala's lean guest contract on KVM.
import PackageDescription

let package = Package(
    name: "LeanHarness",
    platforms: [.macOS("26.0")],
    dependencies: [
        // Koala's pin (Package.resolved): containerization 0.47.0.
        .package(url: "https://github.com/apple/containerization.git", exact: "0.47.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.2"),
    ],
    targets: [
        .executableTarget(
            name: "LeanHarness",
            dependencies: [
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]),
    ]
)
