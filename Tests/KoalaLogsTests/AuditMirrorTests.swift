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
// L11 (#221): on Linux the line reaches syslog's %s as a C string. A Swift
// String in the va_list is not one: every journal line was empty.
@Test func theJournalLineCarriesTheEvent() {
    let line = #"{"id":"0f2c","kind":"vm.created","sequence":7}"#
    let rendered = UnifiedLogSink.withMessage(line) { arguments -> String in
        var buffer = [CChar](repeating: 0, count: 512)
        _ = vsnprintf(&buffer, buffer.count, "%s", arguments)
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
    #expect(rendered == line)
}
#endif
