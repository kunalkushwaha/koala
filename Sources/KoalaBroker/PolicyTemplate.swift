import Foundation
import KoalaSystem

/// B01B1: a broker policy template (`Configuration/broker-templates/NAME.json`).
/// A template is a policy without `name`, `rules` and `auth.credential`, plus
/// named groups of rules and an optional model field. Rendering fills those in
/// and records the template in the policy's `template` key; the result must
/// pass `BrokerPolicy.parse`. Parsed strictly from JSON; unknown fields fail.
public struct PolicyTemplate: Sendable {
    public let name: String
    public let version: Int
    public let description: String
    /// Group names, sorted.
    public let groups: [String]
    public let defaultGroups: [String]
    public let modelField: String?
    public let scheme: String
    public let defaultOrigin: String
    /// C28B: 1 renders a v1 policy; 2 renders a v2 policy, and its `options`
    /// say where `--app-id`, `--installation-id` and `--repo` go.
    public let format: Int
    /// C28B: the rule parameter `--repo`'s owners fill (format 1: `owner`).
    public let ownerParameter: String?
    let source: Data

    public struct Parameters: Sendable {
        public var name: String
        public var credential: String?
        public var origin: String?
        public var tlsPin: String?
        public var groups: [String]?
        public var models: [String]
        /// B01C1, `github-app` templates: the App, its installation, and
        /// `--repo OWNER/NAME` split into owners and names.
        public var appId: String?
        public var installationId: Int?
        public var owners: [String]
        public var repositories: [String]

        public init(name: String, credential: String? = nil, origin: String? = nil, tlsPin: String? = nil,
                    groups: [String]? = nil, models: [String] = [], appId: String? = nil, installationId: Int? = nil,
                    owners: [String] = [], repositories: [String] = []) {
            self.name = name; self.credential = credential; self.origin = origin; self.tlsPin = tlsPin
            self.groups = groups; self.models = models
            self.appId = appId; self.installationId = installationId; self.owners = owners; self.repositories = repositories
        }
    }

    /// C27: the key schemes that put the key in a header or the query; a template
    /// with one of these renders with no key for a server on this computer.
    static let headerSchemes: Set<String> = ["bearer", "header", "basic", "query", "authorization"]

    /// C27: an `http://` origin, which a policy allows only for a loopback host.
    public static func isLocalServer(_ origin: String) -> Bool { origin.lowercased().hasPrefix("http://") }

    /// The templates compiled into this binary (`BuiltInTemplates.swift`).
    public static let builtIn: [String: PolicyTemplate] = BuiltInTemplates.json.compactMapValues {
        try? parse(Data($0.utf8))
    }

