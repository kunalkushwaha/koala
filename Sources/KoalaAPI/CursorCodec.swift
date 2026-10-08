import CryptoKit
import Foundation

public struct PageCursor: Codable, Equatable, Sendable {
    public let lastID: String
    public let limit: Int

    public init(lastID: String, limit: Int) {
        self.lastID = lastID
        self.limit = limit
    }
}

public enum CursorError: Error, Equatable, Sendable {
    case invalid
}

public struct CursorCodec: Sendable {
    private struct Payload: Codable {
        let version: Int
        let lastID: String
        let limit: Int
    }

    private let key: SymmetricKey
    /// S02A2B2: IDs are UUIDs or names; a token for the longest ID fits.
    public static let maximumLastIDBytes = 512
    public static let maximumTokenBytes = 1_024

    public init() { self.key = SymmetricKey(size: .bits256) }

    @_spi(Testing) public init(keyData: Data) {
        self.key = SymmetricKey(data: keyData)
    }

    public func encode(_ cursor: PageCursor) throws -> String {
        guard !cursor.lastID.isEmpty, cursor.lastID.utf8.count <= Self.maximumLastIDBytes,
              (1...1000).contains(cursor.limit) else {
            throw CursorError.invalid
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(Payload(
            version: 1, lastID: cursor.lastID, limit: cursor.limit))
        let signature = Data(HMAC<SHA256>.authenticationCode(for: payload, using: key))
        return (payload + signature).base64URL
    }

    public func decode(_ token: String) throws -> PageCursor {
        guard token.utf8.count <= Self.maximumTokenBytes,
              let combined = Data(base64URL: token), combined.count > 32 else {
            throw CursorError.invalid
        }
        let payload = combined.dropLast(32)
        let signature = combined.suffix(32)
        guard HMAC<SHA256>.isValidAuthenticationCode(
            signature, authenticating: payload, using: key),
              let decoded = try? JSONDecoder().decode(Payload.self, from: payload),
              decoded.version == 1, !decoded.lastID.isEmpty,
              decoded.lastID.utf8.count <= Self.maximumLastIDBytes,
              (1...1000).contains(decoded.limit) else {
            throw CursorError.invalid
        }
        return PageCursor(lastID: decoded.lastID, limit: decoded.limit)
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL: String) {
        var value = base64URL.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        value += String(repeating: "=", count: (4 - value.count % 4) % 4)
        self.init(base64Encoded: value)
    }
}
