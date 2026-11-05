import Foundation
@testable import KoalaBroker
import Testing
#if canImport(Security)
import Security
#else
import Crypto
import _CryptoExtras
#endif

// B01C1: the `github-app` minter's App fields, `{name*}` tails, GitHub App
// keys and JWTs, the token cache, and the `github` template.

/// A policy with GitHub's minter (C28B); `edit` changes the minter.
private func appPolicy(_ edit: (inout [String: Any]) -> Void = { _ in },
                       rules: [[String: Any]] = [["method": "GET", "path": "/repos/{owner}/{repo}"]]) throws -> BrokerPolicy {
    var minter: [String: Any] = [
        "kind": "github-app", "key": "app", "appId": "123456", "installationId": 789,
        "repositories": ["app"], "permissions": ["contents": "read"],
        "request": ["method": "POST", "path": "/app/installations/{installationId}/access_tokens"],
        "answer": ["status": 201, "token": "token", "expiresAt": "expires_at"], "reserved": ["/app", "/installation"],
    ]
    edit(&minter)
    return try BrokerPolicy.parse(try JSONSerialization.data(withJSONObject: [
        "version": 2, "name": "gh", "upstream": ["origin": "https://api.github.com"], "keys": ["app": "gh"],
        "mint": ["gh": minter], "add": [["header": "authorization", "value": "Bearer {mint:gh}"]], "rules": rules,
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ] as [String: Any]))
}

private func failure(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch let error as PolicyError { return error.description } catch let error as Refusal {
        return error.code
    } catch { return "\(error)" }
}

// L01B3: the test keys come from the platform's RSA (SecKey on macOS,
// swift-crypto on Linux); the assertions below are the same on both.
#if canImport(Security)
private func rsaKey(bits: Int = 2048) throws -> SecKey {
    let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: bits]
    return try #require(SecKeyCreateRandomKey(attributes as CFDictionary, nil))
}

private func pkcs1(_ key: SecKey) throws -> [UInt8] {
    [UInt8](try #require(SecKeyCopyExternalRepresentation(key, nil) as Data?))
}

/// An EC P-256 key's X9.63 bytes: not an RSA key.
private func ecKeyBytes() -> [UInt8] {
    let ec = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary, nil)!
    return [UInt8](SecKeyCopyExternalRepresentation(ec, nil)! as Data)
}

/// Whether `signature` is `key`'s RS256 signature of `signed`.
private func verifies(_ key: SecKey, _ signed: Data, _ signature: Data) throws -> Bool {
    let public_ = try #require(SecKeyCopyPublicKey(key))
    return SecKeyVerifySignature(public_, .rsaSignatureMessagePKCS1v15SHA256, signed as CFData, signature as CFData, nil)
}
#else
private func rsaKey(bits: Int = 2048) throws -> _RSA.Signing.PrivateKey {
    bits >= 2048 ? try _RSA.Signing.PrivateKey(keySize: .init(bitCount: bits))
        : try _RSA.Signing.PrivateKey(unsafeKeySize: .init(bitCount: bits))
}

private func pkcs1(_ key: _RSA.Signing.PrivateKey) throws -> [UInt8] { [UInt8](key.derRepresentation) }

private func ecKeyBytes() -> [UInt8] { [UInt8](P256.Signing.PrivateKey().x963Representation) }

private func verifies(_ key: _RSA.Signing.PrivateKey, _ signed: Data, _ signature: Data) throws -> Bool {
    key.publicKey.isValidSignature(
        _RSA.Signing.RSASignature(rawRepresentation: signature), for: signed, padding: .insecurePKCS1v1_5)
}
#endif

private func pem(_ der: [UInt8], _ kind: String) -> [UInt8] {
    let body = Data(der).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
    return Array("-----BEGIN \(kind)-----\n\(body)\n-----END \(kind)-----\n".utf8)
}

private func der(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
    let n = content.count
    let length: [UInt8] = n < 128 ? [UInt8(n)] : n < 256 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 0xff)]
    return [tag] + length + content
}

private func pkcs8(_ pkcs1: [UInt8], oid: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]) -> [UInt8] {
    der(0x30, der(0x02, [0]) + der(0x30, der(0x06, oid) + [0x05, 0x00]) + der(0x04, pkcs1))
}

