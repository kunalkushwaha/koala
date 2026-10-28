import Foundation
import Testing
@_spi(Testing) @testable import KoalaCore
@testable import KoalaLogs

// W08D4: the audit mirror's cursor, first start, gaps, restarts and lines.

private final class Lines: AuditLogSink, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func write(_ line: String) { lock.withLock { stored.append(line) } }
    var all: [String] { lock.withLock { stored } }
    var objects: [[String: Any]] {
        all.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
}

@Test func theMirrorCopiesEachRowOnceFromItsCursor() async throws {
    let root = URL(fileURLWithPath: "/tmp/kam-\(UUID().uuidString.prefix(8).lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root.appendingPathComponent("state"))
    func add(_ count: Int, retain: String = "2099-01-01T00:00:00.000Z") async throws {
        for _ in 0..<count {
            _ = try await store.recordAudit(try AuditEventInput(kind: .vmStopped, vmID: "vm-a"),
                                            id: UUID().uuidString.lowercased(),
                                            at: "2027-01-01T00:00:00.000Z", retainUntil: retain)
        }
    }
    // History before the first start is not replayed.
    try await add(3)
    let lines = Lines()
    let mirror = AuditMirror(store: store, sink: lines, batch: 2)
    #expect(try await mirror.pass() == 0 && lines.all.isEmpty)
    #expect(try await store.auditCursor(AuditMirror.cursorName) == 3)

    // New rows, in batches, in order, each once.
    try await add(3)
    #expect(try await mirror.pass() == 2)
    #expect(try await mirror.pass() == 1)
    #expect(try await mirror.pass() == 0)
    #expect(lines.objects.compactMap { ($0["sequence"] as? NSNumber)?.int64Value } == [4, 5, 6])
    let first = try #require(lines.objects.first)
    #expect(first["kind"] as? String == "vm.stopped" && first["vmId"] as? String == "vm-a"
            && (first["id"] as? String)?.count == 36 && first["cursor"] == nil)
    // One compact line each, keys sorted.
    #expect(lines.all.allSatisfy { !$0.contains("\n") })
    #expect(lines.all.first?.hasPrefix("{\"id\":") == true)

    // A restarted mirror resumes after the cursor: nothing repeated.
    try await add(1)
    let again = AuditMirror(store: store, sink: lines, batch: 256)
    #expect(try await again.pass() == 1)
    #expect(lines.objects.compactMap { ($0["sequence"] as? NSNumber)?.int64Value } == [4, 5, 6, 7])

    // Rows pruned while the mirror was behind give one gap line.
    try await add(2, retain: "2027-01-02T00:00:00.000Z")   // 8, 9: pruned below
    try await add(1)                                          // 10
    _ = try await store.pruneAudit(before: "2027-01-03T00:00:00.000Z")
    #expect(try await again.pass() == 1)
    let tail = Array(lines.objects.suffix(2))
    #expect(tail.first?["event"] as? String == "event-gap"
            && (tail.first?["from"] as? NSNumber)?.int64Value == 8
            && (tail.first?["firstAvailable"] as? NSNumber)?.int64Value == 10)
    #expect((tail.last?["sequence"] as? NSNumber)?.int64Value == 10)
    #expect(try await store.auditCursor(AuditMirror.cursorName) == 10)
    await #expect(throws: StateStoreError.self) { try await store.setAuditCursor("x", to: -1) }
}

#if os(Linux)
// L11A (#221): on Linux each line is one syslog datagram with its own tag;
// the process's other syslog messages keep their own name.

/// A recording `/dev/log`: a datagram socket bound at a path.
private final class Receiver {
    let path: String
    let descriptor: Int32
    init(path: String) throws {
        self.path = path
        unlink(path)
        descriptor = socket(AF_UNIX, Int32(SOCK_DGRAM.rawValue), 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(descriptor >= 0 && bound == 0)
        var wait = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
    }
    /// Every datagram queued now.
    func drain() -> [String] {
        var received: [String] = []
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            guard count > 0 else { return received }
            received.append(String(decoding: buffer.prefix(count), as: UTF8.self))
        }
    }
    func close() { Glibc.close(descriptor); unlink(path) }
}

private func socketPath() -> String { "/tmp/kal-\(UUID().uuidString.prefix(8).lowercased()).sock" }

