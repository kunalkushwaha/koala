import Foundation

// W08A1: the SQLite half of the log spool. Segment files are owned by
// `KoalaLogs.LogSpool`; these rows are the only authority for which bytes and
// gaps are discoverable.

public enum LogChannel: String, Codable, CaseIterable, Sendable {
    case serial, stdout, stderr, pty

    public var code: UInt8 {
        switch self {
        case .serial: 0
        case .stdout: 1
        case .stderr: 2
        case .pty: 3
        }
    }

    public init?(code: UInt8) {
        guard let value = Self.allCases.first(where: { $0.code == code }) else { return nil }
        self = value
    }
}

public enum LogGapReason: String, Codable, Sendable {
    case dropped, quota, evicted, corrupt, missing
}

public struct LogStreamRecord: Equatable, Sendable {
    public let id: String
    public let vmID: String
    public let runID: String
    public let executionID: String?
    public let channel: LogChannel
    public let nextSequence: Int64
    public let firstRetainedSequence: Int64
    public let retainedBytes: Int64
    public let terminal: Bool
    public let truncated: Bool
    public let createdAt: String
    public let terminalAt: String?
    public let retainUntil: String?
    /// The producer's committed position (worker frame sequence or serial
    /// file offset).
    public let sourceCursor: Int64
}

public struct LogSegmentRecord: Equatable, Sendable {
    public let streamID: String
    public let index: Int64
    public let fileName: String
    public let firstSequence: Int64
    public let nextSequence: Int64
    public let committedBytes: Int64
    public let active: Bool
}

public struct LogGapRecord: Equatable, Sendable {
    public let streamID: String
    public let firstSequence: Int64
    public let lastSequence: Int64
    public let reason: LogGapReason
    public let byteCount: Int64
}

public struct LogStreamCreation: Sendable {
    public let id: String
    public let vmID: String
    public let runID: String
    public let executionID: String?
    public let channel: LogChannel
    public let createdAt: String

    public init(id: String, vmID: String, runID: String, executionID: String?,
                channel: LogChannel, createdAt: String) {
        self.id = id; self.vmID = vmID; self.runID = runID
        self.executionID = executionID; self.channel = channel; self.createdAt = createdAt
    }
}

/// One committed append: `records` sequences and `bytes` file bytes.
public struct LogAppendCommit: Sendable {
    public let streamID: String
    public let segmentIndex: Int64
    public let records: Int64
    public let bytes: Int64
    public let payloadBytes: Int64
    /// The highest producer cursor covered by these records.
    public let sourceCursor: Int64?

    public init(streamID: String, segmentIndex: Int64, records: Int64, bytes: Int64,
                payloadBytes: Int64, sourceCursor: Int64? = nil) {
        self.streamID = streamID; self.segmentIndex = segmentIndex
        self.records = records; self.bytes = bytes; self.payloadBytes = payloadBytes
        self.sourceCursor = sourceCursor
    }
}

/// Recovery's verdict on one segment, applied in one transaction.
public enum LogSegmentRepair: Sendable {
    /// The file is gone; committed bytes become a `missing` gap.
    case missing
    /// Records from `validNextSequence` on were damaged; the segment keeps
    /// `validBytes` (and `validPayloadBytes` of payload) and is sealed.
    case truncated(validNextSequence: Int64, validBytes: Int64, validPayloadBytes: Int64)
}

public enum AuditKind: String, Codable, CaseIterable, Sendable {
    case vmCreated = "vm.created"
    case vmStarted = "vm.started"
    case vmStopped = "vm.stopped"
    case vmFailed = "vm.failed"
    case vmTerminationUnknown = "vm.termination-unknown"
    /// S01B2A: the run lost its network session (error NETWORK_HELPER_LOST).
    case vmDegraded = "vm.degraded"
    /// S01B2: a run's network session was activated (grant digest: policy
    /// digest; count: published listeners).
    case networkAttached = "network.attached"
    case vmDeleted = "vm.deleted"
    case operationFailed = "operation.failed"
    case executionTerminal = "execution.terminal"
    /// W08D2: a stopped VM's spec was replaced (grant digest: the new
    /// authority digest; count: the new generation; transition:
    /// grants-changed or grants-unchanged). Replaces the never-emitted
    /// `grant.changed`.
    case specUpdated = "spec.updated"
    case flowDenied = "flow.denied"
    case cleanupCompleted = "cleanup.completed"
    case logDropped = "log.dropped"
    case logEvicted = "log.evicted"
    case logQuotaExhausted = "log.quota-exhausted"
    case logRecovered = "log.recovered"
}

