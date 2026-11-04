import Foundation

/// B01F2: the requests the broker refused, by policy, for `koala policy
/// suggest`. Memory only (the user, 2026-10-30): nothing is written to disk
/// and the audit is unchanged. Kept: the method, the path, the query
/// parameter names, and for a pinned field its refused value; never query
/// values, other body content, or the guest's credential placeholder.
public final class RefusalLog: @unchecked Sendable {
    /// The codes a policy change could answer. Malformed requests, body
    /// errors and rate limits are never recorded.
    public static let recordedCodes: Set<String> = ["not_allowed", "query_not_allowed", "field_not_allowed"]
    public static let perPolicy = 32
    public static let maxPathBytes = 256
    public static let maxValueBytes = 128
    public static let maxQueryNames = 8

    struct Key: Hashable {
        let method: String
        let path: String
        let query: [String]
        let field: String?
        let value: String?  // nil with a field: the value wasn't a string
        let code: String

        /// Breaks a tie in the last time, so the order never comes from
        /// the dictionary.
        static func ordered(_ a: Key, _ b: Key) -> Bool {
            (a.method, a.path, a.query.joined(separator: "&"), a.field ?? "", a.value ?? "", a.code)
                < (b.method, b.path, b.query.joined(separator: "&"), b.field ?? "", b.value ?? "", b.code)
        }
    }

    struct Seen {
        var count: Int
        var first: Date
        var last: Date
    }

    private let lock = NSLock()
    private var entries: [String: [Key: Seen]] = [:]
    private var skipped: [String: Int] = [:]
    private var since: Date

    public init(since: Date = Date()) { self.since = since }

    /// Times are written with milliseconds, so a planned restart keeps the
    /// order of refusals from the same second; whole seconds are read too.
    static func timestamp(_ date: Date) -> String {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.string(from: date)
    }

    static func date(_ text: String) -> Date? {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return format.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    /// Records one refusal of `policy`'s request. `field` is the pinned
    /// field and its value (nil if not a string), for `field_not_allowed`.
    func record(policy: String, rules: [BrokerPolicy.Rule], method: String, target: String, code: String,
                field: (name: String, value: String?)?, version: Int = 1, now: Date = Date()) {
        guard Self.recordedCodes.contains(code) else { return }
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var segments = String(parts[0]).dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // The key's place: a segment where a rule takes PREFIX{credential}.
        for rule in rules {
            for (index, segment) in rule.segments.enumerated() {
                if case .credential(let prefix, let key) = segment, index < segments.count, segments[index].hasPrefix(prefix) {
                    segments[index] = prefix + (version == 1 ? "{credential}" : "{key:\(key)}")
                }
            }
        }
        let path = "/" + segments.joined(separator: "/")
        let names = parts.count == 2 ? parts[1].split(separator: "&").map { String($0.split(separator: "=").first ?? "") } : []
        let query = Array(Set(names.filter { !$0.isEmpty && $0.utf8.count <= 64 })).sorted().prefix(Self.maxQueryNames)
        let tooLong = path.utf8.count > Self.maxPathBytes || (field?.value?.utf8.count ?? 0) > Self.maxValueBytes
        lock.withLock {
            if tooLong { skipped[policy, default: 0] += 1; return }
            let key = Key(method: method, path: path, query: Array(query), field: field?.name, value: field?.value, code: code)
            var list = entries[policy] ?? [:]
            if var seen = list[key] {
                seen.count += 1; seen.last = now; list[key] = seen
            } else {
                if list.count >= Self.perPolicy, let oldest = list.min(by: { $0.value.last < $1.value.last })?.key {
                    list[oldest] = nil
                }
                list[key] = Seen(count: 1, first: now, last: now)
            }
            entries[policy] = list
        }
    }

    /// Forgets the policies not in `names` (removed ones).
    func keep(only names: Set<String>) {
        lock.withLock {
            entries = entries.filter { names.contains($0.key) }
            skipped = skipped.filter { names.contains($0.key) }
        }
    }

    /// `{"since", "policies": {NAME: {"skipped", "refusals": [...]}}}`, for
    /// one policy or all.
    func list(policy: String?) -> [String: Any] {
        lock.withLock {
            let names = policy.map { [$0] } ?? Array(Set(entries.keys).union(skipped.keys)).sorted()
            var policies: [String: Any] = [:]
            for name in names {
                // Ordered by the time as written, which a restored broker
                // reads back, so it lists them the same way.
                let sorted = (entries[name] ?? [:]).map { ($0.key, $0.value, Self.timestamp($0.value.last)) }.sorted {
                    $0.2 != $1.2 ? $0.2 > $1.2 : Key.ordered($0.0, $1.0)
                }
                let rows = sorted.map { key, seen, last -> [String: Any] in
                    var row: [String: Any] = ["method": key.method, "path": key.path, "query": key.query, "code": key.code,
                                              "count": seen.count, "firstSeen": Self.timestamp(seen.first), "lastSeen": last]
                    if let field = key.field { row["field"] = field; row["value"] = key.value ?? NSNull() }
                    return row
                }
                policies[name] = ["skipped": skipped[name] ?? 0, "refusals": rows]
            }
            return ["since": Self.timestamp(since), "policies": policies]
        }
    }

    /// A planned restart (Linux, L06D3c): the old broker's `list(policy: nil)`,
    /// handed to the new one. Malformed rows are dropped.
    func restore(_ object: [String: Any]) {
        lock.withLock {
            if let text = object["since"] as? String, let date = Self.date(text) { since = min(since, date) }
            for (name, value) in object["policies"] as? [String: Any] ?? [:] {
                guard validName(name), let policy = value as? [String: Any] else { continue }
                skipped[name, default: 0] += policy["skipped"] as? Int ?? 0
                var list = entries[name] ?? [:]
                for row in (policy["refusals"] as? [[String: Any]] ?? []).prefix(Self.perPolicy) {
                    guard let method = row["method"] as? String, let path = row["path"] as? String,
                          path.utf8.count <= Self.maxPathBytes, let code = row["code"] as? String,
                          Self.recordedCodes.contains(code), let count = row["count"] as? Int, count > 0,
                          let first = (row["firstSeen"] as? String).flatMap(Self.date),
                          let last = (row["lastSeen"] as? String).flatMap(Self.date) else { continue }
                    let query = (row["query"] as? [String] ?? []).prefix(Self.maxQueryNames)
                    let field = row["field"] as? String
                    let key = Key(method: method, path: path, query: Array(query), field: field,
                                  value: field == nil ? nil : row["value"] as? String, code: code)
                    list[key] = Seen(count: count, first: first, last: last)
                }
                entries[name] = list
            }
        }
    }
}

// MARK: The manager's view (`GET /v1/broker/policies/{name}/refusals`)

extension RefusalLog {
    public struct Row: Encodable, Sendable {
        public let method: String
        public let path: String
        public let query: [String]
        public let field: String?
        public let value: String?
        public let code: String
        public let count: Int
        public let firstSeen: String
        public let lastSeen: String
    }

