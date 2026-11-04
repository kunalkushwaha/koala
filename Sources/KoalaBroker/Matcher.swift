import Foundation

/// The guest's request after it has passed a policy: what the upstream sees.
public struct MatchedRequest: Equatable, Sendable {
    public let rule: BrokerPolicy.Rule
    public let path: String
    public let query: [(String, String)]
    public let headers: [(String, String)]

    public static func == (lhs: MatchedRequest, rhs: MatchedRequest) -> Bool {
        lhs.rule == rhs.rule && lhs.path == rhs.path && lhs.query.elementsEqual(rhs.query, by: ==)
            && lhs.headers.elementsEqual(rhs.headers, by: ==)
    }
}

extension MatchedRequest {
    /// B01B2: the path sent upstream. For a rule with a `PREFIX{credential}`
    /// segment, that segment becomes the prefix and the key, percent-encoded
    /// where needed; the guest's placeholder is never sent. Nil if the rule
    /// needs a key and there is none.
    public func upstreamPath(key: [UInt8]?) -> String? { upstreamPath(keys: key.map { ["main": $0] } ?? [:]) }

    /// C28A: the segment's key by its name (v1's `{credential}` is `main`).
    public func upstreamPath(keys: [String: [UInt8]]) -> String? {
        guard let slot = rule.segments.firstIndex(where: { if case .credential = $0 { true } else { false } }) else {
            return path
        }
        guard case .credential(let prefix, let name) = rule.segments[slot], let key = keys[name], !key.isEmpty else {
            return nil
        }
        var parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard slot < parts.count else { return nil }
        parts[slot] = prefix + String(decoding: percentEncoded(key, keeping: pathKeySafe), as: UTF8.self)
        return "/" + parts.joined(separator: "/")
    }
}

public struct Refusal: Error, Equatable, Sendable {
    public let status: Int
    public let code: String
    public init(_ status: Int, _ code: String) { self.status = status; self.code = code }
}

extension BrokerPolicy {
    /// Normalizes the request target and matches it against the rules. Any
    /// ambiguity (encoded separators, dot segments, empty segments, non-ASCII)
    /// is refused rather than normalized.
    public func match(method: String, target: String, headers: [(String, String)]) throws -> MatchedRequest {
        guard target.utf8.count <= 2048, target.hasPrefix("/"), target.utf8.allSatisfy({ (0x21...0x7e).contains($0) })
        else { throw Refusal(400, "bad_target") }
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(parts[0])
        let lowered = path.lowercased()
        if lowered.contains("%2f") || lowered.contains("%5c") || lowered.contains("%2e") || path.contains("\\")
            || path.contains("#") {
            throw Refusal(400, "bad_target")
        }
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { throw Refusal(400, "bad_target") }
        // B01C1, C28B: a minter's reserved paths, whatever the rules say.
        if reservesPath(segments) { throw Refusal(403, "not_allowed") }
        guard let rule = rules.first(where: { $0.method == method && Self.matches($0, segments) }) else {
            throw Refusal(403, "not_allowed")
        }
        var query: [(String, String)] = []
        if parts.count == 2 && !parts[1].isEmpty {
            for pair in parts[1].split(separator: "&", omittingEmptySubsequences: false) {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                let key = String(kv[0]), value = kv.count == 2 ? String(kv[1]) : ""
                guard rule.query.contains(key) else { throw Refusal(403, "query_not_allowed") }
                guard value.utf8.count <= 256, value.utf8.allSatisfy({ byte in
                    (0x30...0x39).contains(byte) || (0x41...0x5a).contains(byte) || (0x61...0x7a).contains(byte)
                        || [0x2d, 0x2e, 0x5f, 0x7e, 0x25, 0x2b, 0x2c].contains(byte)  // B01B2: `,` (Slack's types=a,b)
                }), Self.wellFormedPercents(value) else { throw Refusal(400, "bad_query") }
                query.append((key, value))
            }
        }
        var forwarded: [(String, String)] = []
        for (name, value) in headers {
            let lower = name.lowercased()
            // Never forwarded, whatever the policy says.
            if requestHeaderForbidden(lower) || strippedRequestHeaders.contains(lower) { continue }
            guard requestHeaders.contains(lower) else { continue }
            guard value.utf8.count <= 1024, value.utf8.allSatisfy({ (0x20...0x7e).contains($0) || $0 == 0x09 }) else {
                throw Refusal(400, "header_not_allowed")
            }
            forwarded.append((lower, value))
        }
        return MatchedRequest(rule: rule, path: path, query: query, headers: forwarded)
    }

    /// L10D: every `%` starts an escape of two hex digits. The upstream URL
    /// is built with `URLComponents.percentEncodedQuery`, which traps on a
    /// malformed escape (Foundation's fatalError, which would end the shared
    /// broker), so one is refused here.
    static func wellFormedPercents(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        func hex(_ byte: UInt8) -> Bool {
            (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
        }
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x25 {
                guard index + 2 < bytes.count, hex(bytes[index + 1]), hex(bytes[index + 2]) else { return false }
                index += 3
            } else {
                index += 1
            }
        }
        return true
    }

    /// C28B: whether `segments` start with one of the minters' reserved prefixes.
    func reservesPath(_ segments: [String]) -> Bool {
        let lowered = segments.map { $0.lowercased() }
        return reservedPaths.contains { lowered.starts(with: $0) }
    }

