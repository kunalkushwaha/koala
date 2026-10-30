import Foundation

/// B01F2: `koala policy suggest`. Each refused request the policy still
/// refuses (tested again with B01F1's `test`) gets the smallest change that
/// would allow it; refusals with the same change are one suggestion. A
/// change is applied to the stored policy's JSON, its other fields kept,
/// and checked by the same parser as `koala policy add`.
public struct PolicySuggestion: Sendable {
    public enum Edit: Hashable, Sendable {
        /// A new rule (its params, if copied from a rule of another method).
        case addRule(method: String, path: String, query: [String], params: [String: [String]])
        case addParamValue(rule: Int, name: String, value: String)
        case addQuery(rule: Int, names: [String])
        case addFieldValue(field: String, value: String)
    }

    /// One refused request, as recorded (path, query names, pinned field).
    public struct Request: Sendable {
        public let method: String
        public let path: String
        public let query: [String]
        public let field: String?
        public let value: String?
        public var text: String {
            "\(method) \(path)" + (query.isEmpty ? "" : "?" + query.joined(separator: "&"))
                + (field.map { " (\($0) \(value ?? "not a string"))" } ?? "")
        }
        /// The request to test: query names with a placeholder value, the
        /// key's place with a placeholder, the field as the body.
        public var target: String {
            path.replacingOccurrences(of: "{credential}", with: "PLACEHOLDER")
                + (query.isEmpty ? "" : "?" + query.map { "\($0)=x" }.joined(separator: "&"))
        }
        public var fields: [(name: String, value: String)] { field.flatMap { name in value.map { [(name, $0)] } } ?? [] }
    }

    public let requests: [Request]
    public let count: Int
    public let lastSeen: String
    /// The change in words, e.g. `add rule POST /v1/embeddings`.
    public let change: String
    /// Nil when no change can be suggested (`change` then says why).
    public let edit: Edit?
}

extension BrokerPolicy {
    /// The suggestions for `rows` (the refusals route's entries), most
    /// recent first. `document` is the stored policy's JSON.
    public func suggestions(for rows: [[String: Any]], document: Data) -> [PolicySuggestion] {
        var order: [String] = []
        var grouped: [String: (requests: [PolicySuggestion.Request], count: Int, last: String, change: String,
                               edit: PolicySuggestion.Edit?)] = [:]
        for row in rows {
            guard let method = row["method"] as? String, let path = row["path"] as? String,
                  let count = row["count"] as? Int, let last = row["lastSeen"] as? String else { continue }
            let field = row["field"] as? String
            let request = PolicySuggestion.Request(method: method, path: path, query: row["query"] as? [String] ?? [],
                                                   field: field, value: field == nil ? nil : row["value"] as? String)
            if field != nil && request.value == nil {
                add(request, count, last, "none: \(field!) isn't a string", nil)
                continue
            }
            let result = test(method: method, target: request.target, fields: request.fields)
            guard !result.allowed, let refusal = result.refusal else { continue }  // allowed now
            let (change, edit) = suggestion(for: request, refusal: refusal)
            if let edit, let problem = Self.problem(applying: edit, to: document) {
                add(request, count, last, "none: \(problem)", nil)
            } else {
                add(request, count, last, change, edit)
            }
        }
        func add(_ request: PolicySuggestion.Request, _ count: Int, _ last: String, _ change: String,
                 _ edit: PolicySuggestion.Edit?) {
            let key = edit.map { "\($0)" } ?? "none \(request.text)"
            if var group = grouped[key] {
                group.requests.append(request); group.count += count; group.last = max(group.last, last)
                grouped[key] = group
            } else {
                order.append(key)
                grouped[key] = ([request], count, last, change, edit)
            }
        }
        let suggestions: [PolicySuggestion] = order.map { key in
            let group = grouped[key]!
            return PolicySuggestion(requests: group.requests, count: group.count, lastSeen: group.last,
                                    change: group.change, edit: group.edit)
        }
        // Most recent first; a tie keeps the rows' order (`list`'s fixed one).
        return suggestions.indices.sorted { a, b in
            suggestions[a].lastSeen != suggestions[b].lastSeen ? suggestions[a].lastSeen > suggestions[b].lastSeen : a < b
        }.map { suggestions[$0] }
    }

