import CryptoKit
import Foundation
import Testing
import KoalaAPI
import KoalaCore
@_spi(Testing) @testable import KoalaImage

private final class MemoryCredentials: RegistryCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: RegistryCredential] = [:]
    func store(_ credential: RegistryCredential) throws {
        lock.withLock { values[credential.id] = credential }
    }
    func load(id: String) throws -> RegistryCredential {
        try lock.withLock {
            guard let value = values[id] else { throw CredentialStoreError.notFound }
            return value
        }
    }
    func delete(id: String) throws -> Bool { lock.withLock { values.removeValue(forKey: id) != nil } }
}

private actor FetchCount {
    private(set) var value = 0
    func increment() { value += 1 }
}

private func temporaryRoot(_ name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c03-\(name)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func digest(_ data: Data) -> String {
    "sha256:" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

@Test func referencesNormalizeAndRejectAmbiguity() throws {
    #expect(try OCIReference.parse("ubuntu").normalized
            == "registry-1.docker.io/library/ubuntu:latest")
    #expect(try OCIReference.parse("docker.io/acme/tool:v1").normalized
            == "registry-1.docker.io/acme/tool:v1")
    #expect(try OCIReference.parse("localhost:5443/acme/tool@sha256:" + String(repeating: "a", count: 64)).registry
            == "localhost:5443")
    #expect(throws: ImageError.invalidReference) { try OCIReference.parse("https://host/repo") }
    #expect(throws: ImageError.invalidReference) { try OCIReference.parse("host/repo@sha256:ABC") }
}

@Test func challengeAndRedirectRulesAreStrict() throws {
    let challenge = try RegistryChallenge.parse(
        "Bearer realm=\"https://auth.example/token\",service=\"registry\",scope=\"repository:acme/tool:pull\"")
    #expect(challenge.scheme == .bearer)
    #expect(challenge.parameters["scope"] == "repository:acme/tool:pull")
    #expect(throws: ImageError.invalidChallenge) {
        try RegistryChallenge.parse("Digest realm=\"example\"")
    }
    #expect(RegistryHTTPClient.redirectPreservesAuthorization(
        from: URL(string: "https://example.test/path")!,
        to: URL(string: "https://example.test:443/other")!))
    #expect(!RegistryHTTPClient.redirectPreservesAuthorization(
        from: URL(string: "https://example.test/path")!,
        to: URL(string: "https://cdn.example.test/blob")!))
    #expect(!RegistryHTTPClient.redirectPreservesAuthorization(
        from: URL(string: "https://example.test/path")!,
        to: URL(string: "http://example.test/path")!))
}

@Test func credentialUploadIsOwnerBoundExpiringAndSingleUse() async throws {
    let memory = MemoryCredentials()
    let uploads = CredentialUploadService(store: memory)
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    let first = try await uploads.begin(
        registry: "docker.io", username: "koala", ownerUID: 501,
        idempotencyKey: "same", now: start)
    let replay = try await uploads.begin(
        registry: "docker.io", username: "koala", ownerUID: 501,
        idempotencyKey: "same", now: start)
    #expect(first == replay)
    await #expect(throws: ImageError.credentialOwnerMismatch) {
        try await uploads.status(id: first.uploadId, ownerUID: 502, now: start)
    }
    let completed = try await uploads.upload(
        id: first.uploadId, ownerUID: 501, secret: Data("sentinel".utf8), now: start)
    #expect(completed.state == .completed)
    #expect(try memory.load(id: first.registryId).secret == Data("sentinel".utf8))
    await #expect(throws: ImageError.credentialUploadConsumed) {
        try await uploads.upload(
            id: first.uploadId, ownerUID: 501, secret: Data("again".utf8), now: start)
    }
    let expiring = try await uploads.begin(
        registry: "example.test", username: "x", ownerUID: 501, now: start)
    await #expect(throws: ImageError.credentialUploadExpired) {
        try await uploads.upload(
            id: expiring.uploadId, ownerUID: 501, secret: Data("late".utf8),
            now: start.addingTimeInterval(61))
    }
    #expect(try await uploads.logout(id: first.registryId))
    #expect(throws: CredentialStoreError.notFound) { try memory.load(id: first.registryId) }
}