/// Bounded, structured audit facts. Every field has a closed grammar, so
/// credential values, raw guest bytes and free text cannot be stored.
public struct AuditEventInput: Equatable, Sendable {
    public let kind: AuditKind
    public let operationID: String?
    public let vmID: String?
    public let runID: String?
    public let executionID: String?
    public let transition: String?
    public let errorCode: String?
    public let grantDigest: String?
    public let count: Int64?

    public init(kind: AuditKind, operationID: String? = nil, vmID: String? = nil,
                runID: String? = nil, executionID: String? = nil, transition: String? = nil,
                errorCode: String? = nil, grantDigest: String? = nil, count: Int64? = nil) throws {
        func check(_ value: String?, _ name: String, _ allowed: (UInt8) -> Bool) throws {
            guard let value else { return }
            let bytes = Array(value.utf8)
            guard (1...64).contains(bytes.count), bytes.allSatisfy(allowed) else {
                throw StateStoreError.invalidInput("audit \(name)")
            }
        }
        let identifier: (UInt8) -> Bool = { (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2d }
        for (value, name) in [(operationID, "operationId"), (vmID, "vmId"), (runID, "runId"),
                              (executionID, "executionId")] {
            try check(value, name, identifier)
        }
        try check(transition, "transition") {
            identifier($0) || $0 == 0x2e || $0 == 0x5f
        }
        try check(errorCode, "errorCode") {
            (0x41...0x5a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5f
        }
        if let grantDigest {
            let hex = grantDigest.dropFirst(7).utf8
            guard grantDigest.hasPrefix("sha256:"), hex.count == 64,
                  hex.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
                throw StateStoreError.invalidInput("audit grantDigest")
            }
        }
        if let count, !(0...(Int64(1) << 53)).contains(count) {
            throw StateStoreError.invalidInput("audit count")
        }
        self.kind = kind; self.operationID = operationID; self.vmID = vmID; self.runID = runID
        self.executionID = executionID; self.transition = transition; self.errorCode = errorCode
        self.grantDigest = grantDigest; self.count = count
    }
}

public struct AuditEventRecord: Equatable, Sendable {
    public let sequence: Int64
    public let id: String
    public let recordedAt: String
    public let event: AuditEventInput
}

extension StateStore {
    // MARK: Streams

    /// Creates the stream for `(run, execution, channel)`, or returns the
    /// existing one.
    public func createLogStream(_ request: LogStreamCreation) throws -> LogStreamRecord {
        try requireNonempty([request.id, request.vmID, request.runID, request.createdAt])
        return try database.transaction {
            if let existing = try database.rows(
                """
                SELECT id FROM log_streams
                WHERE run_id=? AND ifnull(execution_id,'')=? AND channel=?;
                """, [.text(request.runID), .text(request.executionID ?? ""),
                       .text(request.channel.rawValue)]).first?.text("id") {
                return try logStreamRow(existing)
            }
            guard try database.rows("SELECT 1 FROM runs WHERE id=? AND vm_id=?;",
                                    [.text(request.runID), .text(request.vmID)]).first != nil else {
                throw StateStoreError.notFound("run \(request.runID)")
            }
            try database.execute(
                """
                INSERT INTO log_streams (id,vm_id,run_id,execution_id,channel,state,created_at)
                VALUES (?,?,?,?,?,'open',?);
                """, [.text(request.id), .text(request.vmID), .text(request.runID),
                       request.executionID.map(SQLiteValue.text) ?? .null,
                       .text(request.channel.rawValue), .text(request.createdAt)])
            return try logStreamRow(request.id)
        }
    }

    public func logStream(id: String) throws -> LogStreamRecord { try logStreamRow(id) }

    public func logStreams(runID: String? = nil) throws -> [LogStreamRecord] {
        let rows = try runID.map {
            try database.rows("SELECT id FROM log_streams WHERE run_id=? ORDER BY created_at,id;", [.text($0)])
        } ?? database.rows("SELECT id FROM log_streams ORDER BY created_at,id;")
        return try rows.compactMap { $0.text("id") }.map(logStreamRow)
    }

