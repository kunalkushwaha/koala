import KoalaSystem
import Foundation
import Testing
@_spi(Testing) @testable import KoalaCore
@testable import KoalaLogs

// W08A1: the log spool against a real StateStore and real segment files.

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
}

/// The record bound decides the minimum segment; tests use the smallest
/// legal policy so that rotation and eviction happen quickly.
private let segment = Int64(LogRecordCodec.headerBytes + LogRecordCodec.maximumPayloadBytes)

private func policy(perRun: Int64 = 2 * segment, total: Int64 = 8 * segment,
                    ingress: Int = 1 << 20) throws -> LogSpoolPolicy {
    try LogSpoolPolicy(perRunBytes: perRun, totalBytes: total, segmentBytes: segment,
                       ingressBytes: ingress, completedRetention: 86_400,
                       auditRetention: 86_400, auditRateLimit: 60)
}

private struct Fixture {
    let root: URL
    let store: StateStore
    let clock = Clock()
    var logs: URL { root.appendingPathComponent("logs") }

    init() throws {
        root = URL(fileURLWithPath: "/tmp/kls-\(UUID().uuidString.prefix(8).lowercased())")
        store = try StateStore(root: root.appendingPathComponent("state"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func run(_ vm: String, _ run: String, job: Bool = false) async throws {
        _ = try await store.createVM(VMCreation(
            id: vm, name: vm, mode: job ? .job : .environment, cleanupPolicy: job ? .remove : .retain,
            normalizedSpec: Data("{\"profile\":\"lean\"}".utf8),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
            profileID: "lean-v1", operationID: "create-\(vm)",
            createdAt: "2027-01-01T00:00:00.000Z"))
        _ = try await store.completeCreation(vmID: vm, operationID: "create-\(vm)",
                                             completedAt: "2027-01-01T00:00:01.000Z")
        _ = try await store.beginRun(RunCreation(
            id: run, vmID: vm, operationID: "start-\(run)", ownerInstanceID: "w-\(run)",
            createdAt: "2027-01-01T00:00:02.000Z", leases: [], reservations: []))
    }

    func terminate(_ run: String) async throws {
        try await store.confirmTermination(
            runID: run, at: "2027-01-01T00:01:00.000Z",
            evidence: Data("{\"source\":\"test\"}".utf8), operationID: "start-\(run)")
    }

    func open(_ policy: LogSpoolPolicy, index: (any LogIndexing)? = nil,
              testing: LogSpoolTesting = LogSpoolTesting()) async throws
        -> (LogSpool, LogRecoveryReport) {
        let clock = self.clock
        return try await LogSpool.open(directory: logs, index: index ?? store, policy: policy,
                                       now: { clock.now }, testing: testing)
    }

    func files() -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: logs.path)) ?? [])
            .filter { $0.hasSuffix(".seg") })
    }
}

private func bytes(_ count: Int, _ seed: UInt8) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
}

private func records(_ result: LogReadResult) -> [Data] {
    result.entries.compactMap { if case .record(_, _, let data) = $0 { data } else { nil } }
}

private func gaps(_ result: LogReadResult) -> [(Int64, Int64, LogGapReason, Int64)] {
    result.entries.compactMap {
        if case .gap(let first, let last, let reason, let bytes) = $0 { (first, last, reason, bytes) } else { nil }
    }
}

@Test func codecMatchesCRC32CVectorAndRejectsTampering() throws {
    #expect(CRC32C.checksum(Array("123456789".utf8)) == 0xE306_9283)
    let encoded = LogRecordCodec.encode(channel: .stderr, sequence: 7, payload: Data("hi\u{1b}[2J".utf8))
    guard case .record(let record, let size) = LogRecordCodec.decode(encoded, at: 0) else {
        Issue.record("decode"); return
    }
    #expect(record == .init(channel: .stderr, sequence: 7, payload: Data("hi\u{1b}[2J".utf8)))
    #expect(size == encoded.count)
    for index in [0, 1, 5, 12, 16, encoded.count - 1] {
        var tampered = encoded
        tampered[index] ^= 0x40
        if case .record = LogRecordCodec.decode(tampered, at: 0) { Issue.record("tamper at \(index)") }
    }
    #expect(LogRecordCodec.decode(encoded.prefix(encoded.count - 1), at: 0) == .incomplete)
}

