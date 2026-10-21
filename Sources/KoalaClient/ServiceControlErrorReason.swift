import Foundation

// C17 (private issue #22): a service error reads as its reason, never as the
// enum's debug form, in `system info`'s text and `--json`. Portable Swift, in
// its own file so dev/linux takes it in the regular merge.

extension ServiceControlError: CustomStringConvertible {
    /// The reason alone, for people and for `--json`.
    public var reason: String {
        switch self {
        case .notInstalled(let reason), .untrusted(let reason), .launchd(let reason): return reason
        }
    }

    /// The kind, as `system info --json` names it.
    public var kind: String {
        switch self {
        case .notInstalled: return "notInstalled"
        case .untrusted: return "untrusted"
        case .launchd: return "launchd"
        }
    }

    public var description: String { reason }
}

/// The `installation` object of `koala system info`.
public enum ServiceInstallationReport {
    public static func make(_ verify: () throws -> KoalaServiceInstallation) -> [String: Any] {
        do {
            let installation = try verify()
            return ["verified": true, "executable": installation.executable,
                    "configuration": installation.configuration]
        } catch let error as ServiceControlError {
            return ["verified": false, "kind": error.kind, "reason": error.reason]
        } catch {
            return ["verified": false, "kind": "other", "reason": String(describing: error)]
        }
    }
}