    /// C44 (#435): the streams of one execution of a run (or the run's own,
    /// serial, streams when EXECUTIONID is nil), through the identity index,
    /// so the cost doesn't grow with the run's other executions.
    public func logStreams(runID: String, executionID: String?) throws -> [LogStreamRecord] {
        try database.rows(
            "SELECT id FROM log_streams WHERE run_id=? AND ifnull(execution_id,'')=? ORDER BY created_at,id;",
            [.text(runID), .text(executionID ?? "")])
            .compactMap { $0.text("id") }.map(logStreamRow)
    }

    public func markLogStreamTerminal(id: String, at: String, retainUntil: String) throws {
        try database.execute(
            """
            UPDATE log_streams SET state='terminal', terminal_at=?, retain_until=?
            WHERE id=? AND state='open';
            """, [.text(at), .text(retainUntil), .text(id)])
    }

    /// Open streams whose run's termination is confirmed become terminal.
    public func markConfirmedLogStreamsTerminal(at: String, retainUntil: String) throws -> Int {
        try database.transaction {
            let ids = try database.rows(
                """
                SELECT s.id FROM log_streams s JOIN runs r ON r.id=s.run_id
                WHERE s.state='open' AND r.termination_confirmed_at IS NOT NULL;
                """).compactMap { $0.text("id") }
            for id in ids { try markLogStreamTerminal(id: id, at: at, retainUntil: retainUntil) }
            return ids.count
        }
    }

    // MARK: Segments and gaps

    public func logSegments(streamID: String? = nil) throws -> [LogSegmentRecord] {
        let sql = "SELECT * FROM log_segments \(streamID == nil ? "" : "WHERE stream_id=?") " +
            "ORDER BY stream_id, segment_index;"
        return try database.rows(sql, streamID.map { [.text($0)] } ?? []).map(Self.segment)
    }

    public func logGaps(streamID: String) throws -> [LogGapRecord] {
        try database.rows(
            "SELECT * FROM log_gaps WHERE stream_id=? ORDER BY first_sequence;",
            [.text(streamID)]).map(Self.gap)
    }

    /// Seals the active segment (if any) and reserves the next one, before
    /// its file exists.
    public func reserveLogSegment(streamID: String, fileName: String, at: String) throws
        -> LogSegmentRecord {
        try requireNonempty([streamID, fileName, at])
        return try database.transaction {
            let stream = try logStreamRow(streamID)
            guard !stream.terminal else { throw StateStoreError.invalidState("log stream is terminal") }
            try database.execute(
                "UPDATE log_segments SET state='sealed' WHERE stream_id=? AND state='active';",
                [.text(streamID)])
            let index = try database.scalarInt(
                "SELECT ifnull(max(segment_index)+1,0) FROM log_segments WHERE stream_id=?;",
                [.text(streamID)])
            try database.execute(
                """
                INSERT INTO log_segments
                  (stream_id,segment_index,file_name,first_sequence,next_sequence,
                   committed_bytes,state,created_at)
                VALUES (?,?,?,?,?,0,'active',?);
                """, [.text(streamID), .integer(index), .text(fileName),
                       .integer(stream.nextSequence), .integer(stream.nextSequence), .text(at)])
            return try segmentRow(streamID, index)
        }
    }

    public func sealLogSegments(streamID: String) throws {
        try database.execute(
            "UPDATE log_segments SET state='sealed' WHERE stream_id=? AND state='active';",
            [.text(streamID)])
    }

    /// Makes appended records discoverable. The records were written at the
    /// segment's end and fsynced first.
    public func commitLogAppend(_ commit: LogAppendCommit) throws -> LogStreamRecord {
        guard commit.records > 0, commit.bytes > 0, commit.payloadBytes >= 0 else {
            throw StateStoreError.invalidInput("log append")
        }
        return try database.transaction {
            let stream = try logStreamRow(commit.streamID)
            let segment = try segmentRow(commit.streamID, commit.segmentIndex)
            guard segment.active, !stream.terminal else {
                throw StateStoreError.invalidState("log segment is not active")
            }
            let next = stream.nextSequence + commit.records
            try database.execute(
                """
                UPDATE log_segments SET next_sequence=?, committed_bytes=committed_bytes+?
                WHERE stream_id=? AND segment_index=?;
                """, [.integer(next), .integer(commit.bytes), .text(commit.streamID),
                       .integer(commit.segmentIndex)])
            try database.execute(
                "UPDATE log_streams SET next_sequence=?, retained_bytes=retained_bytes+? WHERE id=?;",
                [.integer(next), .integer(commit.bytes), .text(commit.streamID)])
            try advanceSourceCursor(commit.streamID, commit.sourceCursor)
            return try logStreamRow(commit.streamID)
        }
    }

