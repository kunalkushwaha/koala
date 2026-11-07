#if !canImport(Darwin)
import CKoalaSecretService
import Foundation

/// L06F2: the real host programs and stores behind `InstallTools` on Linux:
/// `systemctl --user` for the service. L06F3: the runtime pull and import, as
/// on macOS (RuntimeTools).
public struct SystemInstallTools: InstallTools {
    static let macOSOnly = InstallError("INSTALL_UNSUPPORTED_HOST", "this step is macOS-only")

    public init() {}

    public func codesign(_ arguments: [String]) throws -> Data { throw Self.macOSOnly }
    public func launchctl(_ arguments: [String]) -> (status: Int32, output: String) { (1, Self.macOSOnly.message) }

    public func systemctl(_ arguments: [String]) -> (status: Int32, output: String) {
        Self.run("/usr/bin/systemctl", ["--user"] + arguments)
    }

    public func pullRuntime(reference: String, trust: [String: Data], pinnedLeafSHA256: String?, output: URL) async throws {
        try await RuntimeTools.pull(reference: reference, trust: trust, pinnedLeafSHA256: pinnedLeafSHA256, output: output)
    }

    public func importRuntime(release: URL, trust: [String: Data], artifactRoot: URL, stateRoot: URL) async throws -> [String: Any] {
        try await RuntimeTools.importRelease(release, trust: trust, artifactRoot: artifactRoot, stateRoot: stateRoot)
    }

    public func runtimeDamage(_ runtime: [String: Any], artifactRoot: URL) -> String? {
        RuntimeTools.damage(in: runtime, artifactRoot: artifactRoot)
    }

    /// A purge: Koala's named secrets and registry logins in the session's
    /// Secret Service (L06D2). Files and their keys go with the data root and
    /// the key root. Returns how many namespaces held items.
    public func deleteKeychainItems() throws -> Int {
        var cleared = 0
        for namespace in ["guest-secret.v1", "registry.v1"] {
            var reason = [CChar](repeating: 0, count: 256)
            if koala_ss_load("libsecret-1.so.0", &reason, reason.count) != 0 { return cleared }  // no keyring: nothing there
            switch koala_ss_clear_namespace(namespace, &reason, reason.count) {
            case KOALA_SS_FOUND: cleared += 1
            case KOALA_SS_NOT_FOUND: break
            default:
                let text = String(decoding: reason.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                // No session bus or keyring means there is nothing to delete.
                if text.contains("bus") || text.contains("secrets") || text.contains("not provided") { return cleared }
                throw InstallError("INSTALL_FAILED", "cannot delete Koala's \(namespace) items from your keyring: \(text)")
            }
        }
        return cleared
    }

    static func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe; process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (127, "\(executable) unavailable") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
#endif
