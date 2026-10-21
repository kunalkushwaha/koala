import Foundation

/// L06D1: the manager configuration's `secrets` object, which picks the Linux
/// secret store (ADR 0006 D5). macOS uses the Keychain and has no such
/// setting. L06F's installer writes it; without it, Linux secrets refuse.
public struct SecretStoreSettings: Decodable, Equatable, Sendable {
    public enum Store: String, Decodable, Sendable {
        /// Owner-only files under `root`, AES-GCM sealed with the key at `key`.
        case files
    }

    public let store: Store
    public let root: String
    /// The key file, kept outside the data directory (default
    /// `$XDG_CONFIG_HOME/koala/secret.key`).
    public let key: String

    public enum CodingKeys: String, CodingKey, CaseIterable { case store, root, key }

    public init(store: Store, root: String, key: String) { self.store = store; self.root = root; self.key = key }

    /// The rules beyond the JSON shape: an absolute root, never `/`, on a
    /// platform that uses this setting.
    public func validate() throws {
        #if canImport(Darwin)
        throw SecretStoreSettingsError("secrets is for Linux hosts; macOS uses the Keychain")
        #else
        for (field, path) in [("root", root), ("key", key)] {
            guard path.hasPrefix("/"), path != "/",
                  !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else {
                throw SecretStoreSettingsError("secrets.\(field) must be an absolute path without . or ..")
            }
        }
        // The key must not sit inside the store it protects.
        guard !(key + "/").hasPrefix(root + "/") else {
            throw SecretStoreSettingsError("secrets.key must be outside secrets.root")
        }
        #endif
    }
}

public struct SecretStoreSettingsError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
