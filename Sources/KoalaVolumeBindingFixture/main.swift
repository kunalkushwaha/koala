import CryptoKit
import Darwin
import Foundation
import KoalaConfiguration
import KoalaCore
@_spi(Testing) import KoalaJobs
import KoalaManager
@_spi(Testing) import KoalaRuntime
import KoalaRuntimeBundle
import KoalaStorage
import KoalaWorker

private let observedAt = "2026-10-04T00:00:00.000Z"
private let capacity: Int64 = 128 * 1_048_576
private let privateCapacity: Int64 = 256 * 1_048_576

private struct Envelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private struct Report: Codable {
    let schemaVersion: Int
    let vmID: String
    let runID: String
    let privateDiskID: String
    let volumeID: String
    let volumePath: String
    let volumeFileIdentity: String
    let planPath: String
    let planSchemaVersion: Int
    let planVolumePath: String
    let planVolumeDestination: String
    let planVolumeReadOnly: Bool
    let planVolumeIdentity: WorkerFileIdentity
    let attachmentsBeforeCleanup: Int
    let liveLeasesBeforeCleanup: Int
    let vmStateAfterCleanup: String
    let cleanupStateAfterCleanup: String
    let privateDiskStateAfterCleanup: String
    let privateDiskAbsent: Bool
    let volumeStateAfterCleanup: String
    let attachmentsAfterCleanup: Int
    let liveLeasesAfterCleanup: Int
    let volumeExistsAfterCleanup: Bool
    let markerOffset: Int64
    let markerBase64: String
    let stateDatabasePath: String
}

private final class RuntimeWriter {
    let root: URL
    let key = Curve25519.Signing.PrivateKey()
    let keyID = "w03c2c2b1-fixture-key"

    init(root: URL) throws {
        self.root = root
        try Self.directory(root)
        try Self.directory(root.appendingPathComponent("bundles"))
        try Self.directory(root.appendingPathComponent("bundles/sha256"))
    }

    var trust: RuntimeTrustStore {
        get throws { try RuntimeTrustStore(keys: [keyID: key.publicKey.rawRepresentation]) }
    }

    func publish() throws -> String {
        let digest = "sha256:" + String(repeating: "6", count: 64)
        let bundle = root.appendingPathComponent(
            "bundles/sha256/\(digest.dropFirst(7))")
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try Self.directory(bundle)
        try Self.directory(bundle.appendingPathComponent("blobs"))
        try Self.directory(blobs)
        var artifacts: [RuntimeArtifactDescriptor] = []
        for role in [
            "kernel", "root-filesystem", "package-lock",
            "control-base-filesystem", "control-writable-template",
        ] {
            let data = Data("fixture-\(role)".utf8)
            let hash = Self.hash(data)
            try Self.file(blobs.appendingPathComponent(hash), data)
            artifacts.append(RuntimeArtifactDescriptor(
                role: role, sha256: hash, sizeBytes: Int64(data.count)))
        }
        let manifest = RuntimeManifest(
            runtimeDigest: digest, profileFamily: .full,
            koalaGuestProtocol: RuntimeGuestProtocol(
                minimum: .init(major: 1, minor: 0),
                maximum: .init(major: 1, minor: 0),
                transcriptSHA256: String(repeating: "1", count: 64)),
            upstreamAdapter: RuntimeUpstreamAdapter(
                kind: "apple-containerization-v3",
                service: "com.apple.containerization.sandbox.v3", port: 1024,
                commit: "bc994b88df46207fad7775b0eabc51947e315881",
                artifactDigest: "sha256:" + String(repeating: "2", count: 64),
                evidenceSHA256: String(repeating: "3", count: 64)),
            artifacts: artifacts,
            operations: ["prepare", "exec", "ping", "shutdown"],
            sandboxCompatibility: RuntimeSandboxCompatibility(
                workerMechanism: "seatbelt-per-run", requiresProfileDigest: true),
            filesystemBuilder: "full-v1")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(manifest)
        try Self.file(bundle.appendingPathComponent("manifest.json"), data)
        try Self.file(bundle.appendingPathComponent("signature.json"), try encoder.encode(
            Envelope(
                keyId: keyID, payloadSHA256: Self.hash(data),
                signatureBase64: try key.signature(for: data).base64EncodedString())))
        return digest
    }

