import ContainerizationEXT4
import CryptoKit
import Darwin
import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaExecution
import KoalaImage
@_spi(Testing) import KoalaJobs
import KoalaManager
import KoalaResources
@_spi(Testing) import KoalaRuntime
import KoalaRuntimeBundle
import KoalaStorage
import KoalaWorker
import SystemPackage

private let mib: Int64 = 1_048_576
private let observedAt = "2026-10-04T00:00:00.000Z"
private let codeIdentifier = "dev.koala.job-volume-success-fixture"

private enum FixtureError: Error, CustomStringConvertible {
    case invalid(String)
    case timeout(String)

    var description: String {
        switch self {
        case .invalid(let value): "invalid fixture: \(value)"
        case .timeout(let value): "fixture timed out: \(value)"
        }
    }
}

private struct SignatureEnvelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private struct FixtureClock: JobOrchestrationClock {
    func now() -> Date { Date(timeIntervalSince1970: 2_000_000_000) }
    func sleep(until deadline: Date) async throws {}
}

private struct FixtureSample: HostResourceSampling {
    let device: UInt64
    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        HostResourceSample(
            sampledAt: Date(), physicalMemoryBytes: 32 * 1024 * mib,
            availableMemoryBytes: 30 * 1024 * mib, memoryPressure: pressure,
            filesystemCapacityBytes: 512 * 1024 * mib,
            filesystemAvailableBytes: 400 * 1024 * mib,
            filesystemDevice: device)
    }
}

private struct ReportingResolver: WorkerLaunchPlanResolving {
    let base: RuntimeBundleLaunchPlanResolver
    let errorURL: URL
    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        do { return try await base.resolve(request) }
        catch {
            try? Data("\(error)\n".utf8).write(to: errorURL, options: .atomic)
            throw error
        }
    }
}

private actor ReportingRuntime: WorkerRuntimeManaging {
    let base: ProductionWorkerRuntime
    let errorURL: URL

    init(base: ProductionWorkerRuntime, errorURL: URL) {
        self.base = base; self.errorURL = errorURL
    }

    func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle {
        do { return try await base.launch(request) }
        catch {
            try? Data("\(error)\n".utf8).write(to: errorURL, options: .atomic)
            throw error
        }
    }

    func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult {
        await base.locate(recovery)
    }
}

private actor PreparedImagePuller: ProductionJobImagePulling {
    let expectedReference: String
    let image: ResolvedImage
    let state: StateStore

    init(expectedReference: String, image: ResolvedImage, state: StateStore) {
        self.expectedReference = expectedReference; self.image = image; self.state = state
    }

    func pullForProductionJob(
        reference: String, operationID: String
    ) async throws -> ResolvedImage {
        guard reference == expectedReference else {
            throw FixtureError.invalid("unexpected prepared image reference")
        }
        guard let prepared = image.prepared else {
            throw FixtureError.invalid("prepared image absent")
        }
        try await state.addArtifactReference(
            digest: prepared.artifactDigest, ownerKind: .operation,
            ownerID: operationID)
        return image
    }
}

private struct VolumeReport: Codable {
    let diskID: String
    let name: String
    let path: String
    let destination: String
    let readOnly: Bool
    let fileIdentity: String
    let planIdentity: WorkerFileIdentity
    let state: String
    let attachments: Int
    let liveLeases: Int
    let exists: Bool
    let result: String?
    let resultAbsent: Bool
}

private struct CaseReport: Codable {
    let profile: String
    let scenario: String
    let operationID: String
    let vmID: String
    let runID: String
    let executionID: String
    let operationState: String
    let operationErrorCode: String?
    let checkpoint: String
    let resultJSON: String
    let vmState: String
    let cleanupState: String
    let executionState: String
    let executionReason: String?
    let executionExitCode: Int32?
    let executionSignal: Int32?
    let terminationConfirmed: Bool
    let privateDiskID: String
    let privateDiskState: String
    let privateDiskAbsent: Bool
    let launchPlanSchemaVersion: Int
    let planPath: String
    let bootstrapPath: String
    let journalPath: String
    let serialPath: String
    let volumes: [VolumeReport]
    let createOperationRetained: Bool
    let startOperationRetained: Bool
    let executionOperationRetained: Bool
    let jobOperationRetained: Bool
}

private struct FixtureReport: Codable {
    let schemaVersion: Int
    let stateDatabasePath: String
    let lean: CaseReport
    let full: CaseReport
}

private struct MatrixReport: Codable {
    let schemaVersion: Int
    let stateDatabasePath: String
    let cases: [CaseReport]
}

private enum JobScenario: String, CaseIterable {
    case success
    case nonzero
    case signal
    case startFailure = "start-failure"
    case deadline
    case cancellation

