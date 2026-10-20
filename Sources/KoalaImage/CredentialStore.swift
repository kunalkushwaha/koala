import Foundation
import KoalaAPI

public struct RegistryCredential: Equatable, Sendable {
    public let id: String
    public let registry: String
    public let username: String
    public let secret: Data

    public init(id: String, registry: String, username: String, secret: Data) {
        self.id = id
        self.registry = registry
        self.username = username
        self.secret = secret
    }
}

public enum CredentialStoreError: Error, Equatable, Sendable {
    case notFound
    case keychain(Int32)  // an OSStatus (Int32 on Darwin; spelled out for Linux, L01B2)
    case invalidMetadata
    /// A login-keychain call waited for a macOS approval prompt longer than
    /// the bound (W06D).
    case approvalPending
    /// The user denied a macOS prompt for a Koala keychain item.
    case accessDenied
}

public protocol RegistryCredentialStore: Sendable {
    func store(_ credential: RegistryCredential) throws
    func load(id: String) throws -> RegistryCredential
    @discardableResult func delete(id: String) throws -> Bool
}