    public static func parse(_ data: Data) throws -> PolicyTemplate {
        guard data.count <= 64 * 1024, let root = try? BrokerJSON.object(data) as? [String: Any] else {
            throw PolicyError("template: a JSON object of at most 64 KiB")
        }
        guard let format = jsonInteger(root["format"]), [1, 2].contains(format) else {
            throw PolicyError("template.format: 1 or 2")
        }
        try exactKeys(root, required: ["format", "name", "version", "description", "groups", "defaultGroups", "policy"],
                      optional: format == 2 ? ["modelField", "groupPermissions", "options"] : ["modelField", "groupPermissions"],
                      "template")
        guard let name = root["name"] as? String, validName(name) else { throw PolicyError("template.name: 1-64 of A-Z a-z 0-9 . _ -") }
        guard let version = jsonInteger(root["version"]), (1...10000).contains(version) else {
            throw PolicyError("template.version: 1-10000")
        }
        guard let description = root["description"] as? String, (1...200).contains(description.count),
              description.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { throw PolicyError("template.description: 1-200 characters") }
        guard let groupObject = root["groups"] as? [String: Any], (1...16).contains(groupObject.count) else {
            throw PolicyError("template.groups: 1-16 groups")
        }
        // S02A2C: in sorted order, so a document with several faults always
        // reports the same one.
        for (group, value) in groupObject.sorted(by: { $0.key < $1.key }) {
            guard validName(group), let rules = value as? [[String: Any]], (1...32).contains(rules.count) else {
                throw PolicyError("template.groups.\(group): 1-32 rules")
            }
            for rule in rules { _ = try BrokerPolicy.parseRule(rule, version: format) }
        }
        guard let defaults = root["defaultGroups"] as? [String], !defaults.isEmpty, Set(defaults).count == defaults.count,
              defaults.allSatisfy({ groupObject[$0] != nil })
        else { throw PolicyError("template.defaultGroups: distinct names from groups") }
        var modelField: String?
        if let raw = root["modelField"] {
            guard let field = raw as? String, validName(field) else { throw PolicyError("template.modelField: a field name") }
            modelField = field
        }
        guard let policy = root["policy"] as? [String: Any] else { throw PolicyError("template.policy: an object") }
        for key in ["name", "rules", "template"] where policy[key] != nil {
            throw PolicyError("template.policy: \(key) is filled in when rendering")
        }
        let scheme: String
        var ownerParameter: String?
        if format == 1 {
            guard let auth = policy["auth"] as? [String: Any], let named = auth["scheme"] as? String,
                  auth["credential"] == nil
            else { throw PolicyError("template.policy.auth: a scheme, and no credential") }
            scheme = named
            if scheme == "github-app" { ownerParameter = "owner" }
        } else {
            // C28B: a v2 policy whose one key's credential is "{credential}".
            guard jsonInteger(policy["version"]) == 2 else { throw PolicyError("template.policy.version: 2 (format 2)") }
            let keys = policy["keys"] as? [String: Any] ?? [:]
            guard keys.count <= 1, keys.values.allSatisfy({ $0 as? String == "{credential}" }) else {
                throw PolicyError("template.policy.keys: at most one, whose credential is {credential}")
            }
            let kinds = (policy["mint"] as? [String: Any] ?? [:]).values.compactMap { ($0 as? [String: Any])?["kind"] as? String }
            scheme = kinds == ["github-app"] ? "github-app" : keys.isEmpty ? "none" : "configured"
            let options = try Self.parseOptions(root["options"])
            ownerParameter = options["repo"]?.params.first { $0.value == "owner" }?.key
        }
        guard let origin = (policy["upstream"] as? [String: Any])?["origin"] as? String else {
            throw PolicyError("template.policy.upstream: an origin")
        }
        if let raw = root["groupPermissions"] {
            // B01C1: the token permissions each group needs (github-app templates).
            guard scheme == "github-app", let fields = raw as? [String: Any] else {
                throw PolicyError("template.groupPermissions: an object, for github-app templates only")
            }
            for (group, value) in fields.sorted(by: { $0.key < $1.key }) {
                guard groupObject[group] != nil, let permissions = value as? [String: String], !permissions.isEmpty,
                      permissions.values.allSatisfy({ permissionRank[$0] != nil })
                else { throw PolicyError("template.groupPermissions.\(group): a group's permissions, read, write or admin") }
            }
        }
        let template = PolicyTemplate(name: name, version: version, description: description,
                                      groups: groupObject.keys.sorted(), defaultGroups: defaults,
                                      modelField: modelField, scheme: scheme, defaultOrigin: origin, format: format,
                                      ownerParameter: ownerParameter, source: data)
        // Valid only if it renders to a valid policy, with every group and a model.
        let app = scheme == "github-app"
        _ = try template.render(Parameters(name: name, groups: template.groups,
                                           models: modelField == nil ? [] : ["template-check"],
                                           appId: app ? "1" : nil, installationId: app ? 1 : nil,
                                           owners: app ? ["template-check"] : [], repositories: app ? ["template-check"] : []))
        return template
    }

