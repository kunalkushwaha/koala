import Foundation
import KoalaCore
import KoalaSecretFiles

/// L06D1, L06D2: named secrets on Linux, in namespace `guest-secret.v1` of
/// a `SecretItemStoring`: the encrypted owner-only files or the Secret
/// Service. The metadata and value rules are the Keychain store's.
public struct ItemNamedSecretStore: NamedSecretStoring {
    public static let namespace = "guest-secret.v1"
    private let files: any SecretItemStoring

    public init(items: any SecretItemStoring) { files = items }

    /// The encrypted files: `root` holds the items, `key` is the key file.
    public init(root: String, key: String) {
        self.init(items: OwnerOnlySecretFiles(root: root, namespace: Self.namespace, keyPath: key))
    }

    public func replace(_ secret: NamedSecretValue) throws {
        try NamedSecretService.validate(name: secret.metadata.name)
        guard secret.metadata.byteCount == secret.value.count,
              Self.validVersion(secret.metadata.version),
              Self.validTimestamp(secret.metadata.updatedAt),
              (1...NamedSecretService.maximumValueBytes).contains(secret.value.count)
        else { throw NamedSecretError.invalidMetadata }
        let metadata = try Self.encode(secret.metadata)
        try map { try files.replace(name: secret.metadata.name, .init(metadata: metadata, secret: secret.value)) }
    }

    public func metadata(name: String) throws -> NamedSecretMetadata {
        try load(name: name).metadata
    }

    public func load(name: String) throws -> NamedSecretValue {
        try NamedSecretService.validate(name: name)
        let item = try map { try files.load(name: name) }
        let metadata = try Self.decode(item.metadata, name: name)
        guard metadata.byteCount == item.secret.count else { throw NamedSecretError.invalidMetadata }
        return NamedSecretValue(metadata: metadata, value: item.secret)
    }

    @discardableResult
    public func delete(name: String) throws -> Bool {
        try NamedSecretService.validate(name: name)
        return try map { try files.delete(name: name) }
    }

    private func map<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch let failure as SecretItemFailure {
            switch failure {
            case .notFound: throw NamedSecretError.notFound
            case .invalid: throw NamedSecretError.invalidMetadata
            case .unsafe, .io, .service: throw NamedSecretError.unavailable
            }
        }
    }

    private static func encode(_ metadata: NamedSecretMetadata) throws -> Data {
        let object: [String: Any] = ["schemaVersion": 1, "version": metadata.version,
                                     "updatedAt": metadata.updatedAt, "byteCount": metadata.byteCount]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            throw NamedSecretError.invalidMetadata
        }
        return data
    }

    private static func decode(_ data: Data, name: String) throws -> NamedSecretMetadata {
        // L08G: bounded (the item's metadata could be written by another
        // process of this user; a deep nesting must not exhaust the stack).
        guard let object = try? BoundedJSON.object(data) as? [String: Any],
              Set(object.keys) == ["schemaVersion", "version", "updatedAt", "byteCount"],
              object["schemaVersion"] as? Int == 1,
              let version = object["version"] as? String, validVersion(version),
              let updatedAt = object["updatedAt"] as? String, validTimestamp(updatedAt),
              let byteCount = object["byteCount"] as? Int,
              (1...NamedSecretService.maximumValueBytes).contains(byteCount)
        else { throw NamedSecretError.invalidMetadata }
        return NamedSecretMetadata(name: name, version: version, updatedAt: updatedAt, byteCount: byteCount)
    }

    static func validVersion(_ value: String) -> Bool {
        UUID(uuidString: value) != nil && value == value.lowercased()
    }

    static func validTimestamp(_ value: String) -> Bool {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) != nil
    }
}
