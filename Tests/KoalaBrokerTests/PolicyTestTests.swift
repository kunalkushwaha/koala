import Foundation
@testable import KoalaBroker
import Testing

// B01F1: `koala policy test`. The verdict must be the broker's own (`match`
// then `checkBody`) for every request; the explanations and the view are
// tested exactly.

private func policy(_ edit: (inout [String: Any]) -> Void = { _ in }) throws -> BrokerPolicy {
    var document: [String: Any] = [
        "version": 2, "name": "hand", "upstream": ["origin": "https://api.example.com"],
        "keys": ["api": "hand"], "add": [["header": "authorization", "value": "Bearer {key:api}"]],
        "rules": [["method": "POST", "path": "/v1/chat"],
                  ["method": "GET", "path": "/v1/models/{model}", "params": ["model": ["m-1", "m-2"]]],
                  ["method": "GET", "path": "/v1/items", "query": ["limit", "after"]]],
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": ["model": ["m-1"]]],
        "perVM": ["requestsPerMinute": 10, "concurrency": 2, "responseMiB": 1, "timeoutSeconds": 30, "idleSeconds": 10],
    ]
    edit(&document)
    return try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: document))
}

/// Every built-in template with all its groups (and a model pin where it has one).
private func templatePolicies() throws -> [BrokerPolicy] {
    try PolicyTemplate.builtIn.keys.sorted().map { name in
        let template = PolicyTemplate.builtIn[name]!
        let models = template.modelField == nil ? [] : ["model-a"]
        let options = Set(template.options.map(\.name))
        return try BrokerPolicy.parse(try template.render(.init(
            name: "t-\(name)", groups: template.groups, models: models,
            appId: options.contains("app-id") ? "123456" : nil,
            installationId: options.contains("installation-id") ? 789 : nil)))
    }
}

/// The broker's own verdict, as `BrokerEngine.handle` reaches it.
private func brokerVerdict(_ policy: BrokerPolicy, _ method: String, _ target: String,
                           _ fields: [(name: String, value: String)]) -> Refusal? {
    var body: [UInt8] = [], contentType: String?
    if !fields.isEmpty {
        body = Array(try! JSONSerialization.data(withJSONObject: Dictionary(fields.map { ($0.name, $0.value) },
                                                                            uniquingKeysWith: { $1 }),
                                                 options: [.sortedKeys]))
        contentType = "application/json"
    }
    do {
        _ = try policy.match(method: method, target: target, headers: [])
        try policy.checkBody(body, contentType: contentType)
        return nil
    } catch let refusal as Refusal { return refusal } catch { return Refusal(400, "bad_request") }
}

@Test func theVerdictIsTheBrokersForEveryTemplateAndRequest() throws {
    let hostile = ["/", "//", "/v1//models", "/v1/./models", "/v1/../admin", "/v1/%2e%2e/admin", "/v1%2Fmodels",
                   "/v1%5cmodels", "/v1/models#x", "/v1/models\\x", "/v1/mödels", "/v1/models?limit=%zz",
                   "/v1/models?limit=a b", "/v1/models?=1", "/" + String(repeating: "a", count: 2100), "v1/models",
                   "/app", "/installation/repositories", "/repos/o/r/../../app"]
    var cases = 0
    for policy in try templatePolicies() + [try policy()] {
        var targets = hostile
        for rule in policy.rules {
            // Each rule's path with every parameter filled, allowed or not.
            for fill in ["x", "m-1", "model-a", "bot123:abc"] {
                let path = rule.segments.map { segment -> String in
                    switch segment {
                    case .literal(let text): text
                    case .parameter, .tail: fill
                    case .credential(let prefix, _): prefix + "placeholder"
                    }
                }.joined(separator: "/")
                targets += ["/" + path, "/" + path + "?limit=5", "/" + path + "?" + (rule.query.first ?? "q") + "=1"]
            }
        }
        for target in targets {
            for method in ["GET", "POST", "PUT", "DELETE"] {
                for fields in [[], [("model", "model-a")], [("model", "m-1")], [("model", "nope"), ("extra", "1")]] {
                    let expected = brokerVerdict(policy, method, target, fields)
                    let result = policy.test(method: method, target: target, fields: fields)
                    #expect(result.allowed == (expected == nil) && result.refusal == expected,
                            "\(policy.name) \(method) \(target) \(fields)")
                    #expect(result.allowed == (result.reason == nil) && result.allowed == (result.rule != nil))
                    cases += 1
                }
            }
        }
    }
    #expect(cases > 5000)
}

