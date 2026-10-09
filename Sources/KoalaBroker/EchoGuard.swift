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

    var longest: Int { forms.map(\.count).max() ?? 0 }

    func appears(in bytes: [UInt8]) -> Bool { forms.contains { contains(bytes, $0) } }

    deinit {
        wipe(&raw)
        for index in forms.indices { wipe(&forms[index]) }
    }
}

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