private func base64url(_ text: Substring) -> Data? {
    var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while base.count % 4 != 0 { base += "=" }
    return Data(base64Encoded: base)
}

@Test func githubAppFieldsParseStrictly() throws {
    let policy = try appPolicy()
    #expect(policy.mints["gh"]?.kind == .githubApp(.init(appId: "123456", installationId: 789, repositories: ["app"],
                                                         permissions: ["contents": "read"])))
    let open = try appPolicy { $0["repositories"] = nil; $0["permissions"] = nil; $0["appId"] = "Iv23liClientID" }
    #expect(open.mints["gh"]?.kind
            == .githubApp(.init(appId: "Iv23liClientID", installationId: 789, repositories: nil, permissions: nil)))
    let refused: [(String, (inout [String: Any]) -> Void)] = [
        ("mint.gh.appId", { $0["appId"] = "12-34" }), ("mint.gh.appId", { $0["appId"] = "" }), ("mint.gh.appId", { $0["appId"] = 123456 }),
        ("mint.gh.appId", { $0["appId"] = String(repeating: "1", count: 65) }),
        ("mint.gh.installationId", { $0["installationId"] = 0 }), ("mint.gh.installationId", { $0["installationId"] = "789" }),
        ("mint.gh.installationId", { $0["installationId"] = (1 << 53) + 1 }),
        ("mint.gh.repositories", { $0["repositories"] = [] as [String] }), ("mint.gh.repositories", { $0["repositories"] = ["a", "a"] }),
        ("mint.gh.repositories", { $0["repositories"] = ["a/b"] }), ("mint.gh.repositories", { $0["repositories"] = [".."] }),
        ("mint.gh.repositories", { $0["repositories"] = (0...500).map { "r\($0)" } }),
        ("mint.gh.permissions", { $0["permissions"] = [:] as [String: String] }),
        ("mint.gh.permissions.contents", { $0["permissions"] = ["contents": "owner"] }),
        ("mint.gh.permissions.Contents", { $0["permissions"] = ["Contents": "read"] }),
        ("unknown field token", { $0["token"] = "ghs_x" }), ("missing field installationId", { $0["installationId"] = nil }),
    ]
    for (says, edit) in refused {
        let message = failure { _ = try appPolicy(edit) }
        #expect(message?.contains(says) == true, "\(says): \(message ?? "parsed")")
    }
    // The App's own endpoints are never a VM's, in the rules or by a parameter.
    for path in ["/app/installations/789/access_tokens", "/installation/token", "/App/hook/config"] {
        #expect(failure { _ = try appPolicy(rules: [["method": "POST", "path": path]]) }?.contains("own endpoint") == true, "\(path)")
    }
    let wide = try appPolicy(rules: [["method": "DELETE", "path": "/{area}/{thing}"], ["method": "POST", "path": "/{a}/{b}/{c}/{d}"]])
    for target in ["/installation/token", "/app/installations/789/access_tokens", "/APP/hook"] {
        let method = target == "/installation/token" ? "DELETE" : "POST"
        #expect(failure { _ = try wide.match(method: method, target: target, headers: []) } == "not_allowed", "\(target)")
    }
    #expect(try wide.match(method: "DELETE", target: "/repos/app", headers: []).rule.path == "/{area}/{thing}")
}

@Test func tailParametersMatchTheRestOfThePath() throws {
    let policy = try appPolicy(rules: [["method": "GET", "path": "/repos/{owner}/{repo}/contents/{path*}", "query": ["ref"],
                                        "params": ["repo": ["app"]]]])
    #expect(policy.rules[0].segments.last == .tail("path"))
    for target in ["/repos/acme/app/contents/README.md", "/repos/acme/app/contents/docs/guide/intro.md?ref=main"] {
        #expect(try policy.match(method: "GET", target: target, headers: []).rule.path == "/repos/{owner}/{repo}/contents/{path*}")
    }
    for (target, code) in [("/repos/acme/app/contents", "not_allowed"), ("/repos/acme/other/contents/a", "not_allowed"),
                           ("/repos/acme/app/contents/a@b", "not_allowed"), ("/repos/acme/app/contents/a/../b", "bad_target"),
                           ("/repos/acme/app/contents/a%2Fb", "bad_target"), ("/repos/acme/app/contents/a//b", "bad_target"),
                           ("/repos/acme/app/contents/a?path=x", "query_not_allowed")] {
        #expect(failure { _ = try policy.match(method: "GET", target: target, headers: []) } == code, "\(target)")
    }
    for (path, params, says) in [("/a/{rest*}/b", nil, "must be the last segment"), ("/a/{rest*}/{more*}", nil, "must be the last"),
                                 ("/a/{credential*}", nil, "bad parameter"), ("/a/{x}/{x*}", nil, "bad parameter"),
                                 ("/a/{rest*}", ["rest": ["x"]], "can't be limited")] as [(String, [String: [String]]?, String)] {
        var rule: [String: Any] = ["method": "GET", "path": path]
        if let params { rule["params"] = params }
        #expect(failure { _ = try appPolicy(rules: [rule]) }?.contains(says) == true, "\(path)")
    }
}