@Test func appendsRotateAndReadBackExactly() async throws {
    let f = try Fixture(); defer { f.remove() }
    try await f.run("vm-a", "run-a")
    let (spool, _) = try await f.open(try policy(perRun: 16 * segment, total: 16 * segment))
    let stream = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .stdout)
    let chunks = (0..<6).map { bytes(30_000, UInt8($0)) } + [bytes(150_000, 9)]
    for chunk in chunks { spool.offer(streamID: stream.id, bytes: chunk) }
    await spool.flush()
    let read = try await spool.read(streamID: stream.id, from: 1, maxBytes: 1 << 30)
    #expect(records(read).reduce(Data(), +) == chunks.reduce(Data(), +))
    #expect(gaps(read).isEmpty && read.nextSequence == 10 && !read.complete)
    let segments = try await f.store.logSegments(streamID: stream.id)
    #expect(segments.count >= 4 && segments.filter(\.active).count == 1)
    #expect(f.files() == Set(segments.map(\.fileName)))
    for segment in segments {
        var info = stat()
        #expect(lstat(f.logs.appendingPathComponent(segment.fileName).path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600 && Int64(info.st_size) == segment.committedBytes)
    }
    // Paging resumes exactly where the previous page ended.
    var cursor: Int64 = 1
    var paged = Data()
    while true {
        let page = try await spool.read(streamID: stream.id, from: cursor, maxBytes: 40_000)
        paged += records(page).reduce(Data(), +)
        if page.nextSequence == cursor { break }
        cursor = page.nextSequence
    }
    #expect(paged == chunks.reduce(Data(), +))
    await #expect(throws: LogSpoolError.self) { _ = try await spool.read(streamID: "nope", from: 1) }
}

@Test func overflowIsADurableDropGapAndOfferNeverWaits() async throws {
    let f = try Fixture(); defer { f.remove() }
    try await f.run("vm-a", "run-a")
    let (spool, _) = try await f.open(try policy(ingress: 100_000),
                                      // Long enough that all 2,000 offers land before the
                                      // stalled flush drains, even under parallel test load.
                                      testing: LogSpoolTesting(flushStall: .seconds(2)))
    let stream = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .serial)
    let flushing = Task { await spool.flush() }
    try await Task.sleep(for: .milliseconds(50))
    var accepted = 0
    var slowest: Duration = .zero
    let clock = ContinuousClock()
    for index in 0..<2_000 {
        let started = clock.now
        if spool.offer(streamID: stream.id, bytes: bytes(1_000, UInt8(index % 251))) { accepted += 1 }
        slowest = max(slowest, clock.now - started)
    }
    #expect(accepted == 100 && spool.ingress.queuedBytes == 100_000)
    #expect(slowest < .milliseconds(20), "offer stayed non-blocking while flush stalled: \(slowest)")
    await flushing.value
    await spool.setTesting(LogSpoolTesting())
    await spool.flush()
    let read = try await spool.read(streamID: stream.id, from: 1, maxBytes: 1 << 30)
    #expect(gaps(read).map(\.2) == [.dropped] && gaps(read).first?.3 == 1_900_000)
    #expect(records(read).reduce(0) { $0 + $1.count } == 100_000)
    let audit = try await f.store.auditEvents(after: 0, limit: 10).events
    #expect(audit.map(\.event.kind) == [.logDropped] && audit.first?.event.count == 1_900_000)
    // Repeated drops while the gap is newest merge into the same row.
    for _ in 0..<3 {
        for _ in 0..<200 { spool.offer(streamID: stream.id, bytes: bytes(1_000, 1)) }
        await spool.setTesting(LogSpoolTesting(writeErrno: ENOSPC))
        await spool.flush()
    }
    let merged = try await f.store.logGaps(streamID: stream.id)
    #expect(merged.count == 1 && merged.last?.byteCount == 2_500_000, "\(merged)")
}

