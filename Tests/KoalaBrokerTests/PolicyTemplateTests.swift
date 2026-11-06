import Foundation
@testable import KoalaBroker
import KoalaConfiguration
import Testing

// B01B1: policy templates — strict parsing, rendering, provenance and upgrade.

private func templateJSON(version: Int = 1, _ edit: (inout [String: Any]) -> Void = { _ in }) -> Data {
    var root: [String: Any] = [
        "format": 2, "name": "svc", "version": version, "description": "A test service",
        "groups": ["chat": [["method": "POST", "path": "/v1/chat"]],
                   "models": [["method": "GET", "path": "/v1/models"], ["method": "GET", "path": "/v1/models/{model}"]]],
        "defaultGroups": ["chat"],
        "modelField": "model",
        "policy": [
            "version": 2, "upstream": ["origin": "https://api.example.com"], "keys": ["api": "{credential}"],
            "add": [["header": "authorization", "value": "Bearer {key:api}"]],
            "requestHeaders": ["content-type"], "responseHeaders": ["content-type"],
            "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
            "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
        ] as [String: Any],
    ]
    edit(&root)
    return try! JSONSerialization.data(withJSONObject: root)
}

private func editPolicy(_ edit: @escaping (inout [String: Any]) -> Void) -> (inout [String: Any]) -> Void {
    { root in var policy = root["policy"] as! [String: Any]; edit(&policy); root["policy"] = policy }
}

private func message(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch let error as PolicyError { return error.description } catch { return "\(error)" }
}

private func object(_ data: Data) -> [String: Any] { try! JSONSerialization.jsonObject(with: data) as! [String: Any] }

@Test func builtInTemplatesAreCompiledInAndMatchTheirFiles() throws {
    #expect(Set(PolicyTemplate.builtIn.keys) == ["openai", "anthropic", "telegram", "slack", "discord", "github"])
    #expect(PolicyTemplate.builtIn.count == BuiltInTemplates.json.count, "every built-in parses")
    let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Configuration/broker-templates")
    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") }
    #expect(Set(files.map { String($0.dropLast(5)) }) == Set(BuiltInTemplates.json.keys))
    for file in files {
        let text = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
        #expect(BuiltInTemplates.json[String(file.dropLast(5))] == text, "\(file) is embedded byte for byte")
    }
    for template in PolicyTemplate.builtIn.values {
        let options = Set(template.options.map(\.name))
        let policy = try BrokerPolicy.parse(try template.render(.init(
            name: "check", models: template.modelField == nil ? [] : ["m"],
            appId: options.contains("app-id") ? "1" : nil, installationId: options.contains("installation-id") ? 1 : nil)))
        #expect(policy.template == .init(name: template.name, version: template.version, groups: template.defaultGroups.sorted()))
        #expect(policy.credentialName == "check")
    }
}

