import Foundation
import KoalaCore
import KoalaWorker

/// Resolves a spec's secret references to their current values at start.
public protocol GuestSecretResolving: Sendable {
    /// Throws `ManagerError.grantRequired` naming the secret, never its value.
    func resolve(_ references: [GuestSecretReference]) async throws -> GuestSecretMaterial
}

/// Adapts a named-secret lookup, such as W06A's `NamedSecretService.load`.
/// Only the references in the current spec are looked up.
public struct NamedGuestSecretResolver: GuestSecretResolving {
    private let load: @Sendable (String) async throws -> Data

    public init(load: @escaping @Sendable (String) async throws -> Data) { self.load = load }

    public func resolve(_ references: [GuestSecretReference]) async throws -> GuestSecretMaterial {
        var entries: [(GuestSecretReference, [UInt8])] = []
        defer { for index in entries.indices { GuestSecretBundleCodec.zero(&entries[index].1) } }
        for reference in references {
            var value: Data
            do { value = try await load(reference.name) }
            catch let error as ManagerError { throw error }  // already specific (W06D)
            catch { throw ManagerError.grantRequired("secret \(reference.name) is unavailable") }
            defer { value.resetBytes(in: 0..<value.count) }
            guard (1...GuestSecretRules.maximumValueBytes).contains(value.count) else {
                throw ManagerError.grantRequired("secret \(reference.name) has an unsupported size")
            }
            if case .environment = reference.target,
               !value.withUnsafeBytes(GuestSecretRules.validEnvironmentValue) {
                throw ManagerError.grantRequired(
                    "secret \(reference.name) is not valid environment text")
            }
            entries.append((reference, [UInt8](value)))
        }
        return GuestSecretMaterial(entries)
    }
}

/// The secret references of a normalized spec, in order.
enum SpecSecretReferences {
    private struct Spec: Decodable { let secrets: [Entry]? }
    private struct Entry: Decodable {
        let name: String
        let mode: String
        let destination: String?
        let variable: String?
    }

    static func from(normalizedJSON: String) throws -> [GuestSecretReference] {
        let spec = try JSONDecoder().decode(Spec.self, from: Data(normalizedJSON.utf8))
        return try (spec.secrets ?? []).map { entry in
            switch (entry.mode, entry.destination, entry.variable) {
            case ("file", let destination?, nil):
                return GuestSecretReference(name: entry.name, target: .file(destination: destination))
            case ("environment", nil, let variable?):
                return GuestSecretReference(name: entry.name, target: .environment(variable: variable))
            default:
                throw ManagerError.grantRequired("secret \(entry.name) has an invalid target")
            }
        }
    }
}
