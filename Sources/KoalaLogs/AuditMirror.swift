import Foundation
import KoalaCore
#if canImport(os)
import os
#else
import Glibc
#endif

/// W08D4: where mirrored audit lines go.
public protocol AuditLogSink: Sendable {
    func write(_ line: String)
    /// W18: lines dropped since the start, or nil where the log gives no
    /// failure signal (macOS's `os.Logger`).
    var droppedLines: Int? { get }
    /// W18: where the lines go, in words.
    var destination: String { get }
}

extension AuditLogSink {
    public var droppedLines: Int? { nil }
    public var destination: String { "a test sink" }
}

/// macOS: the unified log, subsystem `dev.koala`, category `audit`, at the
/// default level (kept on disk; info and debug aren't). The line is public:
/// every audit field has a closed grammar (`AuditEventInput`), so it holds no
/// free text, guest bytes or credential values. Linux: a syslog datagram to
/// `/dev/log` tagged `koala-audit`, which journald or rsyslog collects (the
/// manager's own stderr goes to its log file, not the journal).
public struct UnifiedLogSink: AuditLogSink {
    #if canImport(os)
    private let logger = Logger(subsystem: "dev.koala", category: "audit")
    public func write(_ line: String) { logger.log(level: .default, "\(line, privacy: .public)") }
    public init() {}
    public var destination: String { "the unified log (dev.koala, audit)" }
    #else
    public func write(_ line: String) { Self.socket.send(line) }
    public init() {}
    public var destination: String { "syslog (koala-audit)" }
    public var droppedLines: Int? { Self.socket.dropped }
    /// L11A (#221): not openlog(3), which would tag every syslog message of
    /// the process (libdispatch's among them) as `koala-audit`.
    static let socket = SyslogDatagram(path: "/dev/log", tag: "koala-audit")
    #endif
}

#if !canImport(os)
/// L11A (#221): one line, one RFC 3164 datagram to a syslog socket, with its
/// own tag. Never blocks: a line that can't be sent (a full queue, no log
/// daemon, too large) is dropped and counted. A restarted daemon is
/// reconnected on the next line.
final class SyslogDatagram: @unchecked Sendable {
    let path: String
    let tag: String
    private let lock = NSLock()
    private var descriptor: Int32 = -1
    private var drops = 0

    init(path: String, tag: String) { self.path = path; self.tag = tag }
    deinit { if descriptor >= 0 { close(descriptor) } }

    /// Lines dropped since the start.
    var dropped: Int { lock.withLock { drops } }

    func send(_ line: String) {
        let datagram = Array(Self.frame(line, tag: tag, pid: getpid(), at: time(nil)).utf8)
        lock.withLock {
            for attempt in 0..<2 {
                if descriptor < 0 { descriptor = Self.connect(path) }
                guard descriptor >= 0 else { break }
                let sent = datagram.withUnsafeBytes {
                    Glibc.send(descriptor, $0.baseAddress, $0.count, Int32(MSG_DONTWAIT | MSG_NOSIGNAL))
                }
                if sent == datagram.count { return }
                // The daemon restarted or went away: reconnect once.
                guard sent < 0, attempt == 0, [ECONNREFUSED, ENOENT, ENOTCONN].contains(errno) else { break }
                close(descriptor); descriptor = -1
            }
            drops += 1
        }
    }

    /// `<13>Oct 28 03:28:08 koala-audit[PID]: LINE`: user.notice, then the
    /// local time as glibc's syslog(3) writes it.
    static func frame(_ line: String, tag: String, pid: pid_t, at seconds: time_t) -> String {
        var clock = seconds, local = tm()
        localtime_r(&clock, &local)
        var stamp = [CChar](repeating: 0, count: 32)
        let length = strftime(&stamp, stamp.count, "%h %e %T", &local)
        let time = String(decoding: stamp.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return "<13>\(time) \(tag)[\(pid)]: \(line)"
    }

    private static func connect(_ path: String) -> Int32 {
        let fd = socket(AF_UNIX, Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else { return -1 }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); return -1 }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { close(fd); return -1 }
        return fd
    }
}
#endif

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

    /// W18: how far the copy is behind the audit table, and what the sink
    /// dropped. Before the first pass nothing is behind (it starts at the
    /// high-water mark).
    public func status() async throws -> AuditCopyStatus {
        let high = try await store.auditHighWater()
        let cursor = try await store.auditCursor(Self.cursorName) ?? high
        return AuditCopyStatus(destination: sink.destination, behind: max(0, high - cursor),
                               droppedLines: sink.droppedLines)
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

/// W18: the audit copy's state for `koala system info`.
public struct AuditCopyStatus: Codable, Equatable, Sendable {
    public let destination: String
    public let behind: Int64
    /// Nil where the platform's log reports no failures (macOS).
    public let droppedLines: Int?
    public init(destination: String, behind: Int64, droppedLines: Int?) {
        self.destination = destination; self.behind = behind; self.droppedLines = droppedLines
    }

    enum CodingKeys: String, CodingKey { case destination, behind, droppedLines }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(destination, forKey: .destination)
        try container.encode(behind, forKey: .behind)
        try container.encode(droppedLines, forKey: .droppedLines)  // null on macOS, not absent
    }
}