    /// C28B: "a GitHub App's own endpoints (/app, /installation)", for explanations.
    var reservedDescription: String {
        let prefixes = mints.keys.sorted().flatMap { mints[$0]!.reserved }
        let github = mints.values.allSatisfy { if case .githubApp = $0.kind { true } else { false } }
        return (github ? "a GitHub App's own endpoints" : "a minter's own endpoints")
            + " (" + prefixes.joined(separator: ", ") + ")"
    }

    /// `checkValues: false` (B01F1, explanations only) ignores a rule's
    /// allowed `{param}` values, to say which value was refused.
    static func matches(_ rule: Rule, _ segments: [String], checkValues: Bool = true) -> Bool {
        if case .tail = rule.segments.last {
            guard segments.count >= rule.segments.count else { return false }
        } else {
            guard rule.segments.count == segments.count else { return false }
        }
        for (index, template) in rule.segments.enumerated() {
            let actual = segments[index]
            switch template {
            case .tail:
                // B01C1: the rest of the path, each segment as a parameter's value.
                return segments[index...].allSatisfy(validSegment)
            case .literal(let text):
                if text != actual { return false }
            case .parameter(let name):
                if !validSegment(actual) { return false }
                if checkValues, let allowed = rule.params[name], !allowed.contains(actual) { return false }
            case .credential(let prefix, _):
                // B01B2: the guest's placeholder after the prefix is checked, then discarded.
                guard actual.hasPrefix(prefix) else { return false }
                let placeholder = actual.utf8.dropFirst(prefix.utf8.count)
                // `%`: clients may percent-encode it (python-telegram-bot's file URLs).
                if !(1...256).contains(placeholder.count) || !placeholder.allSatisfy({ pathKeySafe($0) || $0 == 0x25 }) {
                    return false
                }
            }
        }
        return true
    }

    /// Content type and pinned top-level JSON fields.
    public func checkBody(_ body: [UInt8], contentType: String?) throws {
        guard body.count <= maxBodyBytes else { throw Refusal(413, "too_large") }
        if !body.isEmpty || contentType != nil {
            let media = (contentType ?? "").split(separator: ";").first.map {
                $0.trimmingCharacters(in: .whitespaces).lowercased()
            } ?? ""
            guard contentTypes.contains(media) else { throw Refusal(415, "content_type") }
        }
        guard !fieldAllow.isEmpty, !body.isEmpty else { return }
        // S02A2C: the guest's body, so nesting is bounded before parsing.
        guard let object = try? BrokerJSON.object(Data(body)) as? [String: Any] else {
            throw Refusal(400, "bad_json")
        }
        // Parser differential: with duplicate keys, the upstream might read a
        // different value than the one checked here.
        guard let keys = topLevelKeys(body), Set(keys).count == keys.count else { throw Refusal(400, "duplicate_field") }
        for (field, allowed) in fieldAllow {
            guard let value = object[field] else { continue }
            guard let text = value as? String, allowed.contains(text) else { throw Refusal(403, "field_not_allowed") }
        }
    }
}

/// The keys of a top-level JSON object, in order, with string escapes decoded.
/// Nested values are skipped. Nil if the text is not a well-formed object.
func topLevelKeys(_ bytes: [UInt8]) -> [String]? {
    var index = 0
    func skipSpace() { while index < bytes.count, [0x20, 0x09, 0x0a, 0x0d].contains(bytes[index]) { index += 1 } }
    func readString() -> String? {
        guard index < bytes.count, bytes[index] == 0x22 else { return nil }
        let start = index
        index += 1
        while index < bytes.count {
            if bytes[index] == 0x5c { index += 2; continue }
            if bytes[index] == 0x22 {
                index += 1
                return (try? JSONSerialization.jsonObject(with: Data(bytes[start..<index]), options: .fragmentsAllowed)) as? String
            }
            index += 1
        }
        return nil
    }
    func skipValue() -> Bool {
        skipSpace()
        guard index < bytes.count else { return false }
        if bytes[index] == 0x22 { return readString() != nil }
        if bytes[index] == 0x7b || bytes[index] == 0x5b {
            var depth = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x22 { guard readString() != nil else { return false }; continue }
                if byte == 0x7b || byte == 0x5b { depth += 1 }
                if byte == 0x7d || byte == 0x5d { depth -= 1; if depth == 0 { index += 1; return true } }
                index += 1
            }
            return false
        }
        while index < bytes.count, ![0x2c, 0x7d, 0x5d, 0x20, 0x09, 0x0a, 0x0d].contains(bytes[index]) { index += 1 }
        return true
    }
    skipSpace()
    guard index < bytes.count, bytes[index] == 0x7b else { return nil }
    index += 1
    var keys: [String] = []
    skipSpace()
    if index < bytes.count, bytes[index] == 0x7d { return [] }
    while true {
        skipSpace()
        guard let key = readString() else { return nil }
        keys.append(key)
        skipSpace()
        guard index < bytes.count, bytes[index] == 0x3a else { return nil }
        index += 1
        guard skipValue() else { return nil }
        skipSpace()
        guard index < bytes.count else { return nil }
        if bytes[index] == 0x2c { index += 1; continue }
        if bytes[index] == 0x7d { return keys }
        return nil
    }
}
