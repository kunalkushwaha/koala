import Crypto
import KoalaSystem
import Foundation
@_spi(Testing) import KoalaCore
@testable import KoalaRuntime
import KoalaManager
import KoalaRuntimeBundle
import KoalaStorage
import KoalaWorker
import Testing

/// L01C2: the resolver clones runtime files and never falls back to a copy,
/// so these tests need a file system with reflink: APFS on macOS, XFS or
/// btrfs on Linux. Linux's behavior on other file systems (ext4) is L06's
/// decision. Skips are reported with this reason, never silent.
private let reflinkAvailable: Bool = {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("koala-reflink-\(UUID().uuidString)")
    guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil
    else { return false }
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent("source")
    guard FileManager.default.createFile(atPath: source.path, contents: Data("x".utf8)) else { return false }
    return cloneFile(source.path, directory.appendingPathComponent("clone").path) == 0
}()
private let needsReflink = "needs a file system with reflink (Linux on ext4 has none; L06 decides the fallback)"

private struct ResolverSignatureEnvelope: Encodable {
    let schemaVersion = 1
    let algorithm = "ed25519"
    let keyId: String
    let payloadSHA256: String
    let signatureBase64: String
}

private final class ResolverFixture: @unchecked Sendable {
    let root: URL
    let bundleRoot: URL
    let imageRoot: URL
    let state: StateStore
    let storage: DiskStorageService
    let key = Curve25519.Signing.PrivateKey()
    let keyID = "c10c-test-key"

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-c10c-\(UUID().uuidString.lowercased())")
        bundleRoot = root.appendingPathComponent("runtime")
        imageRoot = root.appendingPathComponent("images")
        try Self.directory(root)
        try Self.directory(bundleRoot)
        try Self.directory(imageRoot)
        try Self.directory(imageRoot.appendingPathComponent("prepared"))
        try Self.directory(imageRoot.appendingPathComponent("prepared/blobs"))
        try Self.directory(imageRoot.appendingPathComponent("prepared/blobs/sha256"))
        try Self.directory(bundleRoot.appendingPathComponent("bundles"))
        try Self.directory(bundleRoot.appendingPathComponent("bundles/sha256"))
        state = try StateStore(root: root.appendingPathComponent("state"))
        storage = try DiskStorageService(
            root: root.appendingPathComponent("storage"), state: state)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func bundle(profile: RuntimeProfileFamily, character: Character) throws -> String {
        let digest = "sha256:" + String(repeating: character, count: 64)
        let directory = bundleRoot.appendingPathComponent(
            "bundles/sha256/\(digest.dropFirst(7))")
        try Self.directory(directory)
        try Self.directory(directory.appendingPathComponent("blobs"))
        let blobs = directory.appendingPathComponent("blobs/sha256")
        try Self.directory(blobs)
        let roles = profile == .lean
            ? ["kernel", "init-filesystem", "base-filesystem"]
            : ["kernel", "root-filesystem", "package-lock",
               "control-base-filesystem", "control-writable-template"]
        var artifacts: [RuntimeArtifactDescriptor] = []
        for (index, role) in roles.enumerated() {
            let data = Data("\(character)-\(index)-\(role)".utf8)
            let hash = Self.sha256(data)
            try Self.file(blobs.appendingPathComponent(hash), data)
            artifacts.append(RuntimeArtifactDescriptor(
                role: role, sha256: hash, sizeBytes: Int64(data.count)))
        }
        let manifest = RuntimeManifest(
            runtimeDigest: digest, profileFamily: profile,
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
            filesystemBuilder: "builder-v1")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let manifestData = try encoder.encode(manifest)
        try Self.file(directory.appendingPathComponent("manifest.json"), manifestData)
        try Self.file(directory.appendingPathComponent("signature.json"), try encoder.encode(
            ResolverSignatureEnvelope(
                keyId: keyID, payloadSHA256: Self.sha256(manifestData),
                signatureBase64: try key.signature(for: manifestData)
                    .base64EncodedString())))
        return digest
    }