@Test func renderingFillsNameCredentialRulesModelsAndProvenance() throws {
    let openai = try #require(PolicyTemplate.builtIn["openai"])
    let policy = try BrokerPolicy.parse(try openai.render(.init(name: "hermes-openai", models: ["gpt-a", "gpt-a", "gpt-b"])))
    #expect(policy.name == "hermes-openai" && policy.credentialName == "hermes-openai")
    #expect(policy.rules.map { "\($0.method) \($0.path)" } == ["POST /v1/chat/completions", "GET /v1/models", "GET /v1/models/{model}"])
    #expect(policy.fieldAllow == ["model": ["gpt-a", "gpt-b"]])
    #expect(policy.template == .init(name: "openai", version: 2, groups: ["chat", "models"]))
    #expect(policy.origin.text == "https://api.openai.com" && policy.pinSHA256 == nil)

    let pin = String(repeating: "ab", count: 32)
    let custom = try BrokerPolicy.parse(try openai.render(.init(
        name: "groq", credential: "groq-key", origin: "https://api.groq.com:8443", tlsPin: pin,
        groups: ["responses", "embeddings"])))
    #expect(custom.credentialName == "groq-key" && custom.origin.text == "https://api.groq.com:8443")
    #expect(custom.pinSHA256 == [UInt8](repeating: 0xab, count: 32))
    #expect(custom.rules.map(\.path) == ["/v1/embeddings", "/v1/responses"], "groups in sorted order")
    #expect(custom.fieldAllow.isEmpty && custom.template?.groups == ["embeddings", "responses"])

    let anthropic = try BrokerPolicy.parse(try #require(PolicyTemplate.builtIn["anthropic"]).render(.init(name: "claude")))
    #expect(anthropic.additions.map(\.template) == ["{key:api}"] && anthropic.additions[0].place == .header("x-api-key"))
    #expect(anthropic.rules.count == 3)
}

@Test func theGuidesGroqAndOpenRouterOriginsCarryTheirPath() throws {
    // C27 (was D08's sed recipe): docs/user-guide/broker.md uses
    // `--origin https://api.groq.com/openai` and `--origin https://openrouter.ai/api`.
    let openai = try #require(PolicyTemplate.builtIn["openai"])
    for (origin, prefix) in [("https://api.groq.com/openai", "/openai"), ("https://openrouter.ai/api", "/api")] {
        let policy = try BrokerPolicy.parse(try openai.render(.init(
            name: "p", origin: origin, models: ["llama-3.3-70b-versatile"])))
        #expect(policy.origin.text == origin && policy.origin.path == prefix && policy.credentialName == "p")
        // The VM keeps the template's /v1 paths and base URL; the prefix is the broker's.
        #expect(policy.rules.map { "\($0.method) \($0.path)" }
            == ["POST /v1/chat/completions", "GET /v1/models", "GET /v1/models/{model}"])
        #expect(policy.guestEnvironment["OPENAI_BASE_URL"] == "http://{grant}.broker.koala.internal/v1")
        let matched = try policy.match(method: "POST", target: "/v1/chat/completions", headers: [])
        #expect(policy.origin.path + matched.upstreamPath(keys: [:])! == prefix + "/v1/chat/completions")
        #expect(throws: Refusal.self) { _ = try policy.match(method: "POST", target: prefix + "/v1/chat/completions", headers: []) }
    }
}

@Test func renderingIsCanonicalAndDeterministic() throws {
    let template = try PolicyTemplate.parse(templateJSON())
    let parameters = PolicyTemplate.Parameters(name: "p", groups: ["models", "chat"], models: ["m"])
    let first = try template.render(parameters)
    #expect(try template.render(parameters) == first)
    #expect(try PolicyTemplate.canonical(first) == first)
    #expect(first.last == 0x0a)
    // A group named twice by different rules is listed once.
    let overlap = try PolicyTemplate.parse(templateJSON {
        $0["groups"] = ["a": [["method": "GET", "path": "/x"]], "b": [["method": "GET", "path": "/x"], ["method": "GET", "path": "/y"]]]
        $0["defaultGroups"] = ["a", "b"]
    })
    #expect(try BrokerPolicy.parse(try overlap.render(.init(name: "p"))).rules.map(\.path) == ["/x", "/y"])
}

@Test func renderingRefusesBadInput() throws {
    let template = try PolicyTemplate.parse(templateJSON())
    let cases: [(PolicyTemplate.Parameters, String)] = [
        (.init(name: "p", groups: ["nope"]), "has no group nope"),
        (.init(name: "p", groups: []), "groups"),
        (.init(name: "p", groups: ["chat", "chat"]), "groups"),
        (.init(name: ".bad"), "policy name"),
        (.init(name: "p", origin: "http://evil.example"), "upstream.origin"),
        (.init(name: "p", origin: "https://h.example/v1/../admin"), "upstream.origin"),
        (.init(name: "p", origin: "https://h.example/path?x=1"), "upstream.origin"),
        (.init(name: "p", credential: "c", origin: "http://127.0.0.1:11434"), "takes no key"),
        (.init(name: "p", tlsPin: "AB"), "tlsPinSHA256"),
        (.init(name: "p", credential: "a/b"), "keys.api"),
        (.init(name: "p", models: [String(repeating: "m", count: 300)]), "fieldAllow"),
    ]
    for (parameters, expected) in cases {
        #expect(message { _ = try template.render(parameters) }?.contains(expected) == true, "\(expected)")
    }
    let noModel = try PolicyTemplate.parse(templateJSON { $0.removeValue(forKey: "modelField") })
    #expect(message { _ = try noModel.render(.init(name: "p", models: ["m"])) }?.contains("no model") == true)
    let open = try PolicyTemplate.parse(templateJSON(editPolicy { $0["keys"] = nil; $0["add"] = nil }))
    #expect(message { _ = try open.render(.init(name: "p", credential: "c")) }?.contains("uses no credential") == true)
    #expect(try BrokerPolicy.parse(try open.render(.init(name: "p"))).credentialName == nil)
}