// C19 (#272): a flush that finds the queue empty because another flush
// took it still returns only after those bytes are written, so a stream
// marked terminal after it keeps its output.
@Test func aFlushReturnsOnlyAfterAConcurrentFlushWroteWhatItTook() async throws {
    let f = try Fixture(); defer { f.remove() }
    try await f.run("vm-a", "run-a")
    let (spool, _) = try await f.open(try policy(),
                                      testing: LogSpoolTesting(writeStall: .milliseconds(500)))
    let stream = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .stdout)
    #expect(spool.offer(streamID: stream.id, bytes: Data("line-0\nlogs-ok\n".utf8), sourceCursor: 1))
    let taker = Task { await spool.flush() }
    // C48 (#436): wait for the first flush to take the queue, not a fixed
    // 100 ms; a busy host can start the task later than that. It then stalls
    // 500 ms writing, so the flush below still runs while it holds the bytes.
    let deadline = ContinuousClock.now + .seconds(10)
    while spool.ingress.queuedBytes != 0, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(spool.ingress.queuedBytes == 0, "the first flush took the queue")
    await spool.flush()
    try await spool.markTerminal(streamID: stream.id)
    await taker.value
    let read = try await spool.read(streamID: stream.id, from: 1, maxBytes: 1 << 20)
    #expect(records(read) == [Data("line-0\nlogs-ok\n".utf8)], "\(read)")
    #expect(gaps(read).isEmpty && read.complete)
}

@Test func perRunBoundEvictsOldestWithOneExactGap() async throws {
    let f = try Fixture(); defer { f.remove() }
    try await f.run("vm-a", "run-a")
    let (spool, _) = try await f.open(try policy(perRun: 2 * segment))
    let out = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .stdout)
    let err = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .stderr)
    var written = Data()
    for index in 0..<12 {
        let chunk = bytes(40_000, UInt8(index))
        spool.offer(streamID: index % 3 == 0 ? err.id : out.id, bytes: chunk)
        if index % 3 != 0 { written += chunk }
        await spool.flush()
        #expect(try await f.store.runLogBytes(runID: "run-a") <= 2 * segment)
    }
    let read = try await spool.read(streamID: out.id, from: 1, maxBytes: 1 << 30)
    let leading = try #require(gaps(read).first)
    #expect(leading.0 == 1 && leading.2 == .evicted && read.entries.first == .gap(
        first: 1, last: leading.1, reason: .evicted, bytes: leading.3))
    #expect(gaps(read).count == 1, "one merged eviction gap")
    let kept = records(read).reduce(Data(), +)
    #expect(written.suffix(kept.count) == kept && kept.count < written.count)
    let stream = try await f.store.logStream(id: out.id)
    #expect(stream.truncated && stream.firstRetainedSequence == leading.1 + 1)
    #expect(f.files() == Set(try await f.store.logSegments(streamID: nil).map(\.fileName)))
    #expect(try await f.store.logCleanupIntents().isEmpty)
}

