#if !canImport(Darwin)
import Foundation

/// L01B3: Linux has no broker-credential store yet (L06,
/// `BrokerCredentialStoring`); the Keychain methods' Linux forms refuse.
extension BrokerCredential {
    public static func load(name: String, keychain: String?) throws -> BrokerCredential {
        throw unsupported(name)
    }

    public static func store(name: String, value: [UInt8], keychain: String?) throws {
        throw unsupported(name)
    }

    public static func delete(name: String, keychain: String?) throws -> Bool {
        throw unsupported(name)
    }

    public static func exists(name: String, keychain: String?) throws -> Bool {
        throw unsupported(name)
    }

    private static func unsupported(_ name: String) -> PolicyError {
        PolicyError("credential \(name): no credential store on this host yet")
    }
}
#endif
