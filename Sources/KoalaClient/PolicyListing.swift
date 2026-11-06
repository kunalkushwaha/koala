import Foundation

/// B01A2b2 (#218): the human views of `koala policy list` and `koala policy
/// check`, and the lines `koala system install` prints after an upgrade.
/// Values come from the manager's policy list (`GET /v1/broker/policies` or
/// `POST /v1/broker/check`); every one is escaped by the table.
public enum PolicyListing {
    /// Printed before the credentials are read: macOS may show a prompt.
    public static let checkNote =
        "koala: reading the broker's credentials; if macOS asks to allow koala-broker, choose Always Allow"

    /// One policy's state: `invalid` (its file doesn't parse), `not loaded`
    /// (the broker couldn't use it), `disabled` or `enabled`.
    public static func state(_ item: [String: Any]) -> String {
        if item["error"] is String { return "invalid" }
        if item["loaded"] as? Bool == false { return "not loaded" }
        return item["disabled"] as? Bool == true ? "disabled" : "enabled"
    }

    /// `NAME  STATE  TEMPLATE`; `templates` holds each policy's template
    /// text by name. When a policy isn't loaded or is invalid, a pointer to
    /// `koala policy check` follows, which gives every reason (an invalid
    /// policy has no `inspect` view).
    public static func table(_ policies: [[String: Any]], templates: [String: String], pointer: Bool = true) -> [String] {
        let rows = policies.map { item -> [String] in
            let name = item["name"] as? String ?? "-"
            return [name, state(item), templates[name] ?? ""]
        }
        var out = TemplateListing.table(["NAME", "STATE", "TEMPLATE"], rows)
        if pointer, rows.contains(where: { $0[1] == "not loaded" || $0[1] == "invalid" }) {
            out += ["", "Why: koala policy check"]
        }
        return out
    }

    /// The policies that aren't loaded, with the broker's reasons, wrapped
    /// under their column; empty when every policy loaded.
    public static func reasons(_ policies: [[String: Any]]) -> [String] {
        let rows = policies.compactMap { item -> [String]? in
            guard item["loaded"] as? Bool == false, let name = item["name"] as? String else { return nil }
            return [name, (item["reason"] as? String) ?? (item["error"] as? String).map { "invalid: \($0)" } ?? "unknown"]
        }
        return rows.isEmpty ? [] : TemplateListing.table(["POLICY", "NOT LOADED BECAUSE"], rows, wrapLast: true)
    }

    /// `koala policy inspect`'s state lines: the state, then why it isn't
    /// loaded, wrapped to fit beside the label.
    public static func inspectState(_ state: String, reason: String?) -> [String] {
        guard let reason else { return [state] }
        return [state + "; not loaded:"] + TemplateListing.wrap(reason, TemplateListing.width - 13)
    }

    /// `koala policy add` and `create` for a policy stored but not loaded:
    /// `first:`, then the reason (escaped) wrapped under it.
    public static func storedNotLoaded(_ first: String, reason: String) -> [String] {
        [first + ":"] + TemplateListing.wrap(TerminalText.escape(reason), TemplateListing.width - 2).map { "  " + $0 }
    }

    /// Whether any policy uses a credential (only those can need approval).
    public static func usesCredentials(_ policies: [[String: Any]]) -> Bool {
        policies.contains { $0["credential"] is String || !(($0["credentials"] as? [String]) ?? []).isEmpty }
    }

    /// C32: `koala policy status` as a table: each running VM's grants, by
    /// VM name (`names`: VM ID to name; the ID's first 8 characters if it
    /// isn't listed). SENT counts requests sent on, REFUSED every request the
    /// broker refused. Run IDs are in `--json`.
    public static func status(_ reply: [String: Any], names: [String: String]) -> [String] {
        var rows: [[String]] = []
        for run in reply["runs"] as? [[String: Any]] ?? [] {
            let id = run["vm"] as? String ?? "-"
            let vm = names[id] ?? String(id.prefix(8))
            for grant in run["grants"] as? [[String: Any]] ?? [] {
                rows.append([vm, "\(grant["name"] ?? "-")", "\(grant["policy"] ?? "-")",
                             "\(grant["requests"] ?? 0)", "\(grant["refused"] ?? 0)", "\(grant["active"] ?? 0)"])
            }
        }
        guard !rows.isEmpty else { return ["No VM is using a broker grant."] }
        return TemplateListing.table(["VM", "GRANT", "POLICY", "SENT", "REFUSED", "ACTIVE"],
                                     rows.sorted { ($0[0], $0[1]) < ($1[0], $1[1]) })
    }
}
