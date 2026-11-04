import Foundation
import KoalaSystem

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
        // L10G: hex and percent-escapes in the other case, and JSON's `\/`
        // for every form with a slash (a JSON encoder may escape it).
        let upper = Array("0123456789ABCDEF".utf8)
        var extra: [[UInt8]] = [bytes.flatMap { [upper[Int($0 >> 4)], upper[Int($0 & 15)]] }]
        for form in forms where form.contains(0x25) { extra.append(Self.lowercasingEscapes(form)) }
        for form in forms + extra where form.contains(0x2f) {
            extra.append(form.flatMap { $0 == 0x2f ? [0x5c, 0x2f] : [$0] })
        }
        for encoded in extra where !forms.contains(encoded) { forms.append(encoded) }
    }

    /// `form` with the two hex digits after each `%` in lower case.
    static func lowercasingEscapes(_ form: [UInt8]) -> [UInt8] {
        var result = form
        var index = 0
        while index < result.count {
            if result[index] == 0x25, index + 2 < result.count {
                for offset in 1...2 where (0x41...0x46).contains(result[index + offset]) { result[index + offset] += 0x20 }
                index += 3
            } else {
                index += 1
            }
        }
        return result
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

    public static let credentialService = "dev.koala.broker-credential.v1"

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
        if let base = buffer.baseAddress { secureZero(base, buffer.count) }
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
    /// C28A: every key of the policy; a form of any one trips the guard.
    private let credentials: [BrokerCredential]
    private var pending: [UInt8] = []
    public private(set) var tripped = false

    public init(_ credentials: [BrokerCredential]) { self.credentials = credentials }
    public init(_ credential: BrokerCredential?) { self.init(credential.map { [$0] } ?? []) }

    /// Returns the bytes safe to send, or nil once a form has been seen.
    public mutating func feed(_ chunk: [UInt8]) -> [UInt8]? {
        guard !tripped else { return nil }
        guard !credentials.isEmpty else { return chunk }
        pending += chunk
        if credentials.contains(where: { $0.appears(in: pending) }) { tripped = true; pending.removeAll(); return nil }
        let keep = (credentials.map(\.longest).max() ?? 1) - 1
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
