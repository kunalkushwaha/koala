import Foundation
import KoalaRelease

/// The runtime pull and import behind `SystemInstallTools`, on both hosts
/// (R02; Linux since L06F3, with KoalaRelease ported in L05A): pull the
/// signed release by digest, verify it with the payload's trust, and import
/// it into the manager's artifact and state roots.
enum RuntimeTools {
    static func pull(reference: String, trust: [String: Data], pinnedLeafSHA256: String?, output: URL) async throws {
        guard let at = reference.firstIndex(of: "@"), let slash = reference[..<at].firstIndex(of: "/") else {
            throw InstallError.payload("runtime reference \(reference)")
        }
        let client = ReleaseRegistryClient(registry: String(reference[..<slash]),
                                           repository: String(reference[reference.index(after: slash)..<at]),
                                           pinnedLeafSHA256: pinnedLeafSHA256)
        _ = try await ReleaseOCI.pull(digest: String(reference[reference.index(after: at)...]), client: client,
                                      trust: trust, output: output)
    }

    static func importRelease(_ release: URL, trust: [String: Data], artifactRoot: URL,
                              stateRoot: URL) async throws -> [String: Any] {
        try await ReleaseImporter.importRelease(release, trust: trust, artifactRoot: artifactRoot,
                                                stateRoot: stateRoot).configuration
    }

    /// C36 (#398): nil when the installed runtime matches its digests.
    static func damage(in runtime: [String: Any], artifactRoot: URL) -> String? {
        ReleaseImporter.damage(in: runtime, artifactRoot: artifactRoot)
    }
}
