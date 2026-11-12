import Foundation
import KoalaSystem

/// W08D3: one connection the helper refused, as the audit trail keeps it:
/// the protocol, the port and the destination class, never the address or
/// a DNS name (the guest chooses those).
public struct NetworkDenial: Equatable, Sendable {
    public let protocolName: String
    public let port: UInt16
    public let reason: String

    /// The helper's denial reasons; anything else is `unclassified`.
    public static let reasons: Set<String> = [
        "host-address", "prohibited-prefix", "protected-prefix", "non-global-unicast",
        "internet-disabled", "broker-port", "unsupported-protocol", "unsupported-ipv6",
        "route-uncertain", "stale-route-revision", "malformed-address", "active-flow-limit",
        "pending-dial-limit", "broker-unavailable", "guest-unreachable", "listener-error",
        // W19A/W19B: domain grants. The name itself is never recorded.
        "domain-unresolved", "domain-name-not-granted", "domain-address-mismatch", "domain-no-name",
        "domain-not-tls", "domain-peek-timeout", "domain-peek-limit",
    ]

    public init(protocolName: String, port: UInt16, reason: String) {
        self.protocolName = protocolName; self.port = port; self.reason = reason
    }

    /// The `frame-denied` event's `detail` as the helper's contract writer
    /// sends it (`originalKind`, `reason`, `protocol`, `port`). Any missing or
    /// malformed part gives `other`, 0 or `unclassified`; this never fails.
    public init(detail: Any?) {
        let object = detail as? [String: Any] ?? [:]
        let reason = object["reason"] as? String
        self.reason = reason.flatMap { Self.reasons.contains($0) ? $0 : nil } ?? "unclassified"
        if object["originalKind"] as? String == "dns-decision" {
            protocolName = "dns"; port = 53
            return
        }
        switch object["protocol"] as? String {
        case "tcp": protocolName = "tcp"
        case "udp": protocolName = "udp"
        default: protocolName = "other"
        }
        if let number = object["port"] as? NSNumber, !isBooleanNumber(number),
           let value = Int(exactly: number.doubleValue), (0...65_535).contains(value) {
            port = UInt16(value)
        } else {
            port = 0
        }
    }

    /// `<protocol>.<port>.<reason>`, within the audit `transition` grammar.
    public var transition: String { "\(protocolName).\(port).\(reason)" }
}

/// W08D3: one audit row's worth of denials.
public struct FlowDenialRecord: Equatable, Sendable {
    public let vmID: String
    public let runID: String
    public let transition: String
    public let count: Int64

    public init(vmID: String, runID: String, transition: String, count: Int64) {
        self.vmID = vmID; self.runID = runID; self.transition = transition; self.count = count
    }
}

/// W08D3: counts denials per run and reason in fixed windows. The first
/// denial of a window is reported at once; the rest are counted and
/// reported when the window ends or the run closes. Every denial is in
/// exactly one record. `record` is called synchronously from the session's
/// event reader, so it only updates memory.
public final class FlowDenialLedger: @unchecked Sendable {
    public let window: TimeInterval
    private struct Key: Hashable { let runID: String; let reason: String }
    private struct Window { let vmID: String; let start: Date; var pending: Int64; var last: NetworkDenial }
    private let lock = NSLock()
    private var windows: [Key: Window] = [:]
    private var outbox: [FlowDenialRecord] = []

    public init(window: TimeInterval = 60) { self.window = window }

    public func record(vmID: String, runID: String, _ denial: NetworkDenial, at now: Date = Date()) {
        lock.withLock {
            let key = Key(runID: runID, reason: denial.reason)
            if var current = windows[key], now < current.start.addingTimeInterval(window) {
                current.pending += 1; current.last = denial
                windows[key] = current
                return
            }
            if let ended = windows[key], ended.pending > 0 {
                outbox.append(FlowDenialRecord(vmID: ended.vmID, runID: runID,
                                               transition: ended.last.transition, count: ended.pending))
            }
            outbox.append(FlowDenialRecord(vmID: vmID, runID: runID, transition: denial.transition, count: 1))
            windows[key] = Window(vmID: vmID, start: now, pending: 0, last: denial)
        }
    }

    /// Ends a run's windows: their pending counts join the outbox.
    public func close(runID: String) {
        lock.withLock {
            for (key, current) in windows where key.runID == runID {
                if current.pending > 0 {
                    outbox.append(FlowDenialRecord(vmID: current.vmID, runID: runID,
                                                   transition: current.last.transition, count: current.pending))
                }
                windows.removeValue(forKey: key)
            }
        }
    }

    /// The records to write now: those reported at once, then every ended
    /// window's pending count. Ended windows are forgotten.
    public func take(at now: Date = Date()) -> [FlowDenialRecord] {
        lock.withLock {
            for (key, current) in windows where now >= current.start.addingTimeInterval(window) {
                if current.pending > 0 {
                    outbox.append(FlowDenialRecord(vmID: current.vmID, runID: key.runID,
                                                   transition: current.last.transition, count: current.pending))
                }
                windows.removeValue(forKey: key)
            }
            defer { outbox.removeAll() }
            return outbox
        }
    }
}