    func makeRequest(
        profile: WorkerProfile, digest: String,
        retainedSpec: Bool = false, withLease: Bool = true,
        normalizedDigest: String? = nil, mode: VMMode = .environment,
        prepared: Data? = Data("default-oci-workload".utf8),
        volume: (destination: String, readOnly: Bool)? = nil,
        includeVolumeLease: Bool = true, omitVolumes: Bool = false
    ) async throws -> WorkerLaunchRequest {
        let vmID = "vm-\(profile.rawValue)"
        let diskID = UUID().uuidString.lowercased()
        let operationID = "create-\(profile.rawValue)"
        let normalized = try Self.spec(
            profile: profile, digest: normalizedDigest ?? digest, mode: mode,
            volume: volume, omitVolumes: omitVolumes)
        _ = try await state.createVM(VMCreation(
            id: vmID, name: vmID, mode: mode,
            cleanupPolicy: mode == .job ? .remove : .retain,
            normalizedSpec: normalized,
            imageDigest: "sha256:" + String(repeating: "e", count: 64),
            runtimeDigest: digest, profileID: "\(profile.rawValue)-v1",
            operationID: operationID, createdAt: "2027-01-01T00:00:00.000Z"))
        _ = try await state.completeCreation(
            vmID: vmID, operationID: operationID,
            completedAt: "2027-01-01T00:00:01.000Z")
        let firstSpec = try await state.currentSpec(vmID: vmID)
        // W01F: every lean VM boots a prepared image; full VMs use the catalog.
        if let prepared, profile == .lean {
            _ = try await addPrepared(
                prepared, vmID: vmID, generation: firstSpec.generation)
        }
        let diskOperationID = "disk-\(profile.rawValue)"
        _ = try await state.acceptOperation(OperationAcceptance(
            id: diskOperationID, vmID: vmID, kind: "disk.create",
            createdAt: "2027-01-01T00:00:01.500Z"))
        _ = try await storage.createWritableDisk(
            id: diskID, vmID: vmID, capacityBytes: 128 * 1024 * 1024,
            operationID: diskOperationID)
        var volumeDiskID: String?
        if let volume {
            let volumeOperationID = "volume-\(profile.rawValue)"
            _ = try await state.acceptOperation(OperationAcceptance(
                id: volumeOperationID, kind: "volume.create",
                createdAt: "2027-01-01T00:00:01.600Z"))
            let created = try await storage.createVolume(
                id: UUID().uuidString.lowercased(), name: "data",
                capacityBytes: 128 * 1024 * 1024,
                operationID: volumeOperationID).disk
            try await storage.attachVolume(
                id: created.id, vmID: vmID,
                destination: volume.destination, readOnly: volume.readOnly)
            volumeDiskID = created.id
        }
        if retainedSpec {
            _ = try await state.replaceStoppedSpec(SpecAppend(
                vmID: vmID, expectedGeneration: 1, normalizedSpec: normalized,
                imageDigest: firstSpec.imageDigest, runtimeDigest: digest,
                profileID: firstSpec.profileID,
                createdAt: "2027-01-01T00:00:02.000Z"))
        }
        var leases = withLease
            ? [RunLease(id: "lease-\(profile.rawValue)", diskID: diskID)] : []
        if let volumeDiskID, includeVolumeLease {
            leases.append(RunLease(
                id: "volume-lease-\(profile.rawValue)", diskID: volumeDiskID))
        }
        let run = try await state.beginRun(RunCreation(
            id: "run-\(profile.rawValue)", vmID: vmID,
            operationID: "start-\(profile.rawValue)",
            ownerInstanceID: "worker-\(profile.rawValue)",
            createdAt: "2027-01-01T00:00:03.000Z",
            leases: leases,
            reservations: []))
        return WorkerLaunchRequest(
            vm: try await state.vm(id: vmID), run: run,
            spec: retainedSpec ? firstSpec : try await state.currentSpec(vmID: vmID))
    }

