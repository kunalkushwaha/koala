import Foundation
import KoalaAPI
import Security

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
    case keychain(OSStatus)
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

public final class KeychainCredentialStore: RegistryCredentialStore, @unchecked Sendable {
    public static let service = "dev.koala.registry.v1"

    private struct Metadata: Codable {
        let registry: String
        let username: String
    }

    private let keychain: SecKeychain?

    public init() { self.keychain = nil }

    @_spi(Testing) public init(keychain: SecKeychain) { self.keychain = keychain }

    public func store(_ credential: RegistryCredential) throws {
        let metadata = try JSONEncoder().encode(Metadata(
            registry: credential.registry, username: credential.username))
        _ = try? delete(id: credential.id)
        var attributes: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: credential.id,
            kSecAttrGeneric: metadata,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData: credential.secret,
        ]
        applyKeychain(to: &attributes, forAdd: true)
        let status = try Self.call { SecItemAdd(attributes as CFDictionary, nil) }
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }
    }

    public func load(id: String) throws -> RegistryCredential {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: id,
            kSecReturnAttributes: true,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        applyKeychain(to: &query, forAdd: false)
        let (status, item) = try Self.copy(query)
        if status == errSecItemNotFound { throw CredentialStoreError.notFound }
        guard status == errSecSuccess, let values = item as? [CFString: Any],
              let metadataData = values[kSecAttrGeneric] as? Data,
              let secret = values[kSecValueData] as? Data,
              let metadata = try? JSONDecoder().decode(Metadata.self, from: metadataData) else {
            if status != errSecSuccess { throw CredentialStoreError.keychain(status) }
            throw CredentialStoreError.invalidMetadata
        }
        return RegistryCredential(
            id: id, registry: metadata.registry, username: metadata.username, secret: secret)
    }

    @discardableResult
    public func delete(id: String) throws -> Bool {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: id,
        ]
        applyKeychain(to: &query, forAdd: false)
        let status = try Self.call { SecItemDelete(query as CFDictionary) }
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }
        return true
    }

    /// Production uses the login keychain (W06D): the data-protection
    /// keychain needs a team-signed identity, and v0.1 is ad-hoc signed.
    private func applyKeychain(to query: inout [CFString: Any], forAdd: Bool) {
        guard let keychain else { return }
        if forAdd { query[kSecUseKeychain] = keychain }
        else { query[kSecMatchSearchList] = [keychain] }
    }

    /// How long a call may wait on a macOS approval prompt.
    static let approvalSeconds: Double = 60

    private static func call(_ body: @escaping () -> OSStatus) throws -> OSStatus {
        guard let status = BoundedCall.run(seconds: approvalSeconds, body) else {
            throw CredentialStoreError.approvalPending
        }
        if status == errSecAuthFailed || status == errSecUserCanceled { throw CredentialStoreError.accessDenied }
        return status
    }

    private static func copy(_ query: [CFString: Any]) throws -> (OSStatus, CFTypeRef?) {
        guard let result = BoundedCall.run(seconds: approvalSeconds, { () -> (OSStatus, CFTypeRef?) in
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            return (status, item)
        }) else { throw CredentialStoreError.approvalPending }
        if result.0 == errSecAuthFailed || result.0 == errSecUserCanceled { throw CredentialStoreError.accessDenied }
        return result
    }
}

@_spi(Testing) public final class TemporaryKeychain: @unchecked Sendable {
    public let reference: SecKeychain
    public let url: URL

    public init(url: URL, password: String) throws {
        var keychain: SecKeychain?
        let status = password.withCString { passwordBytes in
            SecKeychainCreate(
                url.path, UInt32(password.utf8.count), passwordBytes, false, nil, &keychain)
        }
        guard status == errSecSuccess, let keychain else {
            throw CredentialStoreError.keychain(status)
        }
        let unlock = password.withCString { bytes in
            SecKeychainUnlock(keychain, UInt32(password.utf8.count), bytes, true)
        }
        guard unlock == errSecSuccess else { throw CredentialStoreError.keychain(unlock) }
        self.reference = keychain
        self.url = url
    }

    deinit {
        SecKeychainDelete(reference)
        try? FileManager.default.removeItem(at: url)
    }
}