@Test func totalBoundEvictsOnlyEligibleDataThenRecordsQuotaGaps() async throws {
    let f = try Fixture(); defer { f.remove() }
    for name in ["done", "live", "busy", "new"] { try await f.run("vm-\(name)", "run-\(name)") }
    let (spool, _) = try await f.open(try policy(perRun: 2 * segment, total: 4 * segment))
    var streams: [String: LogStreamRecord] = [:]
    for name in ["done", "live", "busy", "new"] {
        streams[name] = try await spool.createStream(
            vmID: "vm-\(name)", runID: "run-\(name)", executionID: nil, channel: .stdout)
    }
    for name in ["done", "live", "busy"] {
        spool.offer(streamID: streams[name]!.id, bytes: bytes(60_000, 1))
        await spool.flush()
    }
    // `done` is finished and eligible; `busy` is finished but its VM has a
    // pending operation; `live` is still running.
    for name in ["done", "busy"] {
        try await f.terminate("run-\(name)")
        try await spool.markTerminal(streamID: streams[name]!.id)
    }
    _ = try await f.store.acceptOperation(OperationAcceptance(
        id: "pending-busy", vmID: "vm-busy", kind: "vm.remove", createdAt: "2027-01-01T00:02:00.000Z"))

    for index in 0..<4 {
        spool.offer(streamID: streams["new"]!.id, bytes: bytes(60_000, UInt8(index)))
        await spool.flush()
        #expect(try await f.store.totalLogBytes() <= 4 * segment)
    }
    let done = try await spool.read(streamID: streams["done"]!.id, from: 1)
    #expect(gaps(done).map(\.2) == [.evicted] && records(done).isEmpty, "eligible data evicted")
    for name in ["live", "busy"] {
        let kept = try await spool.read(streamID: streams[name]!.id, from: 1)
        #expect(records(kept).count == 1 && gaps(kept).isEmpty, "\(name) protected")
    }
    let new = try await spool.read(streamID: streams["new"]!.id, from: 1)
    #expect(gaps(new).contains { $0.2 == .quota }, "over-quota output became a quota gap")
    let audit = try await f.store.auditEvents(after: 0, limit: 10).events
    #expect(audit.filter { $0.event.kind == .logQuotaExhausted }.count == 1, "rate limited")
    #expect(try await f.store.operation(id: "pending-busy").state == .pending)
}

@Test func diskFullAndDatabaseFailuresNeverExposeUncommittedBytes() async throws {
    let f = try Fixture(); defer { f.remove() }
    try await f.run("vm-a", "run-a")
    let failing = FailingIndex(f.store)
    var (spool, _) = try await f.open(try policy(), index: failing)
    let stream = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .stdout)
    spool.offer(streamID: stream.id, bytes: bytes(1_000, 1)); await spool.flush()

    await spool.setTesting(LogSpoolTesting(writeErrno: ENOSPC))
    spool.offer(streamID: stream.id, bytes: bytes(2_000, 2)); await spool.flush()
    await spool.setTesting(LogSpoolTesting())
    spool.offer(streamID: stream.id, bytes: bytes(4_000, 4)); await spool.flush()
    failing.failNextCommit()
    spool.offer(streamID: stream.id, bytes: bytes(3_000, 3)); await spool.flush()

    let segmentRow = try #require(try await f.store.logSegments(streamID: stream.id).first)
    var info = stat()
    _ = lstat(f.logs.appendingPathComponent(segmentRow.fileName).path, &info)
    #expect(Int64(info.st_size) > segmentRow.committedBytes, "the failed commit left bytes on disk")
    let before = try await spool.read(streamID: stream.id, from: 1)
    #expect(records(before).map(\.count) == [1_000, 4_000])
    #expect(gaps(before).map(\.2) == [.dropped, .dropped] && gaps(before).map(\.3) == [2_000, 3_000])

    // Recovery truncates the uncommitted tail; the visible stream is unchanged.
    let report: LogRecoveryReport
    (spool, report) = try await f.open(try policy())
    #expect(report.uncommittedTailsTruncated == 1)
    _ = lstat(f.logs.appendingPathComponent(segmentRow.fileName).path, &info)
    let after = try await spool.read(streamID: stream.id, from: 1)
    #expect(after == before && Int64(info.st_size) == segmentRow.committedBytes)
}

