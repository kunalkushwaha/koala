import Foundation
@testable import KoalaBroker
import Testing

// C28A: policy version 2: keys and what the broker adds, header allow and
// deny, plain http by flag, limits as bounds; and that v1 converts to v2
// without changing what is enforced.

private func v2(_ edit: (inout [String: Any]) -> Void = { _ in }) -> Data {
    var root: [String: Any] = [
        "version": 2, "name": "azure",
        "upstream": ["origin": "https://acme.openai.azure.com/openai"],
        "keys": ["main": "azure-key"],
        "add": [["header": "api-key", "value": "{key:main}"], ["query": "api-version", "value": "2024-10-21"]],
        "rules": [["method": "POST", "path": "/deployments/{deployment}/chat/completions",
                   "params": ["deployment": ["gpt-4-1-mini"]]]],
        "requestHeaders": ["content-type", "accept"],
        "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ]
    edit(&root)
    return try! JSONSerialization.data(withJSONObject: root)
}

private func refusal(_ data: Data) -> String? {
    do { _ = try BrokerPolicy.parse(data); return nil } catch let error as PolicyError { return error.description } catch {
        return "\(error)"
    }
}

@Test func aVersion2PolicySaysWhereItsKeysGo() throws {
    let policy = try BrokerPolicy.parse(v2())
    #expect(policy.version == 2 && policy.scheme == .configured)
    #expect(policy.keys == ["main": "azure-key"] && policy.credentialNames == ["azure-key"] && policy.credentialName == "azure-key")
    #expect(policy.additions == [
        .init(place: .header("api-key"), value: [.key("main")]),
        .init(place: .query("api-version"), value: [.literal("2024-10-21")]),
    ])
    #expect(policy.origin.text == "https://acme.openai.azure.com/openai")
    #expect(policy.warnings.isEmpty)
    // Two keys, base64, a key in the path.
    let two = try BrokerPolicy.parse(v2 {
        $0["keys"] = ["user": "svc-user", "bot": "tg-bot"]
        $0["add"] = [["header": "authorization", "value": "Basic {key:user|base64}"], ["header": "x-title", "value": "koala"]]
        $0["rules"] = [["method": "GET", "path": "/bot{key:bot}/getMe"]]
    })
    #expect(two.credentialNames == ["svc-user", "tg-bot"] && two.credentialName == nil)
    #expect(two.additions[0].value == [.literal("Basic "), .keyBase64("user")])
    #expect(two.rules[0].segments == [.credential(prefix: "bot", key: "bot"), .literal("getMe")])
    let keys: [String: [UInt8]] = ["user": Array("me:pw".utf8), "bot": Array("123:abc".utf8)]
    #expect(two.additions[0].render(keys).map { String(decoding: $0, as: UTF8.self) } == "Basic bWU6cHc=")
    #expect(two.additions[0].render([:]) == nil, "a missing key is never sent as empty")
}

