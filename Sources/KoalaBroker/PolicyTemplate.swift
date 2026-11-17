import Foundation
import KoalaSystem

/// B01B1: a broker policy template (`Configuration/broker-templates/NAME.json`).
/// A template is a policy without `name`, `rules` and `template`, plus named
/// groups of rules, an optional model field and the options it takes
/// (format 2, the only format since C28F). Rendering fills those in and
/// records the template in the policy's `template` key; the result must pass
/// `BrokerPolicy.parse`. Parsed strictly from JSON; unknown fields fail.
public struct PolicyTemplate: Sendable {
    /// The only format this koala reads (since C28F).
    public static let format = 2
    public let name: String
    public let version: Int
    public let description: String
    /// Group names, sorted.
    public let groups: [String]
    public let defaultGroups: [String]
    public let modelField: String?
    public let defaultOrigin: String
    /// C28F: where the key goes, in words, read from the rendered policy
    /// (`header x-api-key`, `header authorization: Bearer`, `URL path`, …).
    public let key: String
    /// C28F: the options this template takes, in `optionOrder`, and which must be given.
    public let options: [(name: String, required: Bool)]
    /// C28B: the rule parameter `--repo`'s owners fill.
    public let ownerParameter: String?
    let source: Data

    public struct Parameters: Sendable {
        public var name: String
        public var credential: String?
        public var origin: String?
        public var tlsPin: String?
        public var groups: [String]?
        public var models: [String]
        /// B01C1: the App, its installation, and `--repo OWNER/NAME` split
        /// into owners and names; the template's `options` say where they go.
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
        guard jsonInteger(root["format"]) == Self.format else { throw PolicyError("template.format: \(Self.format)") }
        try exactKeys(root, required: ["format", "name", "version", "description", "groups", "defaultGroups", "policy"],
                      optional: ["modelField", "groupPermissions", "options"], "template")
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
        // C28B: a v2 policy whose one key's credential is "{credential}".
        guard jsonInteger(policy["version"]) == 2 else { throw PolicyError("template.policy.version: 2") }
        let keys = policy["keys"] as? [String: Any] ?? [:]
        guard keys.count <= 1, keys.values.allSatisfy({ $0 as? String == "{credential}" }) else {
            throw PolicyError("template.policy.keys: at most one, whose credential is {credential}")
        }
        let options = try Self.parseOptions(root["options"])
        guard let origin = (policy["upstream"] as? [String: Any])?["origin"] as? String else {
            throw PolicyError("template.policy.upstream: an origin")
        }
        if let raw = root["groupPermissions"] {
            // B01C1: the token permissions each group needs (templates with a github-app minter).
            let kinds = (policy["mint"] as? [String: Any] ?? [:]).values.compactMap { ($0 as? [String: Any])?["kind"] as? String }
            guard kinds.contains("github-app"), let fields = raw as? [String: Any] else {
                throw PolicyError("template.groupPermissions: an object, for templates with a github-app minter only")
            }
            for (group, value) in fields.sorted(by: { $0.key < $1.key }) {
                guard groupObject[group] != nil, let permissions = value as? [String: String], !permissions.isEmpty,
                      permissions.values.allSatisfy({ permissionRank[$0] != nil })
                else { throw PolicyError("template.groupPermissions.\(group): a group's permissions, read, write or admin") }
            }
        }
        // Valid only if it renders to a valid policy, with every group, a model and every option.
        let check = Parameters(name: name, groups: groupObject.keys.sorted(),
                               models: modelField == nil ? [] : ["template-check"],
                               appId: options["app-id"] == nil ? nil : "1",
                               installationId: options["installation-id"] == nil ? nil : 1,
                               owners: options["repo"] == nil ? [] : ["template-check"],
                               repositories: options["repo"] == nil ? [] : ["template-check"])
        let rendered = try BrokerPolicy.parse(try render(source: data, name: name, version: version, defaultGroups: defaults,
                                                         modelField: modelField, check))
        return PolicyTemplate(name: name, version: version, description: description,
                              groups: groupObject.keys.sorted(), defaultGroups: defaults,
                              modelField: modelField, defaultOrigin: origin, key: Self.keyDescription(rendered),
                              options: optionOrder.compactMap { flag in options[flag].map { (flag, $0.required) } },
                              ownerParameter: options["repo"]?.params.first { $0.value == "owner" }?.key, source: data)
    }