@Test func recoveryTurnsDamageIntoExplicitGaps() async throws {
    let f = try Fixture(); defer { f.remove() }
    try await f.run("vm-a", "run-a")
    var (spool, _) = try await f.open(try policy(perRun: 16 * segment, total: 16 * segment))
    let stream = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .pty)
    for index in 0..<9 { spool.offer(streamID: stream.id, bytes: bytes(30_000, UInt8(index))) }
    await spool.flush()
    let segments = try await f.store.logSegments(streamID: stream.id)
    #expect(segments.count >= 4)
    let path = { (name: String) in f.logs.appendingPathComponent(name).path }
    // Segment 0: an uncommitted tail. Segment 1: a flipped payload byte in
    // its second record. Segment 2: deleted. Plus an orphan file.
    let tail = try FileHandle(forWritingTo: URL(fileURLWithPath: path(segments[0].fileName)))
    try tail.seekToEnd(); try tail.write(contentsOf: Data(repeating: 0xAA, count: 99)); try tail.close()
    let damaged = try FileHandle(forUpdating: URL(fileURLWithPath: path(segments[1].fileName)))
    try damaged.seek(toOffset: UInt64(LogRecordCodec.headerBytes + 30_000 + LogRecordCodec.headerBytes + 7))
    try damaged.write(contentsOf: Data([0x00])); try damaged.close()
    #expect(unlink(path(segments[2].fileName)) == 0)
    FileManager.default.createFile(atPath: path("orphan.seg"), contents: Data("x".utf8))

    let report: LogRecoveryReport
    (spool, report) = try await f.open(try policy(perRun: 16 * segment, total: 16 * segment))
    #expect(report.uncommittedTailsTruncated == 1 && report.corruptSegments == 1)
    #expect(report.missingSegments == 1 && report.orphanFilesRemoved == 1)
    let read = try await spool.read(streamID: stream.id, from: 1, maxBytes: 1 << 30)
    let reasons = gaps(read).map(\.2)
    #expect(reasons == [.corrupt, .missing])
    // Every sequence is accounted for, in order, and no damaged byte is data.
    var expected: Int64 = 1
    for entry in read.entries {
        #expect(entry.first == expected); expected = entry.last + 1
    }
    #expect(expected == 10)
    let kept = records(read)
    for data in kept { #expect((0..<9).map { bytes(30_000, UInt8($0)) }.contains(data)) }
    #expect(f.files() == Set(try await f.store.logSegments(streamID: nil).map(\.fileName)))
    let audit = try await f.store.auditEvents(after: 0, limit: 10).events
    #expect(audit.map(\.event.kind) == [.logRecovered] && audit.first?.event.count == 2)
}

@Test func auditRowsAreStructuredAndRejectCanaries() async throws {
    let f = try Fixture(); defer { f.remove() }
    let (spool, _) = try await f.open(try policy())
    let canary = "koala-canary-3f9a"
    let refusals: [() throws -> AuditEventInput] = [
        { try AuditEventInput(kind: .operationFailed, transition: "password=\(canary)") },
        { try AuditEventInput(kind: .operationFailed, errorCode: "bad code") },
        { try AuditEventInput(kind: .operationFailed, vmID: "VM-UPPER") },
        { try AuditEventInput(kind: .operationFailed, vmID: String(repeating: "a", count: 65)) },
        { try AuditEventInput(kind: .operationFailed, runID: "") },
        { try AuditEventInput(kind: .operationFailed, transition: "a\u{1b}[31m") },
        { try AuditEventInput(kind: .specUpdated, grantDigest: "sha256:\(canary)") },
        { try AuditEventInput(kind: .flowDenied, count: -1) },
    ]
    for refusal in refusals { #expect(throws: StateStoreError.self) { _ = try refusal() } }
    let event = try AuditEventInput(
        kind: .flowDenied, operationID: "op-1", vmID: "vm-1", runID: "run-1",
        executionID: "exec-1", transition: "running.denied", errorCode: "NETWORK_DENIED",
        grantDigest: "sha256:" + String(repeating: "ab", count: 32), count: 12)
    let recorded = try await spool.audit(event)
    let listed = try await f.store.auditEvents(after: 0, limit: 10)
    #expect(listed.events == [recorded] && listed.firstRetained == recorded.sequence)
    #expect(listed.events.first?.event == event)
    let database = try Data(contentsOf: f.root.appendingPathComponent("state/state.sqlite3"))
    #expect(database.range(of: Data(canary.utf8)) == nil)
}

@Test func pruneWaitsForExpiryAndKeepsAuthorityRows() async throws {
    let f = try Fixture(); defer { f.remove() }
    try await f.run("vm-a", "run-a")
    try await f.run("vm-b", "run-b")
    try await f.run("vm-c", "run-c", job: true)
    let (spool, _) = try await f.open(try policy())
    let done = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .stdout)
    let live = try await spool.createStream(vmID: "vm-b", runID: "run-b", executionID: nil, channel: .stdout)
    let job = try await spool.createStream(vmID: "vm-c", runID: "run-c", executionID: nil, channel: .stdout)
    for stream in [done, live, job] { spool.offer(streamID: stream.id, bytes: bytes(5_000, 1)) }
    await spool.flush()
    try await spool.audit(try AuditEventInput(kind: .vmStopped, vmID: "vm-a"))
    try await f.terminate("run-a")
    try await f.terminate("run-c")
    #expect(try await f.store.cleanupIntent(vmID: "vm-c")?.state != nil, "job cleanup is armed")
    let operation = try await f.store.operation(id: "start-run-a")

    f.clock.advance(3_600)
    #expect(try await spool.prune() == (0, 0), "nothing has expired")
    #expect(try await f.store.logStream(id: done.id).terminal, "confirmed runs become terminal")
    f.clock.advance(86_400 + 1)
    #expect(try await spool.prune() == (1, 1))
    await #expect(throws: LogSpoolError.self) { _ = try await spool.read(streamID: done.id, from: 1) }
    #expect(records(try await spool.read(streamID: live.id, from: 1)).count == 1, "live run kept")
    #expect(records(try await spool.read(streamID: job.id, from: 1)).count == 1,
            "a stream whose VM cleanup is pending is kept")
    let kept = try await f.store.operation(id: "start-run-a")
    #expect(kept.state == operation.state && kept.completedAt == operation.completedAt,
            "authority rows untouched")
    #expect(try await f.store.run(id: "run-a").terminationConfirmedAt != nil)
    #expect(f.files() == Set(try await f.store.logSegments(streamID: nil).map(\.fileName)))
}