    /// Consumes one sequence for bytes that were never stored.
    @discardableResult
    public func recordLogGap(streamID: String, reason: LogGapReason, byteCount: Int64,
                             at: String, sourceCursor: Int64? = nil) throws -> LogGapRecord {
        guard [.dropped, .quota, .missing].contains(reason), byteCount >= 0 else {
            throw StateStoreError.invalidInput("log gap")
        }
        return try database.transaction {
            let stream = try logStreamRow(streamID)
            guard !stream.terminal else { throw StateStoreError.invalidState("log stream is terminal") }
            try advanceSourceCursor(streamID, sourceCursor)
            // A gap that is still the stream's newest entry absorbs further
            // drops of the same reason, so a stalled stream holds one row.
            // Its count is final once a later sequence exists.
            if let newest = try database.rows(
                """
                SELECT first_sequence,byte_count FROM log_gaps
                WHERE stream_id=? AND last_sequence=? AND reason=?;
                """, [.text(streamID), .integer(stream.nextSequence - 1), .text(reason.rawValue)]).first,
               let first = newest.integer("first_sequence"), let total = newest.integer("byte_count") {
                try database.execute(
                    """
                    UPDATE log_gaps SET byte_count=?, recorded_at=?
                    WHERE stream_id=? AND first_sequence=?;
                    """, [.integer(total + byteCount), .text(at), .text(streamID), .integer(first)])
                return LogGapRecord(streamID: streamID, firstSequence: first,
                                    lastSequence: stream.nextSequence - 1, reason: reason,
                                    byteCount: total + byteCount)
            }
            try database.execute(
                """
                INSERT INTO log_gaps (stream_id,first_sequence,last_sequence,reason,byte_count,recorded_at)
                VALUES (?,?,?,?,?,?);
                """, [.text(streamID), .integer(stream.nextSequence), .integer(stream.nextSequence),
                       .text(reason.rawValue), .integer(byteCount), .text(at)])
            try database.execute(
                "UPDATE log_streams SET next_sequence=next_sequence+1 WHERE id=?;", [.text(streamID)])
            // The active segment's range follows the stream so its records
            // and this gap stay ordered.
            try database.execute(
                """
                UPDATE log_segments SET next_sequence=next_sequence+1
                WHERE stream_id=? AND state='active';
                """, [.text(streamID)])
            return LogGapRecord(streamID: streamID, firstSequence: stream.nextSequence,
                                lastSequence: stream.nextSequence, reason: reason,
                                byteCount: byteCount)
        }
    }

    /// Evicts the stream's oldest segment: one `evicted` gap covers
    /// everything before the next retained sequence, and the file gets an
    /// unlink intent in the same transaction.
    public func evictOldestLogSegment(streamID: String, at: String) throws -> LogSegmentRecord? {
        try database.transaction {
            guard let row = try database.rows(
                "SELECT * FROM log_segments WHERE stream_id=? ORDER BY segment_index LIMIT 1;",
                [.text(streamID)]).first else { return nil }
            let segment = Self.segment(row)
            try removeLeadingRange(streamID: streamID, through: segment.nextSequence - 1,
                                   bytes: segment.committedBytes, reason: .evicted, at: at)
            try database.execute(
                "DELETE FROM log_segments WHERE stream_id=? AND segment_index=?;",
                [.text(streamID), .integer(segment.index)])
            try database.execute(
                "INSERT OR IGNORE INTO log_file_cleanup (file_name,created_at) VALUES (?,?);",
                [.text(segment.fileName), .text(at)])
            try database.execute(
                """
                UPDATE log_streams SET retained_bytes=retained_bytes-?, truncated=1 WHERE id=?;
                """, [.integer(segment.committedBytes), .text(streamID)])
            return segment
        }
    }

