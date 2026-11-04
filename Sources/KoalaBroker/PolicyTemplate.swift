import Foundation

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
        try exactKeys(root, required: ["format", "name", "version", "description", "groups", "defaultGroups", "policy"],
                      optional: ["modelField", "groupPermissions"], "template")
        guard jsonInteger(root["format"]) == 1 else { throw PolicyError("template.format: must be 1") }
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
            for rule in rules { _ = try BrokerPolicy.parseRule(rule) }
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
        guard let auth = policy["auth"] as? [String: Any], let scheme = auth["scheme"] as? String,
              auth["credential"] == nil
        else { throw PolicyError("template.policy.auth: a scheme, and no credential") }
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
                                      modelField: modelField, scheme: scheme, defaultOrigin: origin, source: data)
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
            guard let appId = parameters.appId, let installationId = parameters.installationId else {
                throw PolicyError("template \(name) needs --app-id and --installation-id")
            }
            auth["appId"] = appId
            auth["installationId"] = installationId
            // The chosen groups' permissions; the higher level wins.
            var permissions = auth["permissions"] as? [String: String] ?? [:]
            let byGroup = root["groupPermissions"] as? [String: [String: String]] ?? [:]
            for group in chosen.sorted() {
                for (permission, level) in byGroup[group] ?? [:]
                where permissionRank[level] ?? 0 > permissionRank[permissions[permission] ?? ""] ?? 0 {
                    permissions[permission] = level
                }
            }
            if !permissions.isEmpty { auth["permissions"] = permissions }
            if !parameters.repositories.isEmpty {
                guard !parameters.owners.isEmpty else { throw PolicyError("--repo takes OWNER/NAME") }
                var names: [String] = [], owners: [String] = []
                for item in parameters.repositories where !names.contains(item) { names.append(item) }
                for item in parameters.owners where !owners.contains(item) { owners.append(item) }
                auth["repositories"] = names
                // Two layers: the token's repositories, and the rules' {owner} and {repo}.
                rules = rules.map { rule in
                    guard let path = rule["path"] as? String, path.contains("/{owner}/"), path.contains("/{repo}") else { return rule }
                    var limited = rule
                    var params = rule["params"] as? [String: Any] ?? [:]
                    params["owner"] = owners
                    params["repo"] = names
                    limited["params"] = params
                    return limited
                }
            }
            policy["auth"] = auth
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
        // B01C1: a GitHub App policy keeps its App, installation and --repo limits.
        var app: BrokerPolicy.GitHubApp?
        if case .githubApp(let stored) = policy.scheme { app = stored }
        // In the stored order, so an unchanged policy renders byte-equal.
        let owners = (root["rules"] as? [[String: Any]] ?? []).lazy
            .compactMap { ($0["params"] as? [String: Any])?["owner"] as? [String] }.first ?? []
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