@Test func aServerOnThisComputerGetsAPolicyWithNoKey() throws {
    // C27: Ollama or LM Studio through the openai template.
    let openai = try #require(PolicyTemplate.builtIn["openai"])
    let local = try BrokerPolicy.parse(try openai.render(.init(name: "ollama", origin: "http://127.0.0.1:11434",
                                                               models: ["gemma4:31b-cloud"])))
    #expect(local.keys.isEmpty && local.additions.isEmpty && local.credentialName == nil)
    #expect(local.origin.text == "http://127.0.0.1:11434")
    #expect(local.fieldAllow["model"] == ["gemma4:31b-cloud"])
    for origin in ["http://localhost:1234", "http://[::1]:8080", "HTTP://127.0.0.1:11434"] {
        #expect(try BrokerPolicy.parse(try openai.render(.init(name: "p", origin: origin, models: ["m"]))).keys.isEmpty,
                "\(origin)")
    }
    // A key is never put in a policy for http, and a non-loopback http origin stays refused.
    #expect(message { _ = try openai.render(.init(name: "p", credential: "k", origin: "http://127.0.0.1:11434")) }?
        .contains("takes no key") == true)
    #expect(message { _ = try openai.render(.init(name: "p", origin: "http://api.example.com", models: ["m"])) }?
        .contains("upstream.origin") == true)
    // C28F: a key the rules put in the URL path (Telegram) can't be dropped; a key may
    // go to this computer over http (C28A's rule 2), so a local Bot API server keeps it.
    let telegram = try #require(PolicyTemplate.builtIn["telegram"])
    let localBot = try BrokerPolicy.parse(try telegram.render(.init(name: "t", origin: "http://127.0.0.1:8081")))
    #expect(localBot.keys == ["bot": "t"] && localBot.origin.isLoopback)
    // A template that only adds its key, with other additions: those stay.
    let titled = try PolicyTemplate.parse(templateJSON(editPolicy {
        $0["add"] = [["header": "authorization", "value": "Bearer {key:api}"], ["header": "x-title", "value": "koala"]]
    }))
    let localTitled = try BrokerPolicy.parse(try titled.render(.init(name: "p", origin: "http://127.0.0.1:1")))
    #expect(localTitled.keys.isEmpty && localTitled.additions.map(\.template) == ["koala"])
    // https keeps its key, with or without a path prefix.
    let router = try BrokerPolicy.parse(try openai.render(.init(name: "or", origin: "https://openrouter.ai/api",
                                                                models: ["m"])))
    #expect(router.additions.map(\.template) == ["Bearer {key:api}"] && router.credentialName == "or")
    #expect(router.origin.text == "https://openrouter.ai/api")
}

@Test func templateParsingIsStrict() {
    let bad: [(Data, String)] = [
        (templateJSON { $0["extra"] = 1 }, "unknown field extra"),
        (templateJSON { $0["format"] = 1 }, "template.format: 2"),
        (templateJSON(editPolicy { $0["version"] = 1 }), "template.policy.version: 2"),
        (templateJSON(version: 0), "version"),
        (templateJSON(version: 10001), "version"),
        (templateJSON { $0["name"] = "../x" }, "template.name"),
        (templateJSON { $0["description"] = "" }, "description"),
        (templateJSON { $0["description"] = "bad\u{1b}[31m" }, "description"),
        (templateJSON { $0["groups"] = [String: Any]() }, "groups"),
        (templateJSON { $0["groups"] = ["chat": [["method": "TRACE", "path": "/x"]]] }, "rule.method"),
        (templateJSON { $0["groups"] = ["chat": [["method": "GET", "path": "/../etc"]]] }, "rule.path"),
        (templateJSON { $0["groups"] = ["chat": [[String: Any]]()] }, "1-32 rules"),
        (templateJSON { $0["defaultGroups"] = ["nope"] }, "defaultGroups"),
        (templateJSON { $0["defaultGroups"] = ["chat", "chat"] }, "defaultGroups"),
        (templateJSON { $0["defaultGroups"] = [String]() }, "defaultGroups"),
        (templateJSON { $0["modelField"] = "a b" }, "modelField"),
        (templateJSON(editPolicy { $0["name"] = "x" }), "name is filled in"),
        (templateJSON(editPolicy { $0["rules"] = [] }), "rules is filled in"),
        (templateJSON(editPolicy { $0["template"] = [:] }), "template is filled in"),
        (templateJSON(editPolicy { $0["keys"] = ["api": "baked-in"] }), "credential is {credential}"),
        (templateJSON(editPolicy { $0["keys"] = ["api": "{credential}", "b": "{credential}"] }), "at most one"),
        (templateJSON(editPolicy { $0["requestHeaders"] = ["authorization"] }), "authorization is on the default deny list"),
        (templateJSON(editPolicy { $0["proxy"] = true }), "unknown field proxy"),
        (Data("[]".utf8), "JSON object"),
    ]
    for (data, expected) in bad {
        #expect(message { _ = try PolicyTemplate.parse(data) }?.contains(expected) == true, "\(expected)")
    }
}

