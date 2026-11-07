import Crypto
import KoalaSystem
import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaRuntimeBundle
import KoalaStorage
import Testing
@testable import KoalaJobs

private struct ResolverSignatureEnvelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private final class CatalogResolverFixture {
    let root: URL
    let state: StateStore
    let key = Curve25519.Signing.PrivateKey()
    let keyID = "catalog-resolver-key"
    let runtimeDigest = "sha256:" + String(repeating: "b", count: 64)
    let imageDigest = "sha256:" + String(repeating: "a", count: 64)
    let capacity = 256 * 1_048_576
    var catalogDigest = ""
    var rootDigest = ""
    var rootURL: URL!

    init(
        rootRecordKind: String = "catalog-root-ext4",
        omitRole: String? = nil,
        catalogPackageLockOverride: String? = nil
    ) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w03c2c2a-resolver-\(UUID().uuidString.lowercased())")
        try Self.directory(root)
        state = try StateStore(root: root.appendingPathComponent("state"))
        try await makeRuntime(
            rootRecordKind: rootRecordKind, omitRole: omitRole,
            catalogPackageLockOverride: catalogPackageLockOverride)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func resolver() throws -> CatalogProductionJobArtifactResolver {
        let trust = try RuntimeTrustStore(keys: [keyID: key.publicKey.rawRepresentation])
        return try CatalogProductionJobArtifactResolver(
            state: state,
            catalogs: CatalogEntryStore(root: root, trustStore: trust),
            bundles: RuntimeBundleStore(root: root, trustStore: trust),
            catalogDigests: ["ubuntu": catalogDigest],
            runtimeDigestsByFamily: ["full-v1": runtimeDigest],
            storageRoot: root)
    }