    /// The policy for `parameters`, as canonical JSON (`canonical`).
    public func render(_ parameters: Parameters) throws -> Data {
        if format == 2 { return try renderV2(parameters) }
        guard let root = try? JSONSerialization.jsonObject(with: source) as? [String: Any],
              let groupRules = root["groups"] as? [String: [[String: Any]]],
              var policy = root["policy"] as? [String: Any], var auth = policy["auth"] as? [String: Any],
              var upstream = policy["upstream"] as? [String: Any], var body = policy["body"] as? [String: Any]
        else { throw PolicyError("template: unreadable") }
        guard validName(parameters.name) else { throw PolicyError("policy name: 1-64 of A-Z a-z 0-9 . _ -") }
        policy["name"] = parameters.name
        let origin = parameters.origin ?? defaultOrigin
        if scheme == "none" {
            if parameters.credential != nil { throw PolicyError("template \(name) uses no credential") }
        } else if Self.isLocalServer(origin) && Self.headerSchemes.contains(scheme) {
            // C27: a model server on this computer takes no key; a key is never sent over http.
            if parameters.credential != nil {
                throw PolicyError("a server on this computer (\(origin)) takes no key: leave out the credential")
            }
            auth = ["scheme": "none"]
        } else {
            auth["credential"] = parameters.credential ?? parameters.name
        }
        policy["auth"] = auth
        if let origin = parameters.origin { upstream["origin"] = origin }
        if let pin = parameters.tlsPin { upstream["tlsPinSHA256"] = pin }
        policy["upstream"] = upstream
        let chosen = (parameters.groups ?? defaultGroups)
        guard !chosen.isEmpty, Set(chosen).count == chosen.count else { throw PolicyError("groups: distinct names") }
        if let unknown = chosen.first(where: { groupRules[$0] == nil }) {
            throw PolicyError("template \(name) has no group \(unknown) (groups: \(groups.joined(separator: ", ")))")
        }
        var rules: [[String: Any]] = []
        var seen = Set<String>()
        for group in chosen.sorted() {
            for rule in groupRules[group] ?? [] where seen.insert("\(rule["method"] ?? "") \(rule["path"] ?? "")").inserted {
                rules.append(rule)
            }
        }
        if scheme == "github-app" {
            try Self.apply(Self.format1GitHubOptions, template: name, parameters, to: &policy, rules: &rules)
            // The chosen groups' permissions; the higher level wins.
            if var auth = policy["auth"] as? [String: Any] {
                var permissions = auth["permissions"] as? [String: String] ?? [:]
                let byGroup = root["groupPermissions"] as? [String: [String: String]] ?? [:]
                for group in chosen.sorted() {
                    for (permission, level) in byGroup[group] ?? [:]
                    where permissionRank[level] ?? 0 > permissionRank[permissions[permission] ?? ""] ?? 0 {
                        permissions[permission] = level
                    }
                }
                if !permissions.isEmpty { auth["permissions"] = permissions }
                policy["auth"] = auth
            }
        } else if parameters.appId != nil || parameters.installationId != nil || !parameters.repositories.isEmpty {
            throw PolicyError("template \(name) is not a GitHub App template: --app-id, --installation-id and --repo don't apply")
        }
        policy["rules"] = rules
        if !parameters.models.isEmpty {
            guard let modelField else { throw PolicyError("template \(name) has no model to pin") }
            var models: [String] = []
            for model in parameters.models where !models.contains(model) { models.append(model) }
            var fieldAllow = body["fieldAllow"] as? [String: Any] ?? [:]
            fieldAllow[modelField] = models
            body["fieldAllow"] = fieldAllow
            policy["body"] = body
        }
        policy["template"] = ["name": name, "version": version, "groups": chosen.sorted()] as [String: Any]
        let data = try Self.canonical(object: policy)
        _ = try BrokerPolicy.parse(data)
        return data
    }

    /// C28B: a format 2 template's option: what it holds, whether it must be
    /// given, the JSON pointers it sets, and (for `--repo`) the rule
    /// parameters its owners and names fill.
    struct Option {
        let required: Bool
        let set: [[String]]
        let params: [String: String]
    }

    /// The options `koala` has, and their types.
    static let optionTypes: [String: String] = ["app-id": "string", "installation-id": "integer", "repo": "owner/name"]