    func resolver(profile: WorkerProfile) throws -> RuntimeBundleLaunchPlanResolver {
        let family: RuntimeProfileFamily = profile == .lean ? .lean : .full
        let extras: Set<String> = profile == .full
            ? ["control-base-filesystem", "control-writable-template"] : []
        return try RuntimeBundleLaunchPlanResolver(
            state: state,
            bundles: RuntimeBundleStore(
                root: bundleRoot,
                trustStore: RuntimeTrustStore(keys: [
                    keyID: key.publicKey.rawRepresentation,
                ])),
            storage: storage,
            policies: ["\(profile.rawValue)-v1": RuntimeResolverProfilePolicy(
                profile: profile,
                capabilities: RuntimeHostCapabilities(
                    profileFamily: family, additionalArtifactRoles: extras),
                bootTimeoutSeconds: profile == .lean ? 30 : 90)],
            scratchRoot: root.appendingPathComponent("scratch"),
            preparedImageRoot: imageRoot)
    }

    @discardableResult
    func addPrepared(
        _ data: Data, vmID: String, generation: Int64,
        kind: String = "prepared-ext4"
    ) async throws -> URL {
        let digest = "sha256:" + Self.sha256(data)
        let relative = "prepared/blobs/sha256/\(digest.dropFirst(7))"
        let url = imageRoot.appendingPathComponent(relative)
        try Self.file(url, data)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o400], ofItemAtPath: url.path)
        try await state.recordArtifact(ArtifactRecord(
            digest: digest, kind: kind, relativePath: relative,
            logicalBytes: Int64(data.count), verifiedAt: "2027-01-01T00:00:00.000Z"))
        try await state.addArtifactReference(
            digest: digest, ownerKind: .vmSpec, ownerID: "\(vmID):\(generation)")
        return url
    }

    private static func spec(
        profile: WorkerProfile, digest: String, mode: VMMode,
        volume: (destination: String, readOnly: Bool)?, omitVolumes: Bool
    ) throws -> Data {
        let cpu = profile == .lean ? 1 : 2
        let memory = profile == .lean ? 384 : 1024
        var object: [String: Any] = [
            "image": [
                "kind": "oci", "platform": "linux/arm64", "reference": "test",
            ],
            "mode": mode.rawValue, "name": "resolver", "profile": profile.rawValue,
            "resources": ["diskMiB": 1024, "memoryMiB": memory, "vcpus": cpu],
            "runtime": ["bundleDigest": digest], "volumes": [],
        ]
        if let volume {
            object["volumes"] = [[
                "name": "data", "destination": volume.destination,
                "readOnly": volume.readOnly,
            ]]
        } else if omitVolumes {
            object.removeValue(forKey: "volumes")
        }
        return try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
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
            throw RuntimeBundleError.corrupt
        }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A shared runtime image is never attached directly: the plan names a
/// per-run clone with the same bytes and a different inode.
private func expectPerRunRootClone(_ plan: WorkerLaunchPlan, run: String) throws {
    #expect(plan.rootFilesystemPath.hasSuffix("/scratch/\(run)/runtime-root.ext4"))
    #expect(try WorkerFileIdentity.capture(path: plan.rootFilesystemPath)
        == plan.rootFilesystemIdentity)
    var status = stat()
    #expect(lstat(plan.rootFilesystemPath, &status) == 0 && status.st_mode & 0o777 == 0o600)
}

/// W01F: a lean plan's root is a per-run clone of the pinned prepared image
/// and the runtime's base filesystem is a separate control root.
private func expectLeanImageRoot(_ plan: WorkerLaunchPlan, run: String, workload: Data) throws {
    #expect(plan.rootFilesystemPath.hasSuffix("/scratch/\(run)/workload-root.ext4"))
    #expect(try Data(contentsOf: URL(fileURLWithPath: plan.rootFilesystemPath)) == workload)
    #expect(try WorkerFileIdentity.capture(path: plan.rootFilesystemPath) == plan.rootFilesystemIdentity)
    #expect(plan.controlFilesystemPath?.contains("/runtime/bundles/sha256/") == true)
    #expect(plan.controlFilesystemIdentity != nil && plan.controlFilesystemPath != plan.rootFilesystemPath)
}

