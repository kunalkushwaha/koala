import Foundation
@testable import KoalaBroker
import Testing

// B01F2: the broker keeps what it refused (memory only, bounded, never
// query values, other body content or a credential placeholder), and
// `koala policy suggest` turns each refusal into the smallest change.

private func document(_ edit: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
    var root: [String: Any] = [
        "version": 2, "name": "hand", "upstream": ["origin": "https://api.example.com"],
        "keys": ["api": "hand"], "add": [["header": "authorization", "value": "Bearer {key:api}"]],
        "rules": [["method": "POST", "path": "/v1/chat"],
                  ["method": "GET", "path": "/v1/models/{model}", "params": ["model": ["m-1", "m-2"]]],
                  ["method": "GET", "path": "/v1/items", "query": ["limit"]]],
        "requestHeaders": ["accept"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": ["model": ["m-1"]]],
        "perVM": ["requestsPerMinute": 10, "concurrency": 2, "responseMiB": 1, "timeoutSeconds": 30, "idleSeconds": 10],
        "guestEnvironment": ["API_BASE": "http://{grant}.broker.koala.internal"],
    ]
    edit(&root)
    return try JSONSerialization.data(withJSONObject: root)
}

private func rows(_ log: RefusalLog, _ policy: String) -> [[String: Any]] {
    ((log.list(policy: policy)["policies"] as? [String: Any])?[policy] as? [String: Any])?["refusals"] as? [[String: Any]] ?? []
}

private func row(_ method: String, _ path: String, query: [String] = [], field: String? = nil, value: String? = nil,
                 count: Int = 1, last: String = "2026-10-30T09:40:00Z") -> [String: Any] {
    var row: [String: Any] = ["method": method, "path": path, "query": query, "code": "not_allowed", "count": count,
                              "firstSeen": "2026-10-30T09:00:00Z", "lastSeen": last]
    if let field { row["field"] = field; row["value"] = value ?? NSNull() }
    return row
}

// MARK: The log

@Test func onlyRequestsAPolicyChangeCouldAllowAreKept() throws {
    let log = RefusalLog()
    let policy = try BrokerPolicy.parse(try document())
    for code in ["bad_target", "bad_query", "content_type", "too_large", "duplicate_field", "rate_limited", "busy"] {
        log.record(policy: "hand", rules: policy.rules, method: "GET", target: "/x", code: code, field: nil)
    }
    #expect(rows(log, "hand").isEmpty)
    log.record(policy: "hand", rules: policy.rules, method: "GET", target: "/v1/items?limit=5&secret=abc&order=asc",
               code: "query_not_allowed", field: nil)
    log.record(policy: "hand", rules: policy.rules, method: "POST", target: "/v1/chat", code: "field_not_allowed",
               field: ("model", "gpt-5"))
    log.record(policy: "hand", rules: policy.rules, method: "POST", target: "/v1/chat", code: "field_not_allowed",
               field: ("model", nil))
    let kept = rows(log, "hand")
    #expect(kept.count == 3)
    let query = try #require(kept.first { $0["code"] as? String == "query_not_allowed" })
    #expect(query["path"] as? String == "/v1/items" && query["query"] as? [String] == ["limit", "order", "secret"])
    let text = String(decoding: try JSONSerialization.data(withJSONObject: log.list(policy: nil)), as: UTF8.self)
    #expect(!text.contains("abc") && !text.contains("asc") && !text.contains("=5"), "query values are never kept")
    #expect(kept.contains { $0["value"] as? String == "gpt-5" })
    #expect(kept.contains { $0["field"] as? String == "model" && $0["value"] is NSNull })
}

@Test func theKeysPlaceholderIsNeverKept() throws {
    let telegram = try BrokerPolicy.parse(try #require(PolicyTemplate.builtIn["telegram"]).render(.init(name: "tg")))
    let log = RefusalLog()
    log.record(policy: "tg", rules: telegram.rules, method: "POST", target: "/bot123456:REAL-TOKEN-xyz/banChatMember",
               code: "not_allowed", field: nil)
    #expect(rows(log, "tg").first?["path"] as? String == "/bot{key:bot}/banChatMember")
    #expect(!String(decoding: try JSONSerialization.data(withJSONObject: log.list(policy: nil)), as: UTF8.self)
        .contains("REAL-TOKEN"))
}

@Test func theLogIsBoundedAndCounts() throws {
    let policy = try BrokerPolicy.parse(try document())
    let log = RefusalLog()
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    for index in 0..<40 {
        log.record(policy: "hand", rules: policy.rules, method: "GET", target: "/n/\(index)", code: "not_allowed",
                   field: nil, now: start.addingTimeInterval(Double(index)))
    }
    log.record(policy: "hand", rules: policy.rules, method: "GET", target: "/n/39", code: "not_allowed", field: nil,
               now: start.addingTimeInterval(100))
    let kept = rows(log, "hand")
    #expect(kept.count == RefusalLog.perPolicy)
    #expect(!kept.contains { $0["path"] as? String == "/n/0" }, "the oldest went first")
    #expect(kept.first?["path"] as? String == "/n/39" && kept.first?["count"] as? Int == 2, "newest first, counted")
    // Too long to keep: counted, not kept.
    log.record(policy: "hand", rules: policy.rules, method: "GET", target: "/" + String(repeating: "a", count: 300),
               code: "not_allowed", field: nil)
    log.record(policy: "hand", rules: policy.rules, method: "POST", target: "/v1/chat", code: "field_not_allowed",
               field: ("model", String(repeating: "m", count: 200)))
    #expect(((log.list(policy: "hand")["policies"] as? [String: Any])?["hand"] as? [String: Any])?["skipped"] as? Int == 2)
    // A removed policy's refusals go with it.
    log.keep(only: ["other"])
    #expect(rows(log, "hand").isEmpty)
}

@Test func aPlannedRestartHandsTheRefusalsOver() throws {
    let policy = try BrokerPolicy.parse(try document())
    let old = RefusalLog(since: Date(timeIntervalSince1970: 1_700_000_000))
    old.record(policy: "hand", rules: policy.rules, method: "POST", target: "/v1/embeddings", code: "not_allowed", field: nil)
    old.record(policy: "hand", rules: policy.rules, method: "POST", target: "/v1/embeddings", code: "not_allowed", field: nil)
    var saved = old.list(policy: nil)
    var policies = saved["policies"] as! [String: Any]
    var entry = policies["hand"] as! [String: Any]
    entry["refusals"] = (entry["refusals"] as! [[String: Any]]) + [["method": "GET", "path": "x", "code": "nope"]]
    policies["hand"] = entry
    policies["../bad"] = ["refusals": []]
    saved["policies"] = policies
    let new = RefusalLog()
    new.restore(saved)
    let kept = rows(new, "hand")
    #expect(kept.count == 1 && kept[0]["count"] as? Int == 2, "malformed rows are dropped")
    #expect(new.list(policy: nil)["since"] as? String == "2023-11-14T22:13:20.000Z", "the original start is kept")
    #expect((new.list(policy: nil)["policies"] as? [String: Any])?["../bad"] == nil)
}

@Test func refusalsFromTheSameSecondKeepTheirOrderAcrossAPlannedRestart() throws {
    // Found on KVM (#244): the times were carried to the second, so the new
    // broker's order came from the dictionary.
    let policy = try BrokerPolicy.parse(try document())
    let second = Date(timeIntervalSince1970: 1_793_336_525)  // 2026-10-30T05:02:05Z
    let old = RefusalLog(since: second.addingTimeInterval(-60))
    for index in 0..<10 {
        old.record(policy: "hand", rules: policy.rules, method: "GET", target: "/v1/p\(index)", code: "not_allowed",
                   field: nil, now: second.addingTimeInterval(0.05 * Double(index)))
    }
    let before = rows(old, "hand")
    #expect(before.map { $0["path"] as? String } == (0..<10).reversed().map { "/v1/p\($0)" }, "most recent first")
    let new = RefusalLog()
    new.restore(old.list(policy: nil))
    let after = rows(new, "hand")
    #expect(after.map { $0["path"] as? String } == before.map { $0["path"] as? String })
    #expect(after.map { $0["lastSeen"] as? String } == before.map { $0["lastSeen"] as? String })
    #expect(before.first?["lastSeen"] as? String == "2026-10-30T05:02:05.450Z")
}

@Test func equalTimesAreListedInAFixedOrderAndWholeSecondsAreStillRead() throws {
    let policy = try BrokerPolicy.parse(try document())
    let now = Date(timeIntervalSince1970: 1_793_336_525)
    let log = RefusalLog(since: now)
    for (method, target) in [("POST", "/v1/a"), ("GET", "/v1/b"), ("GET", "/v1/a?z=1"), ("GET", "/v1/a")] {
        log.record(policy: "hand", rules: policy.rules, method: method, target: target, code: "not_allowed", field: nil,
                   now: now)
    }
    #expect(rows(log, "hand").map { "\($0["method"]!) \($0["path"]!) \($0["query"]!)" }
            == ["GET /v1/a []", "GET /v1/a [\"z\"]", "GET /v1/b []", "POST /v1/a []"])
    // The same millisecond, as written, is a tie too, whatever the finer time.
    let tie = RefusalLog(since: now)
    tie.record(policy: "hand", rules: policy.rules, method: "GET", target: "/v1/b", code: "not_allowed", field: nil,
               now: now.addingTimeInterval(0.0004))
    tie.record(policy: "hand", rules: policy.rules, method: "GET", target: "/v1/a", code: "not_allowed", field: nil,
               now: now.addingTimeInterval(0.0001))
    #expect(rows(tie, "hand").map { $0["path"] as? String } == ["/v1/a", "/v1/b"])
    let new = RefusalLog()
    new.restore(["since": "2026-10-30T05:00:00Z", "policies": ["hand": ["refusals": [row("GET", "/v1/c")]]]])
    #expect(rows(new, "hand").first?["lastSeen"] as? String == "2026-10-30T09:40:00.000Z")
    #expect(new.list(policy: nil)["since"] as? String == "2026-10-30T05:00:00.000Z")
}