@Test func provenanceIsParsedStrictlyAndIgnoredByEnforcement() throws {
    let template = try PolicyTemplate.parse(templateJSON())
    let rendered = object(try template.render(.init(name: "p", models: ["m"])))
    func parse(_ edit: (inout [String: Any]) -> Void) throws -> BrokerPolicy {
        var root = rendered; edit(&root)
        return try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: root))
    }
    let with = try parse { _ in }
    let without = try parse { $0.removeValue(forKey: "template") }
    #expect(with.template == .init(name: "svc", version: 1, groups: ["chat"]) && without.template == nil)
    #expect(with.rules == without.rules && with.origin == without.origin && with.additions == without.additions
            && with.requestHeaders == without.requestHeaders && with.fieldAllow == without.fieldAllow
            && with.perVM == without.perVM && with.guestEnvironment == without.guestEnvironment)
    let bad: [([String: Any], String)] = [
        (["name": "svc", "version": 1, "groups": ["chat"], "extra": 1], "unknown field extra"),
        (["name": "svc", "version": 0, "groups": ["chat"]], "template.version"),
        (["name": "svc", "version": 1, "groups": ["chat", "chat"]], "template.groups"),
        (["name": "svc", "version": 1, "groups": [String]()], "template.groups"),
        (["name": "../svc", "version": 1, "groups": ["chat"]], "template.name"),
        (["name": "svc", "version": 1], "missing field groups"),
    ]
    for (value, expected) in bad {
        #expect(message { _ = try parse { $0["template"] = value } }?.contains(expected) == true, "\(expected)")
    }
    #expect(message { _ = try parse { $0["template"] = "svc" } }?.contains("template: an object") == true)
}

@Test func upgradeKeepsTheParametersAndShowsTheChange() throws {
    let v1 = try PolicyTemplate.parse(templateJSON(version: 1))
    let v2 = try PolicyTemplate.parse(templateJSON(version: 2, editPolicy { $0["responseHeaders"] = ["content-type", "x-new"] }))
    let stored = try v1.render(.init(name: "p", credential: "c", origin: "https://alt.example", tlsPin: String(repeating: "0f", count: 32),
                                     groups: ["chat", "models"], models: ["m1", "m2"]))
    #expect(try PolicyUpgrade.plan(stored: stored, templates: ["svc": v1]) == .upToDate(template: "svc", version: 1))
    guard case .change(let name, let from, let to, let document, let diff) = try PolicyUpgrade.plan(stored: stored, templates: ["svc": v2])
    else { Issue.record("expected a change"); return }
    #expect(name == "svc" && from == 1 && to == 2)
    let upgraded = try BrokerPolicy.parse(document)
    #expect(upgraded.credentialName == "c" && upgraded.origin.text == "https://alt.example" && upgraded.pinSHA256 != nil)
    #expect(upgraded.fieldAllow == ["model": ["m1", "m2"]] && upgraded.responseHeaders.contains("x-new"))
    #expect(upgraded.template == .init(name: "svc", version: 2, groups: ["chat", "models"]))
    #expect(diff.contains { $0.hasPrefix("+ ") && $0.contains("x-new") })
    #expect(diff.contains { $0.hasPrefix("- ") && $0.contains("\"version\" : 1") })
    #expect(!diff.contains { $0.contains("alt.example") }, "unchanged lines beyond the context are left out")
    #expect(try PolicyUpgrade.plan(stored: document, templates: ["svc": v2]) == .upToDate(template: "svc", version: 2))
    // A policy edited after it was made: the same version, and the edit shows as replaced.
    var edited = object(stored)
    var perVM = edited["perVM"] as! [String: Any]; perVM["requestsPerMinute"] = 7; edited["perVM"] = perVM
    guard case .change(_, 1, 1, _, let editDiff) = try PolicyUpgrade.plan(
        stored: try JSONSerialization.data(withJSONObject: edited), templates: ["svc": v1])
    else { Issue.record("expected the edit to show"); return }
    #expect(editDiff.contains("-     \"requestsPerMinute\" : 7,") && editDiff.contains("+     \"requestsPerMinute\" : 60,"))
}