    /// Recovery's repair of one segment.
    public func repairLogSegment(streamID: String, index: Int64, repair: LogSegmentRepair,
                                 at: String) throws {
        try database.transaction {
            let segment = try segmentRow(streamID, index)
            switch repair {
            case .missing:
                if segment.nextSequence > segment.firstSequence {
                    try insertDamageGap(streamID: streamID, first: segment.firstSequence,
                                        last: segment.nextSequence - 1,
                                        bytes: segment.committedBytes, reason: .missing, at: at)
                }
                try database.execute(
                    "DELETE FROM log_segments WHERE stream_id=? AND segment_index=?;",
                    [.text(streamID), .integer(index)])
                try database.execute(
                    "UPDATE log_streams SET retained_bytes=retained_bytes-? WHERE id=?;",
                    [.integer(segment.committedBytes), .text(streamID)])
            case .truncated(let validNext, let validBytes, _):
                guard validNext >= segment.firstSequence, validNext <= segment.nextSequence,
                      validBytes >= 0, validBytes <= segment.committedBytes else {
                    throw StateStoreError.invalidInput("log segment repair")
                }
                if validNext < segment.nextSequence {
                    try insertDamageGap(streamID: streamID, first: validNext,
                                        last: segment.nextSequence - 1,
                                        bytes: segment.committedBytes - validBytes,
                                        reason: .corrupt, at: at)
                }
                try database.execute(
                    """
                    UPDATE log_segments SET committed_bytes=?, state='sealed'
                    WHERE stream_id=? AND segment_index=?;
                    """, [.integer(validBytes), .text(streamID), .integer(index)])
                try database.execute(
                    "UPDATE log_streams SET retained_bytes=retained_bytes-? WHERE id=?;",
                    [.integer(segment.committedBytes - validBytes), .text(streamID)])
            }
        }
    }

    /// Deletes a stream and its index rows; every file gets an unlink intent.
    public func removeLogStream(id: String, at: String) throws -> [String] {
        try database.transaction {
            let files = try database.rows(
                "SELECT file_name FROM log_segments WHERE stream_id=?;", [.text(id)])
                .compactMap { $0.text("file_name") }
            for file in files {
                try database.execute(
                    "INSERT OR IGNORE INTO log_file_cleanup (file_name,created_at) VALUES (?,?);",
                    [.text(file), .text(at)])
            }
            try database.execute("DELETE FROM log_segments WHERE stream_id=?;", [.text(id)])
            try database.execute("DELETE FROM log_gaps WHERE stream_id=?;", [.text(id)])
            try database.execute("DELETE FROM log_streams WHERE id=?;", [.text(id)])
            return files
        }
    }

    public func logCleanupIntents() throws -> [String] {
        try database.rows("SELECT file_name FROM log_file_cleanup ORDER BY file_name;")
            .compactMap { $0.text("file_name") }
    }

    public func completeLogCleanup(fileName: String) throws {
        try database.execute("DELETE FROM log_file_cleanup WHERE file_name=?;", [.text(fileName)])
    }

    // MARK: Quotas and retention

    public func totalLogBytes() throws -> Int64 {
        try database.scalarInt("SELECT ifnull(sum(retained_bytes),0) FROM log_streams;")
    }

    public func runLogBytes(runID: String) throws -> Int64 {
        try database.scalarInt(
            "SELECT ifnull(sum(retained_bytes),0) FROM log_streams WHERE run_id=?;", [.text(runID)])
    }

    /// The stream in `runID` holding the run's oldest sealed segment.
    public func oldestSealedLogStream(runID: String) throws -> String? {
        try database.rows(
            """
            SELECT g.stream_id FROM log_segments g JOIN log_streams s ON s.id=g.stream_id
            WHERE s.run_id=? AND g.state='sealed'
            ORDER BY g.created_at, g.rowid LIMIT 1;
            """, [.text(runID)]).first?.text("stream_id")
    }

    /// Terminal streams whose run, operations and cleanup no longer need
    /// them, oldest first. `expiredBefore` limits to expired streams.
    public func evictableLogStreams(expiredBefore: String? = nil) throws -> [LogStreamRecord] {
        var sql = """
            SELECT s.id FROM log_streams s JOIN runs r ON r.id=s.run_id
            WHERE s.state='terminal' AND r.termination_confirmed_at IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM operations o
                              WHERE o.vm_id=s.vm_id AND o.state IN ('pending','running'))
              AND NOT EXISTS (SELECT 1 FROM cleanup_intents c
                              WHERE c.vm_id=s.vm_id AND c.state!='done')
            """
        var values: [SQLiteValue] = []
        if let expiredBefore {
            sql += " AND s.retain_until IS NOT NULL AND s.retain_until<=?"
            values.append(.text(expiredBefore))
        }
        sql += " ORDER BY s.terminal_at, s.id;"
        return try database.rows(sql, values).compactMap { $0.text("id") }.map(logStreamRow)
    }