    private func suggestion(for request: PolicySuggestion.Request, refusal: Refusal) -> (String, PolicySuggestion.Edit?) {
        let segments = request.target.split(separator: "?", maxSplits: 1).first.map {
            $0.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        } ?? []
        switch refusal.code {
        case "field_not_allowed":
            guard let field = request.field, let value = request.value else { break }
            return ("allow \(field) \(value)", .addFieldValue(field: field, value: value))
        case "query_not_allowed":
            guard let index = rules.firstIndex(where: { $0.method == request.method && Self.matches($0, segments) }) else { break }
            let names = request.query.filter { !rules[index].query.contains($0) }
            return ("allow query \(names.joined(separator: ", ")) in \(rules[index].method) \(rules[index].path)",
                    .addQuery(rule: index, names: names))
        case "not_allowed":
            if case .githubApp = scheme, let first = segments.first, githubAppOwnPaths.contains(first.lowercased()) {
                return ("none: a GitHub App's own endpoints are never allowed", nil)
            }
            // A {param} value outside a rule's list.
            for (index, rule) in rules.enumerated() where rule.method == request.method
                && Self.matches(rule, segments, checkValues: false) {
                for (position, template) in rule.segments.enumerated() {
                    guard case .parameter(let name) = template, position < segments.count,
                          let allowed = rule.params[name], !allowed.contains(segments[position]) else { continue }
                    return ("allow \(name) \(segments[position]) in \(rule.method) \(rule.path)",
                            .addParamValue(rule: index, name: name, value: segments[position]))
                }
            }
            // The path is allowed with another method: the same shape.
            if let other = rules.first(where: { $0.method != request.method && Self.matches($0, segments) }) {
                let query = Array(other.query.union(request.query)).sorted()
                return ("add rule \(request.method) \(other.path)" + (query.isEmpty ? "" : "?" + query.joined(separator: "&")),
                        .addRule(method: request.method, path: other.path, query: query,
                                 params: other.params.mapValues { $0.sorted() }))
            }
            // A new rule; ID-like segments become parameters.
            var used = 0
            let path = "/" + request.path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map { part -> String in
                let text = String(part)
                guard Self.looksLikeID(text) else { return text }
                used += 1
                return used == 1 ? "{id}" : "{id\(used)}"
            }.joined(separator: "/")
            let query = request.query.sorted()
            return ("add rule \(request.method) \(path)" + (query.isEmpty ? "" : "?" + query.joined(separator: "&")),
                    .addRule(method: request.method, path: path, query: query, params: [:]))
        default:
            break
        }
        return ("none: refused (\(refusal.code))", nil)
    }

    /// All digits, a UUID, or 16 or more hex digits.
    static func looksLikeID(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return false }
        if bytes.allSatisfy({ (0x30...0x39).contains($0) }) { return true }
        let hex: (UInt8) -> Bool = { (0x30...0x39).contains($0) || (0x41...0x46).contains($0) || (0x61...0x66).contains($0) }
        if bytes.count >= 16 && bytes.allSatisfy(hex) { return true }
        if bytes.count == 36 {
            return bytes.enumerated().allSatisfy { index, byte in [8, 13, 18, 23].contains(index) ? byte == 0x2d : hex(byte) }
        }
        return false
    }

    /// Why `edit` can't be applied (the parser's message), or nil.
    static func problem(applying edit: PolicySuggestion.Edit, to document: Data) -> String? {
        do { _ = try BrokerPolicy.parse(try apply([edit], to: document)); return nil } catch let error as PolicyError {
            return error.description
        } catch { return "\(error)" }
    }

    /// The stored policy's JSON with `edits` made, in order; other fields kept.
    public static func apply(_ edits: [PolicySuggestion.Edit], to document: Data) throws -> Data {
        guard var root = try BrokerJSON.object(document) as? [String: Any],
              var rules = root["rules"] as? [[String: Any]] else { throw PolicyError("the stored policy can't be read") }
        for edit in edits {
            switch edit {
            case .addRule(let method, let path, let query, let params):
                if let index = rules.firstIndex(where: { $0["method"] as? String == method && $0["path"] as? String == path }) {
                    let names = Set(rules[index]["query"] as? [String] ?? []).union(query)
                    if !names.isEmpty { rules[index]["query"] = names.sorted() }
                    continue
                }
                var rule: [String: Any] = ["method": method, "path": path]
                if !query.isEmpty { rule["query"] = query }
                if !params.isEmpty { rule["params"] = params }
                rules.append(rule)
            case .addParamValue(let index, let name, let value):
                guard index < rules.count else { throw PolicyError("rule \(index + 1) is gone") }
                var params = rules[index]["params"] as? [String: Any] ?? [:]
                params[name] = Array(Set(params[name] as? [String] ?? []).union([value])).sorted()
                rules[index]["params"] = params
            case .addQuery(let index, let names):
                guard index < rules.count else { throw PolicyError("rule \(index + 1) is gone") }
                rules[index]["query"] = Array(Set(rules[index]["query"] as? [String] ?? []).union(names)).sorted()
            case .addFieldValue(let field, let value):
                var body = root["body"] as? [String: Any] ?? [:]
                var pins = body["fieldAllow"] as? [String: Any] ?? [:]
                pins[field] = Array(Set(pins[field] as? [String] ?? []).union([value])).sorted()
                body["fieldAllow"] = pins
                root["body"] = body
            }
        }
        root["rules"] = rules
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}