@Test func eachLineIsOneTaggedDatagram() throws {
    let receiver = try Receiver(path: socketPath())
    defer { receiver.close() }
    let sink = SyslogDatagram(path: receiver.path, tag: "koala-audit")
    let lines = [#"{"id":"0f2c","kind":"vm.created","sequence":7}"#, #"{"event":"event-gap","from":8}"#]
    for line in lines { sink.send(line) }
    let received = receiver.drain()
    #expect(received.count == 2 && sink.dropped == 0)
    let pattern = try Regex(#"^<13>[A-Z][a-z]{2} [ 1-3][0-9] [0-9]{2}:[0-9]{2}:[0-9]{2} koala-audit\[([0-9]+)\]: (.*)$"#)
    for (datagram, line) in zip(received, lines) {
        let match = try #require(try pattern.wholeMatch(in: datagram))
        #expect(String(match.output[1].substring ?? "") == String(getpid()))
        #expect(String(match.output[2].substring ?? "") == line)
    }
    // The time as glibc's syslog(3) writes it: a one-digit day is padded with a space.
    var day = tm(); day.tm_year = 126; day.tm_mon = 9; day.tm_mday = 3; day.tm_hour = 4; day.tm_min = 5; day.tm_sec = 6
    day.tm_isdst = -1
    #expect(SyslogDatagram.frame("x", tag: "t", pid: 42, at: mktime(&day)) == "<13>Oct  3 04:05:06 t[42]: x")
}

@Test func aLostDaemonDropsLinesUntilItIsBack() throws {
    let path = socketPath()
    var receiver = try Receiver(path: path)
    let sink = SyslogDatagram(path: path, tag: "koala-audit")
    sink.send("one")
    #expect(receiver.drain().count == 1)
    receiver.close()                       // the daemon stops: the line is dropped
    sink.send("two")
    #expect(sink.dropped == 1)
    receiver = try Receiver(path: path)    // and comes back at the same path
    defer { receiver.close() }
    sink.send("three")
    let received = receiver.drain()
    #expect(received.count == 1 && received.first?.hasSuffix(": three") == true && sink.dropped == 1)
}

@Test func aFullQueueNeverBlocksTheWriter() throws {
    let receiver = try Receiver(path: socketPath())
    defer { receiver.close() }
    let sink = SyslogDatagram(path: receiver.path, tag: "koala-audit")
    let line = String(repeating: "x", count: 1_000)
    // Nobody reads: the kernel's queue fills, and the rest are dropped.
    for _ in 0..<5_000 { sink.send(line) }
    let dropped = sink.dropped
    #expect(dropped > 0)
    #expect(receiver.drain().count + dropped == 5_000)
}

// The KVM and rsyslog harnesses run this with KOALA_SYSLOG_PROBE=NONCE and
// read where the two lines went (L11A AC4, AC6).
@Test(.enabled(if: ProcessInfo.processInfo.environment["KOALA_SYSLOG_PROBE"] != nil))
func syslogProbe() {
    let nonce = ProcessInfo.processInfo.environment["KOALA_SYSLOG_PROBE"] ?? ""
    UnifiedLogSink().write(#"{"probe":"\#(nonce)"}"#)
    // As libdispatch reports its errors: syslog(3), no openlog of its own.
    "plain \(nonce)".withCString { message in withVaList([message]) { vsyslog(LOG_NOTICE, "%s", $0) } }
    #expect(UnifiedLogSink.socket.dropped == 0)
}
#endif

// W18: how far behind the copy is, and the sink's drops for `system info`.
private final class DroppingLines: AuditLogSink, @unchecked Sendable {
    func write(_ line: String) {}
    var droppedLines: Int? { 3 }
    var destination: String { "syslog (koala-audit)" }
}

@Test func theMirrorReportsWhatIsWaitingAndWhatWasDropped() async throws {
    let root = URL(fileURLWithPath: "/tmp/kam-\(UUID().uuidString.prefix(8).lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root.appendingPathComponent("state"))
    func add(_ count: Int) async throws {
        for _ in 0..<count {
            _ = try await store.recordAudit(try AuditEventInput(kind: .vmStopped, vmID: "vm-a"),
                                            id: UUID().uuidString.lowercased(),
                                            at: "2027-01-01T00:00:00.000Z", retainUntil: "2099-01-01T00:00:00.000Z")
        }
    }
    let mirror = AuditMirror(store: store, sink: DroppingLines(), batch: 2)
    // Before the first pass nothing is behind: the copy starts at the high water.
    try await add(2)
    #expect(try await mirror.status() == AuditCopyStatus(destination: "syslog (koala-audit)", behind: 0, droppedLines: 3))
    _ = try await mirror.pass()
    try await add(3)
    #expect(try await mirror.status().behind == 3)
    _ = try await mirror.pass(); _ = try await mirror.pass()
    #expect(try await mirror.status().behind == 0)
    // A sink with no failure signal reports null, not zero.
    let quiet = AuditMirror(store: store, sink: Lines())
    let status = try await quiet.status()
    #expect(status.droppedLines == nil)
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any]
    #expect(json?["droppedLines"] is NSNull, "null is written, not left out")
}
