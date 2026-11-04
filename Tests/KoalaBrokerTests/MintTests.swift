import Foundation
@testable import KoalaBroker
import Testing

// C28B: `mint` in a v2 policy: the token request, its answer and reserved
// paths come from the file; the code keeps rule 1 (a minter's key is never
// sent, the VM can't mint) and minting only over https. v1 `github-app`
// policies mean the same minter.

nonisolated(unsafe) private let githubMint: [String: Any] = [
    "kind": "github-app", "key": "app", "appId": "123456", "installationId": 789,
    "repositories": ["web"], "permissions": ["contents": "read"],
    "request": ["method": "POST", "path": "/app/installations/{installationId}/access_tokens",
                "headers": ["accept": "application/vnd.github+json", "x-github-api-version": "2022-11-28"]],
    "answer": ["status": 201, "token": "token", "expiresAt": "expires_at"],
    "reserved": ["/app", "/installation"],
]

private func v2(_ edit: (inout [String: Any]) -> Void = { _ in }) -> Data {
    var root: [String: Any] = [
        "version": 2, "name": "gh",
        "upstream": ["origin": "https://api.github.com"],
        "keys": ["app": "gh-app-key"],
        "mint": ["gh": githubMint],
        "add": [["header": "authorization", "value": "Bearer {mint:gh}"]],
        "rules": [["method": "GET", "path": "/repos/{owner}/{repo}", "params": ["owner": ["acme"], "repo": ["web"]]]],
        "requestHeaders": ["accept"],
        "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ]
    edit(&root)
    return try! JSONSerialization.data(withJSONObject: root)
}

private func editMint(_ edit: @escaping (inout [String: Any]) -> Void) -> Data {
    v2 { root in
        var mint = githubMint
        edit(&mint)
        root["mint"] = ["gh": mint]
    }
}

private func refusal(_ data: Data) -> String? {
    do { _ = try BrokerPolicy.parse(data); return nil } catch let error as PolicyError { return error.description } catch {
        return "\(error)"
    }
}

nonisolated(unsafe) private let v1GitHub: [String: Any] = [
    "version": 1, "name": "gh", "upstream": ["origin": "https://api.github.com"],
    "auth": ["scheme": "github-app", "credential": "gh-app-key", "appId": "123456", "installationId": 789,
             "repositories": ["web"], "permissions": ["contents": "read"]],
    "rules": [["method": "GET", "path": "/repos/{owner}/{repo}", "params": ["owner": ["acme"], "repo": ["web"]]]],
    "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
    "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
    "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
]

@Test func aVersion2MinterIsConfiguredByItsPolicy() throws {
    let policy = try BrokerPolicy.parse(v2())
    let minter = try #require(policy.mints["gh"])
    #expect(minter.key == "app" && minter.method == "POST" && minter.path == "/app/installations/789/access_tokens")
    #expect(minter.headers == ["accept": "application/vnd.github+json", "x-github-api-version": "2022-11-28"])
    #expect(minter.status == 201 && minter.tokenField == "token" && minter.expiresField == "expires_at")
    #expect(minter.kind == .githubApp(.init(appId: "123456", installationId: 789, repositories: ["web"],
                                            permissions: ["contents": "read"])))
    #expect(policy.additions == [.init(place: .header("authorization"), value: [.literal("Bearer "), .mint("gh")])])
    #expect(policy.credentialNames == ["gh-app-key"])
    // The token goes where add puts it; the key behind it is never rendered.
    let keys: [String: [UInt8]] = ["app": Array("private".utf8), mintedKey("gh"): Array("ghs_token".utf8)]
    #expect(policy.additions[0].render(keys).map { String(decoding: $0, as: UTF8.self) } == "Bearer ghs_token")
    #expect(policy.additions[0].render(["app": Array("private".utf8)]) == nil, "no token, nothing sent")

    // Another service's shape: its own path, answer fields, no reserved paths.
    let other = try BrokerPolicy.parse(editMint {
        $0["request"] = ["method": "POST", "path": "/api/v3/app/installations/{installationId}/access_tokens"]
        $0["answer"] = ["status": 200, "token": "access_token", "expiresAt": "expiry"]
        $0.removeValue(forKey: "reserved")
    })
    let configured = try #require(other.mints["gh"])
    #expect(configured.path == "/api/v3/app/installations/789/access_tokens" && configured.headers.isEmpty)
    #expect(configured.status == 200 && configured.tokenField == "access_token" && configured.reserved.isEmpty)
}