@Test(.enabled(if: reflinkAvailable, Comment(rawValue: needsReflink)))
func leanServiceVMBootsItsImage() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .lean, character: "d")
    let workload = Data("service-oci-workload".utf8)
    let request = try await fixture.makeRequest(profile: .lean, digest: digest, mode: .service, prepared: workload)
    try expectLeanImageRoot(try await fixture.resolver(profile: .lean).resolve(request),
                            run: request.run.id, workload: workload)

}

@Test func leanEnvironmentWithoutAPreparedImageIsRefused() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .lean, character: "e")
    let request = try await fixture.makeRequest(profile: .lean, digest: digest, prepared: nil)
    await #expect(throws: RuntimeProcessError.self) {
        try await fixture.resolver(profile: .lean).resolve(request)
    }
}

@Test(.enabled(if: reflinkAvailable, Comment(rawValue: needsReflink)))
func leanResolverBindsSignedArtifactsGenerationResourcesAndC05Disk() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .lean, character: "a")
    let request = try await fixture.makeRequest(profile: .lean, digest: digest)
    let plan = try await fixture.resolver(profile: .lean).resolve(request)
    #expect(plan.profile == .lean && plan.runtimeDigest == digest)
    #expect(plan.cpuCount == 1 && plan.memoryMiB == 384 && plan.bootTimeoutSeconds == 30)
    #expect(plan.initialFilesystemPath.contains("/blobs/sha256/"))
    // W01F: an environment VM boots its image, with Koala's control root apart.
    try expectLeanImageRoot(plan, run: "run-lean", workload: Data("default-oci-workload".utf8))
    #expect(plan.writableFilesystemPath.hasSuffix("/vms/vm-lean/writable.ext4"))
    #expect(try WorkerFileIdentity.capture(path: plan.kernelPath) == plan.kernelIdentity)
    #expect(try WorkerFileIdentity.capture(path: plan.writableFilesystemPath)
        == plan.writableFilesystemIdentity)
}

@Test(.enabled(if: reflinkAvailable, Comment(rawValue: needsReflink)))
func resolverAcceptsLegacyNoVolumeSpecWithoutDurableAttachments() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .lean, character: "0")
    let request = try await fixture.makeRequest(
        profile: .lean, digest: digest, omitVolumes: true)
    let plan = try await fixture.resolver(profile: .lean).resolve(request)
    #expect(plan.schemaVersion == 2)
    #expect(plan.volumeFilesystems == nil)
}

@Test(.enabled(if: reflinkAvailable, Comment(rawValue: needsReflink)))
func leanJobResolverBindsPinnedPreparedRootAndSeparateControlRoot() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .lean, character: "8")
    let workload = Data("immutable-oci-workload".utf8)
    let request = try await fixture.makeRequest(
        profile: .lean, digest: digest, mode: .job, prepared: workload)
    let plan = try await fixture.resolver(profile: .lean).resolve(request)

    #expect(plan.schemaVersion == 2)
    #expect(plan.rootFilesystemPath.hasSuffix("/\(request.run.id)/workload-root.ext4"))
    #expect(plan.controlFilesystemPath?.contains("/runtime/bundles/sha256/") == true)
    #expect(plan.controlFilesystemPath != plan.rootFilesystemPath)
    #expect(plan.controlFilesystemIdentity != nil)
    #expect(try WorkerFileIdentity.capture(path: plan.rootFilesystemPath)
        == plan.rootFilesystemIdentity)
    let staged = try FileManager.default.attributesOfItem(
        atPath: plan.rootFilesystemPath)[.posixPermissions] as? NSNumber
    #expect(staged?.intValue == 0o600)
    #expect(try Data(contentsOf: URL(fileURLWithPath: plan.rootFilesystemPath)) == workload)
}

