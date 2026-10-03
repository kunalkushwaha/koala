import CryptoKit
import Darwin
import Foundation
@_spi(Testing) import KoalaCore
@testable import KoalaRuntime
import KoalaManager
import KoalaRuntimeBundle
import KoalaStorage
import KoalaWorker
import Testing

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
    let state: StateStore
    let storage: DiskStorageService
    let key = Curve25519.Signing.PrivateKey()
    let keyID = "c10c-test-key"

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-c10c-\(UUID().uuidString.lowercased())")
        bundleRoot = root.appendingPathComponent("runtime")
        try Self.directory(root)
        try Self.directory(bundleRoot)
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
        normalizedDigest: String? = nil
    ) async throws -> WorkerLaunchRequest {
        let vmID = "vm-\(profile.rawValue)"
        let diskID = UUID().uuidString.lowercased()
        let operationID = "create-\(profile.rawValue)"
        let normalized = Self.spec(profile: profile, digest: normalizedDigest ?? digest)
        _ = try await state.createVM(VMCreation(
            id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: normalized,
            imageDigest: "sha256:" + String(repeating: "e", count: 64),
            runtimeDigest: digest, profileID: "\(profile.rawValue)-v1",
            operationID: operationID, createdAt: "2027-01-01T00:00:00.000Z"))
        _ = try await state.completeCreation(
            vmID: vmID, operationID: operationID,
            completedAt: "2027-01-01T00:00:01.000Z")
        let firstSpec = try await state.currentSpec(vmID: vmID)
        let diskOperationID = "disk-\(profile.rawValue)"
        _ = try await state.acceptOperation(OperationAcceptance(
            id: diskOperationID, vmID: vmID, kind: "disk.create",
            createdAt: "2027-01-01T00:00:01.500Z"))
        _ = try await storage.createWritableDisk(
            id: diskID, vmID: vmID, capacityBytes: 128 * 1024 * 1024,
            operationID: diskOperationID)
        if retainedSpec {
            _ = try await state.replaceStoppedSpec(SpecAppend(
                vmID: vmID, expectedGeneration: 1, normalizedSpec: normalized,
                imageDigest: firstSpec.imageDigest, runtimeDigest: digest,
                profileID: firstSpec.profileID,
                createdAt: "2027-01-01T00:00:02.000Z"))
        }
        let run = try await state.beginRun(RunCreation(
            id: "run-\(profile.rawValue)", vmID: vmID,
            operationID: "start-\(profile.rawValue)",
            ownerInstanceID: "worker-\(profile.rawValue)",
            createdAt: "2027-01-01T00:00:03.000Z",
            leases: withLease ? [RunLease(id: "lease-\(profile.rawValue)", diskID: diskID)] : [],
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
            scratchRoot: root.appendingPathComponent("scratch"))
    }

    private static func spec(profile: WorkerProfile, digest: String) -> Data {
        let cpu = profile == .lean ? 1 : 2
        let memory = profile == .lean ? 384 : 1024
        return Data((
            "{\"image\":{\"kind\":\"oci\",\"platform\":\"linux/arm64\"," +
            "\"reference\":\"test\"},\"mode\":\"environment\"," +
            "\"name\":\"resolver\",\"profile\":\"\(profile.rawValue)\"," +
            "\"resources\":{\"diskMiB\":1024,\"memoryMiB\":\(memory)," +
            "\"vcpus\":\(cpu)},\"runtime\":{\"bundleDigest\":\"\(digest)\"}}"
        ).utf8)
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

@Test func leanResolverBindsSignedArtifactsGenerationResourcesAndC05Disk() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .lean, character: "a")
    let request = try await fixture.makeRequest(profile: .lean, digest: digest)
    let plan = try await fixture.resolver(profile: .lean).resolve(request)
    #expect(plan.profile == .lean && plan.runtimeDigest == digest)
    #expect(plan.cpuCount == 1 && plan.memoryMiB == 384 && plan.bootTimeoutSeconds == 30)
    #expect(plan.initialFilesystemPath.contains("/blobs/sha256/"))
    #expect(plan.rootFilesystemPath.contains("/blobs/sha256/"))
    #expect(plan.writableFilesystemPath.hasSuffix("/vms/vm-lean/writable.ext4"))
    #expect(try WorkerFileIdentity.capture(path: plan.kernelPath) == plan.kernelIdentity)
    #expect(try WorkerFileIdentity.capture(path: plan.writableFilesystemPath)
        == plan.writableFilesystemIdentity)
}

@Test func fullResolverKeepsPersistentRootAndClonesVerifiedControlOverlay() async throws {
    let fixture = try ResolverFixture()
    let digest = try fixture.bundle(profile: .full, character: "b")
    let request = try await fixture.makeRequest(profile: .full, digest: digest)
    let plan = try await fixture.resolver(profile: .full).resolve(request)
    #expect(plan.profile == .full && plan.cpuCount == 2 && plan.memoryMiB == 1024)
    #expect(plan.initialFilesystemPath.hasSuffix("/vms/vm-full/writable.ext4"))
    #expect(plan.rootFilesystemPath.contains("/blobs/sha256/"))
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
