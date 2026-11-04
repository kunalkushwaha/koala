import Foundation
@testable import KoalaBroker
import Testing

private func policyJSON(_ edit: (inout [String: Any]) -> Void = { _ in }) -> Data {
    var root: [String: Any] = [
        "version": 1, "name": "openai-main",
        "upstream": ["origin": "https://api.example.com"],
        "auth": ["scheme": "bearer", "credential": "openai-main"],
        "rules": [["method": "POST", "path": "/v1/chat/completions"],
                  ["method": "GET", "path": "/v1/models"],
                  ["method": "GET", "path": "/repos/{owner}/{repo}/pulls", "params": ["owner": ["acme"]],
                   "query": ["page"]]],
        "requestHeaders": ["content-type", "accept"],
        "responseHeaders": ["content-type", "x-request-id"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": ["model": ["model-a"]]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ]
    edit(&root)
    return try! JSONSerialization.data(withJSONObject: root)
}

private func refusal(_ body: () throws -> Void) -> String? {
    do { try body(); return nil } catch let error as PolicyError { return error.description } catch let error as Refusal {
        return error.code
    } catch { return "\(error)" }
}

@Test func policyParsesTheReferenceShape() throws {
    let policy = try BrokerPolicy.parse(policyJSON())
    #expect(policy.origin.text == "https://api.example.com")
    #expect(policy.scheme == .bearer)
    #expect(policy.rules.count == 3)
    #expect(policy.maxBodyBytes == 64 * 1024)
}

@Test func policyRefusesUnknownFieldsAndForbiddenHeaders() {
    #expect(refusal { _ = try BrokerPolicy.parse(policyJSON { $0["proxy"] = true }) }?.contains("unknown field") == true)
    for header in ["authorization", "cookie", "host", "x-forwarded-for", "proxy-authorization", "content-length"] {
        #expect(refusal { _ = try BrokerPolicy.parse(policyJSON { $0["requestHeaders"] = [header] }) } != nil, "\(header)")
    }
    for header in ["set-cookie", "www-authenticate", "location"] {
        #expect(refusal { _ = try BrokerPolicy.parse(policyJSON { $0["responseHeaders"] = [header] }) } != nil, "\(header)")
    }
    #expect(refusal { _ = try BrokerPolicy.parse(policyJSON { $0["auth"] = ["scheme": "header", "credential": "c1", "header": "authorization"] }) } != nil)
}

@Test func policyRefusesOriginsThatAreNotHTTPSOrLoopback() {
    for origin in ["http://api.example.com", "https://user@api.example.com",
                   "https://api.example.com?x=1", "https://api.example.com#x", "ftp://api.example.com", "https://"] {
        #expect(refusal { _ = try BrokerPolicy.parse(policyJSON { $0["upstream"] = ["origin": origin] }) } != nil, "\(origin)")
    }
    // Plain http only for loopback, and then without credentials.
    #expect(refusal { _ = try BrokerPolicy.parse(policyJSON { $0["upstream"] = ["origin": "http://127.0.0.1:11434"] }) } != nil)
    #expect(throws: Never.self) {
        _ = try BrokerPolicy.parse(policyJSON {
            $0["upstream"] = ["origin": "http://127.0.0.1:11434"]; $0["auth"] = ["scheme": "none"]
        })
    }
    #expect(refusal { _ = try BrokerPolicy.parse(policyJSON { $0["upstream"] = ["origin": "https://a.example", "tlsPinSHA256": "AB"] }) } != nil)
}

@Test func anOriginMayCarryAFixedPathPrefix() throws {
    // C27: OpenRouter's API is under /api/v1, Groq's under /openai/v1.
    for (origin, path, text) in [("https://openrouter.ai/api", "/api", "https://openrouter.ai/api"),
                                 ("https://openrouter.ai/api/", "/api", "https://openrouter.ai/api"),
                                 ("https://API.groq.com/openai", "/openai", "https://api.groq.com/openai"),
                                 ("https://h.example:8443/a/b-c/d_e.f~g", "/a/b-c/d_e.f~g", "https://h.example:8443/a/b-c/d_e.f~g"),
                                 ("https://api.example.com/", "", "https://api.example.com"),
                                 ("http://127.0.0.1:1234/llm", "/llm", "http://127.0.0.1:1234/llm"),
                                 ("http://[::1]:8080", "", "http://[::1]:8080"),
                                 ("https://[2001:db8::1]/api", "/api", "https://[2001:db8::1]/api")] {
        let policy = try BrokerPolicy.parse(policyJSON {
            $0["upstream"] = ["origin": origin]
            if origin.hasPrefix("http:") { $0["auth"] = ["scheme": "none"] }
        })
        #expect(policy.origin.path == path, "\(origin)")
        #expect(policy.origin.text == text, "\(origin)")
    }
}

@Test func anOriginPathThatCouldEscapeOrSmuggleIsRefused() {
    for origin in ["https://a.example/..", "https://a.example/v1/../admin", "https://a.example/./v1",
                   "https://a.example//v1", "https://a.example/v1//x", "https://a.example/%2e%2e",
                   "https://a.example/a%2fb", "https://a.example/a b", "https://a.example/a;b",
                   "https://a.example/a:b", "https://a.example/a@b", "https://a.example/a\\b",
                   "https://a.example/1/2/3/4/5/6/7/8/9", "https://a.example/" + String(repeating: "a", count: 128)] {
        let message = refusal { _ = try BrokerPolicy.parse(policyJSON { $0["upstream"] = ["origin": origin] }) }
        #expect(message?.contains("upstream.origin") == true, "\(origin): \(message ?? "accepted")")
    }
    // Eight segments are the most.
    #expect(throws: Never.self) {
        _ = try BrokerPolicy.parse(policyJSON { $0["upstream"] = ["origin": "https://a.example/1/2/3/4/5/6/7/8"] })
    }
}

