// L06D1: named secrets and registry logins in the owner-only file store, the
// Keychain tests' rules on files, and the `secrets` setting.
import Foundation
import KoalaAPI
import KoalaSecretFiles
@_spi(Testing) import KoalaImage
import Testing
@_spi(Testing) @testable import KoalaSecrets

private func secretRoot() throws -> (parent: URL, root: String, key: String) {
    let parent = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l06d1-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return (parent, parent.appendingPathComponent("secrets").path, parent.appendingPathComponent("config/secret.key").path)
}

@Test func filesPersistMetadataAndSeparateRegistryCredentials() async throws {
    let (parent, root, key) = try secretRoot(); defer { try? FileManager.default.removeItem(at: parent) }
    let registryStore = ItemRegistryCredentialStore(root: root, key: key)
    #expect(ItemNamedSecretStore.namespace != ItemRegistryCredentialStore.namespace)
    let service = NamedSecretService(store: ItemNamedSecretStore(root: root, key: key),
                                     makeVersion: { "00000000-0000-0000-0000-000000000020" })
    _ = try await service.replace(name: "shared-name", value: Data("named-value".utf8))
    try registryStore.store(RegistryCredential(id: "shared-name", registry: "registry.invalid",
                                               username: "developer", secret: Data("registry-value".utf8)))
    // A new store and service: a manager restart.
    let reopened = NamedSecretService(store: ItemNamedSecretStore(root: root, key: key),
                                      makeVersion: { "00000000-0000-0000-0000-000000000021" })
    #expect(try await reopened.load(name: "shared-name").value == Data("named-value".utf8))
    #expect(try ItemRegistryCredentialStore(root: root, key: key).load(id: "shared-name")
            == RegistryCredential(id: "shared-name", registry: "registry.invalid", username: "developer",
                                  secret: Data("registry-value".utf8)))
    let replaced = try await reopened.replace(name: "shared-name", value: Data("replacement".utf8))
    #expect(replaced.version == "00000000-0000-0000-0000-000000000021")
    #expect(try await reopened.metadata(name: "shared-name") == replaced)
    #expect(try await reopened.load(name: "shared-name").value == Data("replacement".utf8))
    #expect(try registryStore.load(id: "shared-name").secret == Data("registry-value".utf8))
    #expect(try await reopened.delete(name: "shared-name") == true)
    await #expect(throws: NamedSecretError.notFound) { _ = try await reopened.load(name: "shared-name") }
    #expect(try registryStore.delete(id: "shared-name") == true)
    #expect(throws: CredentialStoreError.notFound) { _ = try registryStore.load(id: "shared-name") }
}

@Test func fileStoreRejectsInconsistentCallerMetadataAndCorruptItems() throws {
    let (parent, root, key) = try secretRoot(); defer { try? FileManager.default.removeItem(at: parent) }
    let store = ItemNamedSecretStore(root: root, key: key)
    let malformed = NamedSecretValue(
        metadata: NamedSecretMetadata(name: "token", version: "not-random", updatedAt: "not-a-time", byteCount: 999),
        value: Data([1]))
    #expect(throws: NamedSecretError.invalidMetadata) { try store.replace(malformed) }
    #expect(throws: NamedSecretError.invalidName) {
        try store.replace(NamedSecretValue(metadata: NamedSecretMetadata(
            name: "../x", version: "00000000-0000-0000-0000-000000000001",
            updatedAt: "2026-10-21T00:00:00.000Z", byteCount: 1), value: Data([1])))
    }
    // An item whose metadata is not the store's record.
    let files = OwnerOnlySecretFiles(root: root, namespace: ItemNamedSecretStore.namespace, keyPath: key)
    try files.replace(name: "token", .init(metadata: Data("{}".utf8), secret: Data([1])))
    #expect(throws: NamedSecretError.invalidMetadata) { _ = try store.load(name: "token") }
    // A value whose length disagrees with its metadata.
    try store.replace(NamedSecretValue(metadata: NamedSecretMetadata(
        name: "token", version: "00000000-0000-0000-0000-000000000001",
        updatedAt: "2026-10-21T00:00:00.000Z", byteCount: 1), value: Data([1])))
    let item = try files.load(name: "token")
    try files.replace(name: "token", .init(metadata: item.metadata, secret: Data([1, 2])))
    #expect(throws: NamedSecretError.invalidMetadata) { _ = try store.load(name: "token") }
    let registry = OwnerOnlySecretFiles(root: root, namespace: ItemRegistryCredentialStore.namespace, keyPath: key)
    try registry.replace(name: "login", .init(metadata: Data("[]".utf8), secret: Data([1])))
    #expect(throws: CredentialStoreError.invalidMetadata) { _ = try ItemRegistryCredentialStore(root: root, key: key).load(id: "login") }
}

