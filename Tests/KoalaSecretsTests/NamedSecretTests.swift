import Foundation
import KoalaAPI
@_spi(Testing) import KoalaImage
#if canImport(Security)
import Security
#endif
import Testing
@_spi(Testing) @testable import KoalaSecrets

private final class MemoryStore: NamedSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: NamedSecretValue] = [:]
    var failure: NamedSecretError?

    func replace(_ secret: NamedSecretValue) throws {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        values[secret.metadata.name] = secret
    }

    func metadata(name: String) throws -> NamedSecretMetadata {
        try load(name: name).metadata
    }

    func load(name: String) throws -> NamedSecretValue {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        guard let value = values[name] else { throw NamedSecretError.notFound }
        return value
    }

    func delete(name: String) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        return values.removeValue(forKey: name) != nil
    }
}

private final class VersionSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> String {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return String(format: "00000000-0000-0000-0000-%012d", value)
    }
}

private func body(_ response: APIResponse) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
}

// L01B2: the Keychain exists only on macOS (Linux secret store: L06).
#if canImport(Darwin)
private func temporaryKeychain(_ label: String) throws -> TemporaryKeychain {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w06a-\(label)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("test.keychain-db")
    return try TemporaryKeychain(url: url, password: "koala-w06a-tests")
}
#endif

@Test func serviceValidatesNamesSizesAndCreatesNewVersions() async throws {
    let store = MemoryStore()
    let versions = VersionSequence()
    let date = try #require(ISO8601DateFormatter().date(from: "2026-10-03T05:00:00Z"))
    let service = NamedSecretService(
        store: store, now: { date }, makeVersion: { versions.next() })

    let first = try await service.replace(name: "ci.token_1", value: Data([1]))
    let second = try await service.replace(name: "ci.token_1", value: Data([2, 3]))
    #expect(first.version == "00000000-0000-0000-0000-000000000001")
    #expect(second.version == "00000000-0000-0000-0000-000000000002")
    #expect(second.byteCount == 2)
    #expect(second.updatedAt == "2026-10-03T05:00:00.000Z")
    #expect(try await service.load(name: "ci.token_1").value == Data([2, 3]))

    for name in ["", ".hidden", "bad/name", "bad:name", String(repeating: "a", count: 129)] {
        await #expect(throws: NamedSecretError.invalidName) {
            _ = try await service.replace(name: name, value: Data([1]))
        }
    }
    await #expect(throws: NamedSecretError.invalidValueSize) {
        _ = try await service.replace(name: "empty", value: Data())
    }
    await #expect(throws: NamedSecretError.invalidValueSize) {
        _ = try await service.replace(
            name: "large", value: Data(repeating: 1, count: 64 * 1024 + 1))
    }
}

@Test func routesExposeMetadataOnlyAndEnforceBinaryContract() async throws {
    let store = MemoryStore()
    let service = NamedSecretService(
        store: store, makeVersion: { "00000000-0000-0000-0000-000000000010" })
    let router = APIRouter(routes: NamedSecretRoutes.make(service: service))
    let canary = Data("w06a-route-secret".utf8)
    let valid = APIRequest(
        method: "POST", path: "/v1/secrets/build-token",
        headers: ["content-type": "application/octet-stream"], body: canary)
    let uploaded = await router.route(valid)
    #expect(uploaded.status == 200)
    let uploadJSON = try body(uploaded)
    #expect(Set(uploadJSON.keys) == ["byteCount", "name", "updatedAt", "version"])
    #expect(!uploaded.body.contains(canary))

    let fetched = await router.route(APIRequest(
        method: "GET", path: "/v1/secrets/build-token"))
    #expect(fetched.status == 200)
    #expect(try body(fetched) as NSDictionary == uploadJSON as NSDictionary)
    #expect(!fetched.body.contains(canary))

    let rejected = [
        APIRequest(method: "POST", path: "/v1/secrets/build-token", body: canary),
        APIRequest(
            method: "POST", path: "/v1/secrets/build-token",
            headers: ["content-type": "text/plain"], body: canary),
        APIRequest(
            method: "POST", path: "/v1/secrets/build-token", query: ["x": "1"],
            headers: ["content-type": "application/octet-stream"], body: canary),
        APIRequest(
            method: "POST", path: "/v1/secrets/build-token",
            headers: ["content-type": "application/octet-stream", "content-encoding": "identity"],
            body: canary),
        APIRequest(
            method: "POST", path: "/v1/secrets/build-token",
            headers: ["content-type": "application/octet-stream", "idempotency-key": "no"],
            body: canary),
    ]
    for request in rejected { #expect(await router.route(request).status == 400) }
    let empty = await router.route(APIRequest(
        method: "POST", path: "/v1/secrets/empty",
        headers: ["content-type": "application/octet-stream"]))
    #expect(empty.status == 413)
    let oversized = await router.route(APIRequest(
        method: "POST", path: "/v1/secrets/large",
        headers: ["content-type": "application/octet-stream"],
        body: Data(repeating: 1, count: 64 * 1024 + 1)))
    #expect(oversized.status == 413)

    #expect(await router.route(APIRequest(
        method: "DELETE", path: "/v1/secrets/build-token")).status == 204)
    #expect(await router.route(APIRequest(
        method: "DELETE", path: "/v1/secrets/build-token")).status == 204)
    #expect(await router.route(APIRequest(
        method: "GET", path: "/v1/secrets/build-token")).status == 404)
}