    static let terminalMatrix: [JobScenario] = [
        .nonzero, .signal, .startFailure, .deadline, .cancellation,
    ]
}

private struct VolumeInspection: Codable {
    let result: String?
    let readOnlyWriteStatus: Int?
}

private final class ArtifactFactory {
    let root: URL
    let f02: URL
    let f08: URL
    let busybox: URL
    let helper: URL
    let key = Curve25519.Signing.PrivateKey()
    let keyID = "w03c2c2b2a-evidence-key"
    let leanRuntimeDigest = "sha256:" + String(repeating: "8", count: 64)
    let fullRuntimeDigest = "sha256:" + String(repeating: "9", count: 64)
    let fullImageDigest = "sha256:" + String(repeating: "a", count: 64)
    let fullFamily = "f08-full-v1"
    var preparedImage: ResolvedImage!
    var catalogDigest = ""
    var fullRootDigest = ""

    init(root: URL, f02: URL, f08: URL, busybox: URL, helper: URL) throws {
        self.root = root; self.f02 = f02; self.f08 = f08
        self.busybox = busybox; self.helper = helper
        try Self.directory(root)
        try Self.directory(root.appendingPathComponent("bundles"))
        try Self.directory(root.appendingPathComponent("bundles/sha256"))
        try Self.directory(root.appendingPathComponent("catalogs"))
        try Self.directory(root.appendingPathComponent("catalogs/sha256"))
        try Self.directory(root.appendingPathComponent("prepared"))
        try Self.directory(root.appendingPathComponent("prepared/blobs"))
        try Self.directory(root.appendingPathComponent("prepared/blobs/sha256"))
        try publishLeanPreparedImage()
        _ = try publishRuntime(profile: .lean, digest: leanRuntimeDigest)
        let full = try publishRuntime(profile: .full, digest: fullRuntimeDigest)
        fullRootDigest = full.rootDigest!
        try publishCatalog(packageLockSHA256: full.packageLockSHA256!)
    }

    var trust: RuntimeTrustStore {
        get throws { try RuntimeTrustStore(keys: [keyID: key.publicKey.rawRepresentation]) }
    }

    func register(in state: StateStore) async throws {
        try await state.recordArtifact(ArtifactRecord(
            digest: leanRuntimeDigest, kind: "runtime-bundle",
            relativePath: "bundles/sha256/\(leanRuntimeDigest.dropFirst(7))",
            logicalBytes: 1, verifiedAt: observedAt))
        try await state.recordArtifact(ArtifactRecord(
            digest: fullRuntimeDigest, kind: "runtime-bundle",
            relativePath: "bundles/sha256/\(fullRuntimeDigest.dropFirst(7))",
            logicalBytes: 1, verifiedAt: observedAt))
        try await state.recordArtifact(ArtifactRecord(
            digest: fullRootDigest, kind: "catalog-root-ext4",
            relativePath: "bundles/sha256/\(fullRuntimeDigest.dropFirst(7))/blobs/sha256/\(fullRootDigest.dropFirst(7))",
            logicalBytes: try Self.fileSize(
                f08.appendingPathComponent("root-8192.ext4")),
            verifiedAt: observedAt))
        let prepared = preparedImage.prepared!
        try await state.recordArtifact(ArtifactRecord(
            digest: prepared.artifactDigest, kind: "prepared-ext4",
            relativePath: "prepared/blobs/sha256/\(prepared.artifactDigest.dropFirst(7))",
            logicalBytes: prepared.logicalBytes, verifiedAt: observedAt))
    }