@Test func mintRefusesWhatWouldSendItsKeyOrLetTheVMMint() {
    let cases: [(Data, String)] = [
        // Rule 1: the key a minter signs with is never sent.
        (v2 { $0["add"] = [["header": "authorization", "value": "Bearer {mint:gh}"], ["header": "x-key", "value": "{key:app}"]] },
         "signs a minter's requests and is never sent"),
        (v2 { $0["rules"] = [["method": "GET", "path": "/k{key:app}/x"]] }, "signs a minter's requests"),
        // Rule 1: the VM can't mint, nor reach the reserved paths.
        (v2 { $0["rules"] = [["method": "POST", "path": "/app/installations/789/access_tokens"]] }, "GitHub App's own endpoint"),
        (v2 { $0["rules"] = [["method": "GET", "path": "/App/hook/config"]] }, "GitHub App's own endpoint"),
        (v2 { $0["rules"] = [["method": "GET", "path": "/{area}/x", "params": ["area": ["installation", "repos"]]]] },
         "GitHub App's own endpoint"),
        (v2 {
            var mint = githubMint
            mint["reserved"] = []
            mint["request"] = ["method": "POST", "path": "/mint/{installationId}"]
            $0["mint"] = ["gh": mint]
            $0["rules"] = [["method": "POST", "path": "/mint/789"]]
        }, "/mint/789 is the GitHub App's own endpoint"),
        // Minting signs with a key: https only.
        (v2 { $0["upstream"] = ["origin": "http://localhost:8080"] }, "mint: needs an https origin"),
        // The minter's own headers stay its own.
        (editMint { $0["request"] = ["method": "POST", "path": "/t", "headers": ["authorization": "Bearer x"]] },
         "headers.authorization: a lowercase name the minter doesn't set"),
        (editMint { $0["request"] = ["method": "POST", "path": "/t", "headers": ["host": "evil.example"]] }, "headers.host"),
        (editMint { $0["request"] = ["method": "POST", "path": "/t/{owner}"] }, "only {installationId} and {appId}"),
        (editMint { $0["request"] = ["method": "POST", "path": "/t/../x"] }, "request.path"),
        (editMint { $0["request"] = ["method": "DELETE", "path": "/t"] }, "GET, POST, PUT or PATCH"),
        (editMint { $0["answer"] = ["status": 302, "token": "token", "expiresAt": "e"] }, "answer.status: 200-299"),
        (editMint { $0["kind"] = "sigv4" }, "sigv4 is not a kind this koala has"),
        (editMint { $0["key"] = "other" }, "mint.gh.key: other is not in keys"),
        (editMint { $0["extra"] = true }, "mint.gh: unknown field extra"),
        (editMint { $0["installationId"] = 0 }, "mint.gh.installationId: a positive integer"),
        (editMint { $0["reserved"] = ["app"] }, "reserved: up to 16 path prefixes"),
        // Every minter is used, and only known ones.
        (v2 { $0["add"] = [["header": "x-title", "value": "koala"]] }, "mint.gh: not used by add"),
        (v2 { $0["add"] = [["header": "authorization", "value": "Bearer {mint:other}"]] }, "{mint:other} is not in mint"),
        (v2 { $0["add"] = [["header": "authorization", "value": "Bearer {mint:}"]] }, "not a minter name"),
        (v2 { $0["mint"] = ["a": githubMint, "b": githubMint, "c": githubMint, "d": githubMint, "e": githubMint] }, "1-4 minters"),
    ]
    for (data, expected) in cases {
        let message = refusal(data)
        #expect(message?.contains(expected) == true, "expected \(expected), got \(message ?? "accepted")")
    }
}