@Test func keychainStoresSecretWithNonsecretMetadata() throws {
    let root = try temporaryRoot("keychain")
    defer { try? FileManager.default.removeItem(at: root) }
    let keychain = try TemporaryKeychain(
        url: root.appendingPathComponent("test.keychain-db"), password: "koala-test")
    let store = KeychainCredentialStore(keychain: keychain.reference)
    let expected = RegistryCredential(
        id: UUID().uuidString, registry: "registry.example", username: "developer",
        secret: Data("keychain-sentinel".utf8))
    try store.store(expected)
    #expect(try store.load(id: expected.id) == expected)
    #expect(try store.delete(id: expected.id))
    #expect(throws: CredentialStoreError.notFound) { try store.load(id: expected.id) }
}

@Test func contentPublicationCoalescesAndRejectsCorruption() async throws {
    let root = try temporaryRoot("content")
    defer { try? FileManager.default.removeItem(at: root) }
    let state = try StateStore(root: root.appendingPathComponent("state"))
    let content = try ContentStore(root: root.appendingPathComponent("images"), state: state)
    let bytes = Data(repeating: 0x6b, count: 128 * 1024)
    let descriptor = OCIDescriptor(
        mediaType: "application/vnd.oci.image.layer.v1.tar+gzip",
        digest: digest(bytes), size: Int64(bytes.count))
    let count = FetchCount()
    async let first = content.ensure(descriptor: descriptor, kind: "oci-layer") { url in
        await count.increment(); try await Task.sleep(for: .milliseconds(50))
        try bytes.write(to: url, options: .withoutOverwriting)
    }
    async let second = content.ensure(descriptor: descriptor, kind: "oci-layer") { url in
        await count.increment(); try bytes.write(to: url, options: .withoutOverwriting)
    }
    let (one, two) = try await (first, second)
    #expect(one == two)
    #expect(await count.value == 1)
    #expect(try await state.artifact(digest: descriptor.digest).logicalBytes == Int64(bytes.count))
    let attributes = try FileManager.default.attributesOfItem(atPath: one.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o400)

    let corrupt = OCIDescriptor(
        mediaType: descriptor.mediaType, digest: "sha256:" + String(repeating: "f", count: 64),
        size: 3)
    await #expect(throws: ImageError.self) {
        try await content.ensure(descriptor: corrupt, kind: "oci-layer") { url in
            try Data("bad".utf8).write(to: url)
        }
    }
    #expect(!FileManager.default.fileExists(
        atPath: root.appendingPathComponent("images/blobs/sha256/" + String(repeating: "f", count: 64)).path))
}

@Test func contentRootRejectsSymlinkedHierarchy() async throws {
    let root = try temporaryRoot("symlink")
    defer { try? FileManager.default.removeItem(at: root) }
    let outside = root.appendingPathComponent("outside")
    let images = root.appendingPathComponent("images")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        at: images.appendingPathComponent("blobs"), withDestinationURL: outside)
    let state = try StateStore(root: root.appendingPathComponent("state"))
    #expect(throws: ImageError.self) { _ = try ContentStore(root: images, state: state) }
}

@Test func binaryRoutesEnforceTypeBudgetAndPeerIdentity() async throws {
    let uploads = CredentialUploadService(store: MemoryCredentials())
    let stateRoot = try temporaryRoot("routes")
    defer { try? FileManager.default.removeItem(at: stateRoot) }
    let state = try StateStore(root: stateRoot.appendingPathComponent("state"))
    let content = try ContentStore(root: stateRoot.appendingPathComponent("images"), state: state)
    let images = ImagePullService(http: RegistryHTTPClient(), content: content, credentials: uploads)
    let operations = OperationService(store: state)
    let router = APIRouter(routes: ImageControlRoutes.make(
        uploads: uploads, images: images, operations: operations))
    let metadata = await router.route(APIRequest(
        method: "POST", path: "/v1/registry-logins",
        headers: ["content-type": "application/json"],
        body: Data("{\"registry\":\"docker.io\",\"username\":\"u\"}".utf8), peerUID: 501))
    #expect(metadata.status == 201)
    let view = try JSONDecoder().decode(CredentialUploadView.self, from: metadata.body)
    let wrongType = await router.route(APIRequest(
        method: "PUT", path: "/v1/credential-uploads/\(view.uploadId)",
        headers: ["content-type": "text/plain"], body: Data("secret".utf8), peerUID: 501))
    #expect(wrongType.status == 400)
    let wrongOwner = await router.route(APIRequest(
        method: "PUT", path: "/v1/credential-uploads/\(view.uploadId)",
        headers: ["content-type": "application/octet-stream"],
        body: Data("secret".utf8), peerUID: 502))
    #expect(wrongOwner.status == 403)
}