    func intent(resources: String = "") async throws -> JobIntentSnapshot {
        let id = UUID().uuidString.lowercased()
        let accepted = try ConfigurationParser.validateVMSpec(Data("""
        {"name":"catalog-job","mode":"job","image":{"kind":"catalog","reference":"ubuntu","platform":"\(HostPlatform.guest)"}\(resources),"process":{"entrypoint":["/bin/true"]}}
        """.utf8))
        let identity = JobIdentity(
            operationID: id, vmID: UUID().uuidString.lowercased(),
            runID: UUID().uuidString.lowercased(),
            createOperationID: UUID().uuidString.lowercased(),
            startOperationID: UUID().uuidString.lowercased(),
            executionID: UUID().uuidString.lowercased(),
            executionOperationID: UUID().uuidString.lowercased(),
            writableDiskID: UUID().uuidString.lowercased())
        _ = try await state.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: accepted.canonicalData,
            requestDigest: id, resultJSON: Data("{}".utf8),
            createdAt: "2026-10-04T00:00:00.000Z"))
        return try await state.jobIntent(operationID: id)
    }

    private func makeRuntime(
        rootRecordKind: String, omitRole: String?,
        catalogPackageLockOverride: String?
    ) async throws {
        let formatStorage = root.appendingPathComponent("format-storage")
        let formatter = try DiskStorageService(root: formatStorage, state: state)
        _ = try await state.acceptOperation(OperationAcceptance(
            id: "format-root", kind: "test", createdAt: "2026-10-04T00:00:00.000Z"))
        let volumeID = UUID().uuidString.lowercased()
        _ = try await formatter.createVolume(
            id: volumeID, name: "catalog-source", capacityBytes: Int64(capacity),
            operationID: "format-root")
        let formatted = formatStorage.appendingPathComponent(
            "volumes/\(volumeID)/data.ext4")

        let bundle = root.appendingPathComponent(
            "bundles/sha256/\(runtimeDigest.dropFirst(7))")
        let blobs = bundle.appendingPathComponent("blobs/sha256")
        try Self.directory(root.appendingPathComponent("bundles"))
        try Self.directory(root.appendingPathComponent("bundles/sha256"))
        try Self.directory(bundle)
        try Self.directory(bundle.appendingPathComponent("blobs"))
        try Self.directory(blobs)

        var artifacts: [[String: Any]] = []
        let values: [(String, Data?)] = [
            ("kernel", Data("kernel".utf8)),
            ("root-filesystem", nil),
            ("package-lock", Data("locked-packages".utf8)),
            ("control-base-filesystem", Data("control-base".utf8)),
            ("control-writable-template", Data("control-writable".utf8)),
        ]
        var packageHash = ""
        for (role, data) in values where role != omitRole {
            let digest: String
            let size: Int
            if let data {
                digest = Self.hash(data); size = data.count
                try Self.file(blobs.appendingPathComponent(digest), data)
            } else {
                digest = try Self.hashFile(formatted); size = capacity
                let destination = blobs.appendingPathComponent(digest)
                try FileManager.default.copyItem(at: formatted, to: destination)
                guard chmod(destination.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
                rootURL = destination; rootDigest = "sha256:" + digest
            }
            if role == "package-lock" { packageHash = digest }
            artifacts.append(["role": role, "sha256": digest, "sizeBytes": size])
        }
        let manifest: [String: Any] = [
            "schemaVersion": 1, "runtimeDigest": runtimeDigest,
            "platform": "\(HostPlatform.guest)", "profileFamily": "full",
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
            "deviceProfileMajor": HostPlatform.deviceProfileMajor, "artifacts": artifacts,
            "operations": ["prepare", "exec", "ping", "shutdown"],
            "sandboxCompatibility": [
                "workerMechanism": HostPlatform.workerMechanism, "requiresProfileDigest": true,
            ],
            "filesystemBuilder": "full-v1",
        ]
        let manifestData = try Self.canonical(manifest)
        try Self.file(bundle.appendingPathComponent("manifest.json"), manifestData)
        try Self.sign(
            manifestData, to: bundle.appendingPathComponent("signature.json"),
            key: key, keyID: keyID)
        try await state.recordArtifact(ArtifactRecord(
            digest: runtimeDigest, kind: "runtime-bundle",
            relativePath: "bundles/sha256/\(runtimeDigest.dropFirst(7))",
            logicalBytes: Int64(manifestData.count), verifiedAt: "2026-10-04T00:00:00.000Z"))
        try await state.recordArtifact(ArtifactRecord(
            digest: rootDigest, kind: rootRecordKind,
            relativePath: "bundles/sha256/\(runtimeDigest.dropFirst(7))/blobs/sha256/\(rootDigest.dropFirst(7))",
            logicalBytes: Int64(capacity), verifiedAt: "2026-10-04T00:00:00.000Z"))

        let catalog: [String: Any] = [
            "schemaVersion": 1, "catalogId": "ubuntu-full", "catalogVersion": 1,
            "platform": "\(HostPlatform.guest)", "profile": "full",
            "imageDigest": imageDigest, "runtimeFamily": "full-v1",
            "resources": [
                "vcpus": 2, "memoryMiB": 1024, "diskMiB": 256,
                "measured": true, "status": "selected-default",
            ],
            "provenance": [
                "sourceReference": "docker.io/library/ubuntu:24.04",
                "packageLockSHA256": catalogPackageLockOverride ?? packageHash,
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
        try Self.sign(
            catalogData, to: entry.appendingPathComponent("signature.json"),
            key: key, keyID: keyID)
    }

    private static func sign(
        _ payload: Data, to url: URL,
        key: Curve25519.Signing.PrivateKey, keyID: String
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try file(url, try encoder.encode(ResolverSignatureEnvelope(
            keyId: keyID, payloadSHA256: hash(payload),
            signatureBase64: try key.signature(for: payload).base64EncodedString())))
    }

    private static func canonical(_ value: Any) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func hashFile(_ url: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: url); defer { try? input.close() }
        var hash = SHA256()
        while true {
            let data = try input.read(upToCount: 1 << 20) ?? Data()
            if data.isEmpty { break }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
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
            attributes: [.posixPermissions: 0o600]), chmod(url.path, 0o600) == 0 else {
            throw POSIXError(.EACCES)
        }
    }
}

private func componentCode(
    _ operation: () async throws -> Void
) async -> String? {
    do { try await operation(); return nil }
    catch ProductionJobComponentError.definite(let code) { return code }
    catch ProductionJobComponentError.refused(let code, _) { return code }
    catch { return nil }
}

@Test func catalogResolverBindsSignedFullRuntimeAndRoot() async throws {
    let fixture = try await CatalogResolverFixture()
    let intent = try await fixture.intent()
    let artifacts = try await fixture.resolver().resolve(intent)
    let spec = try ConfigurationParser.validateVMSpec(artifacts.canonicalSpec).spec
    let template = try #require(artifacts.writableTemplate)

    #expect(artifacts.imageDigest == fixture.imageDigest)
    #expect(artifacts.runtimeDigest == fixture.runtimeDigest)
    #expect(artifacts.preparedImageDigest == fixture.rootDigest)
    #expect(artifacts.profileID == "full")
    #expect(artifacts.vcpus == 2 && artifacts.memoryMiB == 1024 && artifacts.diskMiB == 256)
    #expect(spec.profile == .full && spec.resources == VMResources(
        vcpus: 2, memoryMiB: 1024, diskMiB: 256))
    #expect(template.url == fixture.rootURL.standardizedFileURL)
    #expect(template.identity.sizeBytes == Int64(fixture.capacity))
    #expect(try await fixture.state.artifactReferences(
        ownerKind: .operation, ownerID: intent.identity.operationID).map(\.digest)
        == [fixture.rootDigest])
}

