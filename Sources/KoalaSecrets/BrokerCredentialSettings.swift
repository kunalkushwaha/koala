import Foundation

/// L06D3a: the manager configuration's `brokerCredentials` object (Linux):
/// where the broker keeps its own encrypted credential files. The broker's
/// sandbox is granted `root` and the key's directory (and everything below
/// them), so neither may hold the manager's store or key file, nor sit
/// inside the manager's store.
public struct BrokerCredentialSettings: Decodable, Equatable, Sendable {
    public let root: String
    public let key: String

    public enum CodingKeys: String, CodingKey, CaseIterable { case root, key }

    public init(root: String, key: String) { self.root = root; self.key = key }

    public var keyDirectory: String { (key as NSString).deletingLastPathComponent }

    public func validate(secrets: SecretStoreSettings?) throws {
        #if canImport(Darwin)
        throw SecretStoreSettingsError("brokerCredentials is for Linux hosts; macOS uses the Keychain")
        #else
        for (field, path) in [("root", root), ("key", key)] {
            guard path.hasPrefix("/"), path != "/",
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
                throw SecretStoreSettingsError("brokerCredentials.\(field) must be an absolute path without . or ..")
            }
        }
        guard keyDirectory != "/" else {
            throw SecretStoreSettingsError("brokerCredentials.key must be in a directory of its own")
        }
        guard !Self.overlaps(keyDirectory, root) else {
            throw SecretStoreSettingsError("brokerCredentials.key must be outside brokerCredentials.root")
        }
        // The broker is granted these two directories (and what is below
        // them). Neither may hold the manager's store or key file, and
        // neither may sit inside the manager's store.
        let shared = SecretStoreSettingsError("brokerCredentials must not share a directory with the manager's secrets")
        for granted in [root, keyDirectory] {
            for held in [secrets?.root, secrets?.key].compactMap({ $0 }) where Self.within(held, granted) { throw shared }
            if let managerRoot = secrets?.root, Self.within(granted, managerRoot) { throw shared }
        }
        #endif
    }

    /// True when one path is the other or lies inside it.
    static func overlaps(_ lhs: String, _ rhs: String) -> Bool { within(lhs, rhs) || within(rhs, lhs) }

    /// True when `path` is `directory` or lies inside it.
    static func within(_ path: String, _ directory: String) -> Bool { (path + "/").hasPrefix(directory + "/") }
}
