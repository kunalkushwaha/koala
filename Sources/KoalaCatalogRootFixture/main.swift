import CryptoKit
import Darwin
import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaJobs
@_spi(Testing) import KoalaRuntime
import KoalaRuntimeBundle
import KoalaStorage

private let observedAt = "2026-10-04T00:00:00.000Z"
private let capacity: Int64 = 256 * 1_048_576

private struct Envelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private struct CaseReport: Codable {
    let vmID: String
    let diskID: String
    let vmState: String
    let diskState: String
    let diskExists: Bool
    let vmSpecDigests: [String]
}

private struct Report: Codable {
    let schemaVersion: Int
    let catalogDigest: String
    let runtimeDigest: String
    let rootDigest: String
    let sourcePath: String
    let sourceDevice: UInt64
    let sourceInode: UInt64
    let retainedPath: String
    let retainedDevice: UInt64
    let retainedInode: UInt64
    let retainedMode: UInt16
    let retainedStrategy: String
    let retained: CaseReport
    let cleaned: CaseReport
    let rootReferenceCount: Int64
}

private final class Factory {
    let root: URL
    let state: StateStore
    let key = Curve25519.Signing.PrivateKey()
    let keyID = "fixture-key"
    let runtimeDigest = "sha256:" + String(repeating: "b", count: 64)
    let imageDigest = "sha256:" + String(repeating: "a", count: 64)
    var catalogDigest = ""
    var rootDigest = ""
    var rootURL: URL!

    init(root: URL) async throws {
        self.root = root
        try Self.directory(root)
        state = try StateStore(root: root.appendingPathComponent("state"))
        try await publishArtifacts()
    }

    func resolver(storageRoot: URL) throws -> CatalogProductionJobArtifactResolver {
        let trust = try RuntimeTrustStore(keys: [keyID: key.publicKey.rawRepresentation])
        return try CatalogProductionJobArtifactResolver(
            state: state,
            catalogs: CatalogEntryStore(root: root, trustStore: trust),
            bundles: RuntimeBundleStore(root: root, trustStore: trust),
            catalogDigests: ["ubuntu": catalogDigest],
            runtimeDigestsByFamily: ["full-v1": runtimeDigest],
            storageRoot: storageRoot)
    }