/// C28F: a version 1 policy made from a template, as an earlier Koala stored
/// it, upgrades to the template's version 2 policy, keeping its credential,
/// service, pin, groups and models; the result is what `create` makes today.
@Test func aVersion1PolicyFromATemplateUpgradesToVersion2() throws {
    let openai = try #require(PolicyTemplate.builtIn["openai"])
    let pin = String(repeating: "0d", count: 32)
    let stored = try JSONSerialization.data(withJSONObject: [
        "version": 1, "name": "fs-openai",
        "upstream": ["origin": "https://127.0.0.1:4443", "tlsPinSHA256": pin],
        "auth": ["scheme": "bearer", "credential": "fs-key"],
        "rules": [["method": "POST", "path": "/v1/chat/completions"]],
        "requestHeaders": ["content-type"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 4096, "contentTypes": ["application/json"], "fieldAllow": ["model": ["hermes-cpu"]]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 64, "timeoutSeconds": 600, "idleSeconds": 120],
        "template": ["name": "openai", "version": 1, "groups": ["chat", "models"]],
    ] as [String: Any])
    guard case .change(let name, 1, 2, let document, let diff) = try PolicyUpgrade.plan(stored: stored, templates: ["openai": openai])
    else { Issue.record("expected a change"); return }
    #expect(name == "openai" && diff.contains { $0.hasPrefix("- ") && $0.contains("\"scheme\" : \"bearer\"") })
    #expect(document == (try openai.render(.init(name: "fs-openai", credential: "fs-key", origin: "https://127.0.0.1:4443",
                                                 tlsPin: pin, groups: ["chat", "models"], models: ["hermes-cpu"]))))
    let upgraded = try BrokerPolicy.parse(document)
    #expect(upgraded.keys == ["api": "fs-key"] && upgraded.fieldAllow == ["model": ["hermes-cpu"]])
    #expect(try PolicyUpgrade.plan(stored: document, templates: ["openai": openai]) == .upToDate(template: "openai", version: 2))
    // Without a template record there is nothing to render from.
    var hand = object(stored); hand.removeValue(forKey: "template")
    #expect(message { _ = try PolicyUpgrade.plan(stored: try JSONSerialization.data(withJSONObject: hand),
                                                  templates: ["openai": openai]) } == "fs-openai was not made from a template")
}

@Test func upgradeRefusesWhatItCannotRenderFaithfully() throws {
    let v1 = try PolicyTemplate.parse(templateJSON(version: 1))
    let v2 = try PolicyTemplate.parse(templateJSON(version: 2))
    let stored = try v1.render(.init(name: "p", groups: ["chat"]))
    var plain = object(stored); plain.removeValue(forKey: "template")
    let cases: [(Data, [String: PolicyTemplate], String)] = [
        (try JSONSerialization.data(withJSONObject: plain), ["svc": v1], "was not made from a template"),
        (stored, ["other": v1], "has no template svc"),
        (try v2.render(.init(name: "p")), ["svc": v1], "newer than this koala's v1"),
        (stored, ["svc": try PolicyTemplate.parse(templateJSON(version: 3) {
            $0["groups"] = ["models": [["method": "GET", "path": "/v1/models"]]]; $0["defaultGroups"] = ["models"]
        })], "no longer has the group chat"),
    ]
    for (data, templates, expected) in cases {
        #expect(message { _ = try PolicyUpgrade.plan(stored: data, templates: templates) }?.contains(expected) == true, "\(expected)")
    }
}

