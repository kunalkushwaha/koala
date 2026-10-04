import ContainerizationEXT4
import CryptoKit
import Darwin
import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaExecution
import KoalaManager
import KoalaResources
@_spi(Testing) import KoalaRuntime
import KoalaRuntimeBundle
import KoalaStorage
import KoalaWorker
import SystemPackage

private let mib: Int64 = 1_048_576
private let timestamp = "2026-10-04T00:00:00.000Z"
private let codeIdentifier = "dev.koala.job-root-fixture"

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

private struct FixtureSample: HostResourceSampling {
    let device: UInt64

    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        HostResourceSample(
            sampledAt: Date(), physicalMemoryBytes: 16 * 1024 * mib,
            availableMemoryBytes: 15 * 1024 * mib, memoryPressure: pressure,
            filesystemCapacityBytes: 100 * 1024 * mib,
            filesystemAvailableBytes: 90 * 1024 * mib, filesystemDevice: device)
    }
}

private struct LaunchRootEvidence: Codable {
    let path: String
    let digest: String
    let identity: WorkerFileIdentity
    let mode: Int
}

private struct ReportingResolver: WorkerLaunchPlanResolving {
    let base: RuntimeBundleLaunchPlanResolver
    let errorURL: URL
    /// Records the staged workload root while the run is live; C09D removes
    /// it once termination is confirmed.
    let launchRootURL: URL

    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        do {
            let plan = try await base.resolve(request)
            let root = URL(fileURLWithPath: plan.rootFilesystemPath)
            var status = stat()
            guard lstat(root.path, &status) == 0 else { throw POSIXError(.ENOENT) }
            let evidence = LaunchRootEvidence(
                path: root.path, digest: "sha256:" + (try BundleWriter.sha256(root)),
                identity: try WorkerFileIdentity.capture(path: root.path),
                mode: Int(status.st_mode & 0o7777))
            try JSONEncoder().encode(evidence).write(to: launchRootURL, options: .atomic)
            return plan
        } catch {
            try? Data("\(error)\n".utf8).write(to: errorURL, options: .atomic)
            throw error
        }
    }
    func removeScratch(runID: String) async { await base.removeScratch(runID: runID) }
    func reconcileScratch(keeping runIDs: Set<String>) async {
        await base.reconcileScratch(keeping: runIDs)
    }
}

private struct FixtureReport: Codable {
    let schemaVersion: Int
    let vmID: String
    let runID: String
    let executionID: String
    let launchPlanSchemaVersion: Int
    let preparedArtifactPath: String
    let workloadRootPath: String
    let workloadRootDigest: String
    let workloadRootIdentity: WorkerFileIdentity
    let controlRootPath: String
    let controlRootIdentity: WorkerFileIdentity
    let writableRootPath: String
    let writableRootIdentity: WorkerFileIdentity
    let distinctDiskRoles: Bool
    let primaryState: String
    let primaryReason: String?
    let primaryExitCode: Int32?
    let terminationConfirmed: Bool
    let vmState: String
    let cleanupState: String
    let privateDiskState: String
    let privateDiskAbsent: Bool
    let preparedPinReleased: Bool
    let executionRetained: Bool
    let createOperationRetained: Bool
    let startOperationRetained: Bool
    let jobOperationRetained: Bool
    let planPath: String
    let journalPath: String
    let serialPath: String
    let stateDatabasePath: String
}

private final class BundleWriter {
    let root: URL
    let f02: URL
    let control: URL
    let keyID = "w03c2c1-evidence-key"
    let key = Curve25519.Signing.PrivateKey()

    init(root: URL, f02: URL, control: URL) throws {
        self.root = root; self.f02 = f02; self.control = control
        try Self.directory(root)
        try Self.directory(root.appendingPathComponent("bundles"))
        try Self.directory(root.appendingPathComponent("bundles/sha256"))
    }

    var trust: RuntimeTrustStore {
        get throws { try RuntimeTrustStore(keys: [keyID: key.publicKey.rawRepresentation]) }
    }

