import Darwin
import Foundation
import Security

/// A credential in memory, with the forms the echo guard looks for. The bytes
/// are wiped when replaced or released.
public final class BrokerCredential: @unchecked Sendable {
    public private(set) var raw: [UInt8]
    private(set) var forms: [[UInt8]]

    public init(_ bytes: [UInt8]) throws {
        guard (8...4096).contains(bytes.count), bytes.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            var copy = bytes; wipe(&copy)
            throw PolicyError("credential: 8-4096 printable ASCII characters required")
        }
        raw = bytes
        let digits = Array("0123456789abcdef".utf8)
        forms = [bytes, Array(Data(bytes).base64EncodedString().utf8),
                 bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }]
        // B01B2: a key sent in a URL (the path and query schemes) may come
        // back as the URL quotes it, percent-encoded.
        for encoded in [percentEncoded(bytes, keeping: pathKeySafe), percentEncoded(bytes, keeping: isAlnum)]
        where !forms.contains(encoded) {
            forms.append(encoded)
        }
        // B01C1: inside larger base64 (a file from GitHub's contents API), the
        // key may start at any byte offset: its base64 at each alignment.
        for encoded in Self.base64Cores(bytes) where !forms.contains(encoded) { forms.append(encoded) }
    }

    /// The characters of base64(PAD + key + MORE) that the key alone fixes,
    /// for PAD of 0, 1 and 2 bytes, in the standard and URL-safe alphabets:
    /// whole 4-character groups, without a first group that mixes in PAD.
    /// Cores shorter than 16 characters are left out.
    static func base64Cores(_ key: [UInt8]) -> [[UInt8]] {
        var cores: [[UInt8]] = []
        for pad in 0...2 {
            let encoded = Array(Data(Array(repeating: 0, count: pad) + key).base64EncodedString().utf8)
            let start = pad == 0 ? 0 : 4, end = 4 * ((pad + key.count) / 3)
            guard end - start >= 16 else { continue }
            let core = Array(encoded[start..<end])
            let urlSafe = core.map { $0 == 0x2b ? 0x2d : $0 == 0x2f ? 0x5f : $0 }
            for form in [core, urlSafe] where !cores.contains(form) { cores.append(form) }
        }
        return cores
    }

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

    public static let credentialService = "dev.koala.broker-credential.v1"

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

    var longest: Int { forms.map(\.count).max() ?? 0 }

    func appears(in bytes: [UInt8]) -> Bool { forms.contains { contains(bytes, $0) } }

    deinit {
        wipe(&raw)
        for index in forms.indices { wipe(&forms[index]) }
    }
}

/// `%XX` (uppercase hex) for every byte that `keep` refuses.
func percentEncoded(_ bytes: [UInt8], keeping keep: (UInt8) -> Bool) -> [UInt8] {
    let digits = Array("0123456789ABCDEF".utf8)
    var result: [UInt8] = []
    result.reserveCapacity(bytes.count)
    for byte in bytes {
        if keep(byte) { result.append(byte) } else { result += [0x25, digits[Int(byte >> 4)], digits[Int(byte & 15)]] }
    }
    return result
}

/// B01B2: bytes a key keeps in a URL path, and a guest's placeholder may use:
/// A-Z a-z 0-9 - . _ ~ and `:` (Telegram's `DIGITS:TEXT` tokens).
func pathKeySafe(_ byte: UInt8) -> Bool { isAlnum(byte) || [0x2d, 0x2e, 0x5f, 0x7e, 0x3a].contains(byte) }

func wipe(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBytes { buffer in
        if let base = buffer.baseAddress { _ = memset_s(base, buffer.count, 0, buffer.count) }
    }
}

func contains(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty, haystack.count >= needle.count else { return false }
    let first = needle[0], last = haystack.count - needle.count
    var index = 0
    while index <= last {
        if haystack[index] == first, haystack[index..<(index + needle.count)].elementsEqual(needle) { return true }
        index += 1
    }
    return false
}

/// Scans a byte stream for the credential's forms without ever releasing a
/// byte that could complete a match: it holds back `longest - 1` bytes.
public struct EchoGuard {
    private let credential: BrokerCredential?
    private var pending: [UInt8] = []
    public private(set) var tripped = false

    public init(_ credential: BrokerCredential?) { self.credential = credential }

    /// Returns the bytes safe to send, or nil once a form has been seen.
    public mutating func feed(_ chunk: [UInt8]) -> [UInt8]? {
        guard !tripped else { return nil }
        guard let credential else { return chunk }
        pending += chunk
        if credential.appears(in: pending) { tripped = true; pending.removeAll(); return nil }
        let keep = credential.longest - 1
        guard pending.count > keep else { return [] }
        let ready = Array(pending[0..<(pending.count - keep)])
        pending.removeFirst(pending.count - keep)
        return ready
    }

    /// The held-back tail at the end of the stream (already checked).
    public mutating func finish() -> [UInt8]? {
        guard !tripped else { return nil }
        defer { pending.removeAll() }
        return pending
    }
}