@Test func theManagerKeepsOnlyWhatItExpectsFromTheBroker() {
    let reply: [String: Any] = ["since": "2026-10-30T09:00:00Z", "policies": ["hand": ["skipped": 1, "refusals": [
        row("POST", "/v1/embeddings"),
        ["method": "GET", "path": "/x", "code": "evil", "count": 1, "firstSeen": "a", "lastSeen": "b"],
        ["method": "GET", "path": "no-slash", "code": "not_allowed", "count": 1, "firstSeen": "a", "lastSeen": "b"],
        ["method": "GET", "path": "/x", "code": "not_allowed", "count": 0, "firstSeen": "a", "lastSeen": "b"],
        row("POST", "/v1/chat", field: "model", value: String(repeating: "m", count: 200)),
    ]]]]
    let view = RefusalLog.view(policy: "hand", reply: reply)
    #expect(view.running && view.since == "2026-10-30T09:00:00Z" && view.skipped == 1)
    #expect(view.refusals.map(\.path) == ["/v1/embeddings", "/v1/chat"])
    #expect(view.refusals.last?.field == "model" && view.refusals.last?.value == nil, "an over-long value is dropped")
    let stopped = RefusalLog.view(policy: "hand", reply: nil)
    #expect(!stopped.running && stopped.refusals.isEmpty && stopped.since == nil)
}