    // MARK: Audit

    @discardableResult
    public func recordAudit(_ event: AuditEventInput, id: String, at: String,
                            retainUntil: String) throws -> AuditEventRecord {
        try requireNonempty([id, at, retainUntil])
        let optional = { (value: String?) in value.map(SQLiteValue.text) ?? .null }
        try database.execute(
            """
            INSERT INTO audit_events
              (id,recorded_at,kind,operation_id,vm_id,run_id,execution_id,transition,
               error_code,grant_digest,count,retain_until)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?);
            """, [.text(id), .text(at), .text(event.kind.rawValue), optional(event.operationID),
                   optional(event.vmID), optional(event.runID), optional(event.executionID),
                   optional(event.transition), optional(event.errorCode),
                   optional(event.grantDigest), event.count.map(SQLiteValue.integer) ?? .null,
                   .text(retainUntil)])
        let sequence = try database.scalarInt("SELECT sequence FROM audit_events WHERE id=?;", [.text(id)])
        return AuditEventRecord(sequence: sequence, id: id, recordedAt: at, event: event)
    }

    /// Retained audit rows after `sequence`, plus the first retained sequence
    /// (nil when none is retained) so a resumer can detect a gap.
    public func auditEvents(after sequence: Int64, limit: Int) throws
        -> (events: [AuditEventRecord], firstRetained: Int64?) {
        let first = try database.rows("SELECT min(sequence) AS m FROM audit_events;").first?.integer("m")
        let rows = try database.rows(
            "SELECT * FROM audit_events WHERE sequence>? ORDER BY sequence LIMIT ?;",
            [.integer(sequence), .integer(Int64(max(0, min(limit, 1000))))])
        let events = try rows.map { row -> AuditEventRecord in
            guard let kind = row.text("kind").flatMap(AuditKind.init(rawValue:)),
                  let sequence = row.integer("sequence"), let id = row.text("id"),
                  let recordedAt = row.text("recorded_at") else {
                throw StateStoreError.migrationFailed("invalid audit row")
            }
            let event = try AuditEventInput(
                kind: kind, operationID: row.text("operation_id"), vmID: row.text("vm_id"),
                runID: row.text("run_id"), executionID: row.text("execution_id"),
                transition: row.text("transition"), errorCode: row.text("error_code"),
                grantDigest: row.text("grant_digest"), count: row.integer("count"))
            return AuditEventRecord(sequence: sequence, id: id, recordedAt: recordedAt, event: event)
        }
        return (events, first)
    }

    /// W08D4: a named reader's audit position (`audit_cursors`, unused
    /// before W08D4): the last sequence it has handled, or nil if none.
    public func auditCursor(_ name: String) throws -> Int64? {
        try database.rows("SELECT position FROM audit_cursors WHERE name=?;", [.text(name)])
            .first?.text("position").flatMap { Int64($0) }
    }

    public func setAuditCursor(_ name: String, to sequence: Int64) throws {
        guard sequence >= 0 else { throw StateStoreError.invalidInput("audit cursor") }
        _ = try database.execute(
            """
            INSERT INTO audit_cursors (name,position) VALUES (?,?)
            ON CONFLICT(name) DO UPDATE SET position=excluded.position;
            """, [.text(name), .text(String(sequence))])
    }

    /// The highest audit sequence ever assigned (AUTOINCREMENT never
    /// reuses one), so a reader can tell "pruned" from "nothing yet".
    public func auditHighWater() throws -> Int64 {
        try database.rows("SELECT seq FROM sqlite_sequence WHERE name='audit_events';")
            .first?.integer("seq") ?? 0
    }

    public func pruneAudit(before: String) throws -> Int {
        Int(try database.execute("DELETE FROM audit_events WHERE retain_until<=?;", [.text(before)]))
    }

    // MARK: Producer and projection support

    /// Advances the producer cursor without adding a sequence.
    public func advanceLogSourceCursor(streamID: String, to cursor: Int64) throws {
        try database.transaction {
            guard !(try logStreamRow(streamID).terminal) else { return }
            try advanceSourceCursor(streamID, cursor)
        }
    }