@Test func lineDiffKeepsContextAndMarksChanges() {
    let old = (1...10).map { "line \($0)" }
    var new = old; new[4] = "line five"; new.append("line 11")
    let diff = PolicyUpgrade.lineDiff(old, new)
    #expect(diff == ["  line 3", "  line 4", "- line 5", "+ line five", "  line 6", "  line 7", "  …",
                     "  line 9", "  line 10", "+ line 11"])
    #expect(PolicyUpgrade.lineDiff(old, old).isEmpty)
}

@Test func inspectDescribesAPolicyInWords() throws {
    let openai = try #require(PolicyTemplate.builtIn["openai"])
    let policy = try BrokerPolicy.parse(try openai.render(.init(name: "hermes-openai", models: ["gpt-4.1-mini"])))
    let entries = policy.describe()
    let text = entries.flatMap { entry in entry.lines.enumerated().map { "  \($0.offset == 0 ? entry.label : "")\t\($0.element)" } }
    print("hermes-openai\n" + text.joined(separator: "\n"))
    let byLabel = Dictionary(uniqueKeysWithValues: entries.map { ($0.label, $0.lines) })
    #expect(byLabel["template"] == ["openai v2 (groups: chat, models)"])
    #expect(byLabel["service"] == ["https://api.openai.com"])
    #expect(byLabel["key"] == ["api: credential hermes-openai"])
    #expect(byLabel["adds"] == ["header authorization: Bearer <key api>"])
    #expect(byLabel["allows"] == ["POST /v1/chat/completions", "GET  /v1/models", "GET  /v1/models/{model}"])
    #expect(byLabel["models"] == ["gpt-4.1-mini"])
    #expect(byLabel["per VM"]?.first == "60 requests a minute, 4 at a time")
    #expect(byLabel["in the VM"] == ["OPENAI_API_KEY=koala-brokered", "OPENAI_BASE_URL=http://{grant}.broker.koala.internal/v1"])
    #expect(byLabel["headers"]?.allSatisfy { $0.count <= 87 } == true)
    // A hand-written policy with a key in a header, path parameters, a query and a pin.
    let hand = try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
        "version": 2, "name": "gh", "upstream": ["origin": "https://api.github.com", "tlsPinSHA256": String(repeating: "a", count: 64)],
        "keys": ["token": "gh"], "add": [["header": "x-token", "value": "{key:token}"]],
        "rules": [["method": "GET", "path": "/repos/{owner}/{repo}", "params": ["owner": ["acme", "zeta"]], "query": ["page", "per_page"]]],
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 1, "contentTypes": ["application/json"], "fieldAllow": ["tier": ["free"]]],
        "perVM": ["requestsPerMinute": 1, "concurrency": 1, "responseMiB": 1, "timeoutSeconds": 1, "idleSeconds": 1],
    ] as [String: Any]))
    let handLabels = Dictionary(uniqueKeysWithValues: hand.describe().map { ($0.label, $0.lines) })
    #expect(handLabels["template"] == ["none (written by hand)"])
    #expect(handLabels["service"] == ["https://api.github.com, only with its pinned certificate"])
    #expect(handLabels["key"] == ["token: credential gh"] && handLabels["adds"] == ["header x-token: <key token>"])
    #expect(handLabels["allows"] == ["GET /repos/{owner}/{repo}  ({owner}: acme, zeta)  ?page&per_page"])
    #expect(handLabels["tier only"] == ["free"] && handLabels["in the VM"] == nil)
}

