import KoalaSystem
import Foundation
import KoalaCore

// W08A1: the bounded log spool. SQLite (through `LogIndexing`) decides which
// bytes are discoverable; segment files only hold them. A segment row is
// committed before its file exists, and appended records become visible
// only after they are fsynced and their range is committed.

/// The index operations the spool needs; `StateStore` provides them.
public protocol LogIndexing: Sendable {
    func createLogStream(_ request: LogStreamCreation) async throws -> LogStreamRecord
    func logStream(id: String) async throws -> LogStreamRecord
    func logStreams(runID: String?) async throws -> [LogStreamRecord]
    func markLogStreamTerminal(id: String, at: String, retainUntil: String) async throws
    func markConfirmedLogStreamsTerminal(at: String, retainUntil: String) async throws -> Int
    func logSegments(streamID: String?) async throws -> [LogSegmentRecord]
    func logGaps(streamID: String) async throws -> [LogGapRecord]
    func reserveLogSegment(streamID: String, fileName: String, at: String) async throws
        -> LogSegmentRecord
    func commitLogAppend(_ commit: LogAppendCommit) async throws -> LogStreamRecord
    func recordLogGap(streamID: String, reason: LogGapReason, byteCount: Int64, at: String,
                      sourceCursor: Int64?) async throws -> LogGapRecord
    func evictOldestLogSegment(streamID: String, at: String) async throws -> LogSegmentRecord?
    func repairLogSegment(streamID: String, index: Int64, repair: LogSegmentRepair, at: String)
        async throws
    func removeLogStream(id: String, at: String) async throws -> [String]
    func advanceLogSourceCursor(streamID: String, to cursor: Int64) async throws
    func logCleanupIntents() async throws -> [String]
    func completeLogCleanup(fileName: String) async throws
    func totalLogBytes() async throws -> Int64
    func runLogBytes(runID: String) async throws -> Int64
    func oldestSealedLogStream(runID: String) async throws -> String?
    func evictableLogStreams(expiredBefore: String?) async throws -> [LogStreamRecord]
    func recordAudit(_ event: AuditEventInput, id: String, at: String, retainUntil: String)
        async throws -> AuditEventRecord
    func pruneAudit(before: String) async throws -> Int
}

extension StateStore: LogIndexing {}

public struct LogSpoolPolicy: Equatable, Sendable {
    public let perRunBytes: Int64
    public let totalBytes: Int64
    public let segmentBytes: Int64
    public let ingressBytes: Int
    public let completedRetention: TimeInterval
    public let auditRetention: TimeInterval
    public let auditRateLimit: TimeInterval

    /// The design defaults: 16 MiB per run, 256 MiB total, 24 h retention.
    public static let `default` = try! LogSpoolPolicy(
        perRunBytes: 16 << 20, totalBytes: 256 << 20, segmentBytes: 1 << 20,
        ingressBytes: 1 << 20, completedRetention: 86_400, auditRetention: 86_400,
        auditRateLimit: 60)

    public init(perRunBytes: Int64, totalBytes: Int64, segmentBytes: Int64, ingressBytes: Int,
                completedRetention: TimeInterval, auditRetention: TimeInterval,
                auditRateLimit: TimeInterval) throws {
        let record = Int64(LogRecordCodec.headerBytes + LogRecordCodec.maximumPayloadBytes)
        guard segmentBytes >= record, perRunBytes >= 2 * segmentBytes, totalBytes >= perRunBytes,
              ingressBytes > 0, completedRetention >= 0, auditRetention >= 0,
              auditRateLimit >= 0 else {
            throw LogSpoolError.invalidPolicy
        }
        self.perRunBytes = perRunBytes; self.totalBytes = totalBytes
        self.segmentBytes = segmentBytes; self.ingressBytes = ingressBytes
        self.completedRetention = completedRetention; self.auditRetention = auditRetention
        self.auditRateLimit = auditRateLimit
    }
}

public enum LogSpoolError: Error, Equatable, Sendable {
    case invalidPolicy
    case unsafeDirectory(String)
    case notFound(String)
    case io(String, Int32)
}

