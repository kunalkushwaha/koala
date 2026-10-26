import Foundation
import KoalaSecretFiles

/// L06D1, L06D2: the manager configuration's `secrets` object, which picks
/// the Linux secret store (ADR 0006 D5). macOS uses the Keychain and has no
/// such setting. L06F's installer chooses the store and writes it; without
/// it, Linux secrets refuse. The store is fixed here, never detected per
/// call, so a secret cannot seem to vanish because a keyring did not start.
public struct SecretStoreSettings: Decodable, Equatable, Sendable {
    public enum Store: String, Decodable, Sendable {
        /// Owner-only files under `root`, AES-GCM sealed with the key at `key`.
        case files
        /// The session's Secret Service (GNOME Keyring, KWallet).
        case secretService = "secret-service"
    }

    public let store: Store
    /// `files` only: the item directory.
    public let root: String?
    /// `files` only: the key file, kept outside the data directory (default
    /// `$XDG_CONFIG_HOME/koala/secret.key`).
    public let key: String?

    public enum CodingKeys: String, CodingKey, CaseIterable { case store, root, key }

    public init(store: Store, root: String? = nil, key: String? = nil) {
        self.store = store; self.root = root; self.key = key
    }

    /// The rules beyond the JSON shape, on a platform that uses this setting.
    public func validate() throws {
        #if canImport(Darwin)
        throw SecretStoreSettingsError("secrets is for Linux hosts; macOS uses the Keychain")
        #else
        switch store {
        case .secretService:
            guard root == nil, key == nil else {
                throw SecretStoreSettingsError("secrets.root and secrets.key are for the files store only")
            }
        case .files:
            guard let root, let key else { throw SecretStoreSettingsError("the files store needs secrets.root and secrets.key") }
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
        }
        #endif
    }

    /// The configured store's items in `namespace`. Call after `validate()`.
    public func items(namespace: String) -> any SecretItemStoring {
        switch store {
        case .files: OwnerOnlySecretFiles(root: root ?? "", namespace: namespace, keyPath: key ?? "")
        case .secretService: SecretServiceItems(namespace: namespace)
        }
    }
}

public struct SecretStoreSettingsError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
