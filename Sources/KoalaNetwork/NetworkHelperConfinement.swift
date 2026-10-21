import Foundation
import KoalaSystem
#if canImport(Darwin)
import KoalaSandboxSupport
import Security
#endif

/// C06A: what the network provider requires of a running `koala-net` before
/// its session becomes active: the App Sandbox, and no authority beyond
/// client and server networking (published ports listen on host addresses).
public enum NetworkHelperConfinement {
    public static let identifier = "dev.koala.network-helper"
    public static let appSandbox = "com.apple.security.app-sandbox"
    public static let allowedEntitlements: Set<String> = [
        appSandbox, "com.apple.security.network.client", "com.apple.security.network.server",
    ]

    /// Throws unless PID runs validly signed code with `identifier` and only
    /// the allowed entitlements, including the App Sandbox, and the kernel
    /// reports it sandboxed. The sandbox is set up before `main`, so this is
    /// meaningful only after the helper has spoken (its `ready` event).
    @Sendable public static func verify(pid: pid_t) throws {
        #if canImport(Darwin)
        let signing = try signing(pid: pid)
        try check(identifier: signing.identifier, entitlements: signing.entitlements,
                  sandboxed: koala_sandbox_is_sandboxed(pid) == 1)
        #else
        // L04B3: started confined (NetworkHelperProfile), and koala-net checked
        // that itself before reading guest frames; here the manager checks it
        // too: no_new_privs and a seccomp filter beyond the manager's own.
        guard isConfinedChild(pid: pid) else {
            throw refused("the process has no Koala confinement (no_new_privs and its seccomp filter)")
        }
        #endif
    }

    /// L01B4: why every helper is refused on a host without a confinement check.
    public static let unavailableReason = "confinement checks are not available on this host yet"

    /// The decision, apart from reading the process.
    static func check(identifier observed: String?, entitlements: [String: Any], sandboxed: Bool) throws {
        guard observed == identifier else { throw refused("signing identifier \(observed ?? "none")") }
        guard entitlements[appSandbox] as? Bool == true else { throw refused("no App Sandbox entitlement") }
        let extra = Set(entitlements.keys).subtracting(allowedEntitlements)
        guard extra.isEmpty else { throw refused("unexpected entitlements \(extra.sorted())") }
        guard sandboxed else { throw refused("the process is not sandboxed") }
    }

    #if canImport(Darwin)
    static func signing(pid: pid_t) throws -> (identifier: String?, entitlements: [String: Any]) {
        var code: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        var status = SecCodeCopyGuestWithAttributes(nil, attributes, [], &code)
        guard status == errSecSuccess, let code else { throw refused("no code for pid \(pid) (status \(status))") }
        // The running code still matches its signature.
        status = SecCodeCheckValidity(code, [], nil)
        guard status == errSecSuccess else { throw refused("invalid signature (status \(status))") }
        var staticCode: SecStaticCode?
        status = SecCodeCopyStaticCode(code, [], &staticCode)
        guard status == errSecSuccess, let staticCode else { throw refused("no static code (status \(status))") }
        var information: CFDictionary?
        status = SecCodeCopySigningInformation(
            staticCode, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation), &information)
        guard status == errSecSuccess, let values = information as? [String: Any] else {
            throw refused("no signing information (status \(status))")
        }
        return (values[kSecCodeInfoIdentifier as String] as? String,
                values[kSecCodeInfoEntitlementsDict as String] as? [String: Any] ?? [:])
    }
    #endif

    private static func refused(_ reason: String) -> NetworkProviderError {
        .helperFailed("helper is not confined: \(reason)")
    }
}