@Test func pathNormalizationRefusesAmbiguity() throws {
    let policy = try BrokerPolicy.parse(policyJSON())
    for target in ["/v1//chat/completions", "/v1/./chat/completions", "/v1/x/../chat/completions",
                   "/v1/chat%2Fcompletions", "/v1/chat%2fcompletions", "/v1/%2e%2e/models", "/v1\\models",
                   "v1/models", "/v1/models#x", "/v1/modèls"] {
        #expect(throws: Refusal.self, "\(target)") { _ = try policy.match(method: "POST", target: target, headers: []) }
    }
    #expect(refusal { _ = try policy.match(method: "GET", target: "/v1/chat/completions", headers: []) } == "not_allowed")
    #expect(refusal { _ = try policy.match(method: "POST", target: "/v1/admin", headers: []) } == "not_allowed")
    #expect(try policy.match(method: "POST", target: "/v1/chat/completions", headers: []).rule.path == "/v1/chat/completions")
}

@Test func templateParametersAndQueriesAreConstrained() throws {
    let policy = try BrokerPolicy.parse(policyJSON())
    #expect(try policy.match(method: "GET", target: "/repos/acme/app/pulls?page=2", headers: []).query.count == 1)
    #expect(refusal { _ = try policy.match(method: "GET", target: "/repos/other/app/pulls", headers: []) } == "not_allowed")
    #expect(refusal { _ = try policy.match(method: "GET", target: "/repos/acme/app/pulls?state=all", headers: []) } == "query_not_allowed")
    #expect(refusal { _ = try policy.match(method: "GET", target: "/repos/acme/app/pulls?page=<x>", headers: []) } == "bad_query")
    #expect(refusal { _ = try policy.match(method: "GET", target: "/v1/models?x=1", headers: []) } == "query_not_allowed")
}

// L10D: a malformed percent escape in a query value is refused; Foundation's
// percentEncodedQuery setter, which builds the upstream URL, would trap on it
// and end the broker every VM shares.
@Test func malformedPercentEscapesInAQueryAreRefused() throws {
    let policy = try BrokerPolicy.parse(policyJSON())
    for value in ["%", "%4", "%zz", "a%", "%4g", "%%41", "2%2"] {
        #expect(refusal { _ = try policy.match(method: "GET", target: "/repos/acme/app/pulls?page=\(value)", headers: []) }
            == "bad_query", "\(value)")
    }
    for value in ["%41", "%2b%2C", "a+b", "a,b", "2", "%e2%82%ac"] {
        let matched = try policy.match(method: "GET", target: "/repos/acme/app/pulls?page=\(value)", headers: [])
        // What the broker then builds: the setter accepts every value match allowed.
        var components = URLComponents(string: "https://api.github.com")!
        components.percentEncodedQuery = matched.query.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        #expect(components.url != nil && components.percentEncodedQuery == "page=\(value)", "\(value)")
    }
}

@Test func onlyAllowlistedHeadersAreForwardedAndReservedOnesNever() throws {
    let policy = try BrokerPolicy.parse(policyJSON())
    let matched = try policy.match(method: "POST", target: "/v1/chat/completions", headers: [
        ("Content-Type", "application/json"), ("Authorization", "Bearer guest"), ("Cookie", "a=b"),
        ("Host", "evil"), ("X-Forwarded-Host", "evil"), ("X-Koala-VM", "other"), ("Accept", "text/event-stream"),
    ])
    #expect(matched.headers.map(\.0) == ["content-type", "accept"])
}

