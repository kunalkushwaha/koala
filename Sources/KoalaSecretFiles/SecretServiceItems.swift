import CKoalaSecretService
import Foundation
import KoalaAPI

/// L06D2 (ADR 0006 D5): secret items in the session's Secret Service (GNOME
/// Keyring, KWallet), through libsecret loaded at run time. The keyring
/// encrypts the value, which carries the item's metadata too; its only
/// plain attributes are the namespace and the name. Every call is bounded,
/// so a locked keyring waiting on a prompt refuses instead of hanging.
public struct SecretServiceItems: SecretItemStoring {
    public static let library = "libsecret-1.so.0"
    public static let callSeconds: Double = 30
    private static let reasonBytes = 256

    public let namespace: String
    private let library: String
    private let seconds: Double

    public init(namespace: String) {
        self.init(namespace: namespace, library: Self.library, seconds: Self.callSeconds)
    }

    /// Tests name another library and shorten the bound.
    @_spi(Testing) public init(namespace: String, library: String, seconds: Double) {
        self.namespace = namespace
        self.library = library
        self.seconds = seconds
    }

    private struct Record: Codable {
        let schemaVersion: Int
        let metadata: Data
        let secret: Data
    }

    public func replace(name: String, _ item: SecretItem) throws {
        guard !name.isEmpty, let value = try? JSONEncoder().encode(Record(schemaVersion: 1, metadata: item.metadata,
                                                                           secret: item.secret)),
              value.count <= OwnerOnlySecretFiles.maximumItemBytes else { throw SecretItemFailure.invalid }
        let label = "Koala \(namespace) \(name)"
        _ = try call { reason in
            value.withUnsafeBytes { bytes in
                koala_ss_store(namespace, name, label, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                               reason, Self.reasonBytes)
            }
        }
    }

    public func load(name: String) throws -> SecretItem {
        guard !name.isEmpty else { throw SecretItemFailure.invalid }
        let found = try call { reason -> (Int32, Data?) in
            var pointer: UnsafeMutablePointer<UInt8>?
            var length = 0
            let result = koala_ss_lookup(namespace, name, &pointer, &length, reason, Self.reasonBytes)
            defer { koala_ss_free(pointer, length) }
            guard result == KOALA_SS_FOUND, let pointer else { return (result, nil) }
            guard length <= OwnerOnlySecretFiles.maximumItemBytes else { return (result, Data()) }
            return (result, Data(bytes: pointer, count: length))
        }
        guard let data = found else { throw SecretItemFailure.notFound }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), record.schemaVersion == 1 else {
            throw SecretItemFailure.invalid
        }
        return SecretItem(metadata: record.metadata, secret: record.secret)
    }

    @discardableResult
    public func delete(name: String) throws -> Bool {
        guard !name.isEmpty else { throw SecretItemFailure.invalid }
        let removed: Bool? = try call { reason in
            let result = koala_ss_clear(namespace, name, reason, Self.reasonBytes)
            return (result, result == KOALA_SS_FOUND ? true : nil)
        }
        return removed ?? false
    }

    /// Loads the library, then runs `body` on its own thread within the
    /// bound. `body` returns the C result and a value; FAILED becomes
    /// `.service(reason)`, NOT_FOUND a nil value.
    private func call<T>(_ body: @escaping (UnsafeMutablePointer<CChar>) -> (Int32, T?)) throws -> T? {
        let library = library
        let outcome = BoundedCall.run(seconds: seconds) { () -> (Int32, T?, String) in
            var reason = [CChar](repeating: 0, count: Self.reasonBytes)
            if koala_ss_load(library, &reason, Self.reasonBytes) != 0 {
                return (KOALA_SS_FAILED, nil, Self.text(reason))
            }
            let (result, value) = reason.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
            return (result, value, Self.text(reason))
        }
        guard let outcome else {
            throw SecretItemFailure.service("the keyring did not answer in \(Int(seconds)) seconds (locked, or waiting for a prompt)")
        }
        if outcome.0 == KOALA_SS_FAILED { throw SecretItemFailure.service(outcome.2) }
        return outcome.1
    }

    private static func text(_ reason: [CChar]) -> String {
        String(decoding: reason.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// For calls with no value (store): FAILED throws; anything else is done.
    private func call(_ body: @escaping (UnsafeMutablePointer<CChar>) -> Int32) throws -> Bool {
        let _: Bool? = try call { reason in (body(reason), true) }
        return true
    }
}