    /// C28F: where a policy puts its key, in words, from its `add` and `mint`.
    static func keyDescription(_ policy: BrokerPolicy) -> String {
        if let minter = policy.mints.keys.sorted().first.map({ policy.mints[$0]! }) {
            switch minter.kind { case .githubApp: return "minted (github-app)" }
        }
        if policy.rules.contains(where: { $0.segments.contains { if case .credential = $0 { true } else { false } } }) {
            return "URL path"
        }
        for addition in policy.additions where !addition.keyNames.isEmpty {
            switch addition.place {
            case .query(let name): return "query \(name)"
            case .header("authorization"):
                if case .literal(let text) = addition.value.first, text.hasSuffix(" ") {
                    return "header authorization: " + text.dropLast()
                }
                return "header authorization"
            case .header(let name): return "header \(name)"
            }
        }
        return "none"
    }

    /// The policy for `parameters`, as canonical JSON (`canonical`).
    public func render(_ parameters: Parameters) throws -> Data {
        try Self.render(source: source, name: name, version: version, defaultGroups: defaultGroups,
                        modelField: modelField, parameters)
    }

    /// C28B: a template's option: what it holds, whether it must be
    /// given, the JSON pointers it sets, and (for `--repo`) the rule
    /// parameters its owners and names fill.
    struct Option {
        let required: Bool
        let set: [[String]]
        let params: [String: String]
    }

    /// The options `koala` has, and their types.
    static let optionTypes: [String: String] = ["app-id": "string", "installation-id": "integer", "repo": "owner/name"]
    /// C28F: the order `koala policy templates NAME` lists them in, and each one's placeholder.
    static let optionOrder = ["app-id", "installation-id", "repo"]
    public static let optionPlaceholders = ["app-id": "ID", "installation-id": "ID", "repo": "OWNER/NAME"]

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

