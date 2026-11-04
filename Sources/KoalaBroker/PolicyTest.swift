import Foundation

/// B01F1: `koala policy test`, a dry run of one request against a policy.
/// The verdict is the broker's own: `match` then `checkBody`, the checks it
/// runs on every request. The explanation only words that verdict and what
/// the policy allows instead; it never decides. Nothing is sent and no key
/// is read.
public struct PolicyTestResult: Sendable {
    public let allowed: Bool
    /// The broker's refusal (status and code); nil when allowed.
    public let refusal: Refusal?
    /// Why, in words, and what is allowed instead; nil when allowed.
    public let reason: String?
    /// The matching rule, numbered from 1 as the policy lists them.
    public let ruleIndex: Int?
    public let rule: BrokerPolicy.Rule?
    /// Where the broker would send it; the key's place, if in the URL, is
    /// written `{credential}`.
    public let sentTo: String?
    /// One line per given or pinned field.
    public let fields: [String]
}

extension BrokerPolicy {
    /// Tests METHOD TARGET with an optional JSON body of top-level string
    /// fields (sent as `application/json`, as an SDK would).
    public func test(method: String, target: String, fields: [(name: String, value: String)]) -> PolicyTestResult {
        var body: [UInt8] = []
        var contentType: String?
        if !fields.isEmpty {
            var object: [String: String] = [:]
            for field in fields { object[field.name] = field.value }
            body = Array((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data())
            contentType = "application/json"
        }
        let notes = fieldNotes(method: method, fields: fields)
        let matched: MatchedRequest
        do {
            matched = try match(method: method, target: target, headers: [])
            try checkBody(body, contentType: contentType)
        } catch let refusal as Refusal {
            return PolicyTestResult(allowed: false, refusal: refusal,
                                    reason: explain(refusal, method: method, target: target, fields: fields),
                                    ruleIndex: nil, rule: nil, sentTo: nil, fields: notes)
        } catch {
            let refusal = Refusal(400, "bad_request")
            return PolicyTestResult(allowed: false, refusal: refusal, reason: "the broker couldn't read this request",
                                    ruleIndex: nil, rule: nil, sentTo: nil, fields: notes)
        }
        let index = rules.firstIndex(of: matched.rule).map { $0 + 1 }
        return PolicyTestResult(allowed: true, refusal: nil, reason: nil, ruleIndex: index, rule: matched.rule,
                                sentTo: sentTo(matched), fields: notes)
    }

    /// The upstream URL the relay would build, with `{credential}` (v1) or
    /// `{key:NAME}` (v2) where a path or query key would go, and the fixed
    /// query values a v2 policy adds.
    func sentTo(_ matched: MatchedRequest) -> String {
        var path = matched.path
        if let slot = matched.rule.segments.firstIndex(where: { if case .credential = $0 { true } else { false } }),
           case .credential(let prefix, let key) = matched.rule.segments[slot] {
            var parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            if slot < parts.count { parts[slot] = prefix + (version == 1 ? "{credential}" : "{key:\(key)}") }
            path = "/" + parts.joined(separator: "/")
        }
        var items = matched.query.map { "\($0.0)=\($0.1)" }
        for addition in additions {
            guard case .query(let name) = addition.place else { continue }
            items.append("\(name)=" + (version == 1 ? "{credential}" : addition.template))
        }
        return origin.text + path + (items.isEmpty ? "" : "?" + items.joined(separator: "&"))
    }

    private func fieldNotes(method: String, fields: [(name: String, value: String)]) -> [String] {
        var notes: [String] = []
        for field in fields {
            if let allowed = fieldAllow[field.name] {
                notes.append("\(field.name) \(field.value): " + (allowed.contains(field.value) ? "allowed" : "not allowed"))
            } else {
                notes.append("\(field.name) \(field.value): not pinned by this policy")
            }
        }
        // A pin the request didn't exercise, for methods that carry a body.
        if !["GET", "HEAD", "DELETE", "OPTIONS"].contains(method) {
            for name in fieldAllow.keys.sorted() where !fields.contains(where: { $0.name == name }) {
                notes.append("\(name) not given: add " + (name == "model" ? "--model" : "--field \(name)=VALUE")
                             + " to test its pin")
            }
        }
        return notes
    }

    // MARK: Explanations

    private func explain(_ refusal: Refusal, method: String, target: String, fields: [(name: String, value: String)]) -> String {
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(parts.first ?? "")
        let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        switch refusal.code {
        case "bad_target":
            if target.utf8.count > 2048 || !target.hasPrefix("/") || !target.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) {
                return "the target must start with / and be printable ASCII without spaces, at most 2048 bytes"
            }
            if segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
                return "the path has an empty, . or .. segment; the broker refuses it rather than normalise it"
            }
            return "the path has an encoded / or \\ (%2F, %5C), an encoded dot (%2E), a \\ or a #; "
                + "the broker refuses it rather than normalise it"
        case "not_allowed":
            return explainNotAllowed(method: method, path: path, segments: segments)
        case "query_not_allowed":
            let rule = rules.first { $0.method == method && Self.matches($0, segments) }
            let index = rule.flatMap { rules.firstIndex(of: $0) }.map { $0 + 1 }
            let given = parts.count == 2 ? parts[1].split(separator: "&").map { String($0.split(separator: "=").first ?? "") } : []
            let name = given.first { !(rule?.query.contains($0) ?? false) } ?? "?"
            let ruleText = rule.map { "rule \(index ?? 0) (\($0.method) \($0.path))" } ?? "the rule"
            let allowed = rule?.query.sorted() ?? []
            return "query parameter \(name) isn't allowed by \(ruleText); "
                + (allowed.isEmpty ? "it allows no query parameters" : "allowed: " + allowed.joined(separator: ", "))
        case "bad_query":
            return "a query value has characters the broker refuses (it allows letters, digits and - . _ ~ + , %, "
                + "% only as a two-digit escape) or is over 256 bytes"
        case "field_not_allowed":
            for (name, allowed) in fieldAllow.sorted(by: { $0.key < $1.key }) {
                if let given = fields.last(where: { $0.name == name }), !allowed.contains(given.value) {
                    return "\(name) \(given.value) isn't allowed; allowed: " + allowed.sorted().joined(separator: ", ")
                }
            }
            return "a pinned field has a value the policy doesn't allow"
        case "content_type":
            return "the policy accepts only " + contentTypes.sorted().joined(separator: ", ")
                + " bodies; --field and --model send application/json"
        case "too_large":
            return "the body is over the policy's \(maxBodyBytes / 1024) KiB"
        default:
            return "refused (\(refusal.code))"
        }
    }

    private func explainNotAllowed(method: String, path: String, segments: [String]) -> String {
        if case .githubApp = scheme, let first = segments.first, githubAppOwnPaths.contains(first.lowercased()) {
            return "a GitHub App's own endpoints (/app, /installation) are never allowed to a VM"
        }
        // The path is allowed, with another method.
        let others = rules.filter { $0.method != method && Self.matches($0, segments) }.map(\.method)
        if !others.isEmpty {
            return "no rule allows \(method) \(path); this path is allowed with " + others.joined(separator: ", ")
        }
        // A rule's shape matches, but a {param} value isn't one it allows.
        for rule in rules where rule.method == method && Self.matches(rule, segments, checkValues: false) {
            for (index, template) in rule.segments.enumerated() {
                guard case .parameter(let name) = template, index < segments.count,
                      let allowed = rule.params[name], !allowed.contains(segments[index]) else { continue }
                return "\(name) \(segments[index]) isn't allowed in \(rule.method) \(rule.path); allowed: "
                    + allowed.sorted().joined(separator: ", ")
            }
        }
        return "no rule allows \(method) \(path)"
    }
}