@Test func appKeysConvertFromPEMAndOtherValuesAreRefused() throws {
    let key = try rsaKey()
    let der = try pkcs1(key)
    let stored = Array(Data(der).base64EncodedString().utf8)
    #expect(try GitHubAppKey.normalize(pem(der, "RSA PRIVATE KEY")) == stored)
    #expect(try GitHubAppKey.normalize(Array("\n  ".utf8) + pem(pkcs8(der), "PRIVATE KEY")) == stored)
    #expect(try GitHubAppKey.normalize(stored) == stored, "an already stored value is kept")
    #expect(stored.allSatisfy { (0x21...0x7e).contains($0) } && (try? BrokerCredential(stored)) != nil)
    _ = try GitHubAppKey.privateKey(stored: stored)
    let small = try pkcs1(try rsaKey(bits: 1024))
    let ecDER = ecKeyBytes()
    let refused: [[UInt8]] = [
        pem(small, "RSA PRIVATE KEY"),
        pem(pkcs8(ecDER, oid: [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01]), "PRIVATE KEY"),
        pem(der, "PRIVATE KEY"),  // PKCS#1 labelled as PKCS#8
        Array("-----BEGIN RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nAAAA\n-----END RSA PRIVATE KEY-----".utf8),
        Array("-----BEGIN RSA PRIVATE KEY-----\n\(Data(der).base64EncodedString())\n-----END PRIVATE KEY-----".utf8),
        Array("-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----".utf8),
        Array("ghp_notakeyatall1234567890".utf8), Array("".utf8),
    ]
    for value in refused { #expect(throws: PolicyError.self) { _ = try GitHubAppKey.normalize(value) } }
}

@Test func theJWTIsRS256WithGitHubsClaimsAndVerifies() throws {
    let key = try rsaKey()
    for (appId, issuer) in [("123456", 123456 as Any), ("Iv23liClientID", "Iv23liClientID" as Any), ("0123", "0123" as Any)] {
        let jwt = try GitHubAppJWT.make(appId: appId, key: key, now: 1_800_000_000)
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        #expect(parts.count == 3 && !jwt.contains("=") && !jwt.contains("+") && !jwt.contains("/"))
        let headerData = try #require(base64url(parts[0])), claimsData = try #require(base64url(parts[1]))
        let signature = try #require(base64url(parts[2]))
        let header = try #require(JSONSerialization.jsonObject(with: headerData) as? [String: Any])
        let claims = try #require(JSONSerialization.jsonObject(with: claimsData) as? [String: Any])
        #expect(header["alg"] as? String == "RS256" && header["typ"] as? String == "JWT")
        #expect(claims["iat"] as? Int == 1_800_000_000 - 60 && claims["exp"] as? Int == 1_800_000_000 + 540)
        #expect(claims.count == 3)
        if let number = issuer as? Int { #expect(claims["iss"] as? Int == number) } else { #expect(claims["iss"] as? String == issuer as? String) }
        let signed = Data((parts[0] + "." + parts[1]).utf8)
        #expect(try verifies(key, signed, signature))
        let otherKey = try rsaKey()
        #expect(try !verifies(otherKey, signed, signature))
    }
}

@Test func tokensAreReusedUntilNearExpiryAndDiscardedOnChange() throws {
    let credential = try BrokerCredential(Array("ghs_0123456789abcdef".utf8))
    let hour = MintedToken(credential: credential, mintedAt: 0, expiresAt: 3600)
    #expect(hour.fresh(at: 2800) && !hour.fresh(at: 2900), "a fifth of an hour is 12 minutes")
    let short = MintedToken(credential: credential, mintedAt: 0, expiresAt: 120)
    #expect(short.fresh(at: 59) && !short.fresh(at: 61), "at least a minute")

    let cache = TokenCache()
    var clock = 0.0, mints = 0
    func mint() -> MintedToken { mints += 1; return MintedToken(credential: credential, mintedAt: clock, expiresAt: clock + 120) }
    #expect(try cache.token(policy: "gh", now: { clock }, mint: mint).minted)
    clock = 50
    #expect(try !cache.token(policy: "gh", now: { clock }, mint: mint).minted && mints == 1)
    clock = 61
    #expect(try cache.token(policy: "gh", now: { clock }, mint: mint).minted && mints == 2, "near expiry: minted again")
    cache.discard("gh")
    #expect(try cache.token(policy: "gh", now: { clock }, mint: mint).minted && mints == 3, "after a discard (401, change)")
    #expect(try cache.token(policy: "other", now: { clock }, mint: mint).minted && mints == 4, "one token per policy")
    // A discard while minting: that token serves its request but is not kept.
    _ = try cache.token(policy: "racy", now: { clock }) { cache.discard("racy"); return mint() }
    #expect(try cache.token(policy: "racy", now: { clock }, mint: mint).minted)
    // A failed mint keeps nothing and is reported.
    #expect(throws: MintFailure.self) { _ = try cache.token(policy: "bad", now: { clock }) { throw MintFailure(status: 401, reason: "refused") } }
}

/// C28B: the policy's GitHub App, from its minter (v1 and v2 alike).
private func gitHubApp(_ policy: BrokerPolicy) -> BrokerPolicy.GitHubApp? {
    for minter in policy.mints.values { if case .githubApp(let app) = minter.kind { return app } }
    return nil
}

@Test func theGitHubTemplateSetsTokenPermissionsAndRepositoryLimits() throws {
    let github = try #require(PolicyTemplate.builtIn["github"])
    #expect(github.key == "minted (github-app)" && github.defaultGroups == ["read"] && github.defaultOrigin == "https://api.github.com")
    #expect(failure { _ = try github.render(.init(name: "gh")) }?.contains("template github needs --app-id") == true)
    #expect(failure { _ = try github.render(.init(name: "gh", appId: "1")) }?.contains("needs --installation-id") == true)
    let read = try BrokerPolicy.parse(try github.render(.init(name: "gh", appId: "123456", installationId: 789)))
    let app = try #require(gitHubApp(read))
    #expect(app.permissions == ["metadata": "read", "contents": "read", "issues": "read", "pull_requests": "read"])
    #expect(app.repositories == nil && read.rules.count == 11 && read.rules.allSatisfy { $0.method == "GET" })
    #expect(read.guestEnvironment == ["GITHUB_API_URL": "http://{grant}.broker.koala.internal"])

    let write = try BrokerPolicy.parse(try github.render(.init(
        name: "gh", groups: ["read", "issues-write"], appId: "123456", installationId: 789,
        owners: ["acme", "acme"], repositories: ["app", "docs"])))
    let scoped = try #require(gitHubApp(write))
    #expect(scoped.permissions?["issues"] == "write" && scoped.permissions?["pull_requests"] == "read")
    #expect(scoped.repositories == ["app", "docs"] && write.rules.count == 14)
    #expect(write.rules.allSatisfy { $0.params["owner"] == ["acme"] && $0.params["repo"] == ["app", "docs"] })
    #expect(try write.match(method: "GET", target: "/repos/acme/docs/contents/guide/intro.md", headers: []).rule.path
        == "/repos/{owner}/{repo}/contents/{path*}")
    #expect(try write.match(method: "POST", target: "/repos/acme/app/issues/7/comments", headers: []).rule.method == "POST")
    for target in ["/repos/acme/other", "/repos/evil/app"] {
        #expect(failure { _ = try write.match(method: "GET", target: target, headers: []) } == "not_allowed", "\(target)")
    }
    #expect(failure { _ = try write.match(method: "DELETE", target: "/repos/acme/app", headers: []) } == "not_allowed")
    let pulls = try BrokerPolicy.parse(try github.render(.init(name: "gh", groups: ["read", "pulls-write"], appId: "1",
                                                               installationId: 2)))
    let pr = try #require(gitHubApp(pulls))
    #expect(pr.permissions?["pull_requests"] == "write" && pr.permissions?["issues"] == "read")

    // An unchanged policy upgrades to itself, its App, installation and limits kept.
    let document = try github.render(.init(name: "gh", groups: ["read", "issues-write"], appId: "123456", installationId: 789,
                                           owners: ["zeta", "acme"], repositories: ["app"]))
    #expect(try PolicyUpgrade.plan(stored: document, templates: ["github": github]) == .upToDate(template: "github", version: 2))
    // Only templates with those options take the App's parameters.
    let openai = try #require(PolicyTemplate.builtIn["openai"])
    #expect(failure { _ = try openai.render(.init(name: "x", appId: "1", installationId: 2)) }?
        .contains("template openai has no --app-id") == true)

    let lines = Dictionary(uniqueKeysWithValues: write.describe().map { ($0.label, $0.lines) })
    #expect(lines["key"] == ["app: credential gh"])
    #expect(lines["adds"] == ["header authorization: Bearer <token from github>"])
    #expect(lines["mints"] == ["github: a GitHub App token for app 123456, installation 789",
                               "signed with key app, from POST /app/installations/789/access_tokens"])
    #expect(lines["repos"] == ["app, docs"])
    // Every built-in's description fits the 10-character label column.
    for template in PolicyTemplate.builtIn.values {
        let app = !template.options.isEmpty
        let described = try BrokerPolicy.parse(try template.render(.init(
            name: "x", models: template.modelField == nil ? [] : ["m"], appId: app ? "1" : nil, installationId: app ? 1 : nil,
            owners: app ? ["o"] : [], repositories: app ? ["r"] : []))).describe()
        #expect(described.allSatisfy { $0.label.count <= 10 }, "\(template.name): \(described.map(\.label))")
    }
    #expect(lines["token can"] == ["contents: read, issues: write, metadata: read, pull_requests: read"])
}