    static func parseOptions(_ value: Any?) throws -> [String: Option] {
        guard let value else { return [:] }
        guard let fields = value as? [String: Any] else { throw PolicyError("template.options: an object") }
        var options: [String: Option] = [:]
        for (name, raw) in fields.sorted(by: { $0.key < $1.key }) {
            let what = "template.options.\(name)"
            guard let type = optionTypes[name] else {
                throw PolicyError("\(what): not an option koala has (app-id, installation-id, repo)")
            }
            guard let item = raw as? [String: Any] else { throw PolicyError("\(what): an object") }
            try exactKeys(item, required: ["type", "set"], optional: type == "owner/name" ? ["required", "params"] : ["required"], what)
            guard item["type"] as? String == type else { throw PolicyError("\(what).type: \(type)") }
            var required = false
            if let flag = item["required"] {
                guard let number = flag as? NSNumber, isBooleanNumber(number) else { throw PolicyError("\(what).required: true or false") }
                required = number.boolValue
            }
            guard let pointers = item["set"] as? [String], (1...8).contains(pointers.count),
                  pointers.allSatisfy({ $0.hasPrefix("/") && $0.count > 1 })
            else { throw PolicyError("\(what).set: 1-8 JSON pointers into the policy") }
            var params: [String: String] = [:]
            if let raw = item["params"] {
                guard let map = raw as? [String: String], !map.isEmpty,
                      map.allSatisfy({ validName($0.key) && ["owner", "name"].contains($0.value) })
                else { throw PolicyError("\(what).params: rule parameters, each owner or name") }
                params = map
            }
            options[name] = Option(required: required, set: pointers.map { $0.dropFirst().split(separator: "/").map(String.init) },
                                   params: params)
        }
        return options
    }