/// Crash points for the W08A1 fault-injection fixture (`_exit(86)`).
public enum LogFaultPoint: String, CaseIterable, Sendable {
    case afterSegmentReserve, afterRotationReserve, afterSegmentCreate
    case afterRecordWrite, afterFsync, afterCommit
    case afterEvictionCommit, afterUnlink
}

public struct LogSpoolTesting: Sendable {
    public var faultPoint: LogFaultPoint?
    /// Fails segment writes with this errno (for example `ENOSPC`).
    public var writeErrno: Int32?
    /// Holds each flush before it touches the disk.
    public var flushStall: Duration?
    /// Holds each flush after it has taken the queue, before it writes it.
    public var writeStall: Duration?

    public init(faultPoint: LogFaultPoint? = nil, writeErrno: Int32? = nil,
                flushStall: Duration? = nil, writeStall: Duration? = nil) {
        self.faultPoint = faultPoint; self.writeErrno = writeErrno; self.flushStall = flushStall
        self.writeStall = writeStall
    }
}

public enum LogEntry: Equatable, Sendable {
    case record(sequence: Int64, channel: LogChannel, bytes: Data)
    case gap(first: Int64, last: Int64, reason: LogGapReason, bytes: Int64)

    var first: Int64 {
        switch self {
        case .record(let sequence, _, _): sequence
        case .gap(let first, _, _, _): first
        }
    }

    var last: Int64 {
        switch self {
        case .record(let sequence, _, _): sequence
        case .gap(_, let last, _, _): last
        }
    }
}

public struct LogReadResult: Equatable, Sendable {
    public let entries: [LogEntry]
    /// The sequence to resume from.
    public let nextSequence: Int64
    /// The stream is terminal and the read reached its end.
    public let complete: Bool
}

public struct LogRecoveryReport: Equatable, Sendable {
    public var cleanupIntentsCompleted = 0
    public var orphanFilesRemoved = 0
    public var uncommittedTailsTruncated = 0
    public var missingSegments = 0
    public var corruptSegments = 0
    public var streamsMarkedTerminal = 0
}

