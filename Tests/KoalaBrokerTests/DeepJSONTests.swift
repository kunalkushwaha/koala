import Foundation
@testable import KoalaBroker
import Testing

// S02A2C: the broker refuses JSON nested deeper than 64 levels before
// Foundation's recursive parser sees it. Foundation itself accepts up to 512
// levels on macOS 26, which needs about 256 KiB of stack.
private func nested(_ depth: Int, in key: String? = nil) -> Data {
    let value = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
    return Data((key.map { "{\"\($0)\":" + value + "}" } ?? value).utf8)
}

private func pinnedPolicy() throws -> BrokerPolicy {
    let root: [String: Any] = [
        "version": 2, "name": "openai-main",
        "upstream": ["origin": "https://api.example.com"],
        "keys": ["api": "openai-main"], "add": [["header": "authorization", "value": "Bearer {key:api}"]],
        "rules": [["method": "POST", "path": "/v1/chat/completions"]],
        "requestHeaders": ["content-type"], "responseHeaders": ["content-type"],
        "body": ["maxKiB": 64, "contentTypes": ["application/json"], "fieldAllow": ["model": ["model-a"]]],
        "perVM": ["requestsPerMinute": 60, "concurrency": 4, "responseMiB": 8, "timeoutSeconds": 60, "idleSeconds": 10],
    ]
    return try BrokerPolicy.parse(JSONSerialization.data(withJSONObject: root))
}

@Test func aGuestBodyNestedPast64LevelsIsRefusedBeforeParsing() throws {
    let policy = try pinnedPolicy()
    // 65 levels: Foundation would parse it; the broker refuses it unread.
    for body in [nested(65, in: "messages"), nested(65, in: "model"), nested(30_000, in: "model")] {
        #expect(throws: Refusal(400, "bad_json")) {
            try policy.checkBody([UInt8](body), contentType: "application/json")
        }
    }
    // 63 levels inside the object (64 in all) is still a request.
    let body = Data(("{\"model\":\"model-a\",\"messages\":" + String(repeating: "[", count: 63)
        + String(repeating: "]", count: 63) + "}").utf8)
    #expect(throws: Never.self) { try policy.checkBody([UInt8](body), contentType: "application/json") }
}

@Test func brokerJSONMeasuresNestingWithoutRecursion() throws {
    #expect(throws: Never.self) { try BrokerJSON.object(nested(64)) }
    #expect(throws: BrokerJSON.TooDeep(limit: 64)) { try BrokerJSON.object(nested(65)) }
    #expect(throws: BrokerJSON.TooDeep(limit: 64)) { try BrokerJSON.object(nested(30_000)) }
    // Brackets inside strings and escaped quotes are not nesting.
    let text = Data(("[\"" + String(repeating: "[", count: 100) + "\\\"\"]").utf8)
    #expect(throws: Never.self) { try BrokerJSON.object(text) }
    #expect(BrokerJSON.nesting(Data("[{\"a\":[1]},[]]".utf8), stopAbove: 64) == 3)
}

@Test func policiesAndTemplatesNestedPast64LevelsAreRefused() {
    for document in [nested(65), nested(65, in: "rules"), nested(30_000)] {
        #expect(throws: PolicyError.self) { try BrokerPolicy.parse(document) }
        #expect(throws: PolicyError.self) { try PolicyTemplate.parse(document) }
        #expect(throws: PolicyError.self) { try PolicyTemplate.canonical(document) }
    }
}

// S02A2C: S02A1's campaign found PolicyTemplate.parse reporting a different
// fault on two calls with this input (seed 624d3205…): groups were walked in
// dictionary order, which depends on where the dictionary is allocated (it
// moved under ASan). Groups and fields are now checked in sorted order, so
// the input always reports the first group's fault; walked unsorted, the
// same build reported another group's ("rule: unknown field meth[[…").
@Test func aDocumentWithSeveralFaultsReportsTheFirstInSortedOrder() throws {
    let seed = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("fuzz/corpus/broker-policy-template/624d3205dcff797e67e715816c719a33c956dbdd86d1e60d669ccbfe7eec71bc")
    // C28F: the seed is a format 1 template, refused before its groups now;
    // as format 2 (same length) its groups are walked as before.
    let text = try String(contentsOf: seed, encoding: .utf8)
    let template = Data(text.replacingOccurrences(of: "\"format\": 1", with: "\"format\": 2").utf8)
    #expect(template.count == text.utf8.count)
    for _ in 0..<20 {
        #expect(throws: PolicyError("rule.path: an absolute path")) { try PolicyTemplate.parse(template) }
    }
}