@Test func stateV8MatchesFrozenContract() throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 8) == Data(
        contentsOf: repository.appendingPathComponent("docs/contracts/state-v8.sql")))
}

/// Fails one append commit, as a database error would.
private final class FailingIndex: LogIndexing, @unchecked Sendable {
    let store: StateStore
    private let lock = NSLock()
    private var fail = false
    init(_ store: StateStore) { self.store = store }
    func failNextCommit() { lock.withLock { fail = true } }

    func commitLogAppend(_ commit: LogAppendCommit) async throws -> LogStreamRecord {
        if lock.withLock({ defer { fail = false }; return fail }) {
            throw StateStoreError.sqlite(code: 13, message: "injected database full")
        }
        return try await store.commitLogAppend(commit)
    }
    func createLogStream(_ r: LogStreamCreation) async throws -> LogStreamRecord { try await store.createLogStream(r) }
    func logStream(id: String) async throws -> LogStreamRecord { try await store.logStream(id: id) }
    func logStreams(runID: String?) async throws -> [LogStreamRecord] { try await store.logStreams(runID: runID) }
    func markLogStreamTerminal(id: String, at: String, retainUntil: String) async throws {
        try await store.markLogStreamTerminal(id: id, at: at, retainUntil: retainUntil)
    }
    func markConfirmedLogStreamsTerminal(at: String, retainUntil: String) async throws -> Int {
        try await store.markConfirmedLogStreamsTerminal(at: at, retainUntil: retainUntil)
    }
    func logSegments(streamID: String?) async throws -> [LogSegmentRecord] { try await store.logSegments(streamID: streamID) }
    func logGaps(streamID: String) async throws -> [LogGapRecord] { try await store.logGaps(streamID: streamID) }
    func reserveLogSegment(streamID: String, fileName: String, at: String) async throws -> LogSegmentRecord {
        try await store.reserveLogSegment(streamID: streamID, fileName: fileName, at: at)
    }
    func recordLogGap(streamID: String, reason: LogGapReason, byteCount: Int64, at: String,
                      sourceCursor: Int64?) async throws -> LogGapRecord {
        try await store.recordLogGap(streamID: streamID, reason: reason, byteCount: byteCount, at: at,
                                     sourceCursor: sourceCursor)
    }
    func evictOldestLogSegment(streamID: String, at: String) async throws -> LogSegmentRecord? {
        try await store.evictOldestLogSegment(streamID: streamID, at: at)
    }
    func repairLogSegment(streamID: String, index: Int64, repair: LogSegmentRepair, at: String) async throws {
        try await store.repairLogSegment(streamID: streamID, index: index, repair: repair, at: at)
    }
    func removeLogStream(id: String, at: String) async throws -> [String] { try await store.removeLogStream(id: id, at: at) }
    func logCleanupIntents() async throws -> [String] { try await store.logCleanupIntents() }
    func advanceLogSourceCursor(streamID: String, to cursor: Int64) async throws {
        try await store.advanceLogSourceCursor(streamID: streamID, to: cursor)
    }
    func completeLogCleanup(fileName: String) async throws { try await store.completeLogCleanup(fileName: fileName) }
    func totalLogBytes() async throws -> Int64 { try await store.totalLogBytes() }
    func runLogBytes(runID: String) async throws -> Int64 { try await store.runLogBytes(runID: runID) }
    func oldestSealedLogStream(runID: String) async throws -> String? { try await store.oldestSealedLogStream(runID: runID) }
    func evictableLogStreams(expiredBefore: String?) async throws -> [LogStreamRecord] {
        try await store.evictableLogStreams(expiredBefore: expiredBefore)
    }
    func recordAudit(_ event: AuditEventInput, id: String, at: String, retainUntil: String) async throws -> AuditEventRecord {
        try await store.recordAudit(event, id: id, at: at, retainUntil: retainUntil)
    }
    func pruneAudit(before: String) async throws -> Int { try await store.pruneAudit(before: before) }
}

