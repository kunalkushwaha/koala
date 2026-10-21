// swift-tools-version: 6.2
// L02B (ADR 0006): drives containerization's CHVirtualMachineManager the way
// Koala's worker drives VZ, to test Koala's lean guest contract on KVM.
import PackageDescription

let package = Package(
    name: "LeanHarness",
    platforms: [.macOS("26.0")],
    dependencies: [
        // containerization 0.47.0 plus the fork's fixes (branch fixes/0.47.0):
        // stdio relay at exit and the balloon (L02B1), sparse ext4 reads (L02C3),
        // vhost-user NetConfig fields (L03A).
        .package(url: "https://github.com/kunalkushwaha/containerization.git",
                 revision: "4a9b36131abd4267e10897ec6e3dba121b3e1e82"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.2"),
    ],
    targets: [
        .executableTarget(
            name: "LeanHarness",
            dependencies: [
                .product(name: "CloudHypervisor", package: "containerization"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]),
        // L03B: F06's guest-root policy suite on Linux.
        .executableTarget(
            name: "F06Linux",
            dependencies: [
                .product(name: "CloudHypervisor", package: "containerization"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
            ]),
        // L03A: guest networking through koala-net over vhost-user.
        .executableTarget(
            name: "NetHarness",
            dependencies: [
                .product(name: "CloudHypervisor", package: "containerization"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
            ]),
        // L02C3: the full (Docker) profile, as F08 drives it on VZ.
        .executableTarget(
            name: "FullHarness",
            dependencies: [
                .product(name: "CloudHypervisor", package: "containerization"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
            ]),
    ]
)
