#if !canImport(Darwin)
import Foundation
import KoalaSecretFiles

/// L06D3a: broker credentials on Linux, in the broker's own encrypted
/// owner-only files (user decision 2026-10-21: never Secret Service; the
/// broker never touches D-Bus). `main` configures the store once from
/// `--credentials ROOT --credential-key PATH` before the engine starts; the
/// `keychain` parameter is macOS's and is ignored here. Without a store,
/// every call refuses.
extension BrokerCredential {
    public static let credentialNamespace = "broker-credential.v1"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var files: OwnerOnlySecretFiles?

    /// Sets the store; called once, before any request is served.
    public static func configure(root: String, key: String) {
        lock.withLock { files = OwnerOnlySecretFiles(root: root, namespace: credentialNamespace, keyPath: key) }
    }

    private static func store(_ name: String) throws -> OwnerOnlySecretFiles {
        guard let files = lock.withLock({ files }) else {
            throw PolicyError("credential \(name): no credential store on this host (brokerCredentials is not configured)")
        }
        return files
    }

    public static func load(name: String, keychain: String?) throws -> BrokerCredential {
        do {
            var secret = [UInt8](try store(name).load(name: name).secret)
            defer { wipe(&secret) }
            return try BrokerCredential(secret)
        } catch let failure as SecretItemFailure {
            throw PolicyError("credential \(name): not available (\(describe(failure)))")
        }
    }

    public static func store(name: String, value: [UInt8], keychain: String?) throws {
        var copy = value
        defer { wipe(&copy) }
        _ = try BrokerCredential(value)  // the same rule as reading: printable ASCII, 8-4096 bytes
        do { try store(name).replace(name: name, SecretItem(metadata: Data(), secret: Data(copy))) }
        catch let failure as SecretItemFailure { throw PolicyError("credential \(name): store failed (\(describe(failure)))") }
    }

    public static func delete(name: String, keychain: String?) throws -> Bool {
        do { return try store(name).delete(name: name) }
        catch let failure as SecretItemFailure { throw PolicyError("credential \(name): delete failed (\(describe(failure)))") }
    }

    public static func exists(name: String, keychain: String?) throws -> Bool {
        do { _ = try store(name).load(name: name); return true }
        catch SecretItemFailure.notFound { return false }
        catch let failure as SecretItemFailure { throw PolicyError("credential \(name): lookup failed (\(describe(failure)))") }
    }

    private static func describe(_ failure: SecretItemFailure) -> String {
        switch failure {
        case .notFound: "not found"
        case .unsafe(let reason), .service(let reason): reason
        case .io(let code): "errno \(code)"
        case .invalid: "the stored item is not valid"
        }
    }
}
#endif
