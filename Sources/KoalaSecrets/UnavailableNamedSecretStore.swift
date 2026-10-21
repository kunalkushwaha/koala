import Foundation

/// L01C5: a host with no secret store yet (Linux until L06, decision D5).
/// Every call refuses with the existing `unavailable` error.
public struct UnavailableNamedSecretStore: NamedSecretStoring {
    public init() {}
    public func replace(_ secret: NamedSecretValue) throws { throw NamedSecretError.unavailable }
    public func metadata(name: String) throws -> NamedSecretMetadata { throw NamedSecretError.unavailable }
    public func load(name: String) throws -> NamedSecretValue { throw NamedSecretError.unavailable }
    @discardableResult public func delete(name: String) throws -> Bool { throw NamedSecretError.unavailable }
}