    func acceptJob() async throws -> JobIntentSnapshot {
        let operationID = UUID().uuidString.lowercased()
        let accepted = try ConfigurationParser.validateVMSpec(Data("""
        {"name":"catalog-\(operationID.prefix(8))","mode":"job","image":{"kind":"catalog","reference":"ubuntu","platform":"linux/arm64"},"process":{"entrypoint":["/bin/true"]}}
        """.utf8))
        let identity = JobIdentity(
            operationID: operationID, vmID: UUID().uuidString.lowercased(),
            runID: UUID().uuidString.lowercased(),
            createOperationID: UUID().uuidString.lowercased(),
            startOperationID: UUID().uuidString.lowercased(),
            executionID: UUID().uuidString.lowercased(),
            executionOperationID: UUID().uuidString.lowercased(),
            writableDiskID: UUID().uuidString.lowercased())
        _ = try await state.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: accepted.canonicalData,
            requestDigest: operationID, resultJSON: Data("{}".utf8),
            createdAt: observedAt))
        return try await state.jobIntent(operationID: operationID)
    }

    private func publishArtifacts() async throws {
        let formatterRoot = root.appendingPathComponent("formatter")
        let formatter = try DiskStorageService(root: formatterRoot, state: state)
        _ = try await state.acceptOperation(OperationAcceptance(
            id: "format-root", kind: "fixture", createdAt: observedAt))
        let volumeID = UUID().uuidString.lowercased()
        _ = try await formatter.createVolume(
            id: volumeID, name: "source", capacityBytes: capacity,
            operationID: "format-root")
        let formatted = formatterRoot.appendingPathComponent(
            "volumes/\(volumeID)/data.ext4")

        let bundle = root.appendingPathComponent(
            "bundles/sha256/\(runtimeDigest.dropFirst(7))")
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try Self.directory(root.appendingPathComponent("bundles"))
        try Self.directory(root.appendingPathComponent("bundles/sha256"))
        try Self.directory(bundle)
        try Self.directory(bundle.appendingPathComponent("blobs"))
        try Self.directory(blobs)
        var descriptors: [[String: Any]] = []
        var packageLock = ""
        for (role, data) in [
            ("kernel", Data("kernel".utf8)),
            ("root-filesystem", nil),
            ("package-lock", Data("locked-packages".utf8)),
            ("control-base-filesystem", Data("control-base".utf8)),
            ("control-writable-template", Data("control-writable".utf8)),
        ] as [(String, Data?)] {
            let digest: String
            let size: Int64
            if let data {
                digest = Self.hash(data); size = Int64(data.count)
                try Self.file(blobs.appendingPathComponent(digest), data)
            } else {
                digest = try Self.hashFile(formatted); size = capacity
                rootURL = blobs.appendingPathComponent(digest)
                try FileManager.default.copyItem(at: formatted, to: rootURL)
                guard chmod(rootURL.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
                rootDigest = "sha256:" + digest
            }
            if role == "package-lock" { packageLock = digest }
            descriptors.append(["role": role, "sha256": digest, "sizeBytes": size])
        }
        let runtime: [String: Any] = [
            "schemaVersion": 1, "runtimeDigest": runtimeDigest,
            "platform": "linux/arm64", "profileFamily": "full",
            "koalaGuestProtocol": [
                "minimum": ["major": 1, "minor": 0],
                "maximum": ["major": 1, "minor": 0],
                "transcriptSHA256": String(repeating: "1", count: 64),
            ],
            "upstreamAdapter": [
                "kind": "apple-containerization-v3",
                "service": "com.apple.containerization.sandbox.v3", "port": 1024,
                "commit": String(repeating: "2", count: 40),
                "artifactDigest": "sha256:" + String(repeating: "3", count: 64),
                "evidenceSHA256": String(repeating: "4", count: 64),
            ],
            "deviceProfileMajor": 1, "artifacts": descriptors,
            "operations": ["prepare", "exec", "ping", "shutdown"],
            "sandboxCompatibility": [
                "workerMechanism": "seatbelt-per-run", "requiresProfileDigest": true,
            ],
            "filesystemBuilder": "full-v1",
        ]
        let runtimeData = try Self.canonical(runtime)
        try Self.file(bundle.appendingPathComponent("manifest.json"), runtimeData)
        try Self.sign(runtimeData, to: bundle.appendingPathComponent("signature.json"),
                      key: key, keyID: keyID)
        try await state.recordArtifact(ArtifactRecord(
            digest: runtimeDigest, kind: "runtime-bundle",
            relativePath: "bundles/sha256/\(runtimeDigest.dropFirst(7))",
            logicalBytes: Int64(runtimeData.count), verifiedAt: observedAt))
        try await state.recordArtifact(ArtifactRecord(
            digest: rootDigest, kind: "catalog-root-ext4",
            relativePath: "bundles/sha256/\(runtimeDigest.dropFirst(7))/blobs/sha256/\(rootDigest.dropFirst(7))",
            logicalBytes: capacity, verifiedAt: observedAt))

        let catalog: [String: Any] = [
            "schemaVersion": 1, "catalogId": "ubuntu-full", "catalogVersion": 1,
            "platform": "linux/arm64", "profile": "full",
            "imageDigest": imageDigest, "runtimeFamily": "full-v1",
            "resources": [
                "vcpus": 2, "memoryMiB": 1024, "diskMiB": 256,
                "measured": true, "status": "selected-default",
            ],
            "provenance": [
                "sourceReference": "docker.io/library/ubuntu:24.04",
                "packageLockSHA256": packageLock,
            ],
        ]
        let catalogData = try Self.canonical(catalog)
        catalogDigest = "sha256:" + Self.hash(catalogData)
        let entry = root.appendingPathComponent(
            "catalogs/sha256/\(catalogDigest.dropFirst(7))")
        try Self.directory(root.appendingPathComponent("catalogs"))
        try Self.directory(root.appendingPathComponent("catalogs/sha256"))
        try Self.directory(entry)
        try Self.file(entry.appendingPathComponent("manifest.json"), catalogData)
        try Self.sign(catalogData, to: entry.appendingPathComponent("signature.json"),
                      key: key, keyID: keyID)
    }

    static func hashFile(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var value = SHA256()
        while true {
            let data = try handle.read(upToCount: 1 << 20) ?? Data()
            if data.isEmpty { break }
            value.update(data: data)
        }
        return value.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func sign(
        _ data: Data, to url: URL, key: Curve25519.Signing.PrivateKey, keyID: String
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try file(url, try encoder.encode(Envelope(
            keyId: keyID, payloadSHA256: hash(data),
            signatureBase64: try key.signature(for: data).base64EncodedString())))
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
}

private func materialize(
    factory: Factory, storage: DiskStorageService,
    storageRoot: URL
) async throws -> (JobIntentSnapshot, JobResolvedArtifacts, ManagedDiskResult, URL) {
    let intent = try await factory.acceptJob()
    let artifacts = try await factory.resolver(storageRoot: storageRoot).resolve(intent)
    let spec = try ConfigurationParser.validateVMSpec(artifacts.canonicalSpec).spec
    _ = try await factory.state.createVM(VMCreation(
        id: intent.identity.vmID, name: spec.name, mode: .job, cleanupPolicy: .remove,
        normalizedSpec: artifacts.canonicalSpec, imageDigest: artifacts.imageDigest,
        runtimeDigest: artifacts.runtimeDigest, profileID: artifacts.profileID,
        operationID: intent.identity.createOperationID, createdAt: observedAt))
    try await factory.state.addArtifactReference(
        digest: artifacts.preparedImageDigest, ownerKind: .vmSpec,
        ownerID: "\(intent.identity.vmID):1")
    _ = try await factory.state.removeArtifactReference(
        digest: artifacts.preparedImageDigest, ownerKind: .operation,
        ownerID: intent.identity.operationID)
    let result = try await storage.createWritableDisk(
        id: intent.identity.writableDiskID, vmID: intent.identity.vmID,
        capacityBytes: capacity, operationID: intent.identity.createOperationID,
        template: artifacts.writableTemplate!)
    _ = try await factory.state.completeCreation(
        vmID: intent.identity.vmID, operationID: intent.identity.createOperationID,
        completedAt: observedAt)
    return (intent, artifacts, result, storageRoot.appendingPathComponent(result.disk.relativePath))
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count == 2, arguments[0] == "suite" else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let evidence = URL(fileURLWithPath: arguments[1], isDirectory: true)
            try FileManager.default.createDirectory(
                at: evidence, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let fixtureRoot = evidence.appendingPathComponent("fixture")
            let factory = try await Factory(root: fixtureRoot)
            let storageRoot = fixtureRoot.appendingPathComponent("private-storage")
            let storage = try DiskStorageService(root: storageRoot, state: factory.state)

            let retained = try await materialize(
                factory: factory, storage: storage, storageRoot: storageRoot)
            var sourceStatus = stat(), retainedStatus = stat()
            guard lstat(factory.rootURL.path, &sourceStatus) == 0,
                  lstat(retained.3.path, &retainedStatus) == 0 else {
                throw POSIXError(.ENOENT)
            }
            let cleaned = try await materialize(
                factory: factory, storage: storage, storageRoot: storageRoot)
            let removalID = UUID().uuidString.lowercased()
            _ = try await factory.state.beginVMDeletion(LifecycleOperationRequest(
                id: removalID, vmID: cleaned.0.identity.vmID,
                kind: "remove", createdAt: observedAt))
            let cleanup = JobCleanupCoordinator(store: factory.state, storage: storage)
            await cleanup.processNow(vmID: cleaned.0.identity.vmID)

            func report(
                _ value: (JobIntentSnapshot, JobResolvedArtifacts, ManagedDiskResult, URL)
            ) async throws -> CaseReport {
                let vm = try await factory.state.vm(id: value.0.identity.vmID)
                let disk = try await factory.state.disk(id: value.0.identity.writableDiskID)
                return CaseReport(
                    vmID: vm.id, diskID: disk.id, vmState: vm.observedState.rawValue,
                    diskState: disk.state.rawValue,
                    diskExists: FileManager.default.fileExists(atPath: value.3.path),
                    vmSpecDigests: try await factory.state.artifactReferences(
                        ownerKind: .vmSpec, ownerID: "\(vm.id):1").map(\.digest))
            }
            let retainedReport = try await report(retained)
            let cleanedReport = try await report(cleaned)
            let rootReferenceCount = Int64(
                (retainedReport.vmSpecDigests + cleanedReport.vmSpecDigests)
                    .filter { $0 == factory.rootDigest }.count)
            let output = Report(
                schemaVersion: try await factory.state.inspect().schemaVersion,
                catalogDigest: factory.catalogDigest,
                runtimeDigest: factory.runtimeDigest, rootDigest: factory.rootDigest,
                sourcePath: factory.rootURL.path,
                sourceDevice: UInt64(sourceStatus.st_dev),
                sourceInode: UInt64(sourceStatus.st_ino),
                retainedPath: retained.3.path,
                retainedDevice: UInt64(retainedStatus.st_dev),
                retainedInode: UInt64(retainedStatus.st_ino),
                retainedMode: UInt16(retainedStatus.st_mode & 0o777),
                retainedStrategy: retained.2.strategy.rawValue,
                retained: retainedReport, cleaned: cleanedReport,
                rootReferenceCount: rootReferenceCount)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(output)
            try data.write(
                to: evidence.appendingPathComponent("report.json"),
                options: Data.WritingOptions.atomic)
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("koala-catalog-root-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