@Test func version2RefusesWhatWouldLeakAKeyOrLetTheVMSetIt() {
    let cases: [(Data, String)] = [
        // Rule 2: never a key over plain http to another host.
        (v2 { $0["upstream"] = ["origin": "http://192.168.1.20:11434", "plainHTTP": true] }, "never sent over plain http"),
        (v2 { $0["upstream"] = ["origin": "http://192.168.1.20:11434"]; $0.removeValue(forKey: "keys");
              $0["add"] = [["query": "api-version", "value": "1"]] }, "needs \"plainHTTP\": true"),
        (v2 { $0["upstream"] = ["origin": "https://a.example", "plainHTTP": true] }, "only for an http:// origin"),
        (v2 { $0["upstream"] = ["origin": "https://a.example", "plainHTTP": "yes"] }, "true or false"),
        // Rule 1: a key only where the file puts it, never one the VM sets.
        (v2 { $0["requestHeaders"] = ["content-type", "api-key"] }, "set by add"),
        (v2 { $0["rules"] = [["method": "GET", "path": "/models", "query": ["api-version"]]] }, "lets the VM set api-version"),
        (v2 { $0["add"] = [["header": "api-key", "value": "{key:other}"]] }, "{key:other} is not in keys"),
        (v2 { $0["rules"] = [["method": "GET", "path": "/bot{key:nope}/getMe"]] }, "{key:nope}"),
        (v2 { $0["keys"] = ["main": "azure-key", "spare": "x"] }, "keys.spare: not used"),
        (v2 { $0["add"] = [["header": "api-key", "value": "{key:main}"], ["header": "api-key", "value": "x"]] }, "twice"),
        // Values: only the two placeholders, printable, no header injection.
        (v2 { $0["add"] = [["header": "api-key", "value": "{env:HOME}"]] }, "unknown {env:HOME}"),
        (v2 { $0["add"] = [["header": "api-key", "value": "{key:main"]] }, "stray brace"),
        (v2 { $0["add"] = [["header": "api-key", "value": "x}{key:main}"]] }, "stray brace"),
        (v2 { $0["add"] = [["header": "api-key", "value": "{key:main}\r\nx-evil: 1"]] }, "printable ASCII"),
        (v2 { $0["add"] = [["header": "api-key", "value": ""]] }, "1-512"),
        // HTTP's framing stays the broker's.
        (v2 { $0["add"] = [["header": "content-length", "value": "{key:main}"]] }, "framing"),
        (v2 { $0["add"] = [["header": "host", "value": "{key:main}"]] }, "framing"),
        (v2 { $0["add"] = [["header": "accept-encoding", "value": "{key:main}"]] }, "framing"),
        (v2 { $0["requestHeaders"] = ["host"] }, "can never be listed"),
        (v2 { $0["requestHeaders"] = ["transfer-encoding"] }, "can never be listed"),
        (v2 { $0["responseHeaders"] = ["content-length"] }, "can never be listed"),
        // Denied unless the file's own deny list drops it.
        (v2 { $0["requestHeaders"] = ["cookie"] }, "cookie is denied"),
        (v2 { $0["requestHeaders"] = ["x-forwarded-for"] }, "denied (x-forwarded-*)"),
        (v2 { $0["responseHeaders"] = ["set-cookie"] }, "set-cookie is denied"),
        // v1's spelling of a path key is refused in v2.
        (v2 { $0["rules"] = [["method": "GET", "path": "/bot{credential}/getMe"]] }, "PREFIX{key:NAME}"),
        // Not in this step (C28B-D): unknown fields, refused whole.
        (v2 { $0["mint"] = [:] }, "unknown field mint"),
        (v2 { $0["rules"] = [["method": "GET", "path": "/x", "protocol": "websocket"]] }, "unknown field protocol"),
        (v2 { $0["version"] = 3 }, "version: 1 or 2"),
    ]
    for (data, expected) in cases {
        let message = refusal(data)
        #expect(message?.contains(expected) == true, "expected \(expected), got \(message ?? "accepted")")
    }
}

@Test func version2HeadersAreTheFilesToAllowAndDeny() throws {
    // The file's own deny list replaces the defaults; framing stays out.
    let cookies = try BrokerPolicy.parse(v2 {
        $0["requestHeaders"] = ["allow": ["cookie", "content-type"], "deny": ["x-secret-*"]]
        $0["responseHeaders"] = ["allow": ["set-cookie", "location"], "deny": []]
    })
    #expect(cookies.requestHeaders == ["cookie", "content-type"] && cookies.responseHeaders == ["set-cookie", "location"])
    #expect(refusal(v2 { $0["requestHeaders"] = ["allow": ["x-secret-token"], "deny": ["x-secret-*"]] })?
        .contains("denied (x-secret-*)") == true)
    #expect(refusal(v2 { $0["requestHeaders"] = ["allow": ["x"], "deny": ["Bad Name"]] })?.contains("deny") == true)
    #expect(refusal(v2 { $0["requestHeaders"] = ["allow": ["host"], "deny": []] })?.contains("can never be listed") == true)
    // Even with no deny list, the VM can't send a header the broker adds.
    #expect(refusal(v2 { $0["requestHeaders"] = ["allow": ["api-key"], "deny": []] })?.contains("set by add") == true)
}

@Test func plainHTTPWithoutAKeyGoesWhereTheFileSays() throws {
    let lan = try BrokerPolicy.parse(v2 {
        $0["upstream"] = ["origin": "http://192.168.1.20:11434", "plainHTTP": true]
        $0.removeValue(forKey: "keys")
        $0["add"] = [["header": "x-title", "value": "koala"]]
    })
    #expect(lan.plainHTTP && lan.scheme == .none && lan.keys.isEmpty && lan.origin.text == "http://192.168.1.20:11434")
    // Loopback http needs no flag and may carry a key (C27's rule).
    let local = try BrokerPolicy.parse(v2 { $0["upstream"] = ["origin": "http://127.0.0.1:11434"] })
    #expect(!local.plainHTTP && local.keys == ["main": "azure-key"])
}