// MARK: The view (`koala policy test`)

extension PolicyTestResult {
    /// Said on every test: what a dry run can't know.
    public static let notTested = "the VM's grant, rate limits, the key and the service's answer; nothing was sent"

    /// The title line, e.g. `POST /v1/models: allowed by demo`.
    public func title(policy: String, method: String, target: String) -> String {
        "\(method) \(target): " + (allowed ? "allowed by \(policy)"
            : "refused by \(policy) (\(refusal?.status ?? 0) \(refusal?.code ?? "refused"))")
    }

    /// Labels and lines for `InspectRenderer.labeled`; the caller escapes
    /// them (they hold policy text and the request). `state` is a stored
    /// policy's, when it isn't enabled.
    public func entries(policy: BrokerPolicy, state: String? = nil) -> [(label: String, lines: [String])] {
        var out: [(label: String, lines: [String])] = []
        if let state { out.append(("state", Self.wrap(state))) }
        if allowed, let rule, let ruleIndex {
            out.append(("rule", ["\(ruleIndex), \(rule.method) \(rule.path)"]))
            if let sentTo { out.append(("sent to", Self.wrap(sentTo))) }
        } else {
            out.append(("why", Self.wrap(reason ?? "refused")))
            if refusal?.code == "not_allowed" {
                // Method and path only; `koala policy inspect` has each rule's details.
                let width = policy.rules.map(\.method.count).max() ?? 0
                out.append(("rules", policy.rules.flatMap { rule -> [String] in
                    let line = rule.method.padding(toLength: width, withPad: " ", startingAt: 0) + " " + rule.path
                    return line.count <= 87 ? [line] : Self.wrap(line)
                }))
            }
        }
        if allowed, !fields.isEmpty { out.append(("fields", fields.flatMap { Self.wrap($0) })) }
        out.append(("not tested", Self.wrap(Self.notTested)))
        return out
    }

    /// `--json`.
    public func json(policy: String, method: String, target: String) -> [String: Any] {
        var object: [String: Any] = ["policy": policy, "method": method, "target": target, "allowed": allowed,
                                     "fields": fields]
        if allowed, let rule, let ruleIndex {
            object["rule"] = ["index": ruleIndex, "method": rule.method, "path": rule.path]
            object["sentTo"] = sentTo
        } else {
            object["status"] = refusal?.status ?? 0
            object["code"] = refusal?.code ?? "refused"
            object["reason"] = reason ?? "refused"
        }
        return object
    }

    /// Words in lines that fit beside a label (100 columns less 13).
    static func wrap(_ text: String, width: Int = 87) -> [String] {
        var lines: [String] = [], line = ""
        for word in text.split(separator: " ") {
            if !line.isEmpty, line.count + 1 + word.count > width { lines.append(line); line = String(word) }
            else { line += (line.isEmpty ? "" : " ") + word }
        }
        if !line.isEmpty { lines.append(line) }
        return lines.isEmpty ? [""] : lines
    }
}