// C29: inspect's lines fit beside the label (87 of 100 columns), and nothing is lost.
@Test func inspectLinesFitBesideTheirLabel() throws {
    for (name, template) in PolicyTemplate.builtIn {
        var parameters = PolicyTemplate.Parameters(name: "p", groups: template.groups,
                                                   models: template.modelField == nil ? [] : ["m"])
        if !template.options.isEmpty {
            parameters.appId = "1"; parameters.installationId = 2; parameters.owners = ["acme"]; parameters.repositories = ["web"]
        }
        let policy = try BrokerPolicy.parse(try template.render(parameters))
        for entry in policy.describe() {
            #expect(entry.lines.allSatisfy { $0.count <= 87 }, "\(name) \(entry.label): \(entry.lines)")
        }
    }
    // The #359 case: a GitHub rule with parameters and a long query list.
    let query = ["assignee", "creator", "direction", "labels", "mentioned", "milestone", "page", "per_page",
                 "since", "sort", "state", "type"]
    let github = try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
        "version": 2, "name": "gh", "upstream": ["origin": "https://api.github.com"],
        "rules": [["method": "GET", "path": "/repos/{owner}/{repo}/issues",
                   "params": ["owner": ["acme"], "repo": ["web"]], "query": query]],
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 10240, "contentTypes": ["application/json", "application/x-www-form-urlencoded", "multipart/form-data"]],
        "perVM": ["requestsPerMinute": 1, "concurrency": 1, "responseMiB": 1, "timeoutSeconds": 1, "idleSeconds": 1],
    ] as [String: Any]))
    let labels = Dictionary(uniqueKeysWithValues: github.describe().map { ($0.label, $0.lines) })
    #expect(labels["allows"] == [
        "GET /repos/{owner}/{repo}/issues  ({owner}: acme; {repo}: web)  ?assignee&creator&",
        "  direction&labels&mentioned&milestone&page&per_page&since&sort&state&type",
    ])
    #expect(labels["body"] == ["up to 10 MiB of application/json, application/x-www-form-urlencoded,", "  multipart/form-data"])
    // A key in a path reads as it does in "adds".
    let telegram = try #require(PolicyTemplate.builtIn["telegram"])
    let bot = try BrokerPolicy.parse(try telegram.render(.init(name: "tg", groups: ["messages"])))
    let allows = Dictionary(uniqueKeysWithValues: bot.describe().map { ($0.label, $0.lines) })["allows"] ?? []
    #expect(allows.contains { $0.contains("/bot<key bot>/") } && !allows.contains { $0.contains("{key:") }, "\(allows)")
}

// W14: the agent VM templates' policies are requests for these templates.
@Test func vmTemplatePoliciesRenderAndHermesIsTheGuidesPolicy() throws {
    for template in VMTemplate.builtIn.values {
        for request in try template.render(vm: "check", settings: []).policies {
            let policyTemplate = try #require(PolicyTemplate.builtIn[request.template], "\(template.name): \(request.template)")
            _ = try BrokerPolicy.parse(try policyTemplate.render(.init(
                name: request.name, credential: request.credential, origin: request.origin, tlsPin: request.tlsPin,
                groups: request.groups, models: request.models)))
        }
    }
    // The guide's step: koala policy create hermes-openai --template openai --model gpt-4.1-mini
    let hermes = try #require(VMTemplate.builtIn["hermes"])
    let request = try #require(try hermes.render(vm: "hermes", settings: []).policies.first)
    let openai = try #require(PolicyTemplate.builtIn["openai"])
    let fromTemplate = try openai.render(.init(name: request.name, credential: request.credential, origin: request.origin,
                                               tlsPin: request.tlsPin, groups: request.groups, models: request.models))
    #expect(fromTemplate == (try openai.render(.init(name: "hermes-openai", models: ["gpt-4.1-mini"]))))
}

// W14: the guide's example template's policies render too.
@Test func theGuidesTemplateFilesPoliciesRender() throws {
    let guide = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("docs/user-guide")
    for (page, settings) in [("templates.md", [("port", "9000")])] {
        let text = try String(contentsOf: guide.appendingPathComponent(page), encoding: .utf8)
        let block = try #require(text.components(separatedBy: "```json\n").dropFirst().first?.components(separatedBy: "\n```").first)
        let rendered = try VMTemplate.parse(Data(block.utf8)).render(vm: "agent", settings: settings, source: "file")
        #expect(!rendered.policies.isEmpty, "\(page)")
        for request in rendered.policies {
            let template = try #require(PolicyTemplate.builtIn[request.template])
            _ = try BrokerPolicy.parse(try template.render(.init(
                name: request.name, credential: request.credential, origin: request.origin, tlsPin: request.tlsPin,
                groups: request.groups, models: request.models)))
        }
    }
}