    func make() throws -> String {
        let digest = "sha256:" + String(repeating: "7", count: 64)
        let bundle = root.appendingPathComponent("bundles/sha256/\(digest.dropFirst(7))")
        try Self.directory(bundle)
        try Self.directory(bundle.appendingPathComponent("blobs"))
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try Self.directory(blobs)
        let sources = [
            ("kernel", f02.appendingPathComponent("vmlinux.container")),
            ("init-filesystem", f02.appendingPathComponent("init.ext4")),
            ("base-filesystem", control),
        ]
        var artifacts: [RuntimeArtifactDescriptor] = []
        for (role, source) in sources {
            let hash = try Self.sha256(source)
            let size = try Self.fileSize(source)
            let destination = blobs.appendingPathComponent(hash)
            guard clonefile(source.path, destination.path, 0) == 0,
                  chmod(destination.path, 0o600) == 0 else {
                throw FixtureError.invalid("runtime artifact clone errno \(errno)")
            }
            artifacts.append(RuntimeArtifactDescriptor(
                role: role, sha256: hash, sizeBytes: size))
        }
        let manifest = RuntimeManifest(
            runtimeDigest: digest, profileFamily: .lean,
            koalaGuestProtocol: RuntimeGuestProtocol(
                minimum: .init(major: 1, minor: 0), maximum: .init(major: 1, minor: 0),
                transcriptSHA256: String(repeating: "1", count: 64)),
            upstreamAdapter: RuntimeUpstreamAdapter(
                kind: "apple-containerization-v3",
                service: "com.apple.containerization.sandbox.v3", port: 1024,
                commit: "bc994b88df46207fad7775b0eabc51947e315881",
                artifactDigest: "sha256:" + String(repeating: "2", count: 64),
                evidenceSHA256: String(repeating: "3", count: 64)),
            artifacts: artifacts, operations: ["prepare", "exec", "ping", "shutdown"],
            sandboxCompatibility: RuntimeSandboxCompatibility(
                workerMechanism: "seatbelt-per-run", requiresProfileDigest: true),
            filesystemBuilder: "w03c2c1-lean-v1")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let manifestData = try encoder.encode(manifest)
        try Self.file(bundle.appendingPathComponent("manifest.json"), manifestData)
        try Self.file(bundle.appendingPathComponent("signature.json"), try encoder.encode(
            SignatureEnvelope(
                keyId: keyID, payloadSHA256: Self.sha256(manifestData),
                signatureBase64: try key.signature(for: manifestData).base64EncodedString())))
        return digest
    }