@Test func theMatcherRefusesReservedPathsAndTheTokenPathWhateverTheRules() throws {
    // A rule with a free first segment is allowed, as in v1; its requests to
    // the reserved paths and to the token path are not.
    let policy = try BrokerPolicy.parse(editMint { $0["request"] = ["method": "POST", "path": "/mint/{installationId}"] }
        .patched { $0["rules"] = [["method": "GET", "path": "/{area}/{thing}"], ["method": "POST", "path": "/{area}/{thing}"]] })
    for target in ["/app/hook", "/APP/x", "/installation/repositories", "/mint/789"] {
        let method = target == "/mint/789" ? "POST" : "GET"
        #expect(throws: Refusal(403, "not_allowed"), "\(target)") { _ = try policy.match(method: method, target: target, headers: []) }
    }
    _ = try policy.match(method: "GET", target: "/repos/web", headers: [])
    let explained = policy.test(method: "GET", target: "/app/hook", fields: [])
    #expect(!explained.allowed && (explained.reason ?? "").contains("a GitHub App's own endpoints (/app, /installation)"),
            "\(explained.reason ?? "-")")
}

@Test func aVersion1GitHubAppPolicyIsTheSameMinter() throws {
    let v1 = try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: v1GitHub))
    let minter = try #require(v1.mints["main"])
    #expect(minter.method == "POST" && minter.path == "/app/installations/789/access_tokens" && minter.key == "main")
    #expect(minter.reserved == ["/app", "/installation"] && minter.status == 201)
    #expect(v1.additions == [.init(place: .header("Authorization"), value: [.literal("Bearer "), .mint("main")])])
    // It converts, and the result enforces the same: the same minter, the same token's place.
    let converted = try BrokerPolicy.parse(try v1.v2Document())
    #expect(converted.version == 2 && converted.enforcesSameAs(v1))
    #expect(converted.mints["main"] == minter)
    let document = String(decoding: try v1.v2Document(), as: UTF8.self)
    #expect(document.contains(#""path" : "/app/installations/{installationId}/access_tokens""#), "\(document)")
    // A changed minter is not the same policy.
    let other = try BrokerPolicy.parse(v2())
    #expect(!other.enforcesSameAs(v1))
}

@Test func theDescriptionShowsTheMinterNeverAKey() throws {
    let lines = try BrokerPolicy.parse(v2()).describe()
    #expect(lines.first { $0.label == "adds" }?.lines == ["header authorization: Bearer <token from gh>"])
    #expect(lines.first { $0.label == "mints" }?.lines == [
        "gh: a GitHub App token for app 123456, installation 789",
        "signed with key app, from POST /app/installations/789/access_tokens",
    ])
    #expect(lines.first { $0.label == "repos" }?.lines == ["web"])
    #expect(lines.first { $0.label == "token can" }?.lines == ["contents: read"])
}

@Test func tokensAreKeptPerMinterAndDiscardedTogether() throws {
    let cache = TokenCache()
    func token(_ text: String) throws -> MintedToken {
        MintedToken(credential: try BrokerCredential(Array(text.utf8)), mintedAt: 0, expiresAt: 3600)
    }
    var mints = 0
    let a = try cache.token(policy: "p", minter: "a", now: { 0 }) { mints += 1; return try token("token-aaaa") }
    let b = try cache.token(policy: "p", minter: "b", now: { 0 }) { mints += 1; return try token("token-bbbb") }
    #expect(a.minted && b.minted && mints == 2)
    #expect(try !cache.token(policy: "p", minter: "a", now: { 0 }) { try token("token-new") }.minted)
    cache.discard("p")
    #expect(try cache.token(policy: "p", minter: "b", now: { 0 }) { try token("token-new") }.minted)
}

private extension Data {
    func patched(_ edit: (inout [String: Any]) -> Void) -> Data {
        var root = try! JSONSerialization.jsonObject(with: self) as! [String: Any]
        edit(&root)
        return try! JSONSerialization.data(withJSONObject: root)
    }
}

// MARK: template format 2

