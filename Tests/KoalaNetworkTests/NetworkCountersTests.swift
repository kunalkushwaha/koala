import Foundation
@testable import KoalaNetwork
import Testing

// W17C: koala-net's NIC totals, as the session's event state accepts them.

private func state() -> NetworkEventState {
    NetworkEventState(
        runId: "run-1", maxFlows: 2, requested: [], phase: .active, lastSequence: 1, routeRevision: 1,
        activeFlows: 0, openedFlows: 0, closedFlows: 0, denialEvents: 0, published: [], closeReason: nil)
}

private func counters(_ sequence: Int, _ detail: Any) -> Data {
    try! JSONSerialization.data(withJSONObject: [
        "schemaVersion": 1, "runId": "run-1", "sequence": sequence, "kind": "counters", "routeRevision": 1,
        "detail": detail,
    ])
}

private func totals(_ sent: Int, _ received: Int, _ sentPackets: Int = 1, _ receivedPackets: Int = 1) -> [String: Any] {
    ["guestSentBytes": sent, "guestReceivedBytes": received, "guestSentPackets": sentPackets,
     "guestReceivedPackets": receivedPackets]
}

@Test func countersEventsCarryTheLatestTotals() throws {
    var session = state()
    #expect(try session.apply(counters(2, totals(100, 2_000))) == "counters")
    #expect(session.counters == NetworkCounters(
        guestSentBytes: 100, guestReceivedBytes: 2_000, guestSentPackets: 1, guestReceivedPackets: 1))
    // Equal totals (the final report of an idle session) are accepted.
    _ = try session.apply(counters(3, totals(100, 2_000)))
    _ = try session.apply(counters(4, totals(9_007_199_254_740_991, 2_001, 5, 5)))
    #expect(session.counters.guestSentBytes == 9_007_199_254_740_991)
    #expect(session.lastSequence == 4 && session.denial == nil)
}

@Test func malformedOrBackwardCountersFailTheSession() throws {
    var session = state()
    _ = try session.apply(counters(2, totals(100, 200, 3, 4)))
    let before = session
    for detail: Any in [
        totals(99, 200, 3, 4), totals(100, 199, 3, 4), totals(100, 200, 2, 4), totals(100, 200, 3, 3),
        totals(100, 200, 3, 4).merging(["extra": 1]) { $1 },
        ["guestSentBytes": 100, "guestReceivedBytes": 200, "guestSentPackets": 3],
        totals(100, 200, 3, 4).merging(["guestSentBytes": true]) { $1 },
        totals(100, 200, 3, 4).merging(["guestSentBytes": 100.5]) { $1 },
        totals(100, 200, 3, 4).merging(["guestSentBytes": -1]) { $1 },
        totals(100, 200, 3, 4).merging(["guestSentBytes": "100"]) { $1 },
        totals(100, 200, 3, 4).merging(["guestSentBytes": 9_007_199_254_740_992]) { $1 },
        "text",
    ] {
        #expect(throws: NetworkProviderError.self) { try session.apply(counters(3, detail)) }
        #expect(session == before, "a refused counters event changed the state")
    }
    var missing = state()
    #expect(throws: NetworkProviderError.self) {
        try missing.apply(try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "runId": "run-1", "sequence": 2, "kind": "counters", "routeRevision": 1]))
    }
}
