import Crypto
import Foundation

/// W08D2: a digest of what a VM spec lets the VM reach, for the audit trail.
/// It covers exactly the stored spec's `network`, `shares`, `volumes` and
/// `secrets` (null when absent), as canonical JSON, so it changes with any
/// grant detail and not with resources, the process or labels.
public enum SpecAuthority {
    public static let sections = ["network", "shares", "volumes", "secrets"]

    /// `sha256:<hex>` of the authority sections of a canonical spec document
    /// (`{"apiVersion", "kind", "spec": {…}}`, or the bare spec object).
    public static func digest(canonicalSpec data: Data) throws -> String {
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConfigurationError(code: "INVALID_SPEC", pointer: "", message: "the spec is not an object")
        }
        let spec = document["spec"] as? [String: Any] ?? document
        var authority: [String: Any] = [:]
        for section in sections { authority[section] = spec[section] ?? NSNull() }
        let canonical = try JSONSerialization.data(
            withJSONObject: authority, options: [.sortedKeys, .withoutEscapingSlashes])
        return "sha256:" + SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
    }
}