    private func publishLeanPreparedImage() throws {
        let stage = root.appendingPathComponent("prepared-workload.ext4")
        let formatter = try EXT4.Formatter(
            FilePath(stage.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
        for (path, source) in [("/bin/busybox", busybox), ("/bin/sh", busybox)] {
            let stream = InputStream(url: source)!; stream.open(); defer { stream.close() }
            try formatter.create(
                path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: stream)
        }
        try formatter.close()
        let hex = try Self.hashFile(stage)
        let target = root.appendingPathComponent("prepared/blobs/sha256/\(hex)")
        guard rename(stage.path, target.path) == 0, chmod(target.path, 0o400) == 0 else {
            throw FixtureError.invalid("publish prepared workload errno \(errno)")
        }
        var status = stat()
        guard lstat(target.path, &status) == 0 else { throw POSIXError(.ENOENT) }
        preparedImage = ResolvedImage(
            reference: "fixture/lean", manifestDigest: "sha256:" + String(repeating: "c", count: 64),
            configDigest: "sha256:" + String(repeating: "d", count: 64),
            layerDigests: ["sha256:" + String(repeating: "e", count: 64)],
            compressedBytes: 4096,
            prepared: PreparedImageInfo(
                cacheKey: "fixture", artifactDigest: "sha256:\(hex)",
                logicalBytes: Int64(status.st_size),
                allocatedBytes: Int64(status.st_blocks) * 512,
                builderVersion: DiskStorageService.builderVersion,
                formatVersion: DiskStorageService.formatVersion))
    }

    private func publishRuntime(
        profile: WorkerProfile, digest: String
    ) throws -> (rootDigest: String?, packageLockSHA256: String?) {
        let bundle = root.appendingPathComponent("bundles/sha256/\(digest.dropFirst(7))")
        try Self.directory(bundle); try Self.directory(bundle.appendingPathComponent("blobs"))
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try Self.directory(blobs)
        let sources: [(String, URL)] = profile == .lean ? [
            ("kernel", f02.appendingPathComponent("vmlinux.container")),
            ("init-filesystem", f02.appendingPathComponent("init.ext4")),
            ("base-filesystem", try makeLeanControl()),
        ] : [
            ("kernel", f08.appendingPathComponent("vmlinux.container")),
            ("root-filesystem", f08.appendingPathComponent("root-8192.ext4")),
            ("package-lock", f08.appendingPathComponent("package-lock.txt")),
            ("control-base-filesystem", f02.appendingPathComponent("base.ext4")),
            ("control-writable-template", f02.appendingPathComponent("writable.ext4")),
        ]
        var descriptors: [RuntimeArtifactDescriptor] = []
        var rootDigest: String?, packageLock: String?
        for (role, source) in sources {
            let hash = try Self.hashFile(source)
            let size = try Self.fileSize(source)
            let destination = blobs.appendingPathComponent(hash)
            if !FileManager.default.fileExists(atPath: destination.path) {
                guard clonefile(source.path, destination.path, 0) == 0,
                      chmod(destination.path, 0o600) == 0 else {
                    throw FixtureError.invalid("clone runtime artifact errno \(errno)")
                }
            }
            descriptors.append(RuntimeArtifactDescriptor(
                role: role, sha256: hash, sizeBytes: size))
            if role == "root-filesystem" { rootDigest = "sha256:\(hash)" }
            if role == "package-lock" { packageLock = hash }
        }
        let manifest = RuntimeManifest(
            runtimeDigest: digest,
            profileFamily: profile == .lean ? .lean : .full,
            koalaGuestProtocol: RuntimeGuestProtocol(
                minimum: .init(major: 1, minor: 0), maximum: .init(major: 1, minor: 0),
                transcriptSHA256: String(repeating: "1", count: 64)),
            upstreamAdapter: RuntimeUpstreamAdapter(
                kind: "apple-containerization-v3",
                service: "com.apple.containerization.sandbox.v3", port: 1024,
                commit: "bc994b88df46207fad7775b0eabc51947e315881",
                artifactDigest: "sha256:" + String(repeating: "2", count: 64),
                evidenceSHA256: String(repeating: "3", count: 64)),
            artifacts: descriptors, operations: ["prepare", "exec", "ping", "shutdown"],
            sandboxCompatibility: RuntimeSandboxCompatibility(
                workerMechanism: "seatbelt-per-run", requiresProfileDigest: true),
            filesystemBuilder: profile == .lean ? "w03c2c2b2a-lean-v1" : fullFamily)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(manifest)
        try Self.file(bundle.appendingPathComponent("manifest.json"), data)
        try Self.file(bundle.appendingPathComponent("signature.json"), try encoder.encode(
            SignatureEnvelope(
                keyId: keyID, payloadSHA256: Self.hash(data),
                signatureBase64: try key.signature(for: data).base64EncodedString())))
        return (rootDigest, packageLock)
    }

    private func makeLeanControl() throws -> URL {
        let target = root.appendingPathComponent("lean-control.ext4")
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let formatter = try EXT4.Formatter(
            FilePath(target.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
        for (path, source) in [
            ("/bin/busybox", busybox), ("/bin/sh", busybox),
            ("/usr/local/sbin/koala-exec-status", helper),
        ] {
            let stream = InputStream(url: source)!; stream.open(); defer { stream.close() }
            try formatter.create(
                path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: stream)
        }
        try formatter.close(); guard chmod(target.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
        return target
    }

    private func publishCatalog(packageLockSHA256: String) throws {
        let object: [String: Any] = [
            "schemaVersion": 1, "catalogId": "fixture-full", "catalogVersion": 1,
            "platform": "linux/arm64", "profile": "full",
            "imageDigest": fullImageDigest, "runtimeFamily": fullFamily,
            "resources": [
                "vcpus": 2, "memoryMiB": 1024, "diskMiB": 8192,
                "measured": true, "status": "selected-default",
            ],
            "provenance": [
                "sourceReference": "fixture://f08/ubuntu-24.04",
                "packageLockSHA256": packageLockSHA256,
            ],
        ]
        let data = try Self.canonical(object)
        catalogDigest = "sha256:" + Self.hash(data)
        let entry = root.appendingPathComponent(
            "catalogs/sha256/\(catalogDigest.dropFirst(7))")
        try Self.directory(entry)
        try Self.file(entry.appendingPathComponent("manifest.json"), data)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try Self.file(entry.appendingPathComponent("signature.json"), try encoder.encode(
            SignatureEnvelope(
                keyId: keyID, payloadSHA256: Self.hash(data),
                signatureBase64: try key.signature(for: data).base64EncodedString())))
    }

    private static func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hashFile(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let data = try handle.read(upToCount: 8 << 20) ?? Data()
            if data.isEmpty { break }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func fileSize(_ url: URL) throws -> Int64 {
        var value = stat(); guard lstat(url.path, &value) == 0 else { throw POSIXError(.ENOENT) }
        return Int64(value.st_size)
    }

    private static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        guard chmod(url.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
    }

    private static func file(_ url: URL, _ data: Data) throws {
        guard FileManager.default.createFile(
            atPath: url.path, contents: data,
            attributes: [.posixPermissions: 0o600]),
              chmod(url.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
    }
}

private struct FixtureEnvironment {
    let stateRoot: URL
    let state: StateStore
    let storage: DiskStorageService
    let admission: ResourceAdmissionController
    let lifecycle: LifecycleManager
    let cleanup: JobCleanupCoordinator
    let enforcer: ExecutionEnforcer
    let budget: ResourceBudget
    let leanResolver: OCIProductionJobArtifactResolver
    let fullResolver: CatalogProductionJobArtifactResolver
    let leanRuntimeDigest: String
}

private struct Runner {
    let output: URL
    let f02: URL
    let f08: URL
    let busybox: URL
    let helper: URL
    let executable: URL
    let runtimeRoot: URL

    private func environment() async throws -> FixtureEnvironment {
        try FileManager.default.createDirectory(
            at: output, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let stateRoot = output.appendingPathComponent("state")
        let storageRoot = output.appendingPathComponent("storage")
        let artifactRoot = output.appendingPathComponent("artifacts")
        let factory = try ArtifactFactory(
            root: artifactRoot, f02: f02, f08: f08,
            busybox: busybox, helper: helper)
        let state = try StateStore(root: stateRoot, managerID: "w03c2c2b2a-fixture")
        let storage = try DiskStorageService(root: storageRoot, state: state)
        try await factory.register(in: state)
        let bundles = try RuntimeBundleStore(root: artifactRoot, trustStore: factory.trust)
        let runtimeResolver = try RuntimeBundleLaunchPlanResolver(
            state: state, bundles: bundles, storage: storage,
            policies: [
                "lean": RuntimeResolverProfilePolicy(
                    profile: .lean,
                    capabilities: RuntimeHostCapabilities(profileFamily: .lean),
                    bootTimeoutSeconds: 30),
                "full": RuntimeResolverProfilePolicy(
                    profile: .full,
                    capabilities: RuntimeHostCapabilities(
                        profileFamily: .full,
                        additionalArtifactRoles: [
                            "control-base-filesystem", "control-writable-template",
                        ]),
                    bootTimeoutSeconds: 90),
            ],
            scratchRoot: output.appendingPathComponent("scratch"),
            preparedImageRoot: artifactRoot)
        let productionRuntime = try ProductionWorkerRuntime(
            configuration: ProductionWorkerRuntimeConfiguration(
                runtimeRoot: runtimeRoot, executable: executable,
                codeIdentifier: codeIdentifier),
            resolver: ReportingResolver(
                base: runtimeResolver,
                errorURL: output.appendingPathComponent("launch-resolver-error.txt")))
        let runtime = ReportingRuntime(
            base: productionRuntime,
            errorURL: output.appendingPathComponent("worker-launch-error.txt"))
        var storageStatus = stat()
        guard lstat(storageRoot.path, &storageStatus) == 0 else { throw POSIXError(.ENOENT) }
        let budget = ResourceBudget(
            minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
            minimumDiskReserveBytes: 0, diskReservePercent: 0,
            leanOverheadBytes: 64 * mib, fullOverheadBytes: 64 * mib,
            jobGrowthBytes: 64 * mib, persistentGrowthBytes: 64 * mib,
            maximumConcurrentStarts: 1, maximumConcurrentPreparations: 1,
            sampleMaximumAgeSeconds: 10, pressureStopConcurrency: 1,
            pressureStopDeadlineSeconds: 5)
        let admission = try ResourceAdmissionController(
            store: state, root: storageRoot,
            sampler: FixtureSample(device: UInt64(storageStatus.st_dev)), budget: budget)
        let cleanup = JobCleanupCoordinator(store: state, storage: storage)
        let primary = PrimaryExecutionCoordinator(
            store: state,
            metadata: FixedImageProcessMetadataProvider(
                ImageProcessMetadata(process: OCIProcessConfiguration())))
        let lifecycle = LifecycleManager(
            store: state, admission: admission, runtime: runtime, primary: primary,
            cleanup: cleanup,
            configuration: ManagerConfiguration(
                readinessAttempts: 800, readinessPollNanoseconds: 50_000_000,
                primaryPollNanoseconds: 20_000_000))

        let leanResolver = try OCIProductionJobArtifactResolver(
            state: state,
            images: PreparedImagePuller(
                expectedReference: "fixture/lean", image: factory.preparedImage,
                state: state),
            bundles: bundles, defaultRuntimeDigests: ["lean": factory.leanRuntimeDigest],
            storageRoot: storageRoot)
        let fullResolver = try CatalogProductionJobArtifactResolver(
            state: state,
            catalogs: CatalogEntryStore(root: artifactRoot, trustStore: factory.trust),
            bundles: bundles, catalogDigests: ["fixture-full": factory.catalogDigest],
            runtimeDigestsByFamily: [factory.fullFamily: factory.fullRuntimeDigest],
            storageRoot: storageRoot)
        return FixtureEnvironment(
            stateRoot: stateRoot, state: state, storage: storage,
            admission: admission, lifecycle: lifecycle, cleanup: cleanup,
            enforcer: ExecutionEnforcer(store: state, lifecycle: lifecycle),
            budget: budget, leanResolver: leanResolver, fullResolver: fullResolver,
            leanRuntimeDigest: factory.leanRuntimeDigest)
    }

    func run() async throws -> FixtureReport {
        let environment = try await environment()
        let lean = try await runCase(
            profile: .lean, scenario: .success,
            artifacts: environment.leanResolver, environment: environment,
            image: ["kind": "oci", "reference": "fixture/lean", "platform": "linux/arm64"],
            runtimeDigest: environment.leanRuntimeDigest,
            resources: ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256])
        let full = try await runCase(
            profile: .full, scenario: .success,
            artifacts: environment.fullResolver, environment: environment,
            image: ["kind": "catalog", "reference": "fixture-full", "platform": "linux/arm64"],
            runtimeDigest: nil, resources: nil)
        return FixtureReport(
            schemaVersion: try await environment.state.inspect().schemaVersion,
            stateDatabasePath: environment.stateRoot.appendingPathComponent("state.sqlite3").path,
            lean: lean, full: full)
    }

    func runMatrix() async throws -> MatrixReport {
        let environment = try await environment()
        var reports: [CaseReport] = []
        for profile in [WorkerProfile.lean, .full] {
            for scenario in JobScenario.terminalMatrix {
                let report: CaseReport
                switch profile {
                case .lean:
                    report = try await runCase(
                        profile: profile, scenario: scenario,
                        artifacts: environment.leanResolver, environment: environment,
                        image: [
                            "kind": "oci", "reference": "fixture/lean",
                            "platform": "linux/arm64",
                        ],
                        runtimeDigest: environment.leanRuntimeDigest,
                        resources: ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256])
                case .full:
                    report = try await runCase(
                        profile: profile, scenario: scenario,
                        artifacts: environment.fullResolver, environment: environment,
                        image: [
                            "kind": "catalog", "reference": "fixture-full",
                            "platform": "linux/arm64",
                        ], runtimeDigest: nil, resources: nil)
                }
                reports.append(report)
            }
        }
        return MatrixReport(
            schemaVersion: try await environment.state.inspect().schemaVersion,
            stateDatabasePath: environment.stateRoot
                .appendingPathComponent("state.sqlite3").path,
            cases: reports)
    }

    private func runCase(
        profile: WorkerProfile, scenario: JobScenario,
        artifacts: any ProductionJobArtifactResolving,
        environment: FixtureEnvironment,
        image: [String: Any], runtimeDigest: String?,
        resources: [String: Any]?
    ) async throws -> CaseReport {
        let state = environment.state
        let storage = environment.storage
        let lifecycle = environment.lifecycle
        let admission = environment.admission
        let cleanup = environment.cleanup
        let budget = environment.budget
        let token = UUID().uuidString.lowercased()
        let names = (writable: "\(profile.rawValue)-rw-\(token.prefix(8))",
                     readOnly: "\(profile.rawValue)-ro-\(token.prefix(8))")
        let writableVolume = try await createVolume(
            name: names.writable, state: state, storage: storage)
        let readOnlyVolume = try await createVolume(
            name: names.readOnly, state: state, storage: storage)
        let marker = scenario == .success
            ? "koala-\(profile.rawValue)-volume-success"
            : "koala-\(profile.rawValue)-\(scenario.rawValue)-outcome"
        let syncCommand = profile == .lean ? "/bin/busybox sync" : "/bin/sync"
        let sleepCommand = profile == .lean
            ? "/bin/busybox sleep 300" : "/bin/sleep 300"
        let prelude = "echo \(marker) > /rw/result || exit 11; "
            + "test \"$(cat /rw/result)\" = \(marker) || exit 12; "
            + "test ! -e /ro/result || exit 13; "
            + "sh -c 'echo denied > /ro/result'; status=$?; "
            + "echo $status > /rw/ro-write-status; "
            + "test $status -ne 0 || exit 14; "
            + "test ! -e /ro/result || exit 15; \(syncCommand)"
        var process: [String: Any]
        switch scenario {
        case .success:
            process = ["entrypoint": ["/bin/sh", "-c"], "arguments": [prelude]]
        case .nonzero:
            process = [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [prelude + "; exit 23"],
            ]
        case .signal:
            process = [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [prelude + "; kill -TERM $$; exit 16"],
            ]
        case .startFailure:
            process = ["entrypoint": ["/definitely-missing"]]
        case .deadline:
            process = [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [prelude + "; exec \(sleepCommand)"],
                "timeoutSeconds": 2,
            ]
        case .cancellation:
            process = [
                "entrypoint": ["/bin/sh", "-c"],
                "arguments": [prelude + "; exec \(sleepCommand)"],
            ]
        }
        var object: [String: Any] = [
            "name": "job-\(scenario.rawValue)-\(profile.rawValue)-\(token.prefix(8))",
            "mode": "job", "profile": profile.rawValue, "image": image,
            "process": process,
            "volumes": [
                ["name": names.writable, "destination": "/rw", "readOnly": false],
                ["name": names.readOnly, "destination": "/ro", "readOnly": true],
            ],
        ]
        if let runtimeDigest { object["runtime"] = ["bundleDigest": runtimeDigest] }
        if let resources { object["resources"] = resources }
        let parsed = try ConfigurationParser.validateVMSpec(
            JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]))
        let identity = JobIdentity(
            operationID: UUID().uuidString.lowercased(),
            vmID: UUID().uuidString.lowercased(), runID: UUID().uuidString.lowercased(),
            createOperationID: UUID().uuidString.lowercased(),
            startOperationID: UUID().uuidString.lowercased(),
            executionID: UUID().uuidString.lowercased(),
            executionOperationID: UUID().uuidString.lowercased(),
            writableDiskID: UUID().uuidString.lowercased())
        _ = try await state.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: parsed.canonicalData,
            requestDigest: "sha256:" + Self.hash(parsed.canonicalData),
            resultJSON: Data("{\"state\":\"accepted\"}".utf8), createdAt: observedAt))
        let components = LocalProductionJobComponents(
            state: state, artifacts: artifacts, admission: admission,
            storage: storage, lifecycle: lifecycle,
            executionEnforcer: environment.enforcer,
            cleanup: cleanup, budget: budget)
        let backend = ProductionJobBackend(
            store: state, components: components, clock: FixtureClock())
        let coordinator = JobOrchestrationCoordinator(
            store: state, backend: backend, clock: FixtureClock())
        await coordinator.schedule(operationID: identity.operationID)
        var terminal: JobIntentSnapshot?
        var cancellationRunningSince: Date?
        var cancellationRequested = false
        for _ in 0..<2_400 {
            let intent = try await state.jobIntent(operationID: identity.operationID)
            if intent.state == "done" { terminal = intent; break }
            if scenario == .deadline { try await environment.enforcer.rescan() }
            if scenario == .cancellation, !cancellationRequested,
               let execution = try? await state.execution(id: identity.executionID),
               execution.state == .running {
                if let since = cancellationRunningSince,
                   Date().timeIntervalSince(since) >= 0.75 {
                    _ = try await state.requestOperationCancellation(
                        id: identity.operationID)
                    await coordinator.operationCancellationRequested(
                        id: identity.operationID)
                    cancellationRequested = true
                } else if cancellationRunningSince == nil {
                    cancellationRunningSince = Date()
                }
            }
            if let vm = try? await state.vm(id: identity.vmID),
               vm.observedState == .terminationUnknown { _ = await lifecycle.recover() }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let terminal else { throw FixtureError.timeout("\(profile.rawValue) job") }
        await coordinator.waitUntilIdle()
        let operation = try await state.operation(id: identity.operationID)
        let expectedOperation: (OperationState, String?)
        switch scenario {
        case .success, .nonzero, .signal: expectedOperation = (.succeeded, nil)
        case .startFailure: expectedOperation = (.failed, "EXEC_START_FAILED")
        case .deadline: expectedOperation = (.failed, "EXECUTION_TIMED_OUT")
        case .cancellation: expectedOperation = (.cancelled, nil)
        }
        guard operation.state == expectedOperation.0,
              operation.errorCode == expectedOperation.1 else {
            throw FixtureError.invalid(
                "\(profile.rawValue) \(scenario.rawValue) job "
                + "\(operation.state.rawValue) \(operation.errorCode ?? "none")")
        }
        let vm = try await state.vm(id: identity.vmID)
        let run = try await state.run(id: identity.runID)
        let execution = try await state.execution(id: identity.executionID)
        let privateDisk = try await state.disk(id: identity.writableDiskID)
        let layout = try RuntimeLayout(root: runtimeRoot, runID: identity.runID)
        let caseName = scenario == .success
            ? profile.rawValue : "\(profile.rawValue)-\(scenario.rawValue)"
        let caseEvidence = output.appendingPathComponent(caseName)
        try Self.directory(caseEvidence)
        let planURL = caseEvidence.appendingPathComponent("plan.json")
        let bootstrapURL = caseEvidence.appendingPathComponent("bootstrap.json")
        let journalURL = caseEvidence.appendingPathComponent("events.jsonl")
        let serialURL = caseEvidence.appendingPathComponent("serial.log")
        try FileManager.default.copyItem(at: layout.plan, to: planURL)
        try FileManager.default.copyItem(at: layout.bootstrap, to: bootstrapURL)
        try FileManager.default.copyItem(at: layout.journal, to: journalURL)
        try FileManager.default.copyItem(at: layout.serial, to: serialURL)
        let plan = try JSONDecoder().decode(
            WorkerLaunchPlan.self, from: Data(contentsOf: planURL))
        guard let planVolumes = plan.volumeFilesystems, planVolumes.count == 2 else {
            throw FixtureError.invalid("missing plan volumes")
        }
        let storageRoot = await storage.root
        let disks = [writableVolume, readOnlyVolume]
        var reports: [VolumeReport] = []
        for created in disks {
            let current = try await state.disk(id: created.disk.id)
            let path = storageRoot.appendingPathComponent(current.relativePath)
            guard let attachment = planVolumes.first(where: { $0.path == path.path }) else {
                throw FixtureError.invalid("plan volume identity")
            }
            let result: String?
            let absent: Bool
            do {
                let reader = try EXT4.EXT4Reader(blockDevice: FilePath(path.path))
                let data = try reader.readFile(at: FilePath("/result"), count: 256)
                result = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                absent = false
            } catch {
                result = nil; absent = true
            }
            reports.append(VolumeReport(
                diskID: current.id, name: current.name!, path: path.path,
                destination: attachment.destination, readOnly: attachment.readOnly,
                fileIdentity: current.fileIdentity!, planIdentity: attachment.identity,
                state: current.state.rawValue, attachments: current.attachments.count,
                liveLeases: Int(current.liveLeaseCount),
                exists: FileManager.default.fileExists(atPath: path.path),
                result: result, resultAbsent: absent))
        }
        let writableResult = reports.first(where: { !$0.readOnly })?.result
        let readOnlyAbsent = reports.first(where: { $0.readOnly })?.resultAbsent == true
        guard readOnlyAbsent,
              scenario == .startFailure ? writableResult == nil : writableResult == marker else {
            throw FixtureError.invalid("\(scenario.rawValue) guest volume semantics")
        }
        let executionMatches: Bool
        switch scenario {
        case .success:
            executionMatches = execution.state == .completed
                && execution.reason == .exited && execution.exitCode == 0
        case .nonzero:
            executionMatches = execution.state == .completed
                && execution.reason == .exited && execution.exitCode == 23
        case .signal:
            executionMatches = execution.state == .completed
                && execution.reason == .signaled && execution.signal == 15
        case .startFailure:
            executionMatches = execution.state == .failed
                && execution.reason == .startFailed
                && execution.exitCode == nil && execution.signal == nil
        case .deadline:
            executionMatches = execution.state == .failed
                && execution.reason == .timedOut && execution.exitCode == nil
        case .cancellation:
            executionMatches = [.completed, .failed].contains(execution.state)
                && execution.reason != nil
        }
        guard executionMatches else {
            throw FixtureError.invalid("\(profile.rawValue) \(scenario.rawValue) execution")
        }
        let privatePath = storageRoot.appendingPathComponent(privateDisk.relativePath)
        return CaseReport(
            profile: profile.rawValue, scenario: scenario.rawValue,
            operationID: identity.operationID,
            vmID: identity.vmID, runID: identity.runID,
            executionID: identity.executionID,
            operationState: operation.state.rawValue,
            operationErrorCode: operation.errorCode,
            checkpoint: terminal.checkpoint,
            resultJSON: operation.resultJSON ?? "missing", vmState: vm.observedState.rawValue,
            cleanupState: vm.cleanupState ?? "missing",
            executionState: execution.state.rawValue,
            executionReason: execution.reason?.rawValue,
            executionExitCode: execution.exitCode,
            executionSignal: execution.signal,
            terminationConfirmed: run.terminationConfirmedAt != nil,
            privateDiskID: privateDisk.id, privateDiskState: privateDisk.state.rawValue,
            privateDiskAbsent: !FileManager.default.fileExists(atPath: privatePath.path),
            launchPlanSchemaVersion: plan.schemaVersion,
            planPath: planURL.path, bootstrapPath: bootstrapURL.path,
            journalPath: journalURL.path, serialPath: serialURL.path,
            volumes: reports,
            createOperationRetained: (try? await state.operation(
                id: identity.createOperationID)) != nil,
            startOperationRetained: (try? await state.operation(
                id: identity.startOperationID)) != nil,
            executionOperationRetained: (try? await state.operation(
                id: identity.executionOperationID)) != nil,
            jobOperationRetained: (try? await state.operation(
                id: identity.operationID)) != nil)
    }

    private func createVolume(
        name: String, state: StateStore, storage: DiskStorageService
    ) async throws -> ManagedDiskResult {
        let operationID = UUID().uuidString.lowercased()
        _ = try await state.acceptOperation(OperationAcceptance(
            id: operationID, kind: "volume.create", createdAt: observedAt))
        return try await storage.createVolume(
            id: UUID().uuidString.lowercased(), name: name,
            capacityBytes: 128 * mib, operationID: operationID)
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        guard chmod(url.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
    }
}

@main
private struct KoalaJobVolumeSuccessFixture {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard let command = arguments.first else {
                throw FixtureError.invalid("missing command")
            }
            switch command {
            case "worker":
                guard arguments.count == 3, arguments[1] == "--run-dir" else {
                    throw FixtureError.invalid("worker --run-dir PATH")
                }
                try await ProductionWorkerProcess.run(
                    runDirectory: URL(fileURLWithPath: arguments[2], isDirectory: true)
                        .standardizedFileURL)
            case "suite":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "suite OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
                let report = try await Runner(
                    output: output,
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .run()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(report); data.append(0x0a)
                try data.write(to: output.appendingPathComponent("report.json"), options: .atomic)
                FileHandle.standardOutput.write(data)
            case "matrix":
                guard arguments.count == 8 else {
                    throw FixtureError.invalid(
                        "matrix OUTPUT F02 F08 BUSYBOX HELPER EXECUTABLE RUNTIME_ROOT")
                }
                let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
                let report = try await Runner(
                    output: output,
                    f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                    f08: URL(fileURLWithPath: arguments[3], isDirectory: true),
                    busybox: URL(fileURLWithPath: arguments[4]),
                    helper: URL(fileURLWithPath: arguments[5]),
                    executable: URL(fileURLWithPath: arguments[6]).standardizedFileURL,
                    runtimeRoot: URL(
                        fileURLWithPath: arguments[7], isDirectory: true).standardizedFileURL)
                    .runMatrix()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(report); data.append(0x0a)
                try data.write(to: output.appendingPathComponent("report.json"), options: .atomic)
                FileHandle.standardOutput.write(data)
            case "inspect-volume":
                guard arguments.count == 2 else {
                    throw FixtureError.invalid("inspect-volume PATH")
                }
                let reader = try EXT4.EXT4Reader(
                    blockDevice: FilePath(arguments[1]))
                func text(_ path: String) -> String? {
                    guard let data = try? reader.readFile(
                        at: FilePath(path), count: 256) else { return nil }
                    return String(decoding: data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                let inspection = VolumeInspection(
                    result: text("/result"),
                    readOnlyWriteStatus: text("/ro-write-status").flatMap(Int.init))
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                var data = try encoder.encode(inspection); data.append(0x0a)
                FileHandle.standardOutput.write(data)
            default:
                throw FixtureError.invalid("unknown command \(command)")
            }
        } catch {
            FileHandle.standardError.write(
                Data("koala-job-volume-success-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