    /// Every execution of a run, oldest first.
    public func executions(runID: String) throws -> [ExecutionSnapshot] {
        try executionIDs(runID: runID).map { try execution(id: $0) }
    }

    /// C44: the IDs of every execution of a run, oldest first, without
    /// loading each one.
    public func executionIDs(runID: String) throws -> [String] {
        try database.rows("SELECT id FROM executions WHERE run_id=? ORDER BY rowid;", [.text(runID)])
            .compactMap { $0.text("id") }
    }

    /// Terminal operations not yet projected into audit rows, oldest first.
    /// C53: candidates come from `audit_pending`, not a scan of history; the
    /// conditions are v11's, so a stray pending row projects nothing new.
    public func unprojectedOperations(limit: Int) throws -> [OperationSnapshot] {
        try database.rows(
            """
            SELECT o.id FROM audit_pending a JOIN operations o ON o.id=a.id
            WHERE a.source='operation'
              AND o.completed_at IS NOT NULL AND o.state IN ('succeeded','failed','cancelled')
              AND NOT EXISTS (SELECT 1 FROM audit_projected p WHERE p.source='operation' AND p.id=o.id)
            ORDER BY o.completed_at, o.id LIMIT ?;
            """, [.integer(Int64(max(1, min(limit, 500))))])
            .compactMap { $0.text("id") }.map { try operation(id: $0) }
    }

    /// Terminal executions not yet projected, oldest first.
    public func unprojectedExecutions(limit: Int) throws -> [ExecutionSnapshot] {
        try database.rows(
            """
            SELECT e.id FROM audit_pending a JOIN executions e ON e.id=a.id
            WHERE a.source='execution' AND e.finished_at IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM audit_projected p WHERE p.source='execution' AND p.id=e.id)
            ORDER BY e.finished_at, e.id LIMIT ?;
            """, [.integer(Int64(max(1, min(limit, 500))))])
            .compactMap { $0.text("id") }.map { try execution(id: $0) }
    }

    /// Inserts projected audit rows and marks their source rows projected in
    /// one transaction, so each source row is projected exactly once.
    public func projectAudit(
        _ events: [(event: AuditEventInput, id: String)],
        sources: [(source: String, id: String)], at: String, retainUntil: String
    ) throws {
        try requireNonempty([at, retainUntil])
        try database.transaction {
            for item in events {
                _ = try recordAudit(item.event, id: item.id, at: at, retainUntil: retainUntil)
            }
            for item in sources {
                guard ["operation", "execution"].contains(item.source) else {
                    throw StateStoreError.invalidInput("audit source")
                }
                try database.execute(
                    "INSERT INTO audit_projected (source,id) VALUES (?,?);",
                    [.text(item.source), .text(item.id)])
                try database.execute(
                    "DELETE FROM audit_pending WHERE source=? AND id=?;",
                    [.text(item.source), .text(item.id)])
            }
        }
    }

    // MARK: Helpers

    private func advanceSourceCursor(_ streamID: String, _ cursor: Int64?) throws {
        guard let cursor else { return }
        guard cursor >= 0 else { throw StateStoreError.invalidInput("log source cursor") }
        try database.execute(
            "UPDATE log_streams SET source_cursor=max(source_cursor,?) WHERE id=?;",
            [.integer(cursor), .text(streamID)])
    }

    private func removeLeadingRange(streamID: String, through last: Int64, bytes: Int64,
                                    reason: LogGapReason, at: String) throws {
        let stream = try logStreamRow(streamID)
        let first = stream.firstRetainedSequence
        guard last >= first else { return }
        // Gaps inside the removed range are absorbed; an adjacent evicted
        // gap is extended, so at most one leading gap row remains.
        let absorbed = try database.scalarInt(
            """
            SELECT ifnull(sum(byte_count),0) FROM log_gaps
            WHERE stream_id=? AND first_sequence>=? AND last_sequence<=?;
            """, [.text(streamID), .integer(first), .integer(last)])
        try database.execute(
            "DELETE FROM log_gaps WHERE stream_id=? AND first_sequence>=? AND last_sequence<=?;",
            [.text(streamID), .integer(first), .integer(last)])
        if let previous = try database.rows(
            """
            SELECT first_sequence,byte_count FROM log_gaps
            WHERE stream_id=? AND last_sequence=? AND reason=?;
            """, [.text(streamID), .integer(first - 1), .text(reason.rawValue)]).first,
           let start = previous.integer("first_sequence") {
            try database.execute(
                """
                UPDATE log_gaps SET last_sequence=?, byte_count=byte_count+?, recorded_at=?
                WHERE stream_id=? AND first_sequence=?;
                """, [.integer(last), .integer(bytes + absorbed), .text(at), .text(streamID),
                       .integer(start)])
        } else {
            try database.execute(
                """
                INSERT INTO log_gaps (stream_id,first_sequence,last_sequence,reason,byte_count,recorded_at)
                VALUES (?,?,?,?,?,?);
                """, [.text(streamID), .integer(first), .integer(last), .text(reason.rawValue),
                       .integer(bytes + absorbed), .text(at)])
        }
        try database.execute(
            "UPDATE log_streams SET first_retained_sequence=? WHERE id=?;",
            [.integer(last + 1), .text(streamID)])
    }