@Test func theRefusedPinnedFieldIsReadAsCheckBodyReadsIt() throws {
    let policy = try BrokerPolicy.parse(try document())
    #expect(policy.refusedPinnedField(Array(#"{"model":"gpt-5","messages":"secret"}"#.utf8))! == ("model", "gpt-5"))
    #expect(policy.refusedPinnedField(Array(#"{"model":7}"#.utf8))! == ("model", nil))
    #expect(policy.refusedPinnedField(Array(#"{"model":"m-1","other":"x"}"#.utf8)) == nil, "only pinned fields")
    #expect(policy.refusedPinnedField(Array("not json".utf8)) == nil)
}

// MARK: Suggestions

@Test func eachRefusalGetsTheSmallestChange() throws {
    let data = try document()
    let policy = try BrokerPolicy.parse(data)
    let suggestions = policy.suggestions(for: [
        row("POST", "/v1/embeddings", last: "2026-10-30T09:49:00Z"),
        row("PUT", "/v1/chat", last: "2026-10-30T09:48:00Z"),
        row("GET", "/v1/models/m-9", last: "2026-10-30T09:47:00Z"),
        row("GET", "/v1/items", query: ["limit", "order"], last: "2026-10-30T09:46:00Z"),
        row("POST", "/v1/chat", field: "model", value: "gpt-5", last: "2026-10-30T09:45:00Z"),
        row("POST", "/v1/chat", field: "model", value: nil, last: "2026-10-30T09:44:00Z"),
        row("GET", "/v1/items", query: ["limit"], last: "2026-10-30T09:43:00Z"),  // allowed now: left out
        row("GET", "/v2/users/1234/orders/0f8fad5b-d9cb-469f-a165-70867728950e", count: 2, last: "2026-10-30T09:42:00Z"),
        row("GET", "/v2/users/99/orders/7c9e6679-7425-40de-944b-e07fc1f90ae7", count: 3, last: "2026-10-30T09:41:00Z"),
        row("GET", "/v1/a:b", last: "2026-10-30T09:40:00Z"),
    ], document: data)
    #expect(suggestions.map(\.change) == [
        "add rule POST /v1/embeddings",
        "add rule PUT /v1/chat",
        "allow model m-9 in GET /v1/models/{model}",
        "allow query order in GET /v1/items",
        "allow model gpt-5",
        "none: model isn't a string",
        "add rule GET /v2/users/{id}/orders/{id2}",
        "none: rule.path: invalid segment \"a:b\"",
    ])
    let grouped = try #require(suggestions.first { $0.change.hasPrefix("add rule GET /v2") })
    #expect(grouped.count == 5 && grouped.requests.count == 2 && grouped.lastSeen == "2026-10-30T09:42:00Z")
    #expect(suggestions.last?.edit == nil)
}