@Test func leanJobResolverRejectsMissingMultipleWrongKindAndChangedPreparedRoots() async throws {
    let missing = try ResolverFixture()
    let missingDigest = try missing.bundle(profile: .lean, character: "9")
    let missingRequest = try await missing.makeRequest(
        profile: .lean, digest: missingDigest, mode: .job, prepared: nil)
    await #expect(throws: RuntimeProcessError.self) {
        try await missing.resolver(profile: .lean).resolve(missingRequest)
    }

    let multiple = try ResolverFixture()
    let multipleDigest = try multiple.bundle(profile: .lean, character: "a")
    let multipleRequest = try await multiple.makeRequest(
        profile: .lean, digest: multipleDigest, mode: .job,
        prepared: Data("first".utf8))
    _ = try await multiple.addPrepared(
        Data("second".utf8), vmID: multipleRequest.vm.id,
        generation: multipleRequest.spec.generation)
    await #expect(throws: RuntimeProcessError.self) {
        try await multiple.resolver(profile: .lean).resolve(multipleRequest)
    }

    let wrong = try ResolverFixture()
    let wrongDigest = try wrong.bundle(profile: .lean, character: "b")
    let wrongRequest = try await wrong.makeRequest(
        profile: .lean, digest: wrongDigest, mode: .job, prepared: nil)
    _ = try await wrong.addPrepared(
        Data("wrong-kind".utf8), vmID: wrongRequest.vm.id,
        generation: wrongRequest.spec.generation, kind: "oci-layer")
    await #expect(throws: RuntimeProcessError.self) {
        try await wrong.resolver(profile: .lean).resolve(wrongRequest)
    }

    let changed = try ResolverFixture()
    let changedDigest = try changed.bundle(profile: .lean, character: "c")
    let changedRequest = try await changed.makeRequest(
        profile: .lean, digest: changedDigest, mode: .job,
        prepared: Data("original".utf8))
    let records = try await changed.state.artifactReferences(
        ownerKind: .vmSpec,
        ownerID: "\(changedRequest.vm.id):\(changedRequest.spec.generation)")
    let prepared = try #require(records.first { $0.kind == "prepared-ext4" })
    let path = changed.imageRoot.appendingPathComponent(prepared.relativePath)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: path.path)
    try Data("modified".utf8).write(to: path)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o400], ofItemAtPath: path.path)
    await #expect(throws: RuntimeProcessError.self) {
        try await changed.resolver(profile: .lean).resolve(changedRequest)
    }
}

@Test(.enabled(if: reflinkAvailable, Comment(rawValue: needsReflink)))
func fullResolverKeepsPersistentRootAndClonesVerifiedControlOverlay() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .full, character: "b")
    let request = try await fixture.makeRequest(profile: .full, digest: digest)
    let plan = try await fixture.resolver(profile: .full).resolve(request)
    #expect(plan.profile == .full && plan.cpuCount == 2 && plan.memoryMiB == 1024)
    #expect(plan.initialFilesystemPath.hasSuffix("/vms/vm-full/writable.ext4"))
    try expectPerRunRootClone(plan, run: "run-full")
    #expect(plan.writableFilesystemPath.hasSuffix("/run-full/control-writable.ext4"))
    #expect(plan.initialFilesystemIdentity != plan.writableFilesystemIdentity)
    let bundle = try RuntimeBundleStore(
        root: fixture.bundleRoot,
        trustStore: RuntimeTrustStore(keys: [
            fixture.keyID: fixture.key.publicKey.rawRepresentation,
        ])).verify(digest: digest)
    let template = try #require(bundle.artifacts.first {
        $0.descriptor.role == "root-filesystem"
    })
    #expect(plan.initialFilesystemPath != template.url.path)
}

@Test(.enabled(if: reflinkAvailable, Comment(rawValue: needsReflink)))
func resolverBindsExactLeaseBackedVolumesForLeanAndFullPlans() async throws {
    for (profile, readOnly) in [(WorkerProfile.lean, false), (.full, true)] {
        let fixture = try ResolverFixture()
        let digest = try fixture.bundle(
            profile: profile == .lean ? .lean : .full,
            character: profile == .lean ? "4" : "5")
        let request = try await fixture.makeRequest(
            profile: profile, digest: digest,
            volume: (destination: "/data", readOnly: readOnly))
        let plan = try await fixture.resolver(profile: profile).resolve(request)
        let volume = try #require(plan.volumeFilesystems?.first)
        #expect(plan.schemaVersion == 3)
        #expect(plan.volumeFilesystems?.count == 1)
        #expect(volume.destination == "/data" && volume.readOnly == readOnly)
        #expect(volume.path.contains("/storage/volumes/"))
        #expect(try WorkerFileIdentity.capture(path: volume.path) == volume.identity)
    }
}