@Test func limitsAboveV1sRangesWarnInVersion2AndStayRefusedInVersion1() throws {
    let long = try BrokerPolicy.parse(v2 {
        $0["perVM"] = ["requestsPerMinute": 60, "concurrency": 128, "responseMiB": 8, "timeoutSeconds": 7200, "idleSeconds": 10]
    })
    #expect(long.perVM.timeoutSeconds == 7200 && long.perVM.concurrency == 128)
    #expect(long.warnings == ["perVM.concurrency 128 is above the usual 64", "perVM.timeoutSeconds 7200 is above the usual 3600"])
    #expect(long.describe().contains { $0.label == "warnings" })
    #expect(refusal(v2 {
        $0["perVM"] = ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 604_801, "idleSeconds": 10]
    })?.contains("out of range") == true)
    var v1 = try JSONSerialization.jsonObject(with: v2()) as! [String: Any]
    v1["version"] = 1; v1.removeValue(forKey: "keys"); v1.removeValue(forKey: "add")
    v1["upstream"] = ["origin": "https://a.example"]; v1["auth"] = ["scheme": "none"]
    v1["perVM"] = ["requestsPerMinute": 60, "concurrency": 128, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10]
    #expect(refusal(try JSONSerialization.data(withJSONObject: v1))?.contains("perVM.concurrency: out of range") == true)
}

@Test func everyV1PolicyConvertsToVersion2WithTheSameEnforcement() throws {
    // The built-in templates, each rendered (GitHub App aside: C28B).
    var policies: [BrokerPolicy] = []
    for (name, template) in PolicyTemplate.builtIn.sorted(by: { $0.key < $1.key }) where template.scheme != "github-app" {
        let rendered = try template.render(.init(name: name, groups: template.groups,
                                                 models: template.modelField == nil ? [] : ["m-1"]))
        policies.append(try BrokerPolicy.parse(rendered))
    }
    // Each v1 scheme, a pin, a path prefix, a keyless local server.
    let schemes: [[String: Any]] = [
        ["scheme": "bearer", "credential": "c1"], ["scheme": "basic", "credential": "c1"],
        ["scheme": "header", "credential": "c1", "header": "x-api-key"], ["scheme": "query", "credential": "c1", "query": "key"],
        ["scheme": "authorization", "credential": "c1", "type": "Bot"],
    ]
    for auth in schemes {
        policies.append(try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
            "version": 1, "name": "p", "upstream": ["origin": "https://h.example/api", "tlsPinSHA256": String(repeating: "ab", count: 32)],
            "auth": auth, "rules": [["method": "GET", "path": "/v1/models/{model}", "params": ["model": ["a", "b"]], "query": ["page"]]],
            "requestHeaders": ["accept", "accept-encoding"], "responseHeaders": ["content-type"],
            "body": ["maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": ["model": ["a"]]],
            "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
            "guestEnvironment": ["X": "y"],
        ] as [String: Any])))
    }
    #expect(policies.count >= 10)
    for policy in policies {
        let converted = try BrokerPolicy.parse(try policy.v2Document())
        #expect(converted.version == 2)
        #expect(converted.enforcesSameAs(policy), "\(policy.name) \(policy.scheme)")
        // Converting again changes nothing.
        #expect(try converted.v2Document() == policy.v2Document())
    }
    let telegram = try #require(policies.first { $0.rules.contains { $0.path.contains("{credential}") } })
    #expect(try BrokerPolicy.parse(try telegram.v2Document()).rules.contains { $0.path.contains("{key:main}") })
}

@Test func aGitHubAppPolicyStaysVersion1ForNow() throws {
    let github = try #require(PolicyTemplate.builtIn["github"])
    let policy = try BrokerPolicy.parse(try github.render(.init(name: "gh", appId: "1", installationId: 2,
                                                                owners: ["acme"], repositories: ["web"])))
    #expect(throws: PolicyError.self) { _ = try policy.v2Document() }
}

@Test func theDescriptionShowsWhatIsAddedNeverAKey() throws {
    let lines = try BrokerPolicy.parse(v2()).describe()
    let adds = try #require(lines.first { $0.label == "adds" }).lines
    #expect(adds == ["header api-key: <key main>", "query parameter api-version: 2024-10-21"])
    #expect(lines.first { $0.label == "key" }?.lines == ["main: credential azure-key"])
    let test = try BrokerPolicy.parse(v2()).test(method: "POST", target: "/deployments/gpt-4-1-mini/chat/completions", fields: [])
    #expect(test.allowed && test.sentTo?.hasSuffix("/openai/deployments/gpt-4-1-mini/chat/completions?api-version=2024-10-21") == true,
            "\(test.sentTo ?? "-")")
}
