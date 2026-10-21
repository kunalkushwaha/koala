import Foundation

/// L01C5: a host with no credential store yet (Linux until L06, decision
/// D5). Every call refuses as `UNSUPPORTED_CAPABILITY`, as registry access
/// does on Linux (L01B2).
public struct UnavailableRegistryCredentialStore: RegistryCredentialStore {
    static let refusal = ImageError.unsupportedCapability("registry credential store")
    public init() {}
    public func store(_ credential: RegistryCredential) throws { throw Self.refusal }
    public func load(id: String) throws -> RegistryCredential { throw Self.refusal }
    @discardableResult public func delete(id: String) throws -> Bool { throw Self.refusal }
}
