import Crypto
import Foundation
import KoalaSystem
import KoalaConfiguration
import KoalaCore
import KoalaImage
import KoalaRuntimeBundle
import Testing
@testable import KoalaJobs

private actor InjectedPreparedImageSource: ProductionJobImagePulling {
    let state: StateStore
    let image: ResolvedImage
    var calls: [(String, String)] = []

    init(state: StateStore, image: ResolvedImage) {
        self.state = state; self.image = image
    }

    func pullForProductionJob(
        reference: String, operationID: String
    ) async throws -> ResolvedImage {
        calls.append((reference, operationID))
        try await state.addArtifactReference(
            digest: image.prepared!.artifactDigest,
            ownerKind: .operation, ownerID: operationID)
        return image
    }

    func observedCalls() -> [(String, String)] { calls }
}

@Test func ociResolverUsesInjectedImageSourceAndExactOperationPin() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-oci-resolver-injection-\(UUID().uuidString.lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("bundles"),
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("bundles/sha256"),
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let preparedDigest = "sha256:" + String(repeating: "a", count: 64)
    try await state.recordArtifact(ArtifactRecord(
        digest: preparedDigest, kind: "prepared-ext4",
        relativePath: "prepared/blobs/sha256/\(preparedDigest.dropFirst(7))",
        logicalBytes: 256 * 1_048_576,
        verifiedAt: "2026-10-04T00:00:00.000Z"))
    let image = ResolvedImage(
        reference: "fixture/lean",
        manifestDigest: "sha256:" + String(repeating: "b", count: 64),
        configDigest: "sha256:" + String(repeating: "c", count: 64),
        layerDigests: [], compressedBytes: 1,
        prepared: PreparedImageInfo(
            cacheKey: "fixture", artifactDigest: preparedDigest,
            logicalBytes: 256 * 1_048_576, allocatedBytes: 4096,
            builderVersion: "fixture", formatVersion: "fixture"))
    let source = InjectedPreparedImageSource(state: state, image: image)
    let key = Curve25519.Signing.PrivateKey()
    let bundles = try RuntimeBundleStore(
        root: root,
        trustStore: RuntimeTrustStore(keys: ["fixture": key.publicKey.rawRepresentation]))
    let missingRuntime = "sha256:" + String(repeating: "d", count: 64)
    let resolver = try OCIProductionJobArtifactResolver(
        state: state, images: source, bundles: bundles,
        defaultRuntimeDigests: ["lean": missingRuntime], storageRoot: root)
    let operationID = UUID().uuidString.lowercased()
    let identity = JobIdentity(
        operationID: operationID, vmID: UUID().uuidString.lowercased(),
        runID: UUID().uuidString.lowercased(),
        createOperationID: UUID().uuidString.lowercased(),
        startOperationID: UUID().uuidString.lowercased(),
        executionID: UUID().uuidString.lowercased(),
        executionOperationID: UUID().uuidString.lowercased(),
        writableDiskID: UUID().uuidString.lowercased())
    let spec = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"injected-image","mode":"job","profile":"lean","image":{"kind":"oci","reference":"fixture/lean","platform":"\(HostPlatform.guest)"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":256},"process":{"entrypoint":["/bin/true"]}}
    """.utf8))
    _ = try await state.acceptJob(JobAcceptance(
        identity: identity, canonicalSpec: spec.canonicalData,
        requestDigest: operationID, resultJSON: Data("{}".utf8),
        createdAt: "2026-10-04T00:00:00.000Z"))
    do {
        _ = try await resolver.resolve(try await state.jobIntent(operationID: operationID))
        Issue.record("missing runtime unexpectedly resolved")
    } catch let error as ProductionJobComponentError {
        #expect(error == .definite("RUNTIME_NOT_FOUND"))
    }
    let calls = await source.observedCalls()
    #expect(calls.count == 1)
    #expect(calls.first?.0 == "fixture/lean")
    #expect(calls.first?.1 == operationID)
    #expect(try await state.artifactReferences(
        ownerKind: .operation, ownerID: operationID).map(\.digest) == [preparedDigest])
}

private struct RefusingImageSource: ProductionJobImagePulling {
    func pullForProductionJob(reference: String, operationID: String) async throws -> ResolvedImage {
        throw ImageError.unsupportedCapability("registry access")
    }
}

/// L01C5: a job whose image the host cannot fetch (an image source that
/// refuses as unsupported) fails with that reason, not as a preparation failure.
@Test func aHostWithoutRegistryAccessFailsTheJobAsUnsupported() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-oci-resolver-unsupported-\(UUID().uuidString.lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let key = Curve25519.Signing.PrivateKey()
    let bundles = try RuntimeBundleStore(
        root: root, trustStore: RuntimeTrustStore(keys: ["fixture": key.publicKey.rawRepresentation]))
    let resolver = try OCIProductionJobArtifactResolver(
        state: state, images: RefusingImageSource(), bundles: bundles,
        defaultRuntimeDigests: ["lean": "sha256:" + String(repeating: "d", count: 64)], storageRoot: root)
    let operationID = UUID().uuidString.lowercased()
    let identity = JobIdentity(
        operationID: operationID, vmID: UUID().uuidString.lowercased(),
        runID: UUID().uuidString.lowercased(),
        createOperationID: UUID().uuidString.lowercased(),
        startOperationID: UUID().uuidString.lowercased(),
        executionID: UUID().uuidString.lowercased(),
        executionOperationID: UUID().uuidString.lowercased(),
        writableDiskID: UUID().uuidString.lowercased())
    let spec = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"no-registry","mode":"job","profile":"lean","image":{"kind":"oci","reference":"fixture/lean","platform":"\(HostPlatform.guest)"},"resources":{"vcpus":1,"memoryMiB":512,"diskMiB":256},"process":{"entrypoint":["/bin/true"]}}
    """.utf8))
    _ = try await state.acceptJob(JobAcceptance(
        identity: identity, canonicalSpec: spec.canonicalData,
        requestDigest: operationID, resultJSON: Data("{}".utf8),
        createdAt: "2026-10-04T00:00:00.000Z"))
    await #expect(throws: ProductionJobComponentError.definite("UNSUPPORTED_CAPABILITY")) {
        _ = try await resolver.resolve(try await state.jobIntent(operationID: operationID))
    }
}