/// An unsafe store refuses as unavailable; the API says SECRET_STORE_UNAVAILABLE
/// and never echoes the value.
@Test func anUnsafeStoreIsUnavailableWithoutSecretMaterial() async throws {
    let (parent, root, key) = try secretRoot(); defer { try? FileManager.default.removeItem(at: parent) }
    try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o755])
    #expect(chmod(root, 0o755) == 0)
    let router = APIRouter(routes: NamedSecretRoutes.make(service: NamedSecretService(store: ItemNamedSecretStore(root: root, key: key))))
    let canary = Data("l06d1-unsafe-store".utf8)
    let response = await router.route(APIRequest(
        method: "POST", path: "/v1/secrets/token", headers: ["content-type": "application/octet-stream"], body: canary))
    #expect(response.status == 500)
    #expect(!response.body.contains(canary))
    #expect(String(decoding: response.body, as: UTF8.self).contains("SECRET_STORE_UNAVAILABLE"))
    #expect(throws: CredentialStoreError.unavailable) {
        try ItemRegistryCredentialStore(root: root, key: key).store(RegistryCredential(
            id: "login", registry: "r.test", username: "u", secret: Data("p".utf8)))
    }
    #expect(ImageControlRoutes.errorCode(CredentialStoreError.unavailable) == "INTERNAL")
}

@Test func concurrentFileReplacementsResolveToACompleteVersionAndValue() async throws {
    let (parent, root, key) = try secretRoot(); defer { try? FileManager.default.removeItem(at: parent) }
    let service = NamedSecretService(store: ItemNamedSecretStore(root: root, key: key))
    await withTaskGroup(of: Void.self) { group in
        for size in 1...40 {
            group.addTask { _ = try? await service.replace(name: "concurrent", value: Data(repeating: UInt8(size), count: size)) }
        }
    }
    let final = try await service.load(name: "concurrent")
    #expect(final.value.count == final.metadata.byteCount && Set(final.value).count == 1)
}

// MARK: The `secrets` setting