@Test func lateOutputForATerminalStreamIsCountedNotAppended() async throws {
    let f = try Fixture(); defer { f.remove() }
    try await f.run("vm-a", "run-a")
    let (spool, _) = try await f.open(try policy())
    let stream = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .stdout)
    spool.offer(streamID: stream.id, bytes: bytes(100, 1)); await spool.flush()
    try await spool.markTerminal(streamID: stream.id)
    spool.offer(streamID: stream.id, bytes: bytes(700, 2)); await spool.flush()
    let read = try await spool.read(streamID: stream.id, from: 1)
    #expect(records(read).map(\.count) == [100] && read.complete && read.nextSequence == 2)
    let audit = try await f.store.auditEvents(after: 0, limit: 10).events
    #expect(audit.map(\.event.kind) == [.logDropped] && audit.first?.event.count == 700)
}

@Test func repeatedQuotaRefusalsWithOverflowKeepOneGapRow() async throws {
    let f = try Fixture(); defer { f.remove() }
    try await f.run("vm-full", "run-full")
    try await f.run("vm-new", "run-new")
    let (spool, _) = try await f.open(try policy(perRun: 2 * segment, total: 2 * segment, ingress: 50_000))
    let full = try await spool.createStream(vmID: "vm-full", runID: "run-full", executionID: nil, channel: .stdout)
    let new = try await spool.createStream(vmID: "vm-new", runID: "run-new", executionID: nil, channel: .stdout)
    // The live run fills the total; nothing else is eligible for eviction.
    for index in 0..<6 { spool.offer(streamID: full.id, bytes: bytes(40_000, UInt8(index))); await spool.flush() }
    for _ in 0..<20 {
        for _ in 0..<3 { spool.offer(streamID: new.id, bytes: bytes(30_000, 3)) }   // overflows ingress
        await spool.flush()
    }
    let rows = try await f.store.logGaps(streamID: new.id)
    #expect(rows.count == 1 && rows.first?.reason == .quota && rows.first?.byteCount == 20 * 90_000,
            "\(rows)")
    #expect(try await f.store.totalLogBytes() <= 2 * segment)
}