    private static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        guard chmod(url.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
    }

    private static func file(_ url: URL, _ data: Data) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: data),
              chmod(url.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count == 2, arguments[0] == "suite" else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let output = URL(fileURLWithPath: arguments[1], isDirectory: true)
            try FileManager.default.createDirectory(
                at: output, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let state = try StateStore(root: output.appendingPathComponent("state"))
            let storageRoot = output.appendingPathComponent("storage")
            let storage = try DiskStorageService(root: storageRoot, state: state)
            let runtimeWriter = try RuntimeWriter(
                root: output.appendingPathComponent("runtime"))
            let runtimeDigest = try runtimeWriter.publish()

            let volumeOperationID = UUID().uuidString.lowercased()
            _ = try await state.acceptOperation(OperationAcceptance(
                id: volumeOperationID, kind: "volume.create", createdAt: observedAt))
            let volumeID = UUID().uuidString.lowercased()
            let volume = try await storage.createVolume(
                id: volumeID, name: "data", capacityBytes: capacity,
                operationID: volumeOperationID).disk
            let volumePath = storageRoot.appendingPathComponent(volume.relativePath)
            let marker = Data("koala-volume-survives".utf8)
            let markerOffset = capacity - Int64(marker.count) - 64
            let descriptor = open(volumePath.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0,
                  marker.withUnsafeBytes({
                      pwrite(descriptor, $0.baseAddress, $0.count, markerOffset)
                  }) == marker.count else { throw POSIXError(.EIO) }
            close(descriptor)

            let spec = try ConfigurationParser.validateVMSpec(Data("""
            {"name":"volume-fixture","mode":"job","profile":"full","image":{"kind":"catalog","reference":"fixture","platform":"linux/arm64","digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"runtime":{"bundleDigest":"\(runtimeDigest)"},"resources":{"vcpus":2,"memoryMiB":1024,"diskMiB":256},"process":{"entrypoint":["/bin/true"]},"volumes":[{"name":"data","destination":"/data","readOnly":true}]}
            """.utf8))
            let requestVolume = spec.spec.volumes
            let runID = UUID().uuidString.lowercased()
            let vmID = UUID().uuidString.lowercased()
            let resolved = try await OCIProductionJobArtifactResolver.resolveVolumes(
                requestVolume, state: state, vmID: vmID, runID: runID)
            let createID = UUID().uuidString.lowercased()
            _ = try await state.createVM(VMCreation(
                id: vmID, name: "volume-fixture", mode: .job,
                cleanupPolicy: .remove, normalizedSpec: spec.canonicalData,
                imageDigest: "sha256:" + String(repeating: "a", count: 64),
                runtimeDigest: runtimeDigest, profileID: "full-v1",
                operationID: createID, createdAt: observedAt))
            let privateDiskID = UUID().uuidString.lowercased()
            _ = try await storage.createWritableDisk(
                id: privateDiskID, vmID: vmID, capacityBytes: privateCapacity,
                operationID: createID)
            try await LocalProductionJobComponents.ensureVolumeAttachments(
                state: state, storage: storage, vmID: vmID, volumes: resolved)
            _ = try await state.completeCreation(
                vmID: vmID, operationID: createID, completedAt: observedAt)
            let leases = LocalProductionJobComponents.runLeases(
                runID: runID, writableDiskID: privateDiskID, volumes: resolved)
            let run = try await state.beginAdmittedRun(RunCreation(
                id: runID, vmID: vmID,
                operationID: UUID().uuidString.lowercased(),
                ownerInstanceID: "volume-fixture-worker", createdAt: observedAt,
                leases: leases, reservations: [
                    RunReservation(id: UUID().uuidString.lowercased(),
                                   kind: .guestMemory, bytes: 1024 * 1_048_576),
                    RunReservation(id: UUID().uuidString.lowercased(),
                                   kind: .hostOverhead, bytes: 64 * 1_048_576),
                    RunReservation(id: UUID().uuidString.lowercased(),
                                   kind: .diskGrowth, bytes: 64 * 1_048_576),
                ]), capacity: AdmissionCapacity(
                    physicalMemoryBytes: 16 * 1024 * 1_048_576,
                    memoryReserveBytes: 0,
                    filesystemCapacityBytes: 100 * 1024 * 1_048_576,
                    filesystemAvailableBytes: 90 * 1024 * 1_048_576,
                    diskReserveBytes: 0))
            let bundles = try RuntimeBundleStore(
                root: runtimeWriter.root, trustStore: runtimeWriter.trust)
            let resolver = try RuntimeBundleLaunchPlanResolver(
                state: state, bundles: bundles, storage: storage,
                policies: ["full-v1": RuntimeResolverProfilePolicy(
                    profile: .full,
                    capabilities: RuntimeHostCapabilities(
                        profileFamily: .full,
                        additionalArtifactRoles: [
                            "control-base-filesystem", "control-writable-template",
                        ]), bootTimeoutSeconds: 90)],
                scratchRoot: output.appendingPathComponent("scratch"))
            let plan = try await resolver.resolve(WorkerLaunchRequest(
                vm: try await state.vm(id: vmID), run: run,
                spec: try await state.currentSpec(vmID: vmID)))
            let planURL = output.appendingPathComponent("plan.json")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(plan).write(to: planURL, options: .atomic)
            let planVolume = try require(plan.volumeFilesystems?.first)
            let before = try await state.disk(id: volumeID)

            let stopID = UUID().uuidString.lowercased()
            _ = try await state.beginStop(LifecycleOperationRequest(
                id: stopID, vmID: vmID, runID: runID,
                kind: "cancel-start", createdAt: observedAt))
            _ = try await state.confirmLifecycleTermination(
                runID: runID, ownerInstanceID: run.ownerInstanceID,
                at: observedAt, evidence: Data("{\"source\":\"fixture\"}".utf8),
                operationID: stopID, disposition: .stopped)
            let cleanup = JobCleanupCoordinator(store: state, storage: storage)
            await cleanup.processNow(vmID: vmID)

            let after = try await state.disk(id: volumeID)
            let privateDisk = try await state.disk(id: privateDiskID)
            let vm = try await state.vm(id: vmID)
            let cleanupState = try await state.cleanupIntent(vmID: vmID)
            let outputReport = Report(
                schemaVersion: try await state.inspect().schemaVersion,
                vmID: vmID, runID: runID, privateDiskID: privateDiskID,
                volumeID: volumeID, volumePath: volumePath.path,
                volumeFileIdentity: try require(volume.fileIdentity),
                planPath: planURL.path, planSchemaVersion: plan.schemaVersion,
                planVolumePath: planVolume.path,
                planVolumeDestination: planVolume.destination,
                planVolumeReadOnly: planVolume.readOnly,
                planVolumeIdentity: planVolume.identity,
                attachmentsBeforeCleanup: before.attachments.count,
                liveLeasesBeforeCleanup: before.liveLeaseCount,
                vmStateAfterCleanup: vm.observedState.rawValue,
                cleanupStateAfterCleanup: cleanupState?.state ?? "missing",
                privateDiskStateAfterCleanup: privateDisk.state.rawValue,
                privateDiskAbsent: !FileManager.default.fileExists(atPath:
                    storageRoot.appendingPathComponent(privateDisk.relativePath).path),
                volumeStateAfterCleanup: after.state.rawValue,
                attachmentsAfterCleanup: after.attachments.count,
                liveLeasesAfterCleanup: after.liveLeaseCount,
                volumeExistsAfterCleanup: FileManager.default.fileExists(
                    atPath: volumePath.path), markerOffset: markerOffset,
                markerBase64: marker.base64EncodedString(),
                stateDatabasePath: output.appendingPathComponent(
                    "state/state.sqlite3").path)
            let data = try encoder.encode(outputReport)
            try data.write(
                to: output.appendingPathComponent("report.json"),
                options: Data.WritingOptions.atomic)
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("koala-volume-binding-fixture: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func require<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.coderValueNotFound) }
        return value
    }
}
