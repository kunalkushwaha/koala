import Foundation
import KoalaAPI
import Security

public final class KeychainNamedSecretStore: NamedSecretStoring, @unchecked Sendable {
    public static let service = "dev.koala.guest-secret.v1"

    private struct StoredMetadata: Codable {
        let schemaVersion: Int
        let version: String
        let updatedAt: String
        let byteCount: Int
    }

    private let keychain: SecKeychain?

    public init() { keychain = nil }

    @_spi(Testing) public init(keychain: SecKeychain) { self.keychain = keychain }

    public func replace(_ secret: NamedSecretValue) throws {
        try NamedSecretService.validate(name: secret.metadata.name)
        guard secret.metadata.byteCount == secret.value.count,
              Self.validVersion(secret.metadata.version),
              Self.validTimestamp(secret.metadata.updatedAt),
              (1...NamedSecretService.maximumValueBytes).contains(secret.value.count)
        else { throw NamedSecretError.invalidMetadata }
        let encoded = try encode(secret.metadata)
        var query = baseQuery(account: secret.metadata.name)
        applyKeychain(to: &query, forAdd: false)
        let changes: [CFString: Any] = [
            kSecAttrGeneric: encoded,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData: secret.value,
        ]
        let updated = try Self.call { SecItemUpdate(query as CFDictionary, changes as CFDictionary) }
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw NamedSecretError.unavailable }

        var addition = baseQuery(account: secret.metadata.name)
        addition[kSecAttrGeneric] = encoded
        addition[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addition[kSecValueData] = secret.value
        applyKeychain(to: &addition, forAdd: true)
        let added = try Self.call { SecItemAdd(addition as CFDictionary, nil) }
        if added == errSecSuccess { return }
        if added == errSecDuplicateItem {
            let retried = try Self.call { SecItemUpdate(query as CFDictionary, changes as CFDictionary) }
            guard retried == errSecSuccess else { throw NamedSecretError.unavailable }
            return
        }
        throw NamedSecretError.unavailable
    }

    public func metadata(name: String) throws -> NamedSecretMetadata {
        var query = baseQuery(account: name)
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        applyKeychain(to: &query, forAdd: false)
        let (status, item) = try Self.copy(query)
        if status == errSecItemNotFound { throw NamedSecretError.notFound }
        guard status == errSecSuccess, let values = item as? [CFString: Any],
              let data = values[kSecAttrGeneric] as? Data else {
            if status != errSecSuccess { throw NamedSecretError.unavailable }
            throw NamedSecretError.invalidMetadata
        }
        return try decode(data, name: name)
    }

    public func load(name: String) throws -> NamedSecretValue {
        var query = baseQuery(account: name)
        query[kSecReturnAttributes] = true
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        applyKeychain(to: &query, forAdd: false)
        let (status, item) = try Self.copy(query)
        if status == errSecItemNotFound { throw NamedSecretError.notFound }
        guard status == errSecSuccess, let values = item as? [CFString: Any],
              let data = values[kSecAttrGeneric] as? Data,
              let value = values[kSecValueData] as? Data else {
            if status != errSecSuccess { throw NamedSecretError.unavailable }
            throw NamedSecretError.invalidMetadata
        }
        return NamedSecretValue(metadata: try decode(data, name: name), value: value)
    }

    @discardableResult
    public func delete(name: String) throws -> Bool {
        var query = baseQuery(account: name)
        applyKeychain(to: &query, forAdd: false)
        let status = try Self.call { SecItemDelete(query as CFDictionary) }
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw NamedSecretError.unavailable }
        return true
    }

    private func baseQuery(account: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: Self.service,
         kSecAttrAccount: account]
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

    /// Runs one keychain call within the approval bound and maps a denied
    /// prompt; the caller handles every other status as before.
    private static func call(_ body: @escaping () -> OSStatus) throws -> OSStatus {
        guard let status = BoundedCall.run(seconds: approvalSeconds, body) else {
            throw NamedSecretError.approvalPending
        }
        if status == errSecAuthFailed || status == errSecUserCanceled { throw NamedSecretError.accessDenied }
        return status
    }

    private static func copy(_ query: [CFString: Any]) throws -> (OSStatus, CFTypeRef?) {
        guard let result = BoundedCall.run(seconds: approvalSeconds, { () -> (OSStatus, CFTypeRef?) in
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            return (status, item)
        }) else { throw NamedSecretError.approvalPending }
        if result.0 == errSecAuthFailed || result.0 == errSecUserCanceled { throw NamedSecretError.accessDenied }
        return result
    }

    private func encode(_ metadata: NamedSecretMetadata) throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(StoredMetadata(
                schemaVersion: 1, version: metadata.version,
                updatedAt: metadata.updatedAt, byteCount: metadata.byteCount))
        } catch { throw NamedSecretError.invalidMetadata }
    }

    private func decode(_ data: Data, name: String) throws -> NamedSecretMetadata {
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(object.keys) == ["schemaVersion", "version", "updatedAt", "byteCount"],
                  object["schemaVersion"] as? Int == 1,
                  let version = object["version"] as? String, Self.validVersion(version),
                  let updatedAt = object["updatedAt"] as? String,
                  Self.validTimestamp(updatedAt),
                  let byteCount = object["byteCount"] as? Int,
                  (1...NamedSecretService.maximumValueBytes).contains(byteCount)
            else { throw NamedSecretError.invalidMetadata }
            return NamedSecretMetadata(
                name: name, version: version, updatedAt: updatedAt, byteCount: byteCount)
        } catch let error as NamedSecretError { throw error }
        catch { throw NamedSecretError.invalidMetadata }
    }

    private static func validVersion(_ value: String) -> Bool {
        UUID(uuidString: value) != nil && value == value.lowercased()
    }

    private static func validTimestamp(_ value: String) -> Bool {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) != nil
    }
}
