import Foundation

/// L01C5: a Linux manager with no `secrets` setting (L06D1). Every call
/// refuses as `UNSUPPORTED_CAPABILITY`.
public struct UnavailableRegistryCredentialStore: RegistryCredentialStore {
    static let refusal = ImageError.unsupportedCapability("registry credential store")
    public init() {}
    public func store(_ credential: RegistryCredential) throws { throw Self.refusal }
    public func load(id: String) throws -> RegistryCredential { throw Self.refusal }
    @discardableResult public func delete(id: String) throws -> Bool { throw Self.refusal }
}