    public struct View: Encodable, Sendable {
        public let policy: String
        public let running: Bool
        public let since: String?
        public let skipped: Int
        public let refusals: [Row]
    }

    /// The broker's `refusals` reply for one policy, keeping only the
    /// expected fields, types and sizes: it comes from the sandboxed,
    /// guest-facing broker. `reply` nil: the broker isn't running.
    public static func view(policy name: String, reply: [String: Any]?) -> View {
        guard let reply else { return View(policy: name, running: false, since: nil, skipped: 0, refusals: []) }
        let entry = (reply["policies"] as? [String: Any])?[name] as? [String: Any]
        let rows = (entry?["refusals"] as? [[String: Any]] ?? []).prefix(perPolicy).compactMap { row -> Row? in
            guard let method = row["method"] as? String, (1...16).contains(method.utf8.count),
                  let path = row["path"] as? String, path.hasPrefix("/"), path.utf8.count <= maxPathBytes,
                  let code = row["code"] as? String, recordedCodes.contains(code),
                  let count = row["count"] as? Int, count > 0,
                  let first = row["firstSeen"] as? String, first.utf8.count <= 40,
                  let last = row["lastSeen"] as? String, last.utf8.count <= 40 else { return nil }
            let query = (row["query"] as? [String] ?? []).filter { !$0.isEmpty && $0.utf8.count <= 64 }.prefix(maxQueryNames)
            let field = (row["field"] as? String).flatMap { validName($0) ? $0 : nil }
            let value = (row["value"] as? String).flatMap { $0.utf8.count <= maxValueBytes ? $0 : nil }
            return Row(method: method, path: path, query: Array(query), field: field,
                       value: field == nil ? nil : value, code: code, count: count, firstSeen: first, lastSeen: last)
        }
        let since = (reply["since"] as? String).flatMap { $0.utf8.count <= 40 ? $0 : nil }
        return View(policy: name, running: true, since: since, skipped: max(0, entry?["skipped"] as? Int ?? 0),
                    refusals: Array(rows))
    }
}

extension BrokerPolicy {
    /// For `field_not_allowed`: the first pinned field (by name) whose value
    /// the policy doesn't allow, read as `checkBody` reads it; its value is
    /// nil if it isn't a string. Only pinned fields are looked at.
    func refusedPinnedField(_ body: [UInt8]) -> (name: String, value: String?)? {
        guard let object = try? BrokerJSON.object(Data(body)) as? [String: Any] else { return nil }
        for (name, allowed) in fieldAllow.sorted(by: { $0.key < $1.key }) {
            guard let value = object[name] else { continue }
            guard let text = value as? String else { return (name, nil) }
            if !allowed.contains(text) { return (name, text) }
        }
        return nil
    }
}