/// C28F: a GitHub policy an earlier Koala stored (version 1, `auth`)
/// upgrades to the template's minter, its App, installation, repositories
/// and owners kept.
@Test func aVersion1GitHubPolicyUpgradesKeepingItsApp() throws {
    let github = try #require(PolicyTemplate.builtIn["github"])
    let stored = try JSONSerialization.data(withJSONObject: [
        "version": 1, "name": "gh", "upstream": ["origin": "https://api.github.com"],
        "auth": ["scheme": "github-app", "credential": "gh-key", "appId": "123456", "installationId": 789,
                 "repositories": ["app"], "permissions": ["metadata": "read", "contents": "read", "issues": "read",
                                                          "pull_requests": "read"]],
        "rules": [["method": "GET", "path": "/repos/{owner}/{repo}", "params": ["owner": ["acme"], "repo": ["app"]]]],
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 1024, "contentTypes": ["application/json"]],
        "perVM": ["requestsPerMinute": 300, "concurrency": 4, "responseMiB": 16, "timeoutSeconds": 60, "idleSeconds": 30],
        "template": ["name": "github", "version": 1, "groups": ["read"]],
    ] as [String: Any])
    guard case .change(_, 1, 2, let document, _) = try PolicyUpgrade.plan(stored: stored, templates: ["github": github])
    else { Issue.record("no change"); return }
    let upgraded = try BrokerPolicy.parse(document)
    #expect(upgraded.credentialNames == ["gh-key"])
    #expect(gitHubApp(upgraded) == .init(appId: "123456", installationId: 789, repositories: ["app"],
                                         permissions: ["metadata": "read", "contents": "read", "issues": "read",
                                                       "pull_requests": "read"]))
    #expect(upgraded.rules.allSatisfy { $0.params["owner"] == ["acme"] && $0.params["repo"] == ["app"] })
    #expect(try PolicyUpgrade.plan(stored: document, templates: ["github": github]) == .upToDate(template: "github", version: 2))
}