@Test func resolverRejectsAttachedVolumeWithoutAcceptedRunLease() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .lean, character: "3")
    let request = try await fixture.makeRequest(
        profile: .lean, digest: digest,
        volume: (destination: "/data", readOnly: false),
        includeVolumeLease: false)
    await #expect(throws: RuntimeProcessError.self) {
        try await fixture.resolver(profile: .lean).resolve(request)
    }
}

@Test func resolverRejectsIdentityReplacedAttachedVolume() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .lean, character: "2")
    let request = try await fixture.makeRequest(
        profile: .lean, digest: digest,
        volume: (destination: "/data", readOnly: false))
    let disk = try #require(try await fixture.state.disks().first {
        $0.kind == .volume
    })
    let path = fixture.root.appendingPathComponent("storage/\(disk.relativePath)")
    let replacement = path.deletingLastPathComponent().appendingPathComponent("replacement")
    try FileManager.default.copyItem(at: path, to: replacement)
    try FileManager.default.removeItem(at: path)
    try FileManager.default.moveItem(at: replacement, to: path)
    await #expect(throws: RuntimeProcessError.self) {
        try await fixture.resolver(profile: .lean).resolve(request)
    }
}

@Test func resolverRejectsUnpinnedOrStaleRunBeforeReturningPaths() async throws {
    let noLease = try ResolverFixture()
    let firstDigest = try noLease.bundle(profile: .lean, character: "c")
    let unpinned = try await noLease.makeRequest(
        profile: .lean, digest: firstDigest, withLease: false)
    await #expect(throws: RuntimeProcessError.self) {
        try await noLease.resolver(profile: .lean).resolve(unpinned)
    }

    let stale = try ResolverFixture()
    let secondDigest = try stale.bundle(profile: .lean, character: "d")
    let oldSpec = try await stale.makeRequest(
        profile: .lean, digest: secondDigest, retainedSpec: true)
    await #expect(throws: RuntimeProcessError.self) {
        try await stale.resolver(profile: .lean).resolve(oldSpec)
    }
}

@Test func resolverRejectsNormalizedSelectorMismatchAndNonstartingVM() async throws {
    let mismatch = try ResolverFixture()
    let digest = try mismatch.bundle(profile: .lean, character: "e")
    let request = try await mismatch.makeRequest(
        profile: .lean, digest: digest,
        normalizedDigest: "sha256:" + String(repeating: "f", count: 64))
    await #expect(throws: RuntimeProcessError.self) {
        try await mismatch.resolver(profile: .lean).resolve(request)
    }

    let running = try ResolverFixture()
    let runningDigest = try running.bundle(profile: .lean, character: "6")
    let starting = try await running.makeRequest(profile: .lean, digest: runningDigest)
    _ = try await running.state.markRunReady(
        runID: starting.run.id, ownerInstanceID: starting.run.ownerInstanceID,
        completedAt: "2027-01-01T00:00:04.000Z")
    let runningRequest = WorkerLaunchRequest(
        vm: try await running.state.vm(id: starting.vm.id),
        run: try await running.state.run(id: starting.run.id), spec: starting.spec)
    await #expect(throws: RuntimeProcessError.self) {
        try await running.resolver(profile: .lean).resolve(runningRequest)
    }
}

@Test func resolverRejectsUnsafeRunIdentityBeforePathOrStorageResolution() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .full, character: "7")
    let request = try await fixture.makeRequest(profile: .full, digest: digest)
    let encoded = try JSONEncoder().encode(request.run)
    var object = try #require(
        JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    object["id"] = "../escape"
    let unsafeRun = try JSONDecoder().decode(
        RunSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
    let unsafeRequest = WorkerLaunchRequest(
        vm: request.vm, run: unsafeRun, spec: request.spec)

    await #expect(
        throws: RuntimeProcessError.invalidConfiguration("run identity")
    ) {
        try await fixture.resolver(profile: .full).resolve(unsafeRequest)
    }
    #expect(!FileManager.default.fileExists(
        atPath: fixture.root.appendingPathComponent("escape").path))
}