@Test func applyingChangesOnlyWhatItNamesAndThenAllowsTheRequests() throws {
    let data = try document()
    let policy = try BrokerPolicy.parse(data)
    let suggestions = policy.suggestions(for: [
        row("POST", "/v1/embeddings"), row("GET", "/v1/models/m-9"), row("GET", "/v1/items", query: ["order"]),
        row("POST", "/v1/chat", field: "model", value: "gpt-5"), row("PUT", "/v1/chat"),
        row("GET", "/v2/users/1234"),
    ], document: data)
    let updated = try BrokerPolicy.apply(suggestions.compactMap(\.edit), to: data)
    let next = try BrokerPolicy.parse(updated)
    for request in suggestions.flatMap(\.requests) {
        #expect(next.test(method: request.method, target: request.target, fields: request.fields).allowed, "\(request.text)")
    }
    // Everything else as it was.
    var before = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    var after = try JSONSerialization.jsonObject(with: updated) as! [String: Any]
    for key in ["rules", "body"] { before[key] = nil; after[key] = nil }
    #expect(NSDictionary(dictionary: before).isEqual(to: after))
    #expect(next.rules.count == policy.rules.count + 3 && next.fieldAllow["model"] == ["m-1", "gpt-5"])
    #expect(next.rules[1].params["model"] == ["m-1", "m-2", "m-9"] && next.rules[2].query == ["limit", "order"])
    // A rule that's there already is merged, never a duplicate.
    let twice = try BrokerPolicy.apply([.addRule(method: "GET", path: "/v1/items", query: ["page"], params: [:])], to: updated)
    #expect(try BrokerPolicy.parse(twice).rules.filter { $0.path == "/v1/items" }.first?.query == ["limit", "order", "page"])
}

@Test func someRefusalsHaveNoSuggestion() throws {
    let github = try BrokerPolicy.parse(try #require(PolicyTemplate.builtIn["github"]).render(
        .init(name: "gh", appId: "123456", installationId: 789)))
    let data = try #require(PolicyTemplate.builtIn["github"]).render(.init(name: "gh", appId: "123456", installationId: 789))
    let suggestions = github.suggestions(for: [row("POST", "/app/installations/789/access_tokens")], document: data)
    #expect(suggestions.map(\.change) == ["none: a GitHub App's own endpoints (/app, /installation) are never allowed"])
    #expect(BrokerPolicy.looksLikeID("12345") && BrokerPolicy.looksLikeID("0123456789abcdef")
            && BrokerPolicy.looksLikeID("0f8fad5b-d9cb-469f-a165-70867728950e"))
    #expect(!BrokerPolicy.looksLikeID("v1") && !BrokerPolicy.looksLikeID("completions") && !BrokerPolicy.looksLikeID("abc"))
}

@Test func suggestionsFromTheSameTimeKeepTheRowsOrder() throws {
    let data = try document()
    let policy = try BrokerPolicy.parse(data)
    let paths = (0..<12).map { "/v3/p\($0)" }
    let suggestions = policy.suggestions(for: paths.map { row("GET", $0, last: "2026-10-30T05:02:05.000Z") }
                                         + [row("GET", "/v3/latest", last: "2026-10-30T05:02:05.001Z")], document: data)
    #expect(suggestions.map(\.change) == ["add rule GET /v3/latest"] + paths.map { "add rule GET \($0)" })
}