    /// C28B: format 2: a v2 policy. Nothing here knows a service: the
    /// template's options say where their values go.
    func renderV2(_ parameters: Parameters) throws -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: source) as? [String: Any],
              let groupRules = root["groups"] as? [String: [[String: Any]]],
              var policy = root["policy"] as? [String: Any], var upstream = policy["upstream"] as? [String: Any],
              var body = policy["body"] as? [String: Any]
        else { throw PolicyError("template: unreadable") }
        let options = try Self.parseOptions(root["options"])
        guard validName(parameters.name) else { throw PolicyError("policy name: 1-64 of A-Z a-z 0-9 . _ -") }
        policy["name"] = parameters.name
        if let keys = policy["keys"] as? [String: Any], let local = keys.keys.first {
            policy["keys"] = [local: parameters.credential ?? parameters.name]
        } else if parameters.credential != nil {
            throw PolicyError("template \(name) uses no credential")
        }
        if let origin = parameters.origin { upstream["origin"] = origin }
        if let pin = parameters.tlsPin { upstream["tlsPinSHA256"] = pin }
        policy["upstream"] = upstream
        let chosen = (parameters.groups ?? defaultGroups)
        guard !chosen.isEmpty, Set(chosen).count == chosen.count else { throw PolicyError("groups: distinct names") }
        if let unknown = chosen.first(where: { groupRules[$0] == nil }) {
            throw PolicyError("template \(name) has no group \(unknown) (groups: \(groups.joined(separator: ", ")))")
        }
        var rules: [[String: Any]] = []
        var seen = Set<String>()
        for group in chosen.sorted() {
            for rule in groupRules[group] ?? [] where seen.insert("\(rule["method"] ?? "") \(rule["path"] ?? "")").inserted {
                rules.append(rule)
            }
        }

        try Self.apply(options, template: name, parameters, to: &policy, rules: &rules)
        // The chosen groups' permissions, on the template's GitHub App minter; the higher level wins.
        if let byGroup = root["groupPermissions"] as? [String: [String: String]], var mint = policy["mint"] as? [String: Any],
           let minterName = mint.keys.sorted().first(where: { (mint[$0] as? [String: Any])?["kind"] as? String == "github-app" }),
           var minter = mint[minterName] as? [String: Any] {
            var permissions = minter["permissions"] as? [String: String] ?? [:]
            for group in chosen.sorted() {
                for (permission, level) in byGroup[group] ?? [:]
                where permissionRank[level] ?? 0 > permissionRank[permissions[permission] ?? ""] ?? 0 {
                    permissions[permission] = level
                }
            }
            if !permissions.isEmpty { minter["permissions"] = permissions }
            mint[minterName] = minter
            policy["mint"] = mint
        }
        policy["rules"] = rules
        if !parameters.models.isEmpty {
            guard let modelField else { throw PolicyError("template \(name) has no model to pin") }
            var fieldAllow = body["fieldAllow"] as? [String: Any] ?? [:]
            fieldAllow[modelField] = Self.unique(parameters.models)
            body["fieldAllow"] = fieldAllow
            policy["body"] = body
        }
        policy["template"] = ["name": name, "version": version, "groups": chosen.sorted()] as [String: Any]
        let data = try Self.canonical(object: policy)
        _ = try BrokerPolicy.parse(data)
        return data
    }

    /// Format 1's meaning for a `github-app` template: the App's options go
    /// to `auth`, and `--repo` limits the rules' `{owner}` and `{repo}`.
    static let format1GitHubOptions: [String: Option] = [
        "app-id": Option(required: true, set: [["auth", "appId"]], params: [:]),
        "installation-id": Option(required: true, set: [["auth", "installationId"]], params: [:]),
        "repo": Option(required: false, set: [["auth", "repositories"]], params: ["owner": "owner", "repo": "name"]),
    ]

    static func unique(_ list: [String]) -> [String] { list.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }

    /// C28B: the given options, each where `options` says; `--repo`'s owners
    /// and names also limit every rule that has all of its `params`.
    static func apply(_ options: [String: Option], template: String, _ parameters: Parameters,
                      to policy: inout [String: Any], rules: inout [[String: Any]]) throws {
        let given: [String: Any?] = [
            "app-id": parameters.appId, "installation-id": parameters.installationId,
            "repo": parameters.repositories.isEmpty ? nil : unique(parameters.repositories),
        ]
        for flag in ["app-id", "installation-id", "repo"] {
            guard let value = given[flag] ?? nil else {
                if options[flag]?.required == true { throw PolicyError("template \(template) needs --\(flag)") }
                continue
            }
            guard let option = options[flag] else { throw PolicyError("template \(template) has no --\(flag)") }
            for pointer in option.set { try set(&policy, pointer, value) }
            guard flag == "repo" else { continue }
            guard !parameters.owners.isEmpty else { throw PolicyError("--repo takes OWNER/NAME") }
            let values = ["owner": unique(parameters.owners), "name": unique(parameters.repositories)]
            rules = rules.map { rule in
                guard let path = rule["path"] as? String, option.params.keys.allSatisfy({ path.contains("{\($0)}") }) else {
                    return rule
                }
                var limited = rule
                var params = rule["params"] as? [String: Any] ?? [:]
                for (param, source) in option.params { params[param] = values[source] }
                limited["params"] = params
                return limited
            }
        }
    }

    /// Sets `value` at `pointer` in `object`; every object on the way must exist.
    static func set(_ object: inout [String: Any], _ pointer: [String], _ value: Any) throws {
        guard let first = pointer.first else { return }
        if pointer.count == 1 { object[first] = value; return }
        guard var child = object[first] as? [String: Any] else {
            throw PolicyError("template.options: /\(pointer.joined(separator: "/")) is not in the policy")
        }
        try set(&child, Array(pointer.dropFirst()), value)
        object[first] = child
    }

    /// Pretty-printed JSON with sorted keys and a final newline, so equal
    /// policies are equal bytes.
    public static func canonical(_ data: Data) throws -> Data {
        guard let object = try? BrokerJSON.object(data) else { throw PolicyError("policy: not JSON") }
        return try canonical(object: object)
    }

    static func canonical(object: Any) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: object,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        data.append(0x0a)
        return data
    }
}