    private static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func file(_ url: URL, _ data: Data) throws {
        guard FileManager.default.createFile(
            atPath: url.path, contents: data,
            attributes: [.posixPermissions: 0o600]) else {
            throw FixtureError.invalid("create runtime file")
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while true {
            let data = try handle.read(upToCount: 8 << 20) ?? Data()
            if data.isEmpty { break }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func fileSize(_ url: URL) throws -> Int64 {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            throw FixtureError.invalid("stat \(url.path)")
        }
        return Int64(value.st_size)
    }
}

private struct Runner {
    let output: URL
    let f02: URL
    let busybox: URL
    let helper: URL
    let executable: URL
    let runtimeWorkRoot: URL

    func run() async throws -> FixtureReport {
        try FileManager.default.createDirectory(
            at: output, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let stateRoot = output.appendingPathComponent("state")
        let storageRoot = output.appendingPathComponent("storage")
        let imageRoot = output.appendingPathComponent("images")
        try Self.directory(imageRoot)
        try Self.directory(imageRoot.appendingPathComponent("prepared"))
        try Self.directory(imageRoot.appendingPathComponent("prepared/blobs"))
        try Self.directory(imageRoot.appendingPathComponent("prepared/blobs/sha256"))

        let control = output.appendingPathComponent("control.ext4")
        try makeFilesystem(
            at: control,
            files: [
                ("/bin/busybox", busybox, 0o755), ("/bin/sh", busybox, 0o755),
                ("/usr/local/sbin/koala-exec-status", helper, 0o755),
            ], values: [("/control-only-marker", Data("control-v1\n".utf8), 0o444)])
        let stagedWorkload = output.appendingPathComponent("workload.ext4")
        try makeFilesystem(
            at: stagedWorkload,
            files: [("/bin/busybox", busybox, 0o755), ("/bin/sh", busybox, 0o755)],
            values: [("/opt/koala-workload-marker", Data("workload-v1\n".utf8), 0o444)])
        let workloadHex = try BundleWriter.sha256(stagedWorkload)
        let workloadDigest = "sha256:\(workloadHex)"
        let workload = imageRoot.appendingPathComponent("prepared/blobs/sha256/\(workloadHex)")
        guard rename(stagedWorkload.path, workload.path) == 0,
              chmod(workload.path, 0o400) == 0 else {
            throw FixtureError.invalid("publish prepared workload errno \(errno)")
        }

        let writer = try BundleWriter(
            root: output.appendingPathComponent("runtime-bundles"), f02: f02,
            control: control)
        let runtimeDigest = try writer.make()
        let store = try StateStore(root: stateRoot, managerID: "w03c2c1-fixture")
        let storage = try DiskStorageService(root: storageRoot, state: store)
        let bundles = try RuntimeBundleStore(root: writer.root, trustStore: writer.trust)
        try await store.recordArtifact(ArtifactRecord(
            digest: runtimeDigest, kind: "runtime-bundle",
            relativePath: "runtime-bundles/bundles/sha256/\(runtimeDigest.dropFirst(7))",
            logicalBytes: 1, verifiedAt: timestamp))
        var workloadStat = stat()
        guard lstat(workload.path, &workloadStat) == 0 else {
            throw FixtureError.invalid("stat prepared workload")
        }
        try await store.recordArtifact(ArtifactRecord(
            digest: workloadDigest, kind: "prepared-ext4",
            relativePath: "prepared/blobs/sha256/\(workloadHex)",
            logicalBytes: Int64(workloadStat.st_size), verifiedAt: timestamp))

        let identity = JobIdentity(
            operationID: UUID().uuidString.lowercased(),
            vmID: "job-root-\(UUID().uuidString.lowercased())",
            runID: "run-\(UUID().uuidString.lowercased())",
            createOperationID: UUID().uuidString.lowercased(),
            startOperationID: UUID().uuidString.lowercased(),
            executionID: UUID().uuidString.lowercased(),
            executionOperationID: UUID().uuidString.lowercased(),
            writableDiskID: UUID().uuidString.lowercased())
        let command = "test \"$(/bin/busybox cat /opt/koala-workload-marker)\" = workload-v1 && " +
            "test ! -e /control-only-marker && " +
            "test \"$(/bin/busybox cat /run/koala-control/control-only-marker)\" = control-v1"
        let rawSpec = try JSONSerialization.data(withJSONObject: [
            "name": "job-root", "mode": "job", "profile": "lean",
            "image": [
                "kind": "oci", "reference": "fixture/workload",
                "platform": "linux/arm64", "digest": workloadDigest,
            ],
            "runtime": ["bundleDigest": runtimeDigest],
            "resources": ["vcpus": 1, "memoryMiB": 512, "diskMiB": 256],
            "process": ["entrypoint": ["/bin/sh", "-c"], "arguments": [command]],
        ], options: [.sortedKeys])
        let canonical = try ConfigurationParser.validateVMSpec(rawSpec).canonicalData
        _ = try await store.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: canonical,
            requestDigest: "sha256:" + Self.sha256(canonical),
            resultJSON: Data("{\"state\":\"accepted\"}".utf8), createdAt: timestamp))
        _ = try await store.createVM(VMCreation(
            id: identity.vmID, name: "job-root", mode: .job, cleanupPolicy: .remove,
            normalizedSpec: canonical, imageDigest: workloadDigest,
            runtimeDigest: runtimeDigest, profileID: "lean-v1",
            operationID: identity.createOperationID, createdAt: timestamp))
        try await store.addArtifactReference(
            digest: workloadDigest, ownerKind: .vmSpec, ownerID: "\(identity.vmID):1")
        _ = try await storage.createWritableDisk(
            id: identity.writableDiskID, vmID: identity.vmID,
            capacityBytes: 256 * mib, operationID: identity.createOperationID)
        _ = try await store.completeCreation(
            vmID: identity.vmID, operationID: identity.createOperationID,
            completedAt: timestamp)

        let policies = [
            "lean-v1": RuntimeResolverProfilePolicy(
                profile: .lean,
                capabilities: RuntimeHostCapabilities(profileFamily: .lean),
                bootTimeoutSeconds: 30),
        ]
        let resolver = try RuntimeBundleLaunchPlanResolver(
            state: store, bundles: bundles, storage: storage, policies: policies,
            scratchRoot: output.appendingPathComponent("scratch"),
            preparedImageRoot: imageRoot)
        let runtimeRoot = runtimeWorkRoot
        let runtime = try ProductionWorkerRuntime(
            configuration: ProductionWorkerRuntimeConfiguration(
                runtimeRoot: runtimeRoot, executable: executable,
                codeIdentifier: codeIdentifier),
            resolver: ReportingResolver(
                base: resolver,
                errorURL: output.appendingPathComponent("launch-resolver-error.txt"),
                launchRootURL: output.appendingPathComponent("launch-workload-root.json")))
        var rootStat = stat()
        guard lstat(storageRoot.path, &rootStat) == 0 else {
            throw FixtureError.invalid("stat storage root")
        }
        let budget = ResourceBudget(
            minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
            minimumDiskReserveBytes: 0, diskReservePercent: 0,
            leanOverheadBytes: 64 * mib, fullOverheadBytes: 64 * mib,
            jobGrowthBytes: 64 * mib, persistentGrowthBytes: 64 * mib,
            maximumConcurrentStarts: 1, maximumConcurrentPreparations: 1,
            sampleMaximumAgeSeconds: 10, pressureStopConcurrency: 1,
            pressureStopDeadlineSeconds: 5)
        let admission = try ResourceAdmissionController(
            store: store, root: storageRoot,
            sampler: FixtureSample(device: UInt64(rootStat.st_dev)), budget: budget)
        let cleanup = JobCleanupCoordinator(store: store, storage: storage)
        let primary = PrimaryExecutionCoordinator(
            store: store,
            metadata: FixedImageProcessMetadataProvider(
                ImageProcessMetadata(process: OCIProcessConfiguration())))
        let manager = LifecycleManager(
            store: store, admission: admission, runtime: runtime, primary: primary,
            cleanup: cleanup,
            configuration: ManagerConfiguration(
                readinessAttempts: 400, readinessPollNanoseconds: 50_000_000,
                primaryPollNanoseconds: 20_000_000))
        _ = try await manager.start(ManagerStartRequest(
            run: RunCreation(
                id: identity.runID, vmID: identity.vmID,
                operationID: identity.startOperationID,
                ownerInstanceID: "worker-\(UUID().uuidString.lowercased())",
                createdAt: timestamp,
                leases: [RunLease(
                    id: UUID().uuidString.lowercased(), diskID: identity.writableDiskID)],
                reservations: [
                    RunReservation(
                        id: UUID().uuidString.lowercased(), kind: .guestMemory,
                        bytes: 512 * mib),
                    RunReservation(
                        id: UUID().uuidString.lowercased(), kind: .hostOverhead,
                        bytes: 64 * mib),
                    RunReservation(
                        id: UUID().uuidString.lowercased(), kind: .diskGrowth,
                        bytes: 64 * mib),
                ]), expectedFilesystemDevice: UInt64(rootStat.st_dev)))

        let liveLayout = try RuntimeLayout(root: runtimeRoot, runID: identity.runID)
        let plan = try JSONDecoder().decode(
            WorkerLaunchPlan.self, from: Data(contentsOf: liveLayout.plan))
        for _ in 0..<600 {
            let observed = try await store.vm(id: identity.vmID).observedState
            if observed == .deleted { break }
            if observed == .terminationUnknown { _ = await manager.recover() }
            await cleanup.processNow(vmID: identity.vmID)
            try await Task.sleep(for: .milliseconds(50))
        }
        let vm = try await store.vm(id: identity.vmID)
        guard vm.observedState == .deleted else {
            throw FixtureError.timeout("job cleanup")
        }
        let execution = try await store.execution(id: identity.executionID)
        let run = try await store.run(id: identity.runID)
        let cleanupIntent = try await store.cleanupIntent(vmID: identity.vmID)
        let disk = try await store.disk(id: identity.writableDiskID)
        _ = try await store.completeJob(
            operationID: identity.operationID,
            state: execution.state == .completed && execution.exitCode == 0 ? .succeeded : .failed,
            checkpoint: "cleanup-complete",
            resultJSON: Data("{\"executionId\":\"\(identity.executionID)\"}".utf8),
            errorCode: execution.exitCode == 0 ? nil : "PRIMARY_FAILED",
            completedAt: timestamp,
            idempotencyExpiresAt: "2026-10-05T00:00:00.000Z")
        let remaining = try await store.artifactReferences(
            ownerKind: .vmSpec, ownerID: "\(identity.vmID):1")
        let writablePath = storageRoot.appendingPathComponent("vms/\(identity.vmID)/writable.ext4")
        let workerEvidence = output.appendingPathComponent("worker-evidence")
        try Self.directory(workerEvidence)
        let planURL = workerEvidence.appendingPathComponent("plan.json")
        let journalURL = workerEvidence.appendingPathComponent("events.jsonl")
        let serialURL = workerEvidence.appendingPathComponent("serial.log")
        try FileManager.default.copyItem(at: liveLayout.plan, to: planURL)
        try FileManager.default.copyItem(at: liveLayout.journal, to: journalURL)
        try FileManager.default.copyItem(at: liveLayout.serial, to: serialURL)
        let rolePaths = [
            plan.rootFilesystemPath, plan.controlFilesystemPath ?? "",
            plan.writableFilesystemPath,
        ]
        return FixtureReport(
            schemaVersion: 1, vmID: identity.vmID, runID: identity.runID,
            executionID: identity.executionID,
            launchPlanSchemaVersion: plan.schemaVersion,
            preparedArtifactPath: workload.path,
            workloadRootPath: plan.rootFilesystemPath,
            workloadRootDigest: workloadDigest,
            workloadRootIdentity: plan.rootFilesystemIdentity,
            controlRootPath: plan.controlFilesystemPath ?? "",
            controlRootIdentity: try Self.require(plan.controlFilesystemIdentity),
            writableRootPath: plan.writableFilesystemPath,
            writableRootIdentity: plan.writableFilesystemIdentity,
            distinctDiskRoles: Set(rolePaths).count == 3,
            primaryState: execution.state.rawValue,
            primaryReason: execution.reason?.rawValue,
            primaryExitCode: execution.exitCode,
            terminationConfirmed: run.terminationConfirmedAt != nil,
            vmState: vm.observedState.rawValue,
            cleanupState: cleanupIntent?.state ?? "missing",
            privateDiskState: disk.state.rawValue,
            privateDiskAbsent: !FileManager.default.fileExists(atPath: writablePath.path),
            preparedPinReleased: remaining.isEmpty,
            executionRetained: (try? await store.execution(id: identity.executionID)) != nil,
            createOperationRetained: (try? await store.operation(
                id: identity.createOperationID)) != nil,
            startOperationRetained: (try? await store.operation(
                id: identity.startOperationID)) != nil,
            jobOperationRetained: (try? await store.operation(id: identity.operationID)) != nil,
            planPath: planURL.path,
            journalPath: journalURL.path,
            serialPath: serialURL.path,
            stateDatabasePath: stateRoot.appendingPathComponent("state.sqlite3").path)
    }

    private func makeFilesystem(
        at url: URL, files: [(String, URL, UInt16)],
        values: [(String, Data, UInt16)]
    ) throws {
        let formatter = try EXT4.Formatter(
            FilePath(url.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
        for (path, source, mode) in files {
            let stream = InputStream(url: source)!
            stream.open(); defer { stream.close() }
            try formatter.create(
                path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, mode), buf: stream)
        }
        for (path, data, mode) in values {
            let stream = InputStream(data: data)
            stream.open(); defer { stream.close() }
            try formatter.create(
                path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, mode), buf: stream)
        }
        try formatter.close()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw FixtureError.invalid("missing control identity") }
        return value
    }
}

@main
private struct KoalaJobRootFixture {
    static func main() async throws {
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
            guard arguments.count == 7 else {
                throw FixtureError.invalid(
                    "suite OUTPUT F02 BUSYBOX HELPER EXECUTABLE SHORT_RUNTIME_ROOT")
            }
            let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
            let report = try await Runner(
                output: output,
                f02: URL(fileURLWithPath: arguments[2], isDirectory: true),
                busybox: URL(fileURLWithPath: arguments[3]),
                helper: URL(fileURLWithPath: arguments[4]),
                executable: URL(fileURLWithPath: arguments[5]).standardizedFileURL,
                runtimeWorkRoot: URL(
                    fileURLWithPath: arguments[6], isDirectory: true).standardizedFileURL).run()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(report); data.append(0x0a)
            try data.write(to: output.appendingPathComponent("report.json"), options: .atomic)
        default:
            throw FixtureError.invalid("unknown command \(command)")
        }
    }
}
