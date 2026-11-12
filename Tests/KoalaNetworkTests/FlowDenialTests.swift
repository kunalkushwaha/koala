import Foundation
import KoalaNetwork
import Testing

// W08D3: denials as the audit trail keeps them, and their per-window counts.

@Test func denialDetailsBecomeClassProtocolAndPort() {
    let dial = NetworkDenial(detail: ["originalKind": "dial-decision", "reason": "prohibited-prefix",
                                      "protocol": "tcp", "port": 22, "finalAddress": "10.0.0.1"])
    #expect(dial == NetworkDenial(protocolName: "tcp", port: 22, reason: "prohibited-prefix"))
    #expect(dial.transition == "tcp.22.prohibited-prefix")
    let dns = NetworkDenial(detail: ["originalKind": "dns-decision", "reason": "internet-disabled",
                                     "name": "secret.example", "protocol": "udp", "port": 9])
    #expect(dns.transition == "dns.53.internet-disabled", "a DNS name or address is never kept")
    let limit = NetworkDenial(detail: ["originalKind": "flow-denied", "reason": "active-flow-limit", "protocol": "udp"])
    #expect(limit.transition == "udp.0.active-flow-limit")
    // Anything malformed is counted, never refused.
    for detail: Any? in [nil, [:] as [String: Any], "text", ["reason": "made-up", "protocol": "icmp", "port": -1],
                         ["reason": 7, "protocol": true, "port": 70_000], ["port": true], ["port": 22.5]] {
        let denial = NetworkDenial(detail: detail)
        #expect(denial.reason == "unclassified" || NetworkDenial.reasons.contains(denial.reason))
        #expect(["tcp", "udp", "dns", "other"].contains(denial.protocolName))
    }
    #expect(NetworkDenial(detail: ["reason": "made-up"]).transition == "other.0.unclassified")
    #expect(NetworkDenial(detail: ["port": true, "protocol": "tcp"]).port == 0, "a boolean is not a port")
    // Every reason fits the audit transition grammar at its longest port.
    for reason in NetworkDenial.reasons {
        #expect(NetworkDenial(protocolName: "other", port: 65_535, reason: reason).transition.count <= 64)
    }
}

@Test func theLedgerCountsEveryDenialInBoundedRows() {
    let ledger = FlowDenialLedger(window: 60)
    let start = Date(timeIntervalSince1970: 1_000_000)
    let lan = NetworkDenial(protocolName: "tcp", port: 22, reason: "prohibited-prefix")
    let host = NetworkDenial(protocolName: "tcp", port: 8080, reason: "host-address")
    // The first denial of a window is reported at once; the rest wait.
    ledger.record(vmID: "vm-a", runID: "run-a", lan, at: start)
    ledger.record(vmID: "vm-a", runID: "run-a", lan, at: start.addingTimeInterval(1))
    ledger.record(vmID: "vm-a", runID: "run-a", host, at: start.addingTimeInterval(2))
    #expect(ledger.take(at: start.addingTimeInterval(3)) == [
        FlowDenialRecord(vmID: "vm-a", runID: "run-a", transition: "tcp.22.prohibited-prefix", count: 1),
        FlowDenialRecord(vmID: "vm-a", runID: "run-a", transition: "tcp.8080.host-address", count: 1),
    ])
    ledger.record(vmID: "vm-a", runID: "run-a", lan, at: start.addingTimeInterval(4))
    #expect(ledger.take(at: start.addingTimeInterval(5)).isEmpty)
    // The window's end reports what it counted: 2 more for prohibited-prefix.
    #expect(ledger.take(at: start.addingTimeInterval(61)) == [
        FlowDenialRecord(vmID: "vm-a", runID: "run-a", transition: "tcp.22.prohibited-prefix", count: 2),
    ])
    // A denial after an ended but untaken window reports both, in order.
    ledger.record(vmID: "vm-a", runID: "run-b", lan, at: start)
    ledger.record(vmID: "vm-a", runID: "run-b", lan, at: start.addingTimeInterval(10))
    ledger.record(vmID: "vm-a", runID: "run-b", lan, at: start.addingTimeInterval(70))
    #expect(ledger.take(at: start.addingTimeInterval(71)).map(\.count) == [1, 1, 1])
    // Closing a run reports its pending count (the window from 70 s holds
    // the denials at 72 and 73 s) and forgets it.
    ledger.record(vmID: "vm-a", runID: "run-b", lan, at: start.addingTimeInterval(72))
    ledger.record(vmID: "vm-a", runID: "run-b", lan, at: start.addingTimeInterval(73))
    ledger.close(runID: "run-b")
    #expect(ledger.take(at: start.addingTimeInterval(74)) == [
        FlowDenialRecord(vmID: "vm-a", runID: "run-b", transition: "tcp.22.prohibited-prefix", count: 2),
    ])
    #expect(ledger.take(at: start.addingTimeInterval(500)).isEmpty)
}

@Test func aHundredThousandDenialsStayBoundedAndCounted() {
    let ledger = FlowDenialLedger(window: 60)
    let start = Date(timeIntervalSince1970: 2_000_000)
    let reasons = ["prohibited-prefix", "host-address", "non-global-unicast", "internet-disabled"]
    var rows: [FlowDenialRecord] = []
    // 100,000 denials over 10 minutes, four reasons, every port.
    for index in 0..<100_000 {
        let reason = reasons[index % reasons.count]
        ledger.record(vmID: "vm-a", runID: "run-a",
                      NetworkDenial(protocolName: "tcp", port: UInt16(index % 65_536), reason: reason),
                      at: start.addingTimeInterval(Double(index) * 0.006))
        if index % 1_000 == 0 { rows += ledger.take(at: start.addingTimeInterval(Double(index) * 0.006)) }
    }
    ledger.close(runID: "run-a")
    rows += ledger.take(at: start.addingTimeInterval(601))
    #expect(rows.reduce(0) { $0 + $1.count } == 100_000, "every denial is counted once")
    // Ten windows a reason: at most a first and a closing row each.
    #expect(rows.count <= reasons.count * 11 * 2, "\(rows.count) rows")
}

// W19B: koala-net's domain refusals are classified; the name is never kept.
@Test func domainRefusalsAreClassifiedWithoutTheirName() {
    for reason in ["domain-unresolved", "domain-name-not-granted", "domain-address-mismatch", "domain-no-name",
                   "domain-not-tls", "domain-peek-timeout", "domain-peek-limit"] {
        let denial = NetworkDenial(detail: ["originalKind": "dial-decision", "reason": reason, "protocol": "tcp",
                                            "port": 443, "name": "secret.example.com", "bytes": 517])
        #expect(denial.transition == "tcp.443.\(reason)")
    }
}
