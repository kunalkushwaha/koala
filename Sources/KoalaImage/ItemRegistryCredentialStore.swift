import Foundation
import KoalaSecretFiles

/// L06D1, L06D2: registry logins on Linux, in namespace `registry.v1` of a
/// `SecretItemStoring`: the encrypted owner-only files or the Secret
/// Service. The record is the Keychain store's: registry and username as
/// metadata, the password as the secret.
public struct ItemRegistryCredentialStore: RegistryCredentialStore {
    public static let namespace = "registry.v1"
    private let files: any SecretItemStoring

    private struct Metadata: Codable {
        let registry: String
        let username: String
    }

    public init(items: any SecretItemStoring) { files = items }

    /// The encrypted files: `root` holds the items, `key` is the key file.
    public init(root: String, key: String) {
        self.init(items: OwnerOnlySecretFiles(root: root, namespace: Self.namespace, keyPath: key))
    }

    public func store(_ credential: RegistryCredential) throws {
        guard !credential.id.isEmpty,
              let metadata = try? JSONEncoder().encode(Metadata(registry: credential.registry, username: credential.username))
        else { throw CredentialStoreError.invalidMetadata }
        try map { try files.replace(name: credential.id, .init(metadata: metadata, secret: credential.secret)) }
    }

    public func load(id: String) throws -> RegistryCredential {
        let item = try map { try files.load(name: id) }
        guard let metadata = try? JSONDecoder().decode(Metadata.self, from: item.metadata) else {
            throw CredentialStoreError.invalidMetadata
        }
        return RegistryCredential(id: id, registry: metadata.registry, username: metadata.username, secret: item.secret)
    }

    @discardableResult
    public func delete(id: String) throws -> Bool {
        try map { try files.delete(name: id) }
    }

    private func map<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let failure as SecretItemFailure {
            switch failure {
            case .notFound: throw CredentialStoreError.notFound
            case .invalid: throw CredentialStoreError.invalidMetadata
            case .unsafe, .io, .service: throw CredentialStoreError.unavailable
            }
        }
    }
}
