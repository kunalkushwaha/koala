import Foundation
import Testing
@testable import KoalaClient

// B01F2: `koala policy suggest`'s text.

@Test func theSuggestionsAreANumberedTable() {
    let rows = [
        PolicySuggestListing.Row(requests: ["POST /v1/embeddings"], count: 14, lastSeen: "09:40",
                                 change: "add rule POST /v1/embeddings"),
        PolicySuggestListing.Row(requests: ["GET /v1/models?limit"], count: 3, lastSeen: "09:41",
                                 change: "allow query limit in GET /v1/models"),
        PolicySuggestListing.Row(requests: ["GET /v2/users/1234/orders/7", "GET /v2/users/99/orders/8"], count: 5,
                                 lastSeen: "09:42", change: "add rule GET /v2/users/{id}/orders/{id2}"),
    ]
    #expect(PolicySuggestListing.lines(policy: "claw-openai", since: "09:12", rows: rows, skipped: 0) == [
        "Refused by claw-openai since 09:12 (kept in the broker's memory)",
        "#  REQUEST                         TIMES  LAST   SUGGESTION",
        "1  POST /v1/embeddings             14     09:40  add rule POST /v1/embeddings",
        "2  GET /v1/models?limit            3      09:41  allow query limit in GET /v1/models",
        "3  GET /v2/users/1234/orders/7 +1  5      09:42  add rule GET /v2/users/{id}/orders/{id2}",
    ])
    #expect(PolicySuggestListing.lines(policy: "p", since: "Oct 29 09:12", rows: [], skipped: 0)
            == ["No refused requests for p since Oct 29 09:12."])
    #expect(PolicySuggestListing.lines(policy: "p", since: "09:12", rows: [], skipped: 2).last
            == "2 more refused requests were too long to keep (a path over 256 bytes or a value over 128)")
}

@Test func longRequestsAreCutAndEverythingIsEscapedAndFits() {
    let long = "GET /" + String(repeating: "segment/", count: 30)
    let lines = PolicySuggestListing.lines(policy: "p", since: "09:12", rows: [
        .init(requests: [long], count: 1, lastSeen: "09:40", change: "add rule " + long),
        .init(requests: ["GET /x\u{1b}[2J"], count: 1, lastSeen: "09:41", change: "allow model \u{1b}]0;x\u{07}"),
    ], skipped: 0)
    #expect(lines.allSatisfy { $0.count <= 100 }, "\(lines)")
    #expect(lines.contains { $0.contains("1  GET /segment/segment/segment/segmen…  1") })
    #expect(!lines.joined().unicodeScalars.contains { $0.value == 0x1b || $0.value == 0x07 })
    #expect(PolicySuggestListing.listOnly("p") == "Nothing was changed. To choose, run it in a terminal: koala policy suggest p")
}

/// C30 (D19D finding 1): a redirected stdin means nobody answers, so the
/// list only, even with stdout and /dev/tty on a terminal.
@Test func itAsksOnlyWithStdinAndStdoutOnATerminal() {
    #expect(PolicySuggestListing.asks(stdin: true, stdout: true, terminal: true))
    #expect(!PolicySuggestListing.asks(stdin: false, stdout: true, terminal: true))
    #expect(!PolicySuggestListing.asks(stdin: true, stdout: false, terminal: true))
    #expect(!PolicySuggestListing.asks(stdin: true, stdout: true, terminal: false))
}

@Test func timesAreTheClockTodayAndTheDateBefore() throws {
    let zone = try #require(TimeZone(identifier: "Asia/Tokyo"))
    let now = try #require(ISO8601DateFormatter().date(from: "2026-10-30T03:00:00Z"))  // 12:00 in Tokyo
    #expect(PolicySuggestListing.clock("2026-10-30T00:40:00Z", now: now, zone: zone) == "09:40")
    #expect(PolicySuggestListing.clock("2026-10-29T00:40:00Z", now: now, zone: zone) == "Oct 29 09:40")
    #expect(PolicySuggestListing.clock("2026-10-30T00:40:05.450Z", now: now, zone: zone) == "09:40")
    #expect(PolicySuggestListing.clock(nil, now: now, zone: zone) == "-")
}

@Test func policySuggestParses() throws {
    #expect(try CLIArguments.parse(["policy", "suggest", "claw-openai"]).verb == "policy-suggest")
    #expect(try CLIArguments.parse(["policy", "suggest", "claw-openai", "--json"]).json)
    for arguments in [["policy", "suggest"], ["policy", "suggest", "a", "b"], ["policy", "suggest", "a", "--model", "m"]] {
        #expect(throws: CLIUsageError.self, "\(arguments)") { try CLIArguments.parse(arguments) }
    }
}
