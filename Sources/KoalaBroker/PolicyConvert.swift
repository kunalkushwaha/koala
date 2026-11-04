import Foundation

/// C28A: `koala policy convert`: a policy as a version 2 document. Converting
/// changes no enforcement (`enforcesSameAs`), only how the file says it.
extension BrokerPolicy {
    public func v2Document() throws -> Data {
        var root: [String: Any] = ["version": 2, "name": name]
        var upstream: [String: Any] = ["origin": origin.text]
        if let pinSHA256 { upstream["tlsPinSHA256"] = pinSHA256.map { String(format: "%02x", $0) }.joined() }
        if plainHTTP { upstream["plainHTTP"] = true }
        root["upstream"] = upstream
        if !keys.isEmpty { root["keys"] = keys }
        if !mints.isEmpty {
            root["mint"] = mints.mapValues { minter -> [String: Any] in
                var item: [String: Any] = ["key": minter.key, "reserved": minter.reserved,
                                           "answer": ["status": minter.status, "token": minter.tokenField,
                                                      "expiresAt": minter.expiresField]]
                var request: [String: Any] = ["method": minter.method, "path": minter.path]
                if !minter.headers.isEmpty { request["headers"] = minter.headers }
                switch minter.kind {
                case .githubApp(let app):
                    item["kind"] = "github-app"
                    item["appId"] = app.appId
                    item["installationId"] = app.installationId
                    if let repositories = app.repositories { item["repositories"] = repositories }
                    if let permissions = app.permissions { item["permissions"] = permissions }
                    // The template form: the installation in the path is the field's.
                    request["path"] = minter.path.replacingOccurrences(of: "/\(app.installationId)/",
                                                                         with: "/{installationId}/")
                }
                item["request"] = request
                return item
            }
        }
        if !additions.isEmpty {
            root["add"] = additions.map { addition -> [String: Any] in
                switch addition.place {
                case .header(let name): ["header": name.lowercased(), "value": addition.template]
                case .query(let name): ["query": name, "value": addition.template]
                }
            }
        }
        root["rules"] = rules.map { rule -> [String: Any] in
            var item: [String: Any] = ["method": rule.method, "path": rule.v2Path]
            if !rule.params.isEmpty { item["params"] = rule.params.mapValues { $0.sorted() } }
            if !rule.query.isEmpty { item["query"] = rule.query.sorted() }
            return item
        }
        root["requestHeaders"] = requestHeaders.sorted()
        root["responseHeaders"] = responseHeaders.sorted()
        var body: [String: Any] = ["maxKiB": maxBodyBytes / 1024, "contentTypes": contentTypes.sorted()]
        if !fieldAllow.isEmpty { body["fieldAllow"] = fieldAllow.mapValues { $0.sorted() } }
        root["body"] = body
        root["perVM"] = Dictionary(uniqueKeysWithValues: Limits.keys.map { ($0, perVM.value($0)) })
        if !guestEnvironment.isEmpty { root["guestEnvironment"] = guestEnvironment }
        if let template { root["template"] = ["name": template.name, "version": template.version, "groups": template.groups] }
        return try PolicyTemplate.canonical(object: root)
    }

    /// Whether `other` enforces exactly what this policy does: the same
    /// service, keys, additions (header names in any case), rules, headers,
    /// body and limits. The file's version and wording may differ.
    public func enforcesSameAs(_ other: BrokerPolicy) -> Bool {
        func normalized(_ list: [Addition]) -> [Addition] {
            list.map {
                guard case .header(let name) = $0.place else { return $0 }
                return Addition(place: .header(name.lowercased()), value: $0.value)
            }
        }
        return name == other.name && origin == other.origin && pinSHA256 == other.pinSHA256 && plainHTTP == other.plainHTTP
            && keys == other.keys && mints == other.mints && normalized(additions) == normalized(other.additions)
            && rules.map(\.enforced) == other.rules.map(\.enforced)
            && requestHeaders == other.requestHeaders && responseHeaders == other.responseHeaders
            && maxBodyBytes == other.maxBodyBytes && contentTypes == other.contentTypes && fieldAllow == other.fieldAllow
            && perVM == other.perVM && guestEnvironment == other.guestEnvironment && template == other.template
    }
}

extension BrokerPolicy.Rule {
    /// The path as a version 2 file writes it: `{credential}` is `{key:main}`.
    var v2Path: String { path.replacingOccurrences(of: credentialSlot, with: "{key:main}") }

    /// What matching uses; the path's text differs between versions.
    var enforced: [String] {
        [method, segments.map { "\($0)" }.joined(separator: "/"),
         params.keys.sorted().map { "\($0)=\(params[$0]!.sorted())" }.joined(separator: ";"), query.sorted().joined(separator: ",")]
    }
}