    /// C28B: the policy. Nothing here knows a service: the template's
    /// options say where their values go.
    static func render(source: Data, name: String, version: Int, defaultGroups: [String], modelField: String?,
                       _ parameters: Parameters) throws -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: source) as? [String: Any],
              let groupRules = root["groups"] as? [String: [[String: Any]]],
              var policy = root["policy"] as? [String: Any], var upstream = policy["upstream"] as? [String: Any],
              var body = policy["body"] as? [String: Any]
        else { throw PolicyError("template: unreadable") }
        let options = try parseOptions(root["options"])
        guard validName(parameters.name) else { throw PolicyError("policy name: 1-64 of A-Z a-z 0-9 . _ -") }
        policy["name"] = parameters.name
        let origin = parameters.origin ?? (upstream["origin"] as? String ?? "")
        if let keys = policy["keys"] as? [String: Any], let local = keys.keys.first {
            let additions = policy["add"] as? [[String: Any]] ?? []
            let usesKey = { (item: [String: Any]) in (item["value"] as? String)?.contains("{key:\(local)") == true }
            // Only a key that `add` alone uses: not a minter's, not one in a path.
            let onlyAdded = policy["mint"] == nil
                && !groupRules.values.joined().contains { ($0["path"] as? String)?.contains("{key:\(local)}") == true }
            if isLocalServer(origin) && onlyAdded {
                // C27, C28F: a server on this computer takes no key, and a key never goes over http.
                if parameters.credential != nil {
                    throw PolicyError("a server on this computer (\(origin)) takes no key: leave out the credential")
                }
                policy["keys"] = nil
                policy["add"] = additions.filter { !usesKey($0) }
                if (policy["add"] as? [Any])?.isEmpty == true { policy["add"] = nil }
            } else {
                policy["keys"] = [local: parameters.credential ?? parameters.name]
            }
        } else if parameters.credential != nil {
            throw PolicyError("template \(name) uses no credential")
        }
        if let origin = parameters.origin { upstream["origin"] = origin }
        if let pin = parameters.tlsPin { upstream["tlsPinSHA256"] = pin }
        policy["upstream"] = upstream
        let chosen = (parameters.groups ?? defaultGroups)
        guard !chosen.isEmpty, Set(chosen).count == chosen.count else { throw PolicyError("groups: distinct names") }
        if let unknown = chosen.first(where: { groupRules[$0] == nil }) {
            throw PolicyError("template \(name) has no group \(unknown) (groups: \(groupRules.keys.sorted().joined(separator: ", ")))")
        }
        var rules: [[String: Any]] = []
        var seen = Set<String>()
        for group in chosen.sorted() {
            for rule in groupRules[group] ?? [] where seen.insert("\(rule["method"] ?? "") \(rule["path"] ?? "")").inserted {
                rules.append(rule)
            }
        }

        try apply(options, template: name, parameters, to: &policy, rules: &rules)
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
            fieldAllow[modelField] = unique(parameters.models)
            body["fieldAllow"] = fieldAllow
            policy["body"] = body
        }
        policy["template"] = ["name": name, "version": version, "groups": chosen.sorted()] as [String: Any]
        let data = try canonical(object: policy)
        _ = try BrokerPolicy.parse(data)
        return data
    }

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
        guard let root = try? BrokerJSON.object(stored) as? [String: Any] else { throw PolicyError("policy: unreadable") }
        // C28F: a version 1 file is no longer parsed; one made from a template
        // is re-rendered from its own fields, as any other upgrade.
        let old = jsonInteger(root["version"]) == 1
        let policy = old ? nil : try BrokerPolicy.parse(stored)
        guard let name = policy?.name ?? (root["name"] as? String).flatMap({ validName($0) ? $0 : nil }) else {
            throw PolicyError("policy: no valid name")
        }
        let auth = root["auth"] as? [String: Any]
        guard let reference = try policy?.template ?? BrokerPolicy.parseTemplateRef(root["template"]) else {
            throw PolicyError("\(name) was not made from a template")
        }
        guard let template = templates[reference.name] else {
            throw PolicyError("this koala has no template \(reference.name)")
        }
        guard reference.version <= template.version else {
            throw PolicyError("\(name) was made from \(reference.name) v\(reference.version), "
                              + "newer than this koala's v\(template.version)")
        }
        if let missing = reference.groups.first(where: { !template.groups.contains($0) }) {
            throw PolicyError("\(reference.name) v\(template.version) no longer has the group \(missing)")
        }
        guard let upstream = root["upstream"] as? [String: Any] else { throw PolicyError("policy: unreadable") }
        let fieldAllow = (root["body"] as? [String: Any])?["fieldAllow"] as? [String: Any]
        let models = template.modelField.flatMap { fieldAllow?[$0] as? [String] } ?? []
        // B01C1, C28B: a GitHub App policy keeps its App, installation and --repo limits.
        var app: BrokerPolicy.GitHubApp?
        for minter in (policy?.mints ?? [:]).keys.sorted() {
            if case .githubApp(let stored) = policy!.mints[minter]!.kind { app = stored; break }
        }
        if old, let auth, auth["scheme"] as? String == "github-app" { app = try BrokerPolicy.parseGitHubApp(auth, "auth") }
        // In the stored order, so an unchanged policy renders byte-equal.
        let owners = template.ownerParameter.flatMap { owner in
            (root["rules"] as? [[String: Any]] ?? []).lazy.compactMap { ($0["params"] as? [String: Any])?[owner] as? [String] }.first
        } ?? []
        let rendered = try template.render(.init(
            name: name, credential: policy?.credentialName ?? auth?["credential"] as? String, origin: upstream["origin"] as? String,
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