// L01B2: the Keychain exists only on macOS (Linux secret store: L06).
#if canImport(Darwin)
@Test func keychainPersistsAtomicMetadataAndSeparatesRegistryCredentials() async throws {
    let keychain = try temporaryKeychain("persistence")
    let namedStore = KeychainNamedSecretStore(keychain: keychain.reference)
    let registryStore = KeychainCredentialStore(keychain: keychain.reference)
    #expect(KeychainNamedSecretStore.service != KeychainCredentialStore.service)

    let service = NamedSecretService(
        store: namedStore, makeVersion: { "00000000-0000-0000-0000-000000000020" })
    _ = try await service.replace(name: "shared-name", value: Data("named-value".utf8))
    try registryStore.store(RegistryCredential(
        id: "shared-name", registry: "registry.invalid", username: "developer",
        secret: Data("registry-value".utf8)))

    let reopened = NamedSecretService(
        store: KeychainNamedSecretStore(keychain: keychain.reference),
        makeVersion: { "00000000-0000-0000-0000-000000000021" })
    #expect(try await reopened.load(name: "shared-name").value == Data("named-value".utf8))
    #expect(try registryStore.load(id: "shared-name").secret == Data("registry-value".utf8))

    let replaced = try await reopened.replace(
        name: "shared-name", value: Data("replacement".utf8))
    #expect(replaced.version == "00000000-0000-0000-0000-000000000021")
    #expect(try await reopened.metadata(name: "shared-name") == replaced)
    #expect(try await reopened.load(name: "shared-name").value == Data("replacement".utf8))
    #expect(try registryStore.load(id: "shared-name").secret == Data("registry-value".utf8))
}

#endif

@Test func concurrentReplacementsResolveToACompleteVersionAndValue() async throws {
    let store = MemoryStore()
    let versions = VersionSequence()
    let service = NamedSecretService(store: store, makeVersion: { versions.next() })
    await withTaskGroup(of: Void.self) { group in
        for size in 1...40 {
            group.addTask {
                _ = try? await service.replace(
                    name: "concurrent", value: Data(repeating: UInt8(size), count: size))
            }
        }
    }
    let final = try await service.load(name: "concurrent")
    #expect(final.value.count == final.metadata.byteCount)
    #expect(Set(final.value).count == 1)
    #expect(UUID(uuidString: final.metadata.version) != nil)
}

// L01B2: the Keychain exists only on macOS (Linux secret store: L06).
#if canImport(Darwin)
@Test func keychainStoreRejectsInconsistentCallerMetadata() throws {
    let keychain = try temporaryKeychain("invalid-metadata")
    let store = KeychainNamedSecretStore(keychain: keychain.reference)
    let malformed = NamedSecretValue(
        metadata: NamedSecretMetadata(
            name: "token", version: "not-random", updatedAt: "not-a-time", byteCount: 999),
        value: Data([1]))
    #expect(throws: NamedSecretError.invalidMetadata) { try store.replace(malformed) }
}

#endif

@Test func keychainDenialMapsToFixedErrorWithoutSecretMaterial() async throws {
    let store = MemoryStore()
    store.failure = .unavailable
    let router = APIRouter(routes: NamedSecretRoutes.make(
        service: NamedSecretService(store: store)))
    let canary = Data("w06a-denied-secret".utf8)
    let response = await router.route(APIRequest(
        method: "POST", path: "/v1/secrets/denied",
        headers: ["content-type": "application/octet-stream"], body: canary))
    #expect(response.status == 500)
    #expect(try body(response)["error"] != nil)
    #expect(!response.body.contains(canary))
    #expect(String(decoding: response.body, as: UTF8.self).contains("SECRET_STORE_UNAVAILABLE"))
}

/// L01C5: a host with no secret store refuses every call, and the API says so.
@Test func unavailableStoreRefusesWithTheStoreUnavailableCode() async throws {
    let store = UnavailableNamedSecretStore()
    #expect(throws: NamedSecretError.unavailable) { try store.load(name: "token") }
    #expect(throws: NamedSecretError.unavailable) { try store.metadata(name: "token") }
    #expect(throws: NamedSecretError.unavailable) { try store.delete(name: "token") }
    let router = APIRouter(routes: NamedSecretRoutes.make(service: NamedSecretService(store: store)))
    let response = await router.route(APIRequest(
        method: "POST", path: "/v1/secrets/token",
        headers: ["content-type": "application/octet-stream"], body: Data("value".utf8)))
    #expect(String(decoding: response.body, as: UTF8.self).contains("SECRET_STORE_UNAVAILABLE"))
    #expect(!response.body.contains(Data("value".utf8)))
}
