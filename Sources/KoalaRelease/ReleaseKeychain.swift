import CryptoKit
import Foundation
import KoalaAPI
import Security

public enum ReleaseKeyError: Error, Equatable, CustomStringConvertible {
    case invalidKeyID
    case exists
    case notFound
    case invalidKey
    case approvalPending
    case accessDenied
    case keychain(OSStatus)

    public var description: String {
        switch self {
        case .invalidKeyID: "key IDs are 1-64 characters: a-z, 0-9, '.', '-'"
        case .exists: "a release key with that ID already exists; it is never overwritten"
        case .notFound: "no release key with that ID in the keychain"
        case .invalidKey: "the keychain item is not a 32-byte Ed25519 private key"
        case .approvalPending: "macOS is asking to allow access to the release key; approve the prompt, then retry"
        case .accessDenied: "access to the release key was denied"
        case .keychain(let status): "keychain error \(status)"
        }
    }
}

/// The Ed25519 release signing key, kept only in a keychain (R01B): the
/// login keychain by default, or a file keychain for tests. The private key
/// never leaves this type except as a CryptoKit value in memory.
public struct ReleaseKeychain {
    public static let service = "dev.koala.release-signing.v1"
    static let approvalSeconds: Double = 60

    private let keychain: SecKeychain?

    /// `path` selects an already unlocked file keychain (tests only).
    public init(path: String? = nil) throws {
        guard let path else { keychain = nil; return }
        var reference: SecKeychain?
        let status = SecKeychainOpen(path, &reference)
        guard status == errSecSuccess, let reference else { throw ReleaseKeyError.keychain(status) }
        keychain = reference
    }

    public static func validKeyID(_ keyID: String) -> Bool {
        (1...64).contains(keyID.utf8.count) && keyID.utf8.first.map({ (97...122).contains($0) || (48...57).contains($0) }) == true
            && keyID.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || $0 == 46 || $0 == 45
        }
    }

    /// Creates a new key; refuses if one with this ID exists.
    public func create(keyID: String) throws -> Curve25519.Signing.PublicKey {
        guard Self.validKeyID(keyID) else { throw ReleaseKeyError.invalidKeyID }
        if try exists(keyID: keyID) { throw ReleaseKeyError.exists }
        let key = Curve25519.Signing.PrivateKey()
        var query = base(keyID)
        query[kSecValueData] = key.rawRepresentation
        query[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        query[kSecAttrLabel] = "Koala release signing key (\(keyID))"
        if let keychain { query[kSecUseKeychain] = keychain }
        let status = try Self.call { SecItemAdd(query as CFDictionary, nil) }
        if status == errSecDuplicateItem { throw ReleaseKeyError.exists }
        guard status == errSecSuccess else { throw ReleaseKeyError.keychain(status) }
        return key.publicKey
    }

    public func signingKey(keyID: String) throws -> Curve25519.Signing.PrivateKey {
        guard Self.validKeyID(keyID) else { throw ReleaseKeyError.invalidKeyID }
        var query = search(keyID)
        query[kSecReturnData] = true
        var item: CFTypeRef?
        let status = try Self.call { SecItemCopyMatching(query as CFDictionary, &item) }
        if status == errSecItemNotFound { throw ReleaseKeyError.notFound }
        guard status == errSecSuccess else { throw ReleaseKeyError.keychain(status) }
        guard let data = item as? Data, data.count == 32,
              let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
            throw ReleaseKeyError.invalidKey
        }
        return key
    }

    public func exists(keyID: String) throws -> Bool {
        let status = try Self.call { SecItemCopyMatching(self.search(keyID) as CFDictionary, nil) }
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw ReleaseKeyError.keychain(status) }
        return true
    }

    /// Test cleanup only: removes the key with this ID.
    @_spi(Testing) public func delete(keyID: String) throws {
        let status = try Self.call { SecItemDelete(self.search(keyID) as CFDictionary) }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ReleaseKeyError.keychain(status)
        }
    }

    private func base(_ keyID: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service, kSecAttrAccount: keyID]
    }

    private func search(_ keyID: String) -> [CFString: Any] {
        var query = base(keyID)
        query[kSecMatchLimit] = kSecMatchLimitOne
        if let keychain { query[kSecMatchSearchList] = [keychain] }
        return query
    }

    /// One keychain call, bounded while an approval prompt is open (W06D).
    private static func call(_ body: @escaping () -> OSStatus) throws -> OSStatus {
        guard let status = BoundedCall.run(seconds: approvalSeconds, body) else {
            throw ReleaseKeyError.approvalPending
        }
        if status == errSecAuthFailed || status == errSecUserCanceled { throw ReleaseKeyError.accessDenied }
        return status
    }
}
