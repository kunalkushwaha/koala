import Foundation
import KoalaSecretFiles

/// L06D1: registry logins in owner-only files (`OwnerOnlySecretFiles`,
/// namespace `registry.v1`), the Linux store without a Secret Service. The
/// record is the Keychain store's: registry and username as metadata, the
/// password as the secret.
public struct FileRegistryCredentialStore: RegistryCredentialStore {
    public static let namespace = "registry.v1"
    private let files: OwnerOnlySecretFiles

    private struct Metadata: Codable {
        let registry: String
        let username: String
    }

    /// `root` holds the items; `key` is the store's key file (L06D1).
    public init(root: String, key: String) {
        files = OwnerOnlySecretFiles(root: root, namespace: Self.namespace, keyPath: key)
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
        do { return try body() } catch let failure as OwnerOnlySecretFiles.Failure {
            switch failure {
            case .notFound: throw CredentialStoreError.notFound
            case .invalid: throw CredentialStoreError.invalidMetadata
            case .unsafe, .io: throw CredentialStoreError.unavailable
            }
        }
    }
}