@Test func fieldAllowPinsTheModelAndRefusesDuplicateKeys() throws {
    let policy = try BrokerPolicy.parse(policyJSON())
    #expect(throws: Never.self) { try policy.checkBody(Array(#"{"model":"model-a","messages":[]}"#.utf8), contentType: "application/json") }
    #expect(refusal { try policy.checkBody(Array(#"{"model":"model-b"}"#.utf8), contentType: "application/json") } == "field_not_allowed")
    #expect(refusal { try policy.checkBody(Array(#"{"model":7}"#.utf8), contentType: "application/json") } == "field_not_allowed")
    // A parser differential: a duplicate key, including an escaped spelling.
    #expect(refusal { try policy.checkBody(Array(#"{"model":"model-a","model":"model-b"}"#.utf8), contentType: "application/json") } == "duplicate_field")
    #expect(refusal { try policy.checkBody(Array(#"{"model":"model-a","model":"model-b"}"#.utf8), contentType: "application/json") } == "duplicate_field")
    #expect(refusal { try policy.checkBody(Array(#"{"model":"model-a"}"#.utf8), contentType: "text/plain") } == "content_type")
    #expect(refusal { try policy.checkBody([UInt8](repeating: 32, count: 65 * 1024), contentType: "application/json") } == "too_large")
}

@Test func topLevelKeysSkipNestedValuesAndStrings() {
    #expect(topLevelKeys(Array(#"{"a":{"model":1,"x":[1,{"model":2}]},"b":"}\"model","c":[]}"#.utf8)) == ["a", "b", "c"])
    #expect(topLevelKeys(Array(#"{"a":1"#.utf8)) == nil)
    #expect(topLevelKeys(Array("[]".utf8)) == nil)
}

@Test func grantLimitsMayOnlyTighten() throws {
    let limits = try BrokerPolicy.parse(policyJSON()).perVM
    #expect(try limits.tightened(by: ["concurrency": 2]).concurrency == 2)
    #expect(refusal { _ = try limits.tightened(by: ["concurrency": 8]) }?.contains("only tighten") == true)
    #expect(refusal { _ = try limits.tightened(by: ["burst": 1]) }?.contains("unknown field") == true)
}

@Test func echoGuardNeverReleasesAByteThatCompletesAForm() throws {
    let secret = Array("kcSECRETvalue1234567890abcdef".utf8)
    let credential = try BrokerCredential(secret)
    let forms = [secret, Array(Data(secret).base64EncodedString().utf8),
                 Array(secret.map { String(format: "%02x", $0) }.joined().utf8)]
    for form in forms {
        let stream = Array("data: hello ".utf8) + form + Array(" tail\n\n".utf8)
        // Every split point, including one byte at a time.
        for split in 1..<stream.count {
            var guardian = EchoGuard(credential)
            var released: [UInt8] = []
            var tripped = false
            for piece in [Array(stream[0..<split]), Array(stream[split...])] {
                guard let ready = guardian.feed(piece) else { tripped = true; break }
                released += ready
            }
            #expect(tripped, "split \(split)")
            #expect(!contains(released, form), "split \(split)")
            // Nothing past the last byte before the form's final byte can have gone out.
            #expect(released.count < Array("data: hello ".utf8).count + form.count)
        }
    }
    var clean = EchoGuard(credential)
    var out = clean.feed(Array("data: ok\n\n".utf8))!
    out += clean.finish()!
    #expect(out == Array("data: ok\n\n".utf8))
}

// L10G: the echo guard also finds a key written with upper-case hex, with
// lower-case percent-escapes, or with JSON's escaped slash.
@Test func theEchoGuardFindsMoreEncodingsOfTheKey() throws {
    let key = Array("sk-abc/def+ghi=jkl".utf8)
    let credential = try BrokerCredential(key)
    let upperHex = key.map { String(format: "%02X", $0) }.joined()
    #expect(credential.appears(in: Array("{\"x\":\"\(upperHex)\"}".utf8)))
    #expect(credential.appears(in: Array("sk-abc%2fdef%2bghi%3djkl".utf8)))
    #expect(credential.appears(in: Array("{\"k\":\"sk-abc\\/def+ghi=jkl\"}".utf8)))
    #expect(!credential.appears(in: Array("sk-abc def+ghi=jkl".utf8)))
}

// L10G: compression and ranges are never asked for upstream (the guard scans
// one whole, unencoded body), even where a policy lists those headers.
@Test func acceptEncodingAndRangeAreNeverForwarded() throws {
    let policy = try BrokerPolicy.parse(policyJSON { $0["requestHeaders"] = ["accept", "accept-encoding", "range"] })
    let matched = try policy.match(method: "POST", target: "/v1/chat/completions", headers: [
        ("Accept", "application/json"), ("Accept-Encoding", "gzip"), ("Range", "bytes=0-10"), ("If-Range", "x"),
    ])
    #expect(matched.headers.map(\.0) == ["accept"])
}
