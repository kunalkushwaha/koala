// C41 (#424): a job's or VM's image comes from the cache without the
// registry; only `koala image pull` asks the registry for a tag again.
import Crypto
import Foundation
import KoalaCore
import KoalaSystem
import Testing
@_spi(Testing) @testable import KoalaImage

private final class NoRegistryLogins: RegistryCredentialStore, @unchecked Sendable {
    func store(_ credential: RegistryCredential) throws {}
    func load(id: String) throws -> RegistryCredential { throw CredentialStoreError.notFound }
    func delete(id: String) throws -> Bool { false }
}

/// Counts the registry's requests; `refusing` answers every one with 429,
/// as Docker Hub does past its anonymous pull limit.
private final class RegistryLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var refuse = false
    var requests: Int { lock.withLock { count } }
    var refusing: Bool {
        get { lock.withLock { refuse } }
        set { lock.withLock { refuse = newValue } }
    }
    func record() { lock.withLock { count += 1 } }
}

private func cachedDigest(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

@Test func aCachedImageResolvesWithoutTheRegistry() async throws {
    let config = Data("{\"architecture\":\"\(HostPlatform.guestArchitecture)\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[]}}".utf8)
    let layer = Data("c41-layer".utf8)
    let manifest = Data("""
        {"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",\
        "config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"\(cachedDigest(config))","size":\(config.count)},\
        "layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"\(cachedDigest(layer))","size":\(layer.count)}]}
        """.utf8)
    let ledger = RegistryLedger()
    let registry = try StreamingTestRegistry { method, path, _ in
        ledger.record()
        if ledger.refusing { return .data(429, [:], Data("{\"errors\":[{\"code\":\"TOOMANYREQUESTS\"}]}".utf8)) }
        if method == "HEAD" { return .data(200, [:], Data()) }
        if path.hasSuffix("/manifests/v1") {
            return .data(200, ["Content-Type": "application/vnd.oci.image.manifest.v1+json",
                               "Docker-Content-Digest": cachedDigest(manifest)], manifest)
        }
        if path.hasSuffix(cachedDigest(config)) { return .data(200, [:], config) }
        if path.hasSuffix(cachedDigest(layer)) { return .data(200, [:], layer) }
        return .data(404, [:], Data())
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-c41-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let content = try ContentStore(root: root.appendingPathComponent("images"), state: state)
    let images = ImagePullService(http: registry.client(), content: content,
                                  credentials: CredentialUploadService(store: NoRegistryLogins()))
    let reference = "\(registry.host)/public/app:v1"

    // Not cached yet: nothing to resolve, and the registry isn't asked.
    await #expect(throws: ImageError.self) {
        _ = try await images.resolveCached(reference: reference, operationID: "op-before")
    }
    #expect(ledger.requests == 0)

    let pulled = try await images.pull(reference: reference)
    let afterPull = ledger.requests
    #expect(afterPull > 0)

    // Cached: the same image, and no request reaches the registry, even one
    // that is refusing every request.
    ledger.refusing = true
    let cached = try await images.resolveCached(reference: reference, operationID: "op-1")
    #expect(cached == pulled)
    #expect(ledger.requests == afterPull)

    // A pull still asks the registry (it refreshes a tag), and its refusal
    // is the registry's error.
    await #expect(throws: ImageError.self) { _ = try await images.pull(reference: reference) }
    #expect(ledger.requests > afterPull)

    // Another tag of the same repository isn't the cached one.
    let requests = ledger.requests
    await #expect(throws: ImageError.self) {
        _ = try await images.resolveCached(reference: "\(registry.host)/public/app:v2", operationID: "op-2")
    }
    #expect(ledger.requests == requests)
}

/// C41A: records which prepared images are kept for which operation.
private actor RecordingPreparer: ImagePreparer {
    var retained: [String] = []
    func prepare(image: ResolvedImage, operationID: String?) async throws -> PreparedImageInfo {
        PreparedImageInfo(
            cacheKey: "c41a", artifactDigest: "sha256:" + String(repeating: "a", count: 64),
            logicalBytes: 1_048_576, allocatedBytes: 4096,
            builderVersion: "c41a", formatVersion: "c41a")
    }
    func validatePrepared(_ info: PreparedImageInfo) async throws {}
    func retainPrepared(_ info: PreparedImageInfo, operationID: String) async throws {
        retained.append(operationID)
    }
    func users(for image: ResolvedImage) async -> ImageUserFiles? { nil }
    func keptFor() -> [String] { retained }
}

@Test func aCachedImageTheCallerRefusesIsNotKept() async throws {
    let config = Data("{\"architecture\":\"\(HostPlatform.guestArchitecture)\",\"os\":\"linux\",\"rootfs\":{\"type\":\"layers\",\"diff_ids\":[]}}".utf8)
    let layer = Data("c41a-layer".utf8)
    let manifest = Data("""
        {"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",\
        "config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"\(cachedDigest(config))","size":\(config.count)},\
        "layers":[{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"\(cachedDigest(layer))","size":\(layer.count)}]}
        """.utf8)
    let registry = try StreamingTestRegistry { method, path, _ in
        if method == "HEAD" { return .data(200, [:], Data()) }
        if path.hasSuffix("/manifests/v1") {
            return .data(200, ["Content-Type": "application/vnd.oci.image.manifest.v1+json",
                               "Docker-Content-Digest": cachedDigest(manifest)], manifest)
        }
        if path.hasSuffix(cachedDigest(config)) { return .data(200, [:], config) }
        if path.hasSuffix(cachedDigest(layer)) { return .data(200, [:], layer) }
        return .data(404, [:], Data())
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-c41a-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let content = try ContentStore(root: root.appendingPathComponent("images"), state: state)
    let preparer = RecordingPreparer()
    let images = ImagePullService(http: registry.client(), content: content,
                                  credentials: CredentialUploadService(store: NoRegistryLogins()),
                                  preparer: preparer)
    let reference = "\(registry.host)/public/app:v1"
    let pulled = try await images.pull(reference: reference)
    #expect(pulled.prepared != nil)
    #expect(await preparer.keptFor().isEmpty)

    // Refused by the caller: nil, and nothing is kept for the operation.
    let refused = try await images.resolveCached(
        reference: reference, operationID: "op-refused", where: { _ in false })
    #expect(refused == nil)
    #expect(await preparer.keptFor().isEmpty)

    // Accepted: the same image, kept once for its operation.
    let accepted = try await images.resolveCached(
        reference: reference, operationID: "op-accepted", where: { $0 == pulled })
    #expect(accepted == pulled)
    #expect(await preparer.keptFor() == ["op-accepted"])
}
