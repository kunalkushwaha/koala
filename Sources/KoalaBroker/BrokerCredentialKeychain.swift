// Moved unchanged from EchoGuard.swift (L01B3): the Keychain methods are
// macOS-only and excluded on Linux, where BrokerCredentialLinux.swift refuses.
import Foundation
import Security

extension BrokerCredential {
    /// Reads `dev.koala.broker-credential.v1` / NAME from the login keychain,
    /// or from an already unlocked file keychain (tests).
    public static func load(name: String, keychain: String?) throws -> BrokerCredential {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: credentialService,
            kSecAttrAccount: name, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
        ]
        if let keychain {
            var reference: SecKeychain?
            let status = SecKeychainOpen(keychain, &reference)
            guard status == errSecSuccess, let reference else { throw PolicyError("credential \(name): keychain \(status)") }
            query[kSecMatchSearchList] = [reference]
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            throw PolicyError("credential \(name): not available (\(status))")
        }
        return try BrokerCredential([UInt8](data))
    }

    /// B01A2b: credentials are written by the broker itself. On the login
    /// keychain, an item's partition list names the code that created it, so
    /// an item made by any other program would need the keychain password
    /// (a prompt) before the broker could read it.
    public static func store(name: String, value: [UInt8], keychain: String?) throws {
        var copy = value
        defer { wipe(&copy) }
        _ = try BrokerCredential(value)  // the same rule as reading: printable ASCII, 8-4096 bytes
        var match: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: credentialService, kSecAttrAccount: name,
        ]
        if let keychain { match[kSecMatchSearchList] = [try open(keychain)] }
        let update = SecItemUpdate(match as CFDictionary, [kSecValueData: Data(copy)] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw PolicyError("credential \(name): keychain update \(update)") }
        var add: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: credentialService, kSecAttrAccount: name,
            kSecValueData: Data(copy), kSecAttrLabel: "Koala broker credential \(name)",
        ]
        if let keychain { add[kSecUseKeychain] = try open(keychain) }
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw PolicyError("credential \(name): keychain add \(status)") }
    }

    public static func delete(name: String, keychain: String?) throws -> Bool {
        var match: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: credentialService, kSecAttrAccount: name,
        ]
        if let keychain { match[kSecMatchSearchList] = [try open(keychain)] }
        let status = SecItemDelete(match as CFDictionary)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw PolicyError("credential \(name): keychain delete \(status)") }
        return true
    }

    public static func exists(name: String, keychain: String?) throws -> Bool {
        var match: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: credentialService, kSecAttrAccount: name,
            kSecMatchLimit: kSecMatchLimitOne, kSecReturnAttributes: true,
        ]
        if let keychain { match[kSecMatchSearchList] = [try open(keychain)] }
        let status = SecItemCopyMatching(match as CFDictionary, nil)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw PolicyError("credential \(name): keychain lookup \(status)") }
        return true
    }

    private static func open(_ path: String) throws -> SecKeychain {
        var reference: SecKeychain?
        let status = SecKeychainOpen(path, &reference)
        guard status == errSecSuccess, let reference else { throw PolicyError("keychain \(status)") }
        return reference
    }
}