@Test func catalogResolverRejectsResourceAndArtifactRecordMismatch() async throws {
    let fixture = try await CatalogResolverFixture()
    let acceptedOverride = try await fixture.intent(resources:
        ",\"resources\":{\"vcpus\":4,\"memoryMiB\":2048,\"diskMiB\":256}")
    let overridden = try await fixture.resolver().resolve(acceptedOverride)
    #expect(overridden.vcpus == 4 && overridden.memoryMiB == 2048)
    let wrongResources = try await fixture.intent(resources:
        ",\"resources\":{\"vcpus\":4,\"memoryMiB\":2048,\"diskMiB\":512}")
    #expect(await componentCode {
        _ = try await fixture.resolver().resolve(wrongResources)
    } == "IMAGE_INCOMPATIBLE")
    let wrongRecord = try await CatalogResolverFixture(
        rootRecordKind: "prepared-root-ext4")
    #expect(await componentCode {
        _ = try await wrongRecord.resolver().resolve(try await wrongRecord.intent())
    } == "RUNTIME_INCOMPATIBLE")
}

@Test func catalogResolverRejectsRootReplacement() async throws {
    let fixture = try await CatalogResolverFixture()
    var changed = stat()
    #expect(lstat(fixture.rootURL.path, &changed) == 0)
    let replacement = fixture.rootURL.deletingLastPathComponent()
        .appendingPathComponent("replacement")
    try FileManager.default.copyItem(at: fixture.rootURL, to: replacement)
    let output = try FileHandle(forWritingTo: replacement)
    try output.write(contentsOf: Data([0xff]))
    try output.close()
    try FileManager.default.removeItem(at: fixture.rootURL)
    try FileManager.default.moveItem(at: replacement, to: fixture.rootURL)
    #expect(await componentCode {
        _ = try await fixture.resolver().resolve(try await fixture.intent())
    } == "RUNTIME_CORRUPT")
    // C36 (#398): the create's reason names the repair.
    await #expect(throws: ProductionJobComponentError.refused(
        code: "RUNTIME_CORRUPT", reason: "a file of the VM's runtime is damaged (it no longer matches its digest); "
            + "nothing was created. Fix: koala system install")) {
        _ = try await fixture.resolver().resolve(try await fixture.intent())
    }
}

@Test func catalogResolverRejectsMissingRoleAndPackageLockMismatch() async throws {
    let missingRole = try await CatalogResolverFixture(
        omitRole: "control-base-filesystem")
    #expect(await componentCode {
        _ = try await missingRole.resolver().resolve(try await missingRole.intent())
    } == "RUNTIME_INCOMPATIBLE")

    let wrongPackage = try await CatalogResolverFixture(
        catalogPackageLockOverride: String(repeating: "0", count: 64))
    #expect(await componentCode {
        _ = try await wrongPackage.resolver().resolve(try await wrongPackage.intent())
    } == "RUNTIME_INCOMPATIBLE")
}
