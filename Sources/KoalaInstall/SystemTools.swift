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
        try await RuntimeTools.pull(reference: reference, trust: trust, pinnedLeafSHA256: pinnedLeafSHA256, output: output)
    }

    public func importRuntime(release: URL, trust: [String: Data], artifactRoot: URL, stateRoot: URL) async throws -> [String: Any] {
        try await RuntimeTools.importRelease(release, trust: trust, artifactRoot: artifactRoot, stateRoot: stateRoot)
    }

    public func runtimeDamage(_ runtime: [String: Any], artifactRoot: URL) -> String? {
        RuntimeTools.damage(in: runtime, artifactRoot: artifactRoot)
    }

    /// Registry logins (C04/W06D), guest secrets (W06D) and the broker's API
    /// keys (B01A2b; `BrokerCredential.credentialService`, L10G2) in the login
    /// keychain.
    static let keychainServices = ["dev.koala.registry.v1", "dev.koala.guest-secret.v1", "dev.koala.broker-credential.v1"]

    /// The items' access control trusts only the manager that created them and
    /// Apple's tools, so `SecItemDelete` from this process is refused
    /// (errSecInvalidOwnerEdit, R02D). Listing attributes is allowed; each item
    /// is deleted with `/usr/bin/security`, then the listing is repeated.
    public func deleteKeychainItems() throws -> Int { try deleteKeychainItems(keychain: nil) }

    /// The same in a keychain file instead of the login keychain (tests).
    func deleteKeychainItems(keychain: String?) throws -> Int {
        var deleted = 0
        for service in Self.keychainServices {
            for account in try Self.keychainAccounts(service, keychain: keychain) {
                let (status, _, error) = Self.run("/usr/bin/security",
                                                  ["delete-generic-password", "-s", service, "-a", account]
                                                      + (keychain.map { [$0] } ?? []))
                if status == 0 { deleted += 1; continue }
                guard status == 44 else {  // 44: the item is already gone
                    let reason = String(decoding: error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    throw InstallError("INSTALL_FAILED", "cannot delete a keychain item for \(service): \(reason); "
                                       + "delete it with: security delete-generic-password -s \(service) -a \(account)")
                }
            }
        }
        let left = try Self.keychainServices.reduce(0) { $0 + (try Self.keychainAccounts($1, keychain: keychain)).count }
        guard left == 0 else {
            throw InstallError("INSTALL_FAILED", "\(left) Koala keychain item(s) remain after deletion; "
                               + "delete them with: security delete-generic-password -s SERVICE -a ACCOUNT, "
                               + "for the services \(Self.keychainServices.joined(separator: ", "))")
        }
        return deleted
    }

    static func keychainAccounts(_ service: String, keychain: String? = nil) throws -> [String] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecMatchLimit as String: kSecMatchLimitAll,
                                    kSecReturnAttributes as String: true]
        if let keychain {
            var reference: SecKeychain?
            guard SecKeychainOpen(keychain, &reference) == errSecSuccess, let reference else {
                throw InstallError("INSTALL_FAILED", "cannot open the keychain \(keychain)")
            }
            query[kSecMatchSearchList as String] = [reference]
        }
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