@Test func groupPermissionsAreForGitHubAppTemplatesOnly() throws {
    // C28F: a template whose policy has a github-app minter, or one that only adds a key.
    func template(minted: Bool, _ permissions: Any) -> Data {
        let minter: [String: Any] = [
            "kind": "github-app", "key": "k",
            "request": ["method": "POST", "path": "/app/installations/{installationId}/access_tokens"],
            "answer": ["status": 201, "token": "token", "expiresAt": "expires_at"], "reserved": ["/app"],
        ]
        var policy: [String: Any] = [
            "version": 2, "upstream": ["origin": "https://api.github.com"], "keys": ["k": "{credential}"],
            "add": [["header": "authorization", "value": minted ? "Bearer {mint:m}" : "Bearer {key:k}"]],
            "requestHeaders": [] as [String], "responseHeaders": [] as [String],
            "body": ["maxKiB": 1, "contentTypes": [] as [String]],
            "perVM": ["requestsPerMinute": 1, "concurrency": 1, "responseMiB": 1, "timeoutSeconds": 1, "idleSeconds": 1],
        ]
        var root: [String: Any] = [
            "format": 2, "name": "t", "version": 1, "description": "d",
            "groups": ["read": [["method": "GET", "path": "/repos/{owner}/{repo}"]]], "defaultGroups": ["read"],
            "groupPermissions": permissions,
        ]
        if minted {
            policy["mint"] = ["m": minter]
            root["options"] = ["app-id": ["type": "string", "required": true, "set": ["/mint/m/appId"]],
                               "installation-id": ["type": "integer", "required": true, "set": ["/mint/m/installationId"]]]
        }
        root["policy"] = policy
        return try! JSONSerialization.data(withJSONObject: root)
    }
    _ = try PolicyTemplate.parse(template(minted: true, ["read": ["contents": "read"]]))
    for (minted, permissions) in [(false, ["read": ["contents": "read"]] as Any),
                                  (true, ["write": ["contents": "write"]]), (true, ["read": ["contents": "owner"]]),
                                  (true, ["read": [:] as [String: String]]), (true, ["read"])] {
        #expect(throws: PolicyError.self) { _ = try PolicyTemplate.parse(template(minted: minted, permissions)) }
    }
}

