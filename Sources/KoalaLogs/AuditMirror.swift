import Foundation
import KoalaCore
#if canImport(os)
import os
#endif

/// W08D4: where mirrored audit lines go.
public protocol AuditLogSink: Sendable {
    func write(_ line: String)
}

/// macOS: the unified log, subsystem `dev.koala`, category `audit`, at the
/// default level (kept on disk; info and debug aren't). The line is public:
/// every audit field has a closed grammar (`AuditEventInput`), so it holds no
/// free text, guest bytes or credential values. Linux: syslog(3) with the
/// identifier `koala-audit`, which journald collects (the manager's own
/// stderr goes to its log file, not the journal).
public struct UnifiedLogSink: AuditLogSink {
    #if canImport(os)
    private let logger = Logger(subsystem: "dev.koala", category: "audit")
    public func write(_ line: String) { logger.log(level: .default, "\(line, privacy: .public)") }
    public init() {}
    #else
    public func write(_ line: String) {
        // syslog(3) is variadic; vsyslog takes the list. The line is an
        // argument, never the format.
        Self.withMessage(line) { vsyslog(LOG_NOTICE, "%s", $0) }
    }

    /// L11: the line as a C string for `%s`. A Swift String in the va_list
    /// is not one, and gave every journal line an empty message.
    static func withMessage<R>(_ line: String, _ body: (CVaListPointer) -> R) -> R {
        line.withCString { message in withVaList([message]) { body($0) } }
    }
    public init() { Self.open }
    /// openlog(3) keeps the identifier's pointer: a copy that is never freed.
    private static let open: Void = openlog(strdup("koala-audit"), LOG_PID, LOG_USER)
    #endif
}

/// W08D4: copies audit rows, in sequence order, to a sink. Its position is
/// the `unified-log` row of `audit_cursors`: a sequence cursor is safe
/// (SQLite serializes writers and AUTOINCREMENT never reuses a sequence),
/// unlike the time cursor W08A3 dropped. A first start begins at the current
/// high-water mark; a pruned range gives one gap line. Delivery is at least
/// once: a crash between writing and saving the cursor repeats those lines.
public actor AuditMirror {
    public static let cursorName = "unified-log"
    private let store: StateStore
    private let sink: any AuditLogSink
    private let batch: Int

    public init(store: StateStore, sink: any AuditLogSink = UnifiedLogSink(), batch: Int = 256) {
        self.store = store; self.sink = sink; self.batch = max(1, min(batch, 1_000))
    }

    /// One pass; returns the rows written (gap lines not counted).
    @discardableResult
    public func pass() async throws -> Int {
        guard let cursor = try await store.auditCursor(Self.cursorName) else {
            try await store.setAuditCursor(Self.cursorName, to: try await store.auditHighWater())
            return 0
        }
        let events = try await store.auditEvents(after: cursor, limit: batch).events
        guard let first = events.first, let last = events.last else { return 0 }
        if first.sequence > cursor + 1 {
            sink.write(Self.json(["event": "event-gap", "from": cursor + 1, "firstAvailable": first.sequence]))
        }
        for record in events { sink.write(Self.line(record)) }
        try await store.setAuditCursor(Self.cursorName, to: last.sequence)
        return events.count
    }

    /// Passes once a second until cancelled; a full batch goes on at once.
    public func run(every interval: Duration = .seconds(1)) async {
        while !Task.isCancelled {
            var written = 0
            repeat { written = (try? await pass()) ?? 0 } while written >= batch && !Task.isCancelled
            try? await Task.sleep(for: interval)
        }
    }

    /// The event as `GET /v1/events` sends it, with the row's `id` and
    /// without a reader's cursor.
    static func line(_ record: AuditEventRecord) -> String {
        let event = record.event
        var object: [String: Any] = [
            "id": record.id, "sequence": record.sequence, "recordedAt": record.recordedAt,
            "kind": event.kind.rawValue,
        ]
        let optional: [(String, Any?)] = [
            ("operationId", event.operationID), ("vmId", event.vmID), ("runId", event.runID),
            ("executionId", event.executionID), ("transition", event.transition),
            ("errorCode", event.errorCode), ("grantDigest", event.grantDigest), ("count", event.count),
        ]
        for (key, value) in optional { if let value { object[key] = value } }
        return json(object)
    }

    static func json(_ object: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