private func format2(_ edit: (inout [String: Any]) -> Void = { _ in }) -> Data {
    var root: [String: Any] = [
        "format": 2, "name": "t", "version": 1, "description": "d",
        "groups": ["read": [["method": "GET", "path": "/orgs/{org}/repos/{repo}"]]], "defaultGroups": ["read"],
        "options": ["app-id": ["type": "string", "required": true, "set": ["/mint/m/appId"]],
                    "installation-id": ["type": "integer", "required": true, "set": ["/mint/m/installationId"]],
                    "repo": ["type": "owner/name", "set": ["/mint/m/repositories"], "params": ["org": "owner", "repo": "name"]]],
        "policy": ["version": 2, "upstream": ["origin": "https://git.example.com/api/v3"],
                   "keys": ["k": "{credential}"],
                   "mint": ["m": ["kind": "github-app", "key": "k",
                                  "request": ["method": "POST", "path": "/app/installations/{installationId}/access_tokens"],
                                  "answer": ["status": 201, "token": "token", "expiresAt": "expires_at"], "reserved": ["/app"]]],
                   "add": [["header": "authorization", "value": "Bearer {mint:m}"]],
                   "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
                   "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
                   "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10]],
    ]
    edit(&root)
    return try! JSONSerialization.data(withJSONObject: root)
}

private func templateRefusal(_ data: Data, _ parameters: PolicyTemplate.Parameters? = nil) -> String? {
    do {
        let template = try PolicyTemplate.parse(data)
        if let parameters { _ = try template.render(parameters) }
        return nil
    } catch let error as PolicyError { return error.description } catch { return "\(error)" }
}

/// The options put their values where the template says, whatever the
/// service: here an Enterprise host whose rules name `{org}`, not `{owner}`.
@Test func aFormat2TemplatesOptionsGoWhereItSays() throws {
    let template = try PolicyTemplate.parse(format2())
    #expect(template.format == 2 && template.scheme == "github-app" && template.ownerParameter == "org")
    let policy = try BrokerPolicy.parse(try template.render(.init(name: "ghe", credential: "ghe-key", appId: "42", installationId: 7,
                                                                  owners: ["acme"], repositories: ["web", "web"])))
    #expect(policy.version == 2 && policy.keys == ["k": "ghe-key"])
    let minter = try #require(policy.mints["m"])
    #expect(minter.kind == .githubApp(.init(appId: "42", installationId: 7, repositories: ["web"], permissions: nil)))
    #expect(minter.path == "/app/installations/7/access_tokens" && policy.origin.text == "https://git.example.com/api/v3")
    #expect(policy.rules.map(\.params) == [["org": ["acme"], "repo": ["web"]]])
    #expect(policy.template == .init(name: "t", version: 1, groups: ["read"]))
}

@Test func aFormat2TemplateRefusesBadOptionsAndMissingValues() {
    let app = PolicyTemplate.Parameters(name: "x", appId: "1", installationId: 2)
    let cases: [(Data, PolicyTemplate.Parameters?, String)] = [
        (format2 { $0["options"] = ["model": ["type": "string", "set": ["/x"]]] }, nil, "not an option koala has"),
        (format2 { $0["options"] = ["app-id": ["type": "integer", "set": ["/mint/m/appId"]]] }, nil, "app-id.type: string"),
        (format2 { $0["options"] = ["app-id": ["type": "string", "set": [] as [String]]] }, nil, "set: 1-8 JSON pointers"),
        (format2 { $0["options"] = ["app-id": ["type": "string", "set": ["/nowhere/at/all"], "required": true],
                                    "installation-id": ["type": "integer", "set": ["/mint/m/installationId"], "required": true]] },
         nil, "/nowhere/at/all is not in the policy"),
        (format2 { $0["options"] = ["app-id": ["type": "string", "set": ["/a"], "params": ["org": "owner"]]] }, nil,
         "unknown field params"),
        (format2 { var policy = $0["policy"] as! [String: Any]; policy["keys"] = ["k": "fixed-name"]; $0["policy"] = policy },
         nil, "keys: at most one, whose credential is {credential}"),
        (format2 { var policy = $0["policy"] as! [String: Any]; policy["version"] = 1; $0["policy"] = policy }, nil,
         "policy.version: 2"),
        (format2 { $0["format"] = 3 }, nil, "template.format: 1 or 2"),
        (format2(), .init(name: "x", installationId: 2), "template t needs --app-id"),
        (format2(), .init(name: "x", appId: "1", installationId: 2, repositories: ["web"]), "--repo takes OWNER/NAME"),
        (format2 { $0.removeValue(forKey: "options") }, app, "template t has no --app-id"),
    ]
    for (data, parameters, expected) in cases {
        let message = templateRefusal(data, parameters)
        #expect(message?.contains(expected) == true, "expected \(expected), got \(message ?? "accepted")")
    }
}
