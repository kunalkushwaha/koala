import Foundation

public struct NamedSecretMetadata: Codable, Equatable, Sendable {
    public let name: String
    public let version: String
    public let updatedAt: String
    public let byteCount: Int

    public init(name: String, version: String, updatedAt: String, byteCount: Int) {
        self.name = name
        self.version = version
        self.updatedAt = updatedAt
        self.byteCount = byteCount
    }
}

public struct NamedSecretValue: Equatable, Sendable {
    public let metadata: NamedSecretMetadata
    public let value: Data

    public init(metadata: NamedSecretMetadata, value: Data) {
        self.metadata = metadata
        self.value = value
    }
}

public enum NamedSecretError: Error, Equatable, Sendable {
    case invalidName
    case invalidValueSize
    case notFound
    case unavailable
    case invalidMetadata
    /// A login-keychain call waited for a macOS approval prompt longer than
    /// the bound (W06D). A mutation's outcome is then unknown until approval.
    case approvalPending
    /// The user denied a macOS prompt for a Koala keychain item.
    case accessDenied
}

public protocol NamedSecretStoring: Sendable {
    func replace(_ secret: NamedSecretValue) throws
    func metadata(name: String) throws -> NamedSecretMetadata
    func load(name: String) throws -> NamedSecretValue
    @discardableResult func delete(name: String) throws -> Bool
}

public actor NamedSecretService {
    public static let maximumValueBytes = 64 * 1024
    public static let maximumNameBytes = 128

    private let store: any NamedSecretStoring
    private let now: @Sendable () -> Date
    private let makeVersion: @Sendable () -> String

    public init(
        store: any NamedSecretStoring,
        now: @escaping @Sendable () -> Date = Date.init,
        makeVersion: @escaping @Sendable () -> String = {
            UUID().uuidString.lowercased()
        }
    ) {
        self.store = store
        self.now = now
        self.makeVersion = makeVersion
    }

    public func replace(name: String, value: Data) throws -> NamedSecretMetadata {
        try Self.validate(name: name)
        guard (1...Self.maximumValueBytes).contains(value.count) else {
            throw NamedSecretError.invalidValueSize
        }
        let metadata = NamedSecretMetadata(
            name: name, version: makeVersion(), updatedAt: Self.timestamp(now()),
            byteCount: value.count)
        try store.replace(NamedSecretValue(metadata: metadata, value: value))
        return metadata
    }

    public func metadata(name: String) throws -> NamedSecretMetadata {
        try Self.validate(name: name)
        return try store.metadata(name: name)
    }

    public func load(name: String) throws -> NamedSecretValue {
        try Self.validate(name: name)
        return try store.load(name: name)
    }

    @discardableResult
    public func delete(name: String) throws -> Bool {
        try Self.validate(name: name)
        return try store.delete(name: name)
    }

    public static func validate(name: String) throws {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumNameBytes,
              asciiAlphaNumeric(bytes[0]),
              bytes.dropFirst().allSatisfy({ asciiAlphaNumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 })
        else { throw NamedSecretError.invalidName }
    }

    private static func asciiAlphaNumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
