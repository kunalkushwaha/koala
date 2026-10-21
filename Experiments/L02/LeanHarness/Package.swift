// swift-tools-version: 6.2
// L02B (ADR 0006): drives containerization's CHVirtualMachineManager the way
// Koala's worker drives VZ, to test Koala's lean guest contract on KVM.
import PackageDescription

let package = Package(
    name: "LeanHarness",
    platforms: [.macOS("26.0")],
    dependencies: [
        // containerization 0.47.0 plus two fixes (L02B1): stdio relay at exit (F1)
        // and the Cloud Hypervisor balloon (F2). Branch fixes/0.47.0 of the fork.
        .package(url: "https://github.com/kunalkushwaha/containerization.git",
                 revision: "bc78926a6eb90de13f3c1f96b85ba85230175c71"),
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
