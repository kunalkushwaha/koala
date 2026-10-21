#if !canImport(Darwin)
import Foundation

/// L01C4: Linux has no installer tools yet (the systemd installer is L06).
/// `Installer` refuses on Linux before it uses any tool (L01C3); these refuse
/// too, so nothing can reach a macOS tool.
public struct SystemInstallTools: InstallTools {
    static let unavailable = InstallError("INSTALL_UNSUPPORTED_HOST", "Koala cannot be installed on Linux yet; koala system check shows what this host needs")

    public init() {}

    public func codesign(_ arguments: [String]) throws -> Data { throw Self.unavailable }
    public func launchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        (1, Self.unavailable.message)
    }
    public func pullRuntime(reference: String, trust: [String: Data], pinnedLeafSHA256: String?, output: URL) async throws {
        throw Self.unavailable
    }
    public func importRuntime(release: URL, trust: [String: Data], artifactRoot: URL, stateRoot: URL) async throws -> [String: Any] {
        throw Self.unavailable
    }
    public func deleteKeychainItems() throws -> Int { throw Self.unavailable }
}
#endif