@Test func secretStoreSettingsDecodeAndValidate() throws {
    let settings = try JSONDecoder().decode(SecretStoreSettings.self, from: Data(
        #"{"store":"files","root":"/home/u/.local/share/koala/secrets","key":"/home/u/.config/koala/secret.key"}"#.utf8))
    #expect(settings == SecretStoreSettings(store: .files, root: "/home/u/.local/share/koala/secrets",
                                            key: "/home/u/.config/koala/secret.key"))
    #expect(throws: (any Error).self) {
        _ = try JSONDecoder().decode(SecretStoreSettings.self, from: Data(#"{"store":"vault","root":"/x","key":"/y"}"#.utf8))
    }
    #if canImport(Darwin)
    #expect(throws: SecretStoreSettingsError("secrets is for Linux hosts; macOS uses the Keychain")) { try settings.validate() }
    #else
    try settings.validate()
    for root in ["relative", "/", "/a/../b", "/a/./b"] {
        #expect(throws: SecretStoreSettingsError("secrets.root must be an absolute path without . or ..")) {
            try SecretStoreSettings(store: .files, root: root, key: "/k/secret.key").validate()
        }
        #expect(throws: SecretStoreSettingsError("secrets.key must be an absolute path without . or ..")) {
            try SecretStoreSettings(store: .files, root: "/data/secrets", key: root).validate()
        }
    }
    #expect(throws: SecretStoreSettingsError("secrets.key must be outside secrets.root")) {
        try SecretStoreSettings(store: .files, root: "/data/secrets", key: "/data/secrets/secret.key").validate()
    }
    try SecretStoreSettings(store: .files, root: "/data/secrets", key: "/data/secrets-key/secret.key").validate()
    // L06D2: secret-service takes neither path; files needs both.
    let service = try JSONDecoder().decode(SecretStoreSettings.self, from: Data(#"{"store":"secret-service"}"#.utf8))
    #expect(service == SecretStoreSettings(store: .secretService))
    try service.validate()
    #expect(throws: SecretStoreSettingsError("secrets.root and secrets.key are for the files store only")) {
        try SecretStoreSettings(store: .secretService, root: "/data/secrets").validate()
    }
    #expect(throws: SecretStoreSettingsError("the files store needs secrets.root and secrets.key")) {
        try SecretStoreSettings(store: .files, root: "/data/secrets").validate()
    }
    #endif
}

// MARK: The `brokerCredentials` setting (L06D3a)

@Test func brokerCredentialSettingsKeepTheBrokerApartFromTheManager() throws {
    let manager = SecretStoreSettings(store: .files, root: "/h/.local/share/koala/secrets", key: "/h/.config/koala/secret.key")
    let good = BrokerCredentialSettings(root: "/h/.local/share/koala/broker-secrets", key: "/h/.config/koala/broker/secret.key")
    #if canImport(Darwin)
    #expect(throws: SecretStoreSettingsError("brokerCredentials is for Linux hosts; macOS uses the Keychain")) {
        try good.validate(secrets: manager)
    }
    #else
    try good.validate(secrets: manager)
    try good.validate(secrets: SecretStoreSettings(store: .secretService))
    try good.validate(secrets: nil)
    let shared = SecretStoreSettingsError("brokerCredentials must not share a directory with the manager's secrets")
    for bad in [BrokerCredentialSettings(root: "/h/.local/share/koala/secrets", key: "/h/.config/koala/broker/secret.key"),
                BrokerCredentialSettings(root: "/h/.local/share/koala/secrets/broker", key: "/h/.config/koala/broker/secret.key"),
                BrokerCredentialSettings(root: "/h/.local/share/koala", key: "/h/.config/koala/broker/secret.key"),
                // The key's directory would be the manager's: it holds the manager's key.
                BrokerCredentialSettings(root: "/h/.local/share/koala/broker-secrets", key: "/h/.config/koala/broker-secret.key"),
                BrokerCredentialSettings(root: "/h/.local/share/koala/broker-secrets", key: "/h/.config/broker-secret.key")] {
        #expect(throws: shared, "\(bad)") { try bad.validate(secrets: manager) }
    }
    #expect(throws: SecretStoreSettingsError("brokerCredentials.key must be outside brokerCredentials.root")) {
        try BrokerCredentialSettings(root: "/h/b", key: "/h/b/k/secret.key").validate(secrets: nil)
    }
    #expect(throws: SecretStoreSettingsError("brokerCredentials.root must be an absolute path without . or ..")) {
        try BrokerCredentialSettings(root: "b", key: "/k/secret.key").validate(secrets: nil)
    }
    #expect(throws: SecretStoreSettingsError("brokerCredentials.key must be in a directory of its own")) {
        try BrokerCredentialSettings(root: "/b", key: "/secret.key").validate(secrets: nil)
    }
    #endif
}