/// B01C1: GitHub's permission levels, in order.
let permissionRank: [String: Int] = ["read": 1, "write": 2, "admin": 3]

/// B01B1: `koala policy upgrade`. The stored policy is re-rendered from the
/// current template, keeping its name, credential, upstream, groups and models.
public enum PolicyUpgrade: Equatable, Sendable {
    case upToDate(template: String, version: Int)
    /// `from == to` when the policy was edited after it was made.
    case change(template: String, from: Int, to: Int, document: Data, diff: [String])

    public static func plan(stored: Data, templates: [String: PolicyTemplate]) throws -> PolicyUpgrade {
        let policy = try BrokerPolicy.parse(stored)
        guard let reference = policy.template else {
            throw PolicyError("\(policy.name) was not made from a template")
        }
        guard let template = templates[reference.name] else {
            throw PolicyError("this koala has no template \(reference.name)")
        }
        guard reference.version <= template.version else {
            throw PolicyError("\(policy.name) was made from \(reference.name) v\(reference.version), "
                              + "newer than this koala's v\(template.version)")
        }
        if let missing = reference.groups.first(where: { !template.groups.contains($0) }) {
            throw PolicyError("\(reference.name) v\(template.version) no longer has the group \(missing)")
        }
        guard let root = try? BrokerJSON.object(stored) as? [String: Any],
              let upstream = root["upstream"] as? [String: Any] else { throw PolicyError("policy: unreadable") }
        let fieldAllow = (root["body"] as? [String: Any])?["fieldAllow"] as? [String: Any]
        let models = template.modelField.flatMap { fieldAllow?[$0] as? [String] } ?? []
        // B01C1, C28B: a GitHub App policy keeps its App, installation and --repo limits.
        var app: BrokerPolicy.GitHubApp?
        for name in policy.mints.keys.sorted() { if case .githubApp(let stored) = policy.mints[name]!.kind { app = stored; break } }
        // In the stored order, so an unchanged policy renders byte-equal.
        let ownerParameter = template.ownerParameter ?? "owner"
        let owners = (root["rules"] as? [[String: Any]] ?? []).lazy
            .compactMap { ($0["params"] as? [String: Any])?[ownerParameter] as? [String] }.first ?? []
        let rendered = try template.render(.init(
            name: policy.name, credential: policy.credentialName, origin: upstream["origin"] as? String,
            tlsPin: upstream["tlsPinSHA256"] as? String, groups: reference.groups, models: models,
            appId: app?.appId, installationId: app?.installationId,
            owners: app?.repositories == nil ? [] : owners, repositories: app?.repositories ?? []))
        let current = try PolicyTemplate.canonical(stored)
        if rendered == current { return .upToDate(template: template.name, version: template.version) }
        return .change(template: template.name, from: reference.version, to: template.version, document: rendered,
                       diff: lineDiff(lines(current), lines(rendered)))
    }

    static func lines(_ data: Data) -> [String] {
        String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// A line diff ("- ", "+ ", "  "), with two lines of context around changes.
    static func lineDiff(_ old: [String], _ new: [String]) -> [String] {
        let n = old.count, m = new.count
        var table = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = old[i] == new[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var all: [String] = []
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, old[i] == new[j] {
                all.append("  " + old[i]); i += 1; j += 1
            } else if i < n, j == m || table[i + 1][j] >= table[i][j + 1] {
                all.append("- " + old[i]); i += 1
            } else {
                all.append("+ " + new[j]); j += 1
            }
        }
        let changed = all.indices.filter { !all[$0].hasPrefix("  ") }
        var keep = Set<Int>()
        for index in changed { for k in max(0, index - 2)...min(all.count - 1, index + 2) { keep.insert(k) } }
        var out: [String] = []
        var last = -1
        for index in keep.sorted() {
            if last >= 0, index > last + 1 { out.append("  …") }
            out.append(all[index]); last = index
        }
        return out
    }
}
