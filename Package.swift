// swift-tools-version: 6.2

import PackageDescription

// L01A (ADR 0006): Linux has no SQLite3 module of its own, so the system
// library takes that name there; macOS keeps the SDK's module.
#if os(Linux)
let linuxSQLite: [Target.Dependency] = ["SQLite3"]
let linuxZlib: [Target.Dependency] = ["zlib"]
#else
let linuxSQLite: [Target.Dependency] = []
let linuxZlib: [Target.Dependency] = []
#endif

// L06C: the Linux registry transport. Conditioned, so macOS links none of it.
let linuxRegistryTransport: [Target.Dependency] = [
    .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: [.linux])),
    .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: [.linux])),
    .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: [.linux])),
    .product(name: "NIOSSL", package: "swift-nio-ssl", condition: .when(platforms: [.linux])),
]

let package = Package(
    name: "Koala",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "koala-harness", targets: ["KoalaHarness"]),
        .library(name: "KoalaCore", targets: ["KoalaCore"]),
        .library(name: "KoalaAPI", targets: ["KoalaAPI"]),
        .library(name: "KoalaConfiguration", targets: ["KoalaConfiguration"]),
        .library(name: "KoalaRuntimeBundle", targets: ["KoalaRuntimeBundle"]),
        .library(name: "KoalaSecrets", targets: ["KoalaSecrets"]),
        .library(name: "KoalaImage", targets: ["KoalaImage"]),
        .library(name: "KoalaStorage", targets: ["KoalaStorage"]),
        .library(name: "KoalaNetwork", targets: ["KoalaNetwork"]),
        .library(name: "KoalaWorker", targets: ["KoalaWorker"]),
        .library(name: "KoalaResources", targets: ["KoalaResources"]),
        .library(name: "KoalaManager", targets: ["KoalaManager"]),
        .library(name: "KoalaRuntime", targets: ["KoalaRuntime"]),
        .library(name: "KoalaRuntimeUpdate", targets: ["KoalaRuntimeUpdate"]),
        .library(name: "KoalaExecution", targets: ["KoalaExecution"]),
        .library(name: "KoalaJobs", targets: ["KoalaJobs"]),
        .library(name: "KoalaClient", targets: ["KoalaClient"]),
        .executable(name: "koala", targets: ["KoalaCLI"]),
        .executable(name: "koala-transfer", targets: ["KoalaTransferHelper"]),
        .executable(name: "koala-manager", targets: ["KoalaManagerDaemon"]),
        .executable(name: "koala-runtime", targets: ["KoalaRuntimeTool"]),
        .executable(name: "koala-confine", targets: ["KoalaConfine"]),
        .executable(name: "koala-state-fixture", targets: ["KoalaStateFixture"]),
        .executable(name: "koala-api-fixture", targets: ["KoalaAPIFixture"]),
        .executable(
            name: "koala-configuration-fixture",
            targets: ["KoalaConfigurationFixture"]),
        .executable(
            name: "koala-runtime-bundle-fixture",
            targets: ["KoalaRuntimeBundleFixture"]),
        .executable(name: "koala-secrets-fixture", targets: ["KoalaSecretsFixture"]),
        // S03A example and its test fixture; never part of the release payload.
        .executable(name: "koala-broker-example", targets: ["KoalaBrokerExample"]),
        // B01A1: the policy-driven credential broker.
        .executable(name: "koala-broker", targets: ["KoalaBrokerDaemon"]),
        .executable(name: "koala-broker-fixture", targets: ["KoalaBrokerFixture"]),
        .executable(name: "koala-broker-host-test", targets: ["KoalaBrokerHostTest"]),
        .executable(name: "koala-extractor-host-test", targets: ["KoalaExtractorHostTest"]),
        .executable(name: "koala-image-fixture", targets: ["KoalaImageFixture"]),
        .executable(name: "koala-image-extractor", targets: ["KoalaImageExtractor"]),
        .executable(name: "koala-storage-fixture", targets: ["KoalaStorageFixture"]),
        .executable(name: "koala-network-fixture", targets: ["KoalaNetworkFixture"]),
        .executable(name: "koala-worker-fixture", targets: ["KoalaWorkerFixture"]),
        .executable(name: "koala-resources-fixture", targets: ["KoalaResourcesFixture"]),
        .executable(name: "koala-log-spool-fixture", targets: ["KoalaLogSpoolFixture"]),
        .library(name: "KoalaLogs", targets: ["KoalaLogs"]),
        .executable(
            name: "koala-lifecycle-state-fixture",
            targets: ["KoalaLifecycleStateFixture"]),
        .executable(
            name: "koala-transfer-fixture",
            targets: ["KoalaTransferFixture"]),
        .executable(
            name: "koala-share-grant-fixture",
            targets: ["KoalaShareGrantFixture"]),
        .executable(
            name: "koala-manager-fixture",
            targets: ["KoalaManagerFixture"]),
        .executable(
            name: "koala-lifecycle-fixture",
            targets: ["KoalaLifecycleFixture"]),
        .executable(
            name: "koala-runtime-update-fixture",
            targets: ["KoalaRuntimeUpdateFixture"]),
        .executable(
            name: "koala-runtime-resolver-fixture",
            targets: ["KoalaRuntimeResolverFixture"]),
        .executable(
            name: "koala-execution-fixture",
            targets: ["KoalaExecutionFixture"]),
        .executable(
            name: "koala-guest-execution-fixture",
            targets: ["KoalaGuestExecutionFixture"]),
        .executable(
            name: "koala-guest-stream-fixture",
            targets: ["KoalaGuestStreamFixture"]),
        .executable(
            name: "koala-guest-transfer-fixture",
            targets: ["KoalaGuestTransferFixture"]),
        .executable(
            name: "koala-secret-delivery-fixture",
            targets: ["KoalaSecretDeliveryFixture"]),
        .executable(
            name: "koala-stream-fixture",
            targets: ["KoalaStreamFixture"]),
        .executable(
            name: "koala-cleanup-fixture",
            targets: ["KoalaCleanupFixture"]),
        .executable(
            name: "koala-job-ledger-fixture",
            targets: ["KoalaJobLedgerFixture"]),
        .executable(
            name: "koala-job-identity-fixture",
            targets: ["KoalaJobIdentityFixture"]),
        .executable(
            name: "koala-job-backend-fixture",
            targets: ["KoalaJobBackendFixture"]),
        .executable(
            name: "koala-job-root-fixture",
            targets: ["KoalaJobRootFixture"]),
        .executable(
            name: "koala-catalog-root-fixture",
            targets: ["KoalaCatalogRootFixture"]),
        .executable(
            name: "koala-volume-binding-fixture",
            targets: ["KoalaVolumeBindingFixture"]),
        .executable(
            name: "koala-job-volume-success-fixture",
            targets: ["KoalaJobVolumeSuccessFixture"]),
    ],
    dependencies: [
        // L07B: containerization 0.47.0 with L02B1's fixes (stdio relay, balloon,
        // sparse ext4 reads, vhost-user NetConfig; L07G4: the VM stops when
        // cloud-hypervisor exits; L08B: the root overlay with xino=on; L08C5: stdio
        // vsock listeners bound per stream), each reported upstream but the
        // xino one (Koala's guest agent needs it). The
        // guest agent stays 0.47.0's (GuestAdapter.commit).
        .package(url: "https://github.com/kunalkushwaha/containerization.git",
                 revision: "cb75d7a01338a3019ef2affff4ad0213b2ca26aa"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.103.0"),
        .package(url: "https://github.com/apple/swift-system.git", exact: "1.6.4"),
        // L01A: the resolved transitive version; Crypto re-exports CryptoKit on Apple platforms.
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.2"),
        // L06C: the Linux registry transport (TLS with a pin callback) and its
        // test registry's certificate; the versions containerization resolves.
        .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.37.5"),
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.21.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.7.3"),
    ],
    targets: [
        // L01A: host calls that differ between Darwin and Linux.
        .target(name: "CKoalaSystem"),
        .target(name: "KoalaSystem", dependencies: ["CKoalaSystem"]),
        // L04B1: KoalaSystemTests runs this fixture to test verifyConfined.
        .executableTarget(name: "KoalaConfinementProbe", dependencies: ["KoalaSystem", "CKoalaSystem"]),
        // L07E2: the per-VM confinement of cloud-hypervisor and virtiofsd (C).
        .executableTarget(name: "KoalaConfine", dependencies: ["CKoalaSystem"]),
        .testTarget(name: "KoalaSystemTests", dependencies: ["KoalaSystem", "KoalaConfinementProbe", "KoalaSecretFiles", "KoalaConfine"]),
        .target(
            name: "KoalaCore",
            dependencies: ["KoalaSystem", .product(name: "Crypto", package: "swift-crypto")] + linuxSQLite,
            // R02K: the migrations are compiled in (StateMigrations.swift,
            // generated from these files), so no binary needs a resource bundle.
            exclude: ["Resources"]
        ),
        .target(
            name: "KoalaLogs",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "KoalaLogsTests",
            dependencies: ["KoalaLogs", "KoalaCore", "KoalaAPI", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .executableTarget(
            name: "KoalaLogSpoolFixture",
            dependencies: ["KoalaLogs", "KoalaCore"]
        ),
        .target(
            name: "KoalaAPI",
            dependencies: [
                "KoalaCore", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
            ]
        ),
        .target(
            name: "KoalaConfiguration",
            dependencies: ["KoalaCore", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .target(
            name: "KoalaRuntimeBundle",
            dependencies: ["KoalaCore", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .target(
            name: "KoalaRelease",
            dependencies: [
                "KoalaAPI", "KoalaCore", "KoalaImage", "KoalaRuntimeBundle", "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            // L05A: zlib's raw DEFLATE and the NIO registry transport on Linux.
            ] + linuxZlib + linuxRegistryTransport,
            linkerSettings: [.linkedFramework("Security")]
        ),
        .executableTarget(
            name: "KoalaRuntimeTool",
            dependencies: ["KoalaRelease"]
        ),
        .target(
            name: "KoalaInstall",
            dependencies: [
                "KoalaRelease", "KoalaCore", "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                // L06F1: the session bus (Secret Service) for readiness checks.
                .target(name: "CKoalaSystem", condition: .when(platforms: [.linux])),
                // L06F2: a purge clears Koala's keyring items.
                .target(name: "CKoalaSecretService", condition: .when(platforms: [.linux])),
            ],
            linkerSettings: [.linkedFramework("Security")]
        ),
        // L06D1: the encrypted owner-only secret files (Linux's store without
        // a Secret Service); shared by secrets, registry logins and the broker.
        // L06D3b: Linux's HTTP client parts (TLS trust and pinning, a blocking
        // exchange), shared by the registry transport and the broker's relay.
        .target(
            name: "KoalaHTTPClient",
            dependencies: [.product(name: "Crypto", package: "swift-crypto")] + linuxRegistryTransport
        ),
        // L06E: emits logind's sleep signal on a private bus (tests only).
        .target(name: "CKoalaTestSupport", linkerSettings: [.linkedLibrary("dl", .when(platforms: [.linux]))]),
        // L06C, L06D3b: a real HTTP(S) server for the Linux HTTP clients' tests.
        // Test support only; no product depends on it.
        .target(
            name: "KoalaTestSupport",
            dependencies: [.product(name: "Crypto", package: "swift-crypto")] + linuxRegistryTransport + [
                .product(name: "X509", package: "swift-certificates", condition: .when(platforms: [.linux])),
                .product(name: "SwiftASN1", package: "swift-asn1", condition: .when(platforms: [.linux])),
            ]
        ),
        // L06D2: the Secret Service through libsecret, loaded at run time.
        .target(name: "CKoalaSecretService", linkerSettings: [.linkedLibrary("dl", .when(platforms: [.linux]))]),
        .target(
            name: "KoalaSecretFiles",
            dependencies: ["CKoalaSecretService", "KoalaAPI", "KoalaSystem",
                           .product(name: "Crypto", package: "swift-crypto")]
        ),
        .target(
            name: "KoalaSecrets",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaSecretFiles"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .target(
            name: "KoalaImage",
            dependencies: [
                "KoalaAPI", "KoalaCore", "KoalaSecretFiles", "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ContainerizationArchive", package: "containerization"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ] + linuxZlib + linuxRegistryTransport
                + [.target(name: "KoalaHTTPClient", condition: .when(platforms: [.linux]))],
            linkerSettings: [.linkedFramework("Security"), .linkedLibrary("z")]
        ),
        .target(
            name: "KoalaStorage",
            dependencies: [
                "KoalaAPI", "KoalaCore", "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]
        ),
        .target(name: "KoalaSandboxSupport"),
        .target(
            name: "KoalaTransferHost",
            dependencies: ["KoalaCore", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .target(
            name: "KoalaTransfer",
            dependencies: [
                "KoalaAPI", "KoalaCore", "KoalaManager", "KoalaSystem", "KoalaTransferHost", "KoalaWorker",
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
        .executableTarget(
            name: "KoalaTransferHelper",
            path: "Experiments/F08/Guest",
            exclude: [
                "Dockerfile", "containerd.toml", "daemon.json", "koala-agent-wrapper",
                "koala-exec-status.c", "koala-guest-agent.service", "koala-host-exec.c",
                "koala-host-exec.service", "koala-network.service", "koala-sample.service",
                "koala-subreaper.c", "resolv.conf", "var-lib-containerd.mount", "var-lib-docker.mount",
            ],
            sources: ["koala-transfer.c"]
        ),
        .executableTarget(
            name: "KoalaTransferFixture",
            dependencies: ["KoalaTransfer", "KoalaCore"]
        ),
        .target(
            name: "KoalaNetwork",
            dependencies: [
                "KoalaBroker", "KoalaConfiguration", "KoalaCore", "KoalaSandboxSupport", "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                // L06E: rtnetlink routes and logind's sleep signal on Linux.
                .target(name: "CKoalaSystem", condition: .when(platforms: [.linux])),
                // L06G2: the HTTPS proxy settings, for the broker's port rule.
                .target(name: "KoalaHTTPClient", condition: .when(platforms: [.linux])),
            ]
        ),
        .target(
            name: "KoalaWorker",
            dependencies: [
                "KoalaAPI", "KoalaCore", "KoalaNetwork", "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Containerization", package: "containerization"),
                .product(name: "ContainerizationExtras", package: "containerization"),
                // L07D: Cloud Hypervisor's VM configuration (the balloon, the root disk).
                .product(name: "CloudHypervisor", package: "containerization",
                         condition: .when(platforms: [.linux])),
            ],
            linkerSettings: [.linkedFramework("Virtualization")]
        ),
        .target(
            name: "KoalaResources",
            dependencies: ["KoalaCore"]
        ),
        .target(
            name: "KoalaManager",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaResources", "KoalaSystem", "KoalaWorker"]
        ),
        .target(
            name: "KoalaRuntime",
            dependencies: [
                "KoalaCore", "KoalaManager", "KoalaResources", "KoalaRuntimeBundle",
                "KoalaSandboxSupport", "KoalaStorage", "KoalaSystem", "KoalaWorker",
                .product(name: "Crypto", package: "swift-crypto"),
            ],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("Security")]
        ),
        .target(
            name: "KoalaClient",
            dependencies: [
                "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOWebSocket", package: "swift-nio"),
            ],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .executableTarget(
            name: "KoalaManagerDaemon",
            dependencies: [
                "KoalaSystem",
                "KoalaAPI", "KoalaBroker", "KoalaClient", "KoalaConfiguration", "KoalaCore", "KoalaExecution",
                "KoalaImage", "KoalaJobs", "KoalaLogs", "KoalaManager", "KoalaNetwork", "KoalaResources",
                "KoalaRuntime", "KoalaRuntimeBundle", "KoalaRuntimeUpdate", "KoalaSecrets", "KoalaStorage",
                "KoalaTransfer", "KoalaWorker",
            ]
        ),
        .executableTarget(
            name: "KoalaCLI",
            dependencies: [
                "KoalaBroker", "KoalaClient", "KoalaConfiguration", "KoalaCore", "KoalaInstall", "KoalaSystem",
                "KoalaTransferHost",
                // C66: `koala template update`'s https fetch on Linux.
                .target(name: "KoalaHTTPClient", condition: .when(platforms: [.linux])),
            ]
        ),
        .target(
            name: "KoalaRuntimeUpdate",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaRuntimeBundle", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .target(
            name: "KoalaExecution",
            dependencies: [
                "KoalaSystem", .product(name: "Crypto", package: "swift-crypto"),
                "KoalaAPI", "KoalaConfiguration", "KoalaCore", "KoalaImage",
                "KoalaLogs", "KoalaManager", "KoalaWorker",
            ]
        ),
        .target(
            name: "KoalaJobs",
            dependencies: [
                "KoalaSystem", .product(name: "Crypto", package: "swift-crypto"),
                "KoalaAPI", "KoalaConfiguration", "KoalaCore", "KoalaImage",
                "KoalaExecution", "KoalaManager", "KoalaNetwork", "KoalaResources", "KoalaRuntime",
                "KoalaRuntimeBundle", "KoalaStorage",
            ]
        ),
        .executableTarget(
            name: "KoalaHarness",
            path: "Sources/KoalaHarness"
        ),
        .executableTarget(
            name: "KoalaStateFixture",
            dependencies: ["KoalaCore"]
        ),
        .executableTarget(
            name: "KoalaAPIFixture",
            dependencies: ["KoalaAPI", "KoalaCore"]
        ),
        .executableTarget(
            name: "KoalaConfigurationFixture",
            dependencies: ["KoalaConfiguration"]
        ),
        .executableTarget(
            name: "KoalaRuntimeBundleFixture",
            dependencies: ["KoalaRuntimeBundle"]
        ),
        .executableTarget(
            name: "KoalaSecretsFixture",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaSecrets"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .target(
            name: "KoalaBroker",
            dependencies: [
                "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                // L01B3: RSA for GitHub App JWTs on Linux; Darwin uses SecKey.
                .product(name: "_CryptoExtras", package: "swift-crypto", condition: .when(platforms: [.linux])),
                // L06D3a: the broker's own encrypted credential files on Linux.
                .target(name: "KoalaSecretFiles", condition: .when(platforms: [.linux])),
                // L06D3b: the upstream relay and GitHub App minting on Linux.
                .target(name: "KoalaHTTPClient", condition: .when(platforms: [.linux])),
            ],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .executableTarget(
            name: "KoalaBrokerDaemon",
            dependencies: ["KoalaBroker", "KoalaSystem"]
        ),
        .testTarget(
            name: "KoalaBrokerTests",
            dependencies: [
                "KoalaBroker", "KoalaConfiguration", "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "_CryptoExtras", package: "swift-crypto", condition: .when(platforms: [.linux])),
                // L06D3b: a real upstream for the relay's Linux tests.
                .target(name: "KoalaTestSupport", condition: .when(platforms: [.linux])),
                .target(name: "KoalaHTTPClient", condition: .when(platforms: [.linux])),
            ]
        ),
        .executableTarget(
            name: "KoalaBrokerExample",
            // L08D4: on Linux the credential is a private file (no Keychain).
            linkerSettings: [.linkedFramework("Security", .when(platforms: [.macOS]))]
        ),
        // L08E3: S04's orphan check's extractor on Linux (test only, never packaged).
        .executableTarget(
            name: "KoalaExtractorHostTest",
            dependencies: ["KoalaImage", "KoalaSystem"]
        ),
        // L08D6: B01A1's broker on Linux (test only, never packaged).
        .executableTarget(
            name: "KoalaBrokerHostTest",
            dependencies: ["KoalaBroker", "KoalaNetwork", "KoalaSystem"]
        ),
        .executableTarget(
            name: "KoalaBrokerFixture",
            // L08D4: on Linux the credential is a private file (no Keychain).
            linkerSettings: [.linkedFramework("Security", .when(platforms: [.macOS]))]
        ),
        .executableTarget(
            name: "KoalaImageFixture",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaImage"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .executableTarget(
            name: "KoalaImageExtractor",
            dependencies: ["KoalaCore", "KoalaImage", "KoalaSystem"]
        ),
        .executableTarget(
            name: "KoalaStorageFixture",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaStorage"]
        ),
        .executableTarget(
            name: "KoalaNetworkFixture",
            dependencies: ["KoalaNetwork", "KoalaConfiguration",
                           .target(name: "KoalaSandboxSupport", condition: .when(platforms: [.macOS]))]
        ),
        .executableTarget(
            name: "KoalaWorkerFixture",
            dependencies: ["KoalaWorker"]
        ),
        .executableTarget(
            name: "KoalaResourcesFixture",
            dependencies: ["KoalaCore", "KoalaResources"]
        ),
        .executableTarget(
            name: "KoalaShareGrantFixture",
            dependencies: ["KoalaCore", "KoalaManager", "KoalaResources", "KoalaWorker"]
        ),
        .executableTarget(
            name: "KoalaLifecycleStateFixture",
            dependencies: ["KoalaCore"]
        ),
        .executableTarget(
            name: "KoalaManagerFixture",
            dependencies: ["KoalaCore", "KoalaManager", "KoalaResources", "KoalaWorker"]
        ),
        .executableTarget(
            name: "KoalaLifecycleFixture",
            dependencies: [
                "KoalaCore", "KoalaManager", "KoalaResources", "KoalaRuntime", "KoalaWorker",
            ]
        ),
        .executableTarget(
            name: "KoalaRuntimeUpdateFixture",
            dependencies: [
                "KoalaAPI", "KoalaCore", "KoalaRuntimeBundle", "KoalaRuntimeUpdate",
            ]
        ),
        .executableTarget(
            name: "KoalaRuntimeResolverFixture",
            dependencies: [
                "KoalaCore", "KoalaManager", "KoalaRuntime", "KoalaRuntimeBundle",
                "KoalaRuntimeUpdate", "KoalaStorage", "KoalaWorker",
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]
        ),
        .executableTarget(
            name: "KoalaExecutionFixture",
            dependencies: ["KoalaCore"]
        ),
        .executableTarget(
            name: "KoalaGuestExecutionFixture",
            dependencies: [
                "KoalaWorker",
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]
        ),
        .executableTarget(
            name: "KoalaSecretDeliveryFixture",
            dependencies: [
                "KoalaConfiguration", "KoalaCore", "KoalaExecution", "KoalaImage", "KoalaManager",
                "KoalaNetwork", "KoalaResources", "KoalaRuntime", "KoalaSecrets", "KoalaWorker",
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]
        ),
        .executableTarget(
            name: "KoalaGuestTransferFixture",
            dependencies: [
                "KoalaAPI", "KoalaCore", "KoalaTransfer", "KoalaWorker",
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]
        ),
        .executableTarget(
            name: "KoalaGuestStreamFixture",
            dependencies: [
                "KoalaAPI", "KoalaManager", "KoalaWorker",
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]
        ),
        .executableTarget(
            name: "KoalaStreamFixture",
            dependencies: ["KoalaWorker"]
        ),
        .executableTarget(
            name: "KoalaCleanupFixture",
            dependencies: ["KoalaCore", "KoalaRuntime", "KoalaStorage"]
        ),
        .executableTarget(
            name: "KoalaJobLedgerFixture",
            dependencies: ["KoalaCore"]
        ),
        .executableTarget(
            name: "KoalaJobIdentityFixture",
            dependencies: [
                "KoalaConfiguration", "KoalaCore", "KoalaExecution",
                "KoalaManager", "KoalaWorker",
            ]
        ),
        .executableTarget(
            name: "KoalaJobBackendFixture",
            dependencies: ["KoalaConfiguration", "KoalaCore", "KoalaJobs"]
        ),
        .executableTarget(
            name: "KoalaJobRootFixture",
            dependencies: [
                "KoalaConfiguration", "KoalaCore", "KoalaExecution", "KoalaManager",
                "KoalaResources", "KoalaRuntime", "KoalaRuntimeBundle", "KoalaStorage",
                "KoalaWorker",
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]
        ),
        .executableTarget(
            name: "KoalaCatalogRootFixture",
            dependencies: [
                "KoalaConfiguration", "KoalaCore", "KoalaJobs", "KoalaRuntime",
                "KoalaRuntimeBundle", "KoalaStorage",
            ]
        ),
        .executableTarget(
            name: "KoalaVolumeBindingFixture",
            dependencies: [
                "KoalaConfiguration", "KoalaCore", "KoalaJobs", "KoalaManager",
                "KoalaRuntime", "KoalaRuntimeBundle", "KoalaStorage", "KoalaWorker",
            ]
        ),
        .executableTarget(
            name: "KoalaJobVolumeSuccessFixture",
            dependencies: [
                "KoalaAPI", "KoalaConfiguration", "KoalaCore", "KoalaExecution", "KoalaImage",
                "KoalaJobs", "KoalaManager", "KoalaResources", "KoalaRuntime",
                "KoalaRuntimeBundle", "KoalaSandboxSupport", "KoalaStorage", "KoalaWorker",
                .product(name: "ContainerizationEXT4", package: "containerization"),
                .product(name: "SystemPackage", package: "swift-system"),
            ]
        ),
        .testTarget(
            name: "KoalaHarnessTests",
            dependencies: ["KoalaHarness"],
            path: "Tests/KoalaHarnessTests"
        ),
        .testTarget(
            name: "KoalaTransferTests",
            dependencies: ["KoalaTransfer", "KoalaTransferHost", "KoalaCore", "KoalaAPI", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "KoalaCoreTests",
            dependencies: ["KoalaCore", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "KoalaClientTests",
            dependencies: ["KoalaSystem", "KoalaClient", "KoalaAPI", "KoalaConfiguration",
                           .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "KoalaAPITests",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto"),
                           .product(name: "NIOCore", package: "swift-nio"),
                           .product(name: "NIOPosix", package: "swift-nio")]
        ),
        .testTarget(
            name: "KoalaConfigurationTests",
            dependencies: ["KoalaConfiguration", "KoalaCore", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "KoalaInstallTests",
            dependencies: ["KoalaInstall", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "KoalaReleaseTests",
            dependencies: ["KoalaConfiguration", "KoalaCore", "KoalaImage", "KoalaRelease", "KoalaRuntimeBundle", "KoalaSystem",
                           .product(name: "Crypto", package: "swift-crypto")] + linuxRegistryTransport + [
                // L05A: the test registry (KoalaTestSupport).
                .target(name: "KoalaTestSupport", condition: .when(platforms: [.linux])),
            ],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .testTarget(
            name: "KoalaRuntimeBundleTests",
            dependencies: ["KoalaCore", "KoalaRuntimeBundle", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "KoalaSecretsTests",
            dependencies: ["KoalaAPI", "KoalaImage", "KoalaSecretFiles", "KoalaSecrets"],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .testTarget(
            name: "KoalaImageTests",
            // L04B2: the real extractor, for the confinement tests.
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaImage", "KoalaImageExtractor",
                           .product(name: "Crypto", package: "swift-crypto")] + linuxRegistryTransport + [
                // L06C: the test registry (KoalaTestSupport).
                .target(name: "KoalaTestSupport", condition: .when(platforms: [.linux])),
                // L06G2: the proxy settings.
                .target(name: "KoalaHTTPClient", condition: .when(platforms: [.linux])),
            ],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .testTarget(
            name: "KoalaStorageTests",
            dependencies: ["KoalaSystem", "KoalaAPI", "KoalaCore", "KoalaStorage", .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "KoalaNetworkTests",
            // L04B4: the real broker, for its confinement tests.
            dependencies: ["KoalaNetwork", "KoalaConfiguration", "KoalaSystem", "KoalaBrokerDaemon", "KoalaBroker",
                           // L06D3b: a real upstream for the confined broker's relay.
                           .target(name: "KoalaTestSupport", condition: .when(platforms: [.linux])),
                           // L06E: logind's sleep signal on a private bus.
                           .target(name: "CKoalaTestSupport", condition: .when(platforms: [.linux])),
                           .target(name: "CKoalaSystem", condition: .when(platforms: [.linux]))]
        ),
        .testTarget(
            name: "KoalaWorkerTests",
            dependencies: ["KoalaSystem", "KoalaWorker"]
        ),
        .testTarget(
            // S02A1: decoder fuzz targets, corpus replay and campaigns.
            name: "KoalaFuzzTests",
            dependencies: ["KoalaAPI", "KoalaBroker", "KoalaConfiguration", "KoalaCore", "KoalaExecution", "KoalaImage",
                           "KoalaInstall", "KoalaLogs", "KoalaManager", "KoalaNetwork", "KoalaRelease",
                           "KoalaRuntimeBundle", "KoalaTransferHost", "KoalaWorker",
                           // L08G: CryptoKit's API on Linux.
                           .product(name: "Crypto", package: "swift-crypto",
                                    condition: .when(platforms: [.linux]))]
        ),
        .testTarget(
            name: "KoalaResourcesTests",
            dependencies: ["KoalaSystem", "KoalaCore", "KoalaResources"]
        ),
        .testTarget(
            name: "KoalaLifecycleStateTests",
            dependencies: ["KoalaCore"]
        ),
        .testTarget(
            name: "KoalaManagerTests",
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaManager", "KoalaSystem", "KoalaWorker"]
        ),
        .testTarget(
            name: "KoalaRuntimeTests",
            dependencies: [
                "KoalaCore", "KoalaManager", "KoalaNetwork", "KoalaRuntime", "KoalaRuntimeBundle",
                "KoalaStorage", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto"), "KoalaWorker",
            ]
        ),
        .testTarget(
            name: "KoalaRuntimeUpdateTests",
            // L05D: KoalaRelease imports real releases for the update test.
            dependencies: ["KoalaAPI", "KoalaCore", "KoalaRelease", "KoalaRuntimeBundle", "KoalaRuntimeUpdate", "KoalaSystem",
                           .product(name: "Crypto", package: "swift-crypto")]
        ),
        .testTarget(
            name: "KoalaExecutionTests",
            dependencies: [
                "KoalaAPI", "KoalaConfiguration", "KoalaCore", "KoalaExecution", "KoalaSystem", .product(name: "Crypto", package: "swift-crypto"),
                "KoalaImage", "KoalaManager", "KoalaResources", "KoalaTransfer", "KoalaWorker",
            ]
        ),
        .testTarget(
            name: "KoalaJobsTests",
            dependencies: [
                "KoalaAPI", "KoalaConfiguration", "KoalaCore", "KoalaImage",
                "KoalaJobs", "KoalaRuntimeBundle", "KoalaSystem",
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        ),
    ]
)

#if os(Linux)
// L01 (ADR 0006): on Linux the package holds only the ported targets, so an
// unported module is a build error rather than a runtime stub. Each L01 child
// extends this list.
let linuxPortedTargets: Set<String> = [
    // L08B: W09A3's secret check, against the file store (only `check` on Linux).
    "KoalaSecretsFixture", "koala-secrets-fixture",
    "CKoalaSystem", "KoalaSystem", "KoalaSystemTests", "SQLite3",
    "KoalaConfinementProbe",  // L04B1
    // L08D4: S03's example broker and its fixture, with a file credential.
    "KoalaBrokerExample", "koala-broker-example", "KoalaBrokerFixture", "koala-broker-fixture",
    "KoalaBrokerHostTest", "koala-broker-host-test",  // L08D6
    "KoalaExtractorHostTest", "koala-extractor-host-test",  // L08E3
    "KoalaFuzzTests",  // L08G: S02A's trust-boundary fuzzing on Linux
    "KoalaCore", "KoalaCoreTests",
    "KoalaAPI", "KoalaAPITests",
    "KoalaLogs", "KoalaLogsTests",
    "KoalaConfiguration", "KoalaConfigurationTests",
    "KoalaRuntimeBundle", "KoalaRuntimeBundleTests",
    "KoalaRuntimeUpdate", "KoalaRuntimeUpdateTests",
    "KoalaTransferHost",
    // L01B1
    "KoalaStorage", "KoalaStorageTests",
    "KoalaResources", "KoalaResourcesTests",
    "KoalaSecrets",
    "KoalaClient", "KoalaClientTests",
    // L01B2
    "KoalaImage", "KoalaImageTests", "KoalaSecretsTests", "zlib",
    // L01B3
    "KoalaBroker", "KoalaBrokerTests",
    // L01B4
    "KoalaNetwork", "KoalaNetworkTests",
    // L08C3: the network fixture (S01A2, S01B1, S01C1)
    "KoalaNetworkFixture", "koala-network-fixture",
    // L01C1
    "KoalaWorker", "KoalaWorkerTests", "KoalaManager", "KoalaManagerTests",
    // L01C2
    "KoalaRuntime", "KoalaRuntimeTests", "KoalaExecution", "KoalaExecutionTests",
    "KoalaTransfer", "KoalaTransferTests",
    // L01C3
    "KoalaJobs", "KoalaJobsTests", "KoalaInstall", "KoalaInstallTests",
    // L01C4: the executables (target, then product name)
    "KoalaCLI", "koala", "KoalaBrokerDaemon", "koala-broker",
    "KoalaImageExtractor", "koala-image-extractor", "KoalaTransferHelper", "koala-transfer",
    // L01C5
    "KoalaManagerDaemon", "koala-manager",
    // L06D1, L06D2
    "KoalaSecretFiles", "CKoalaSecretService",
    // L06D3b
    "KoalaHTTPClient", "KoalaTestSupport",
    // L06E
    "CKoalaTestSupport",
    // L07E2
    "KoalaConfine", "koala-confine",
    // L05A: the maintainer's release tool
    "KoalaRelease", "KoalaReleaseTests", "KoalaRuntimeTool", "koala-runtime",
]
// L01B1: macOS-only implementations (Keychain, launchd, Mach and dispatch
// samplers) do not exist on Linux; their Linux adapters are L06.
let linuxExcludedSources: [String: [String]] = [
    "KoalaResources": ["DarwinResourceSampler.swift", "MemoryPressureMonitor.swift"],
    "KoalaSecrets": ["KeychainNamedSecretStore.swift"],
    "KoalaClient": ["KoalaServiceController.swift"],
    // L01B2: the Keychain store, and the URLSession streaming that Linux
    // Foundation lacks (registry access refuses on Linux until L06).
    "KoalaImage": ["KeychainCredentialStore.swift", "BoundedHTTP.swift"],
    // L01B3: the broker's Keychain methods (BrokerCredentialLinux.swift refuses).
    "KoalaBroker": ["BrokerCredentialKeychain.swift"],
    // L01B4, L06E: Darwin route parsing and IOKit power notifications (Linux:
    // rtnetlink and logind, HostRoutesLinux.swift and HostRouteMonitor.swift).
    "KoalaNetwork": ["HostRoutesDarwin.swift", "PowerNotificationsDarwin.swift"],
    // L07D: the VZ machine (Linux: CHWorkerMachine.swift).
    "KoalaWorker": ["VZWorkerMachine.swift"],
    // L01C2: the IOKit power observer, and code-signature and proc_pidinfo
    // process checks (Linux: L06).
    "KoalaRuntime": ["HostPowerObserverDarwin.swift", "ProcessIdentity.swift"],
    // L01C3: the macOS InstallTools (KoalaRelease pulls, Keychain listing).
    "KoalaInstall": ["SystemTools.swift"],
    // L05A: the macOS keychain-backed pin test (Linux: ReleaseRegistryLinuxTests).
    "KoalaReleaseTests": ["PinnedTLSTests.swift"],
]
// L01B4: macOS-only targets that a ported target names; only these are
// dropped, so any other unported dependency is still a build error.
let linuxDroppedDependencies: Set<String> = ["KoalaSandboxSupport"]
for target in package.targets {
    target.exclude += linuxExcludedSources[target.name] ?? []
    target.dependencies.removeAll { dependency in
        switch dependency {
        case .targetItem(let name, _), .byNameItem(let name, _): linuxDroppedDependencies.contains(name)
        default: false
        }
    }
}
package.targets.append(
    .systemLibrary(
        name: "SQLite3", path: "Sources/SQLite3Linux", pkgConfig: "sqlite3",
        providers: [.apt(["libsqlite3-dev"])]))
package.targets.append(
    .systemLibrary(
        name: "zlib", path: "Sources/ZlibLinux", pkgConfig: "zlib",
        providers: [.apt(["zlib1g-dev"])]))
package.targets = package.targets.filter { linuxPortedTargets.contains($0.name) }
// Library products carry their target's name; an executable product joins by
// adding its product name here when its targets are ported.
package.products = package.products.filter { linuxPortedTargets.contains($0.name) }
#endif