public actor LogSpool {
    public nonisolated let directory: URL
    public nonisolated let policy: LogSpoolPolicy
    public nonisolated let ingress: LogIngress
    private let index: any LogIndexing
    private let now: @Sendable () -> Date
    private var testing: LogSpoolTesting
    private var lastQuotaAudit: Date?
    private var lastDropAudit: Date?
    /// C19: the newest flush. Flushes run one after another, so a flush
    /// that finds the queue empty returns only after the bytes an earlier
    /// one took are written.
    private var flushTail: Task<Void, Never>?

    /// Opens the spool and runs recovery before anything is appended.
    public static func open(
        directory: URL, index: any LogIndexing, policy: LogSpoolPolicy = .default,
        now: @escaping @Sendable () -> Date = Date.init, testing: LogSpoolTesting = LogSpoolTesting()
    ) async throws -> (LogSpool, LogRecoveryReport) {
        let spool = try LogSpool(directory: directory, index: index, policy: policy, now: now,
                                 testing: testing)
        let report = try await spool.recover()
        return (spool, report)
    }

    init(directory: URL, index: any LogIndexing, policy: LogSpoolPolicy,
         now: @escaping @Sendable () -> Date, testing: LogSpoolTesting) throws {
        self.directory = directory.standardizedFileURL
        self.index = index; self.policy = policy; self.now = now; self.testing = testing
        self.ingress = LogIngress(capacityBytes: policy.ingressBytes)
        try FileManager.default.createDirectory(
            at: self.directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(self.directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid() else {
            throw LogSpoolError.unsafeDirectory(self.directory.path)
        }
        guard chmod(self.directory.path, 0o700) == 0 else {
            throw LogSpoolError.io("chmod", errno)
        }
    }

    public func setTesting(_ value: LogSpoolTesting) { testing = value }

    // MARK: Producers

    public func createStream(vmID: String, runID: String, executionID: String?,
                             channel: LogChannel) async throws -> LogStreamRecord {
        try await index.createLogStream(LogStreamCreation(
            id: UUID().uuidString.lowercased(), vmID: vmID, runID: runID,
            executionID: executionID, channel: channel, createdAt: timestamp()))
    }

    /// Never waits: overflow is recorded as a drop for the stream.
    /// `sourceCursor` is the producer position these bytes reach; offers at
    /// or below the stream's committed cursor are skipped as duplicates. An
    /// offer with a cursor is atomic only up to one record
    /// (`LogRecordCodec.maximumPayloadBytes`); producers split larger output.
    @discardableResult
    public nonisolated func offer(streamID: String, bytes: Data, sourceCursor: Int64? = nil) -> Bool {
        ingress.offer(streamID: streamID, bytes: bytes, sourceCursor: sourceCursor)
    }

    /// Producer-side loss through `cursor`, kept in order with the output.
    public nonisolated func sourceGap(streamID: String, through cursor: Int64) {
        ingress.sourceGap(streamID: streamID, through: cursor)
    }

    /// The producer has seen everything through `cursor`; none of it is for
    /// this stream.
    public nonisolated func advance(streamID: String, to cursor: Int64) {
        ingress.advance(streamID: streamID, to: cursor)
    }

    /// Writes everything queued, after any flush already running.
    /// Errors for one stream do not stop others.
    public func flush() async {
        let previous = flushTail
        let current = Task {
            await previous?.value
            await self.writeQueued()
        }
        flushTail = current
        await current.value
    }

    private func writeQueued() async {
        if let stall = testing.flushStall { try? await Task.sleep(for: stall) }
        let batches = ingress.drain()
        if let stall = testing.writeStall, !batches.isEmpty { try? await Task.sleep(for: stall) }
        for (streamID, batch) in batches {
            do { try await write(streamID: streamID, batch: batch) }
            catch {
                // The index failed mid-batch. Whatever it did not commit is
                // counted as dropped (best effort: the index may still fail).
                _ = try? await index.recordLogGap(
                    streamID: streamID, reason: .dropped,
                    byteCount: Int64(batch.queuedBytes) + batch.droppedBytes, at: timestamp(),
                    sourceCursor: nil)
            }
        }
    }

    /// After every flush already begun: bytes it took keep their place
    /// before the stream's end.
    public func markTerminal(streamID: String) async throws {
        await flushTail?.value
        try await index.markLogStreamTerminal(
            id: streamID, at: timestamp(), retainUntil: timestamp(policy.completedRetention))
    }

    // MARK: Audit

    @discardableResult
    public func audit(_ event: AuditEventInput) async throws -> AuditEventRecord {
        try await index.recordAudit(event, id: UUID().uuidString.lowercased(), at: timestamp(),
                                    retainUntil: timestamp(policy.auditRetention))
    }

    // MARK: Write path

    private func write(streamID: String, batch: LogIngress.Batch) async throws {
        var stream = try await index.logStream(id: streamID)
        guard !stream.terminal else {
            // A terminal stream has no further sequences: late output is
            // counted in a (rate-limited) audit row instead of appended.
            let late = Int64(batch.queuedBytes) + batch.droppedBytes
            if late > 0 { try await rateLimitedAudit(.logDropped, stream: stream, count: late) }
            return
        }
        // Re-offered producer output at or below the committed cursor is a
        // duplicate of committed (or explicitly lost) data.
        // The running cursor also rejects a repeat inside this batch.
        var runningCursor = stream.sourceCursor
        let items = batch.items.filter {
            let cursor: Int64? = switch $0 {
            case .bytes(_, let cursor): cursor
            case .sourceGap(let through): through
            case .advance(let to): to
            }
            guard let cursor else { return true }
            guard cursor > runningCursor else { return false }
            runningCursor = cursor
            return true
        }
        var records: [(payload: Data, cursor: Int64?)] = []
        for case .bytes(let chunk, let cursor) in items {
            for offset in stride(from: 0, to: chunk.count, by: LogRecordCodec.maximumPayloadBytes) {
                let end = min(chunk.count, offset + LogRecordCodec.maximumPayloadBytes)
                records.append((chunk.subdata(in: (chunk.startIndex + offset)..<(chunk.startIndex + end)),
                                // Only a chunk's last record reaches its cursor.
                                end == chunk.count ? cursor : nil))
            }
        }
        let payloadBytes = Int64(records.reduce(0) { $0 + $1.payload.count })
        let fileBytes = payloadBytes + Int64(records.count * LogRecordCodec.headerBytes)
        let batchCursor = ([batch.droppedCursor] + items.map {
            switch $0 {
            case .bytes(_, let cursor): cursor
            case .sourceGap(let through): through
            case .advance(let to): to
            }
        }).compactMap { $0 }.max()

        // The hard total bound is checked before any byte is written. A
        // refused batch and its ingress drops are one `quota` gap, so
        // consecutive refusals merge into a single row.
        if !records.isEmpty, try await !makeRoom(fileBytes) {
            let lost = payloadBytes + batch.droppedBytes
            _ = try await index.recordLogGap(streamID: streamID, reason: .quota,
                                             byteCount: lost, at: timestamp(), sourceCursor: batchCursor)
            try await rateLimitedAudit(.logQuotaExhausted, stream: stream, count: lost)
            return
        }

        var state = PendingWrite(stream: stream, segment: try await activeSegment(streamID))
        var recordIndex = 0
        for item in items {
            switch item {
            case .sourceGap(let through):
                // Output before the loss is committed first, then the gap.
                try await commitPending(&state)
                _ = try await index.recordLogGap(streamID: streamID, reason: .missing, byteCount: 0,
                                                 at: timestamp(), sourceCursor: through)
                state.stream = try await index.logStream(id: streamID)
            case .advance(let to):
                try await commitPending(&state)
                try await index.advanceLogSourceCursor(streamID: streamID, to: to)
                state.stream = try await index.logStream(id: streamID)
            case .bytes(let chunk, _):
                let count = (chunk.count + LogRecordCodec.maximumPayloadBytes - 1)
                    / LogRecordCodec.maximumPayloadBytes
                for (payload, cursor) in records[recordIndex..<(recordIndex + count)] {
                    let size = Int64(LogRecordCodec.headerBytes + payload.count)
                    if state.segment == nil
                        || state.segment!.committedBytes + Int64(state.bytes.count) + size > policy.segmentBytes {
                        try await commitPending(&state)
                        state.segment = try await rotate(streamID: streamID, rotating: state.segment != nil)
                        state.stream = try await index.logStream(id: streamID)
                    }
                    state.bytes.append(LogRecordCodec.encode(
                        channel: state.stream.channel,
                        sequence: state.stream.nextSequence + state.records, payload: payload))
                    state.records += 1
                    state.payload += Int64(payload.count)
                    if let cursor { state.cursor = max(state.cursor ?? 0, cursor) }
                }
                recordIndex += count
            }
        }
        try await commitPending(&state)
        stream = state.stream
        // Ingress drops happened after the queued output; recording them last
        // keeps the cursor from passing output that is not yet committed.
        if batch.droppedBytes > 0 {
            _ = try await index.recordLogGap(streamID: streamID, reason: .dropped,
                                             byteCount: batch.droppedBytes, at: timestamp(),
                                             sourceCursor: batch.droppedCursor)
            try await rateLimitedAudit(.logDropped, stream: stream, count: batch.droppedBytes)
        }
        if !records.isEmpty { try await enforceRunBound(runID: stream.runID) }
    }

    private struct PendingWrite {
        var stream: LogStreamRecord
        var segment: LogSegmentRecord?
        var bytes = Data()
        var records: Int64 = 0
        var payload: Int64 = 0
        var cursor: Int64?
    }

    private func commitPending(_ state: inout PendingWrite) async throws {
        guard let current = state.segment, state.records > 0 else { return }
        state.stream = try await commit(stream: state.stream, segment: current, bytes: state.bytes,
                                        records: state.records, payload: state.payload,
                                        sourceCursor: state.cursor)
        state.segment = try await activeSegment(state.stream.id)
        state.bytes = Data(); state.records = 0; state.payload = 0; state.cursor = nil
    }

    private func activeSegment(_ streamID: String) async throws -> LogSegmentRecord? {
        try await index.logSegments(streamID: streamID).last(where: \.active)
    }

    /// Reserves the next segment row, then creates its file.
    private func rotate(streamID: String, rotating: Bool) async throws -> LogSegmentRecord {
        let name = "\(UUID().uuidString.lowercased()).seg"
        let segment = try await index.reserveLogSegment(streamID: streamID, fileName: name,
                                                        at: timestamp())
        crash(rotating ? .afterRotationReserve : .afterSegmentReserve)
        let descriptor = LibC.open(path(name), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw LogSpoolError.io("create segment", errno) }
        close(descriptor)
        syncDirectory()
        crash(.afterSegmentCreate)
        return segment
    }

    /// Writes at the committed end, fsyncs, then commits the range. A failed
    /// write leaves the committed length and becomes a `dropped` gap.
    private func commit(stream: LogStreamRecord, segment: LogSegmentRecord, bytes: Data,
                        records: Int64, payload: Int64,
                        sourceCursor: Int64?) async throws -> LogStreamRecord {
        let current = try await index.logSegments(streamID: stream.id)
            .first { $0.index == segment.index } ?? segment
        let descriptor = LibC.open(path(segment.fileName), O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            _ = try await index.recordLogGap(streamID: stream.id, reason: .dropped,
                                             byteCount: payload, at: timestamp(),
                                             sourceCursor: sourceCursor)
            return try await index.logStream(id: stream.id)
        }
        defer { close(descriptor) }
        var failure = testing.writeErrno
        if failure == nil {
            let written = bytes.withUnsafeBytes {
                pwrite(descriptor, $0.baseAddress, bytes.count, off_t(current.committedBytes))
            }
            if written != bytes.count { failure = written < 0 ? errno : EIO }
        }
        crash(.afterRecordWrite)
        if failure == nil, fullSync(descriptor) != 0 {
            failure = errno
        }
        if failure != nil {
            _ = ftruncate(descriptor, off_t(current.committedBytes))
            _ = try await index.recordLogGap(streamID: stream.id, reason: .dropped,
                                             byteCount: payload, at: timestamp(),
                                             sourceCursor: sourceCursor)
            return try await index.logStream(id: stream.id)
        }
        crash(.afterFsync)
        let committed = try await index.commitLogAppend(LogAppendCommit(
            streamID: stream.id, segmentIndex: segment.index, records: records,
            bytes: Int64(bytes.count), payloadBytes: payload, sourceCursor: sourceCursor))
        crash(.afterCommit)
        return committed
    }

    // MARK: Quotas

    /// Evicts eligible completed streams, oldest first, until `bytes` fit
    /// under the total. Returns false when only protected data remains.
    private func makeRoom(_ bytes: Int64) async throws -> Bool {
        var total = try await index.totalLogBytes()
        guard total + bytes > policy.totalBytes else { return true }
        for candidate in try await index.evictableLogStreams(expiredBefore: nil)
        where candidate.retainedBytes > 0 {
            while total + bytes > policy.totalBytes,
                  let evicted = try await evictOldest(streamID: candidate.id) {
                total -= evicted.committedBytes
            }
            if total + bytes <= policy.totalBytes { return true }
        }
        return total + bytes <= policy.totalBytes
    }

    private func enforceRunBound(runID: String) async throws {
        while try await index.runLogBytes(runID: runID) > policy.perRunBytes,
              let streamID = try await index.oldestSealedLogStream(runID: runID) {
            guard try await evictOldest(streamID: streamID) != nil else { return }
        }
    }

    private func evictOldest(streamID: String) async throws -> LogSegmentRecord? {
        guard let segment = try await index.evictOldestLogSegment(streamID: streamID,
                                                                  at: timestamp()) else {
            return nil
        }
        crash(.afterEvictionCommit)
        try unlinkSegment(segment.fileName)
        crash(.afterUnlink)
        try await index.completeLogCleanup(fileName: segment.fileName)
        return segment
    }

    private func rateLimitedAudit(_ kind: AuditKind, stream: LogStreamRecord,
                                  count: Int64) async throws {
        let current = now()
        let previous = kind == .logDropped ? lastDropAudit : lastQuotaAudit
        if let previous, current.timeIntervalSince(previous) < policy.auditRateLimit { return }
        if kind == .logDropped { lastDropAudit = current } else { lastQuotaAudit = current }
        try await audit(try AuditEventInput(kind: kind, vmID: stream.vmID, runID: stream.runID,
                                            executionID: stream.executionID, count: count))
    }

    // MARK: Retention

    /// Removes expired audit rows and expired, eligible terminal streams.
    public func prune() async throws -> (streams: Int, audit: Int) {
        let cutoff = timestamp()
        _ = try await index.markConfirmedLogStreamsTerminal(
            at: cutoff, retainUntil: timestamp(policy.completedRetention))
        var removed = 0
        for stream in try await index.evictableLogStreams(expiredBefore: cutoff) {
            for file in try await index.removeLogStream(id: stream.id, at: cutoff) {
                try unlinkSegment(file)
                try await index.completeLogCleanup(fileName: file)
            }
            removed += 1
        }
        return (removed, try await index.pruneAudit(before: cutoff))
    }

    // MARK: Reading

    /// Ordered records and gaps from `from`. Bytes are only ever returned
    /// from committed, verified records; anything else is an explicit gap.
    public func read(streamID: String, from: Int64, maxBytes: Int = 1 << 20) async throws
        -> LogReadResult {
        let stream: LogStreamRecord
        do { stream = try await index.logStream(id: streamID) }
        catch { throw LogSpoolError.notFound(streamID) }
        let start = max(1, from)
        var entries: [LogEntry] = try await index.logGaps(streamID: streamID)
            .filter { $0.lastSequence >= start }
            .map { .gap(first: $0.firstSequence, last: $0.lastSequence, reason: $0.reason,
                        bytes: $0.byteCount) }
        for segment in try await index.logSegments(streamID: streamID)
        where segment.nextSequence > start && segment.committedBytes > 0 {
            entries += readSegment(segment).filter { $0.last >= start }
        }
        entries.sort { $0.first < $1.first }

        var output: [LogEntry] = []
        var cursor = start
        var bytes = 0
        var limited = false
        for entry in entries where entry.last >= cursor && entry.first < stream.nextSequence {
            if entry.first > cursor {
                output.append(.gap(first: cursor, last: entry.first - 1, reason: .missing, bytes: 0))
            }
            if case .record(_, _, let data) = entry {
                if bytes > 0 && bytes + data.count > maxBytes { limited = true; break }
                bytes += data.count
            }
            output.append(entry)
            cursor = entry.last + 1
        }
        // Sequences the index says exist but nothing accounts for are an
        // explicit gap, never silently skipped.
        if !limited, cursor < stream.nextSequence {
            output.append(.gap(first: cursor, last: stream.nextSequence - 1, reason: .missing, bytes: 0))
            cursor = stream.nextSequence
        }
        return LogReadResult(entries: output, nextSequence: cursor,
                             complete: stream.terminal && cursor >= stream.nextSequence)
    }

    private func readSegment(_ segment: LogSegmentRecord) -> [LogEntry] {
        guard let data = readFile(segment.fileName, limit: Int(segment.committedBytes)),
              data.count == Int(segment.committedBytes) else {
            return [.gap(first: segment.firstSequence, last: segment.nextSequence - 1,
                         reason: .corrupt, bytes: segment.committedBytes)]
        }
        var entries: [LogEntry] = []
        var offset = 0
        var previous = segment.firstSequence - 1
        while offset < data.count {
            guard case .record(let record, let size) = LogRecordCodec.decode(data, at: offset),
                  record.sequence > previous, record.sequence < segment.nextSequence else {
                entries.append(.gap(first: previous + 1, last: segment.nextSequence - 1,
                                    reason: .corrupt, bytes: Int64(data.count - offset)))
                return entries
            }
            entries.append(.record(sequence: record.sequence, channel: record.channel,
                                   bytes: record.payload))
            previous = record.sequence
            offset += size
        }
        return entries
    }

    // MARK: Recovery

    private func recover() async throws -> LogRecoveryReport {
        var report = LogRecoveryReport()
        for file in try await index.logCleanupIntents() {
            try unlinkSegment(file)
            try await index.completeLogCleanup(fileName: file)
            report.cleanupIntentsCompleted += 1
        }
        let segments = try await index.logSegments(streamID: nil)
        let known = Set(segments.map(\.fileName))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasSuffix(".seg") && !known.contains(name) {
            try unlinkSegment(name)
            report.orphanFilesRemoved += 1
        }
        var gapsByStream: [String: [LogGapRecord]] = [:]
        for segment in segments {
            if gapsByStream[segment.streamID] == nil {
                gapsByStream[segment.streamID] = try await index.logGaps(streamID: segment.streamID)
            }
            let verdict = verify(segment, gaps: gapsByStream[segment.streamID] ?? [], report: &report)
            if let verdict {
                try await index.repairLogSegment(streamID: segment.streamID, index: segment.index,
                                                 repair: verdict, at: timestamp())
                gapsByStream[segment.streamID] = nil
            }
        }
        report.streamsMarkedTerminal = try await index.markConfirmedLogStreamsTerminal(
            at: timestamp(), retainUntil: timestamp(policy.completedRetention))
        let repaired = report.missingSegments + report.corruptSegments
        if repaired > 0 {
            _ = try? await audit(try AuditEventInput(kind: .logRecovered, count: Int64(repaired)))
        }
        return report
    }

    /// Truncates an uncommitted tail, then checks every committed record.
    private func verify(_ segment: LogSegmentRecord, gaps: [LogGapRecord],
                        report: inout LogRecoveryReport) -> LogSegmentRepair? {
        let file = path(segment.fileName)
        var info = stat()
        guard lstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            if lstat(file, &info) == 0 { unlink(file) }
            if segment.committedBytes > 0 || segment.nextSequence > segment.firstSequence {
                report.missingSegments += 1
            }
            return .missing
        }
        if Int64(info.st_size) > segment.committedBytes {
            _ = truncate(file, off_t(segment.committedBytes))
            report.uncommittedTailsTruncated += 1
        }
        let data = readFile(segment.fileName, limit: Int(segment.committedBytes)) ?? Data()
        let covered = { (sequence: Int64) in
            gaps.first { $0.firstSequence <= sequence && sequence <= $0.lastSequence }
        }
        // `expected` is the first sequence not yet accounted for by a valid
        // record or an existing gap.
        var expected = segment.firstSequence
        func skipGaps() { while let gap = covered(expected) { expected = gap.lastSequence + 1 } }
        skipGaps()
        var offset = 0
        var payload: Int64 = 0
        while offset < data.count {
            guard case .record(let record, let size) = LogRecordCodec.decode(data, at: offset),
                  record.sequence == expected, record.sequence < segment.nextSequence else { break }
            offset += size
            payload += Int64(record.payload.count)
            expected += 1
            skipGaps()
        }
        guard offset == Int(segment.committedBytes), expected >= segment.nextSequence else {
            _ = truncate(file, off_t(offset))
            report.corruptSegments += 1
            return .truncated(validNextSequence: min(expected, segment.nextSequence),
                              validBytes: Int64(offset), validPayloadBytes: payload)
        }
        return nil
    }

    // MARK: Files

    /// Segment names are generated here (`<uuid>.seg`); anything else from
    /// the index resolves to a name that cannot exist.
    private func path(_ name: String) -> String {
        let valid = name.hasSuffix(".seg") && !name.contains("/") && !name.hasPrefix(".")
            && name.utf8.count <= 64
        return directory.appendingPathComponent(valid ? name : ".invalid-segment-name").path
    }

    private func readFile(_ name: String, limit: Int) -> Data? {
        let descriptor = LibC.open(path(name), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var data = Data(count: limit)
        var total = 0
        while total < limit {
            let count = data.withUnsafeMutableBytes {
                pread(descriptor, $0.baseAddress! + total, limit - total, off_t(total))
            }
            if count <= 0 { break }
            total += count
        }
        return data.prefix(total)
    }

    private func unlinkSegment(_ name: String) throws {
        guard !name.contains("/"), name.hasSuffix(".seg") else {
            throw LogSpoolError.io("segment name", EINVAL)
        }
        if unlink(path(name)) != 0, errno != ENOENT { throw LogSpoolError.io("unlink", errno) }
    }

    private func syncDirectory() {
        let descriptor = LibC.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if descriptor >= 0 { _ = fsync(descriptor); close(descriptor) }
    }

    private func crash(_ point: LogFaultPoint) {
        if testing.faultPoint == point { LibC.exit(86) }
    }

    private func timestamp(_ offset: TimeInterval = 0) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: now().addingTimeInterval(offset))
    }
}
