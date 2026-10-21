import Foundation

/// L06D2: where Linux keeps secret items, by name within a namespace: the
/// encrypted owner-only files (L06D1) or the Secret Service. The named-secret
/// and registry-login adapters work over either.
public protocol SecretItemStoring: Sendable {
    func replace(name: String, _ item: SecretItem) throws
    func load(name: String) throws -> SecretItem
    @discardableResult func delete(name: String) throws -> Bool
}

public typealias SecretItem = OwnerOnlySecretFiles.Item
public typealias SecretItemFailure = OwnerOnlySecretFiles.Failure
