import Foundation
import KoalaRelease
import Security

/// The real host programs and stores behind `InstallTools`.
public struct SystemInstallTools: InstallTools {
    public init() {}

    public func codesign(_ arguments: [String]) throws -> Data {
        let (status, output, error) = Self.run("/usr/bin/codesign", arguments)
        guard status == 0 else {
            throw InstallError("INSTALL_SIGNING_FAILED",
                               "codesign \(arguments.first ?? "") failed: \(String(decoding: error, as: UTF8.self))")
        }
        return output
    }

    public func launchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let (status, output, error) = Self.run("/bin/launchctl", arguments)
        return (status, String(decoding: output + error, as: UTF8.self))
    }

    /// L06F2: systemd is Linux's; never called on macOS.
    public func systemctl(_ arguments: [String]) -> (status: Int32, output: String) { (127, "systemctl is not on macOS") }

    public func pullRuntime(reference: String, trust: [String: Data], pinnedLeafSHA256: String?, output: URL) async throws {
        guard let at = reference.firstIndex(of: "@"), let slash = reference[..<at].firstIndex(of: "/") else {
            throw InstallError.payload("runtime reference \(reference)")
        }
        let client = ReleaseRegistryClient(registry: String(reference[..<slash]),
                                           repository: String(reference[reference.index(after: slash)..<at]),
                                           pinnedLeafSHA256: pinnedLeafSHA256)
        _ = try await ReleaseOCI.pull(digest: String(reference[reference.index(after: at)...]), client: client,
                                      trust: trust, output: output)
    }

    public func importRuntime(release: URL, trust: [String: Data], artifactRoot: URL, stateRoot: URL) async throws -> [String: Any] {
        try await ReleaseImporter.importRelease(release, trust: trust, artifactRoot: artifactRoot,
                                                stateRoot: stateRoot).configuration
    }

    /// Registry logins (C04/W06D) and guest secrets (W06D) in the login keychain.
    static let keychainServices = ["dev.koala.registry.v1", "dev.koala.guest-secret.v1"]

    /// The items' access control trusts only the manager that created them and
    /// Apple's tools, so `SecItemDelete` from this process is refused
    /// (errSecInvalidOwnerEdit, R02D). Listing attributes is allowed; each item
    /// is deleted with `/usr/bin/security`, then the listing is repeated.
    public func deleteKeychainItems() throws -> Int {
        var deleted = 0
        for service in Self.keychainServices {
            for account in try Self.keychainAccounts(service) {
                let (status, _, error) = Self.run("/usr/bin/security",
                                                  ["delete-generic-password", "-s", service, "-a", account])
                if status == 0 { deleted += 1; continue }
                guard status == 44 else {  // 44: the item is already gone
                    let reason = String(decoding: error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw InstallError("INSTALL_FAILED", "cannot delete a keychain item for \(service): \(reason); "
                                       + "delete it with: security delete-generic-password -s \(service) -a \(account)")
                }
            }
        }
        let left = try Self.keychainServices.reduce(0) { $0 + (try Self.keychainAccounts($1)).count }
        guard left == 0 else {
            throw InstallError("INSTALL_FAILED", "\(left) Koala keychain item(s) remain after deletion; "
                               + "delete them with: security delete-generic-password -s SERVICE -a ACCOUNT, "
                               + "for the services \(Self.keychainServices.joined(separator: " and "))")
        }
        return deleted
    }

    static func keychainAccounts(_ service: String) throws -> [String] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecMatchLimit as String: kSecMatchLimitAll,
                                    kSecReturnAttributes as String: true]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status != errSecItemNotFound else { return [] }
        guard status == errSecSuccess else {
            throw InstallError("INSTALL_FAILED", "cannot list keychain items for \(service): \(status)")
        }
        return (result as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
    }

    static func run(_ executable: String, _ arguments: [String]) -> (Int32, Data, Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let output = Pipe(), error = Pipe()
        process.standardOutput = output; process.standardError = error
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return (127, Data(), Data("\(executable) unavailable".utf8)) }
        // Read stderr on another thread, so a full pipe cannot block the child.
        let stderr = PipeBox()
        let group = DispatchGroup()
        group.enter()
        let reader = error.fileHandleForReading
        DispatchQueue.global().async { stderr.set(reader.readDataToEndOfFile()); group.leave() }
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()
        return (process.terminationStatus, stdout, stderr.value)
    }
}

private final class PipeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ value: Data) { lock.withLock { data = value } }
    var value: Data { lock.withLock { data } }
}