    private func insertDamageGap(streamID: String, first: Int64, last: Int64, bytes: Int64,
                                 reason: LogGapReason, at: String) throws {
        // Earlier gaps inside the damaged range keep their own reason; the
        // damage gap covers the record sequences between them.
        let existing = try logGaps(streamID: streamID).filter {
            $0.lastSequence >= first && $0.firstSequence <= last
        }
        var cursor = first
        var remaining = bytes
        for gap in existing + [LogGapRecord(streamID: streamID, firstSequence: last + 1,
                                            lastSequence: last + 1, reason: reason, byteCount: 0)] {
            if gap.firstSequence > cursor {
                try database.execute(
                    """
                    INSERT INTO log_gaps (stream_id,first_sequence,last_sequence,reason,byte_count,recorded_at)
                    VALUES (?,?,?,?,?,?);
                    """, [.text(streamID), .integer(cursor), .integer(gap.firstSequence - 1),
                           .text(reason.rawValue), .integer(remaining), .text(at)])
                remaining = 0
            }
            cursor = max(cursor, gap.lastSequence + 1)
        }
    }

    private func logStreamRow(_ id: String) throws -> LogStreamRecord {
        guard let row = try database.rows("SELECT * FROM log_streams WHERE id=?;", [.text(id)]).first,
              let channel = row.text("channel").flatMap(LogChannel.init(rawValue:)),
              let vmID = row.text("vm_id"), let runID = row.text("run_id"),
              let next = row.integer("next_sequence"), let first = row.integer("first_retained_sequence"),
              let bytes = row.integer("retained_bytes"), let state = row.text("state"),
              let truncated = row.integer("truncated"), let createdAt = row.text("created_at") else {
            throw StateStoreError.notFound("log stream \(id)")
        }
        return LogStreamRecord(
            id: id, vmID: vmID, runID: runID, executionID: row.text("execution_id"),
            channel: channel, nextSequence: next, firstRetainedSequence: first,
            retainedBytes: bytes, terminal: state == "terminal", truncated: truncated == 1,
            createdAt: createdAt, terminalAt: row.text("terminal_at"),
            retainUntil: row.text("retain_until"), sourceCursor: row.integer("source_cursor") ?? 0)
    }

    private func segmentRow(_ streamID: String, _ index: Int64) throws -> LogSegmentRecord {
        guard let row = try database.rows(
            "SELECT * FROM log_segments WHERE stream_id=? AND segment_index=?;",
            [.text(streamID), .integer(index)]).first else {
            throw StateStoreError.notFound("log segment \(streamID)/\(index)")
        }
        return Self.segment(row)
    }

    private static func segment(_ row: [String: SQLiteValue]) -> LogSegmentRecord {
        LogSegmentRecord(
            streamID: row.text("stream_id") ?? "", index: row.integer("segment_index") ?? -1,
            fileName: row.text("file_name") ?? "", firstSequence: row.integer("first_sequence") ?? 0,
            nextSequence: row.integer("next_sequence") ?? 0,
            committedBytes: row.integer("committed_bytes") ?? 0,
            active: row.text("state") == "active")
    }

    private static func gap(_ row: [String: SQLiteValue]) -> LogGapRecord {
        LogGapRecord(
            streamID: row.text("stream_id") ?? "", firstSequence: row.integer("first_sequence") ?? 0,
            lastSequence: row.integer("last_sequence") ?? 0,
            reason: row.text("reason").flatMap(LogGapReason.init(rawValue:)) ?? .missing,
            byteCount: row.integer("byte_count") ?? 0)
    }
}