@Test func eachRefusalSaysWhyAndWhatIsAllowed() throws {
    let hand = try policy()
    func why(_ method: String, _ target: String, _ fields: [(name: String, value: String)] = []) -> String? {
        hand.test(method: method, target: target, fields: fields).reason
    }
    #expect(why("POST", "/v1/embeddings") == "no rule allows POST /v1/embeddings")
    #expect(why("PUT", "/v1/chat") == "no rule allows PUT /v1/chat; this path is allowed with POST")
    #expect(why("GET", "/v1/models/m-9") == "model m-9 isn't allowed in GET /v1/models/{model}; allowed: m-1, m-2")
    #expect(why("GET", "/v1/items?limit=5&order=asc")
            == "query parameter order isn't allowed by rule 3 (GET /v1/items); allowed: after, limit")
    #expect(why("GET", "/v1/models/m-1?x=1")
            == "query parameter x isn't allowed by rule 2 (GET /v1/models/{model}); it allows no query parameters")
    #expect(why("GET", "/v1/items?limit=%zz")?.hasPrefix("a query value has characters the broker refuses") == true)
    #expect(why("POST", "/v1/chat", [("model", "m-2")]) == "model m-2 isn't allowed; allowed: m-1")
    #expect(why("GET", "/v1/../items") == "the path has an empty, . or .. segment; the broker refuses it rather than normalise it")
    #expect(why("GET", "/v1/%2E%2E/items")?.hasPrefix("the path has an encoded / or \\") == true)
    #expect(why("GET", "v1/items") == "the target must start with / and be printable ASCII without spaces, at most 2048 bytes")
    let form = try policy { $0["body"] = ["maxKiB": 64, "contentTypes": ["application/x-www-form-urlencoded"]] }
    #expect(form.test(method: "POST", target: "/v1/chat", fields: [("a", "b")]).reason
            == "the policy accepts only application/x-www-form-urlencoded bodies; --field and --model send application/json")
    let github = try #require(try templatePolicies().first { !$0.mints.isEmpty })
    #expect(github.test(method: "POST", target: "/app/installations/1/access_tokens", fields: []).reason
            == "a GitHub App's own endpoints (/app, /installation) are never allowed to a VM")
}

@Test func whereItWouldBeSentNeverHoldsTheKey() throws {
    let hand = try policy()
    #expect(hand.test(method: "GET", target: "/v1/items?limit=5", fields: []).sentTo == "https://api.example.com/v1/items?limit=5")
    let telegram = try BrokerPolicy.parse(try #require(PolicyTemplate.builtIn["telegram"]).render(.init(name: "tg")))
    let rule = try #require(telegram.rules.first { $0.method == "POST" })
    let target = rule.path.replacingOccurrences(of: "{key:bot}", with: "TOKEN")
    let sent = telegram.test(method: "POST", target: target, fields: []).sentTo
    #expect(sent?.contains("bot{key:bot}") == true && sent?.contains("TOKEN") == false, "\(sent ?? "-")")
    let query = try policy { $0["add"] = [["query": "key", "value": "{key:api}"]] }
    #expect(query.test(method: "GET", target: "/v1/items?limit=5", fields: []).sentTo
            == "https://api.example.com/v1/items?limit=5&key={key:api}")
}

@Test func theViewIsLabelledAndFitsTheTerminal() throws {
    let hand = try policy()
    let allowed = hand.test(method: "POST", target: "/v1/chat", fields: [("model", "m-1")])
    #expect(allowed.title(policy: "hand", method: "POST", target: "/v1/chat") == "POST /v1/chat: allowed by hand")
    #expect(allowed.entries(policy: hand).map { "\($0.label)|\($0.lines.joined(separator: "/"))" } == [
        "rule|1, POST /v1/chat",
        "sent to|https://api.example.com/v1/chat",
        "fields|model m-1: allowed",
        "not tested|the VM's grant, rate limits, the key and the service's answer; nothing was sent",
    ])
    let unpinned = hand.test(method: "POST", target: "/v1/chat", fields: [])
    #expect(unpinned.entries(policy: hand).first { $0.label == "fields" }?.lines == ["model not given: add --model to test its pin"])
    #expect(hand.test(method: "GET", target: "/v1/items", fields: []).fields.isEmpty, "no pin hint for a GET")

    let refused = hand.test(method: "POST", target: "/v1/embeddings", fields: [])
    #expect(refused.title(policy: "hand", method: "POST", target: "/v1/embeddings")
            == "POST /v1/embeddings: refused by hand (403 not_allowed)")
    #expect(refused.entries(policy: hand, state: "disabled: the broker refuses every request until koala policy enable hand")
        .map { "\($0.label)|\($0.lines.joined(separator: "/"))" } == [
        "state|disabled: the broker refuses every request until koala policy enable hand",
        "why|no rule allows POST /v1/embeddings",
        "rules|POST /v1/chat/GET  /v1/models/{model}/GET  /v1/items",
        "not tested|the VM's grant, rate limits, the key and the service's answer; nothing was sent",
    ])
    // InspectRenderer puts a line at column 13; long reasons wrap to fit 100.
    let long = try policy { $0["body"] = ["maxKiB": 64, "contentTypes": ["application/json"],
                                          "fieldAllow": ["model": (1...20).map { "a-very-long-model-name-\($0)" }]] }
    let lines = long.test(method: "POST", target: "/v1/chat", fields: [("model", "x")]).entries(policy: long).flatMap(\.lines)
    #expect(lines.count > 4 && lines.allSatisfy { 13 + $0.count <= 100 }, "\(lines)")

    for template in try templatePolicies() {
        let view = template.test(method: "PATCH", target: "/nowhere", fields: []).entries(policy: template)
        #expect(view.flatMap(\.lines).allSatisfy { 13 + $0.count <= 100 }, "\(template.name)")
    }

    let json = refused.json(policy: "hand", method: "POST", target: "/v1/embeddings")
    #expect(json["allowed"] as? Bool == false && json["status"] as? Int == 403 && json["code"] as? String == "not_allowed")
    #expect(json["reason"] as? String == "no rule allows POST /v1/embeddings" && json["rule"] == nil)
    let yes = allowed.json(policy: "hand", method: "POST", target: "/v1/chat")
    #expect((yes["rule"] as? [String: Any])?["index"] as? Int == 1 && yes["sentTo"] as? String == "https://api.example.com/v1/chat")
    #expect(yes["fields"] as? [String] == ["model m-1: allowed"] && yes["code"] == nil)
}