@Test func theEchoGuardFindsTheKeyInsideLargerBase64AtAnyOffset() throws {
    let token = Array("ghs_16C7e42F292c6912E7710c838347Ae178B4a".utf8)
    let credential = try BrokerCredential(token)
    for offset in 0...5 {
        for suffix in [[] as [UInt8], Array(" tail".utf8), Array("\n".utf8)] {
            let blob = Array("Bearer xyz".utf8.prefix(offset)) + token + suffix
            let standard = Array(Data(blob).base64EncodedString().utf8)
            let urlSafe = standard.map { $0 == 0x2b ? 0x2d : $0 == 0x2f ? 0x5f : $0 }
            for encoded in [standard, urlSafe] {
                let answer = Array(#"{"type": "file", "encoding": "base64", "content": ""#.utf8) + encoded + Array(#""}"#.utf8)
                #expect(credential.appears(in: answer), "offset \(offset), suffix \(suffix.count)")
                // Streamed one split at a time, nothing that completes a form goes out.
                for split in stride(from: 1, to: answer.count, by: 7) {
                    var guardian = EchoGuard(credential)
                    var tripped = false
                    for piece in [Array(answer[0..<split]), Array(answer[split...])] where guardian.feed(piece) == nil { tripped = true }
                    #expect(tripped, "offset \(offset), split \(split)")
                }
            }
        }
    }
    // Another token's base64, and the stand-in's ordinary answers, pass.
    let other = Array(Data(Array("Bearer ghs_26C7e42F292c6912E7710c838347Ae178B4a".utf8)).base64EncodedString().utf8)
    #expect(!credential.appears(in: other))
    #expect(!credential.appears(in: Array(Data(Array("koala file docs/guide/intro.md\n".utf8)).base64EncodedString().utf8)))
    // Short keys add no short base64 cores (which could match by chance).
    let short = try BrokerCredential(Array("k8bytes!".utf8))
    #expect(BrokerCredential.base64Cores(Array("k8bytes!".utf8)).allSatisfy { $0.count >= 16 })
    #expect(!short.appears(in: Array("AAAAAAAAAAAAAAAAAAAA".utf8)))
}
