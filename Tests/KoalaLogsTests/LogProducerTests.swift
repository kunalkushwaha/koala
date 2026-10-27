import Crypto
import KoalaSystem
import Foundation
import Testing
@_spi(Testing) @testable import KoalaCore
@testable import KoalaLogs

// W08A2: source cursors, the serial producer and the audit projector.

private struct World {
    let root: URL
    let store: StateStore
    var logs: URL { root.appendingPathComponent("logs") }

    init() throws {
        root = URL(fileURLWithPath: "/tmp/klp-\(UUID().uuidString.prefix(8).lowercased())")
        store = try StateStore(root: root.appendingPathComponent("state"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func open() async throws -> LogSpool {
        try await LogSpool.open(directory: logs, index: store).0
    }

    /// A VM whose run is Running.
    func live(_ vm: String, _ run: String) async throws {
        _ = try await store.createVM(VMCreation(
            id: vm, name: vm, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: Data("{\"profile\":\"lean\"}".utf8), imageDigest: "sha256:image",
            runtimeDigest: "sha256:runtime", profileID: "lean-v1", operationID: "create-\(vm)",
            createdAt: "2027-01-01T00:00:00.000Z"))
        _ = try await store.completeCreation(vmID: vm, operationID: "create-\(vm)",
                                             completedAt: "2027-01-01T00:00:01.000Z")
        _ = try await store.beginRun(RunCreation(
            id: run, vmID: vm, operationID: "start-\(run)", ownerInstanceID: "w-\(run)",
            createdAt: "2027-01-01T00:00:02.000Z", leases: [], reservations: []))
        _ = try await store.markRunReady(runID: run, ownerInstanceID: "w-\(run)",
                                         completedAt: "2027-01-01T00:00:03.000Z")
    }
}

private func content(_ spool: LogSpool, _ stream: String) async throws -> [LogEntry] {
    try await spool.read(streamID: stream, from: 1, maxBytes: 1 << 30).entries
}

@Test func sourceCursorsMakeReOffersIdempotentAndKeepGapsInOrder() async throws {
    let w = try World(); defer { w.remove() }
    try await w.live("vm-a", "run-a")
    var spool = try await w.open()
    let stream = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .stdout)
    spool.offer(streamID: stream.id, bytes: Data("one".utf8), sourceCursor: 1)
    spool.sourceGap(streamID: stream.id, through: 4)
    spool.offer(streamID: stream.id, bytes: Data("five".utf8), sourceCursor: 5)
    // A repeat in the same batch, and an older cursor, are both skipped.
    spool.offer(streamID: stream.id, bytes: Data("five".utf8), sourceCursor: 5)
    spool.offer(streamID: stream.id, bytes: Data("old".utf8), sourceCursor: 3)
    await spool.flush()
    let expected: [LogEntry] = [
        .record(sequence: 1, channel: .stdout, bytes: Data("one".utf8)),
        .gap(first: 2, last: 2, reason: .missing, bytes: 0),
        .record(sequence: 3, channel: .stdout, bytes: Data("five".utf8)),
    ]
    #expect(try await content(spool, stream.id) == expected)
    #expect(try await w.store.logStream(id: stream.id).sourceCursor == 5)

    // After a restart a producer re-offering from an older position adds
    // only what is new.
    spool = try await w.open()
    spool.offer(streamID: stream.id, bytes: Data("five".utf8), sourceCursor: 5)
    spool.offer(streamID: stream.id, bytes: Data("six".utf8), sourceCursor: 6)
    await spool.flush()
    #expect(try await content(spool, stream.id) == expected + [
        .record(sequence: 4, channel: .stdout, bytes: Data("six".utf8))])
}

@Test func droppedOutputAdvancesTheCursorOnlyWithItsGap() async throws {
    let w = try World(); defer { w.remove() }
    try await w.live("vm-a", "run-a")
    let spool = try await LogSpool.open(
        directory: w.logs, index: w.store,
        policy: try LogSpoolPolicy(perRunBytes: 2 << 20, totalBytes: 2 << 20, segmentBytes: 1 << 20,
                                   ingressBytes: 10, completedRetention: 60, auditRetention: 60,
                                   auditRateLimit: 60)).0
    let stream = try await spool.createStream(vmID: "vm-a", runID: "run-a", executionID: nil, channel: .stderr)
    spool.offer(streamID: stream.id, bytes: Data("12345".utf8), sourceCursor: 1)
    spool.offer(streamID: stream.id, bytes: Data("678901".utf8), sourceCursor: 2)   // overflows
    await spool.flush()
    #expect(try await content(spool, stream.id) == [
        .record(sequence: 1, channel: .stderr, bytes: Data("12345".utf8)),
        .gap(first: 2, last: 2, reason: .dropped, bytes: 6),
    ])
    #expect(try await w.store.logStream(id: stream.id).sourceCursor == 2)
}

@Test func serialIngestorTailsByOffsetAndFailsClosed() async throws {
    let w = try World(); defer { w.remove() }
    try await w.live("vm-a", "run-a")
    let spool = try await w.open()
    let serial = w.root.appendingPathComponent("serial.log")
    let target = w.root.appendingPathComponent("elsewhere.log")
    final class Box: @unchecked Sendable { var url: URL; init(_ url: URL) { self.url = url } }
    let box = Box(serial)
    let ingestor = SerialLogIngestor(store: w.store, spool: spool, maximumBytesPerTick: 1_000) { _ in box.url }

    let boot = Data((0..<2_500).map { UInt8($0 % 251) })
    FileManager.default.createFile(atPath: serial.path, contents: boot.prefix(1_500))
    #expect(try await ingestor.tick() == 1_000)
    #expect(try await ingestor.tick() == 500)
    try FileHandle(forWritingTo: serial).seekToEndAndWrite(boot.suffix(1_000))
    #expect(try await ingestor.tick() == 1_000)
    await spool.flush()
    let stream = try #require(try await w.store.logStreams(runID: "run-a").first)
    let bytes = try await content(spool, stream.id).compactMap {
        if case .record(_, _, let data) = $0 { data } else { nil }
    }.reduce(Data(), +)
    #expect(bytes == boot && stream.channel == .serial)

    // A restarted producer resumes at the committed offset.
    let again = SerialLogIngestor(store: w.store, spool: spool) { _ in box.url }
    #expect(try await again.tick() == 0)
    // A symlink, or a file shorter than the cursor, is never read.
    FileManager.default.createFile(atPath: target.path, contents: Data(repeating: 7, count: 5_000))
    let link = w.root.appendingPathComponent("link.log")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    box.url = link
    #expect(try await again.tick() == 0)
    box.url = target
    FileManager.default.createFile(atPath: target.path, contents: Data(repeating: 7, count: 10))
    #expect(try await again.tick() == 0)
    #expect(await again.anomalies == 2)
}

@Test func auditProjectionIsExactlyOnceAndAtomic() async throws {
    let w = try World(); defer { w.remove() }
    try await w.live("vm-a", "run-a")
    let canonical = Data("{\"argv\":[\"/bin/true\"]}".utf8)
    let digest = SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
    _ = try await w.store.beginExecution(ExecutionAcceptance(
        id: "0b3f9d1e-0000-4000-8000-000000000001", vmID: "vm-a", runID: "run-a", operationID: "0b3f9d1e-0000-4000-8000-000000000002", kind: .exec,
        canonicalRequest: canonical, requestDigest: digest, createdAt: "2027-01-01T00:00:04.000Z",
        deadlineAt: nil, readyGuestChannel: true, idempotencyScope: nil, idempotencyKey: nil))
    _ = try await w.store.markExecutionRunning(id: "0b3f9d1e-0000-4000-8000-000000000001", requestDigest: digest,
                                               observedAt: "2027-01-01T00:00:05.000Z")
    _ = try await w.store.finishExecution(id: "0b3f9d1e-0000-4000-8000-000000000001", requestDigest: digest, evidence: ExecutionResultEvidence(
        reason: .exited, exitCode: 3, observedAt: "2027-01-01T00:00:06.000Z"))
    _ = try await w.store.acceptOperation(OperationAcceptance(
        id: "pull-1", kind: "image.pull", createdAt: "2027-01-01T00:00:07.000Z"))
    _ = try await w.store.advanceOperation(id: "pull-1", state: .failed, checkpoint: "failed",
                                           errorCode: "IMAGE_NOT_FOUND",
                                           completedAt: "2027-01-01T00:00:08.000Z")

    let projector = AuditProjector(store: w.store)
    #expect(try await projector.tick() > 0)
    let first = try await w.store.auditEvents(after: 0, limit: 100).events
    let kinds = first.map(\.event.kind)
    #expect(kinds.contains(.vmCreated) == false, "creation here is not a vm.create API operation")
    #expect(kinds.contains(.vmStarted) && kinds.contains(.operationFailed) && kinds.contains(.executionTerminal))
    let failed = try #require(first.first { $0.event.kind == .operationFailed })
    #expect(failed.event.operationID == "pull-1" && failed.event.errorCode == "IMAGE_NOT_FOUND"
            && failed.event.transition == "image.pull")
    let execution = try #require(first.first { $0.event.kind == .executionTerminal })
    #expect(execution.event.executionID == "0b3f9d1e-0000-4000-8000-000000000001" && execution.event.runID == "run-a"
            && execution.event.transition == "exited" && execution.event.count == 3)
    let started = try #require(first.first { $0.event.kind == .vmStarted })
    #expect(started.event.vmID == "vm-a" && started.event.runID == "run-a")

    // Repeated ticks and a restarted projector add nothing.
    #expect(try await projector.tick() == 0)
    #expect(try await AuditProjector(store: w.store).tick() == 0)
    #expect(try await w.store.auditEvents(after: 0, limit: 100).events == first)

    // A failed projection commits neither rows nor the projected marks.
    let event = try AuditEventInput(kind: .vmStopped, vmID: "vm-a")
    await #expect(throws: StateStoreError.self) {
        try await w.store.projectAudit([(event, "fresh-id")], sources: [("operation", "pull-1")],
                                       at: "t", retainUntil: "u")
    }
    #expect(try await w.store.auditEvents(after: 0, limit: 100).events == first)

    // A row that commits after projection with an older timestamp is still
    // projected: there is no time cursor to fall behind.
    _ = try await w.store.acceptOperation(OperationAcceptance(
        id: "late-1", kind: "image.pull", createdAt: "2027-01-01T00:00:00.100Z"))
    _ = try await w.store.advanceOperation(id: "late-1", state: .failed, checkpoint: "failed",
                                           errorCode: "LATE", completedAt: "2027-01-01T00:00:00.200Z")
    #expect(try await projector.tick() == 1)
    let late = try await w.store.auditEvents(after: 0, limit: 100).events
        .filter { $0.event.operationID == "late-1" }
    #expect(late.count == 1 && late.first?.event.errorCode == "LATE")
}

@Test func stateV9MatchesFrozenContract() throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 9) == Data(
        contentsOf: repository.appendingPathComponent("docs/contracts/state-v9.sql")))
}

private extension FileHandle {
    func seekToEndAndWrite(_ data: Data) throws {
        try seekToEnd(); try write(contentsOf: data); try close()
    }
}

@Test func byteFreeIngressItemsStayBounded() {
    let ingress = LogIngress(capacityBytes: 4)
    for cursor in 1...10_000 {
        ingress.advance(streamID: "s", to: Int64(cursor))
        ingress.sourceGap(streamID: "t", through: Int64(cursor))
    }
    ingress.offer(streamID: "s", bytes: Data("ab".utf8), sourceCursor: 10_001)
    ingress.advance(streamID: "s", to: 10_002)
    let drained = Dictionary(uniqueKeysWithValues: ingress.drain().map { ($0.streamID, $0.batch.items) })
    #expect(drained["s"] == [.advance(to: 10_000), .bytes(Data("ab".utf8), cursor: 10_001), .advance(to: 10_002)])
    #expect(drained["t"] == [.sourceGap(through: 10_000)])
}

// W08C finding: after a refused offer, a smaller later chunk that fits must
// not be queued, or the drop gap (written after the queued output) would sit
// after bytes produced later and a retained run would silently skip data.
@Test func refusalIsStickyUntilDrainSoLossStaysContiguous() {
    let ingress = LogIngress(capacityBytes: 10)
    #expect(ingress.offer(streamID: "s", bytes: Data(repeating: 1, count: 8), sourceCursor: 1))
    #expect(!ingress.offer(streamID: "s", bytes: Data(repeating: 2, count: 5), sourceCursor: 2))
    #expect(!ingress.offer(streamID: "s", bytes: Data(repeating: 3, count: 1), sourceCursor: 3))
    // Another stream is unaffected by s's refusal.
    #expect(ingress.offer(streamID: "t", bytes: Data(repeating: 4, count: 2), sourceCursor: 1))
    let drained = Dictionary(uniqueKeysWithValues: ingress.drain().map { ($0.streamID, $0.batch) })
    #expect(drained["s"]?.items == [.bytes(Data(repeating: 1, count: 8), cursor: 1)])
    #expect(drained["s"]?.droppedBytes == 6 && drained["s"]?.droppedCursor == 3)
    #expect(drained["t"]?.items == [.bytes(Data(repeating: 4, count: 2), cursor: 1)])
    // After a drain the stream is accepted again.
    #expect(ingress.offer(streamID: "s", bytes: Data(repeating: 5, count: 1), sourceCursor: 4))
}

@Test func stateV10MatchesFrozenContract() throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 10) == Data(
        contentsOf: repository.appendingPathComponent("docs/contracts/state-v10.sql")))
}

@Test func stateV11MatchesFrozenContract() throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 11) == Data(
        contentsOf: repository.appendingPathComponent("docs/contracts/state-v11.sql")))
}

// W10E: a drain reads what ticks had not committed, once, and fails closed.
@Test func serialDrainReadsTheRestOnceAndFailsClosed() async throws {
    let w = try World(); defer { w.remove() }
    try await w.live("vm-a", "run-a")
    let spool = try await w.open()
    let serial = w.root.appendingPathComponent("serial.log")
    final class Box: @unchecked Sendable { var url: URL; init(_ url: URL) { self.url = url } }
    let box = Box(serial)
    let ingestor = SerialLogIngestor(store: w.store, spool: spool, maximumBytesPerTick: 1_000) { _ in box.url }
    let boot = Data((0..<5_500).map { UInt8($0 % 251) })
    FileManager.default.createFile(atPath: serial.path, contents: boot.prefix(1_500))
    #expect(try await ingestor.tick() == 1_000)
    try FileHandle(forWritingTo: serial).seekToEndAndWrite(boot.suffix(4_000))
    #expect(try await ingestor.drain(runID: "run-a") == 4_500)   // the rest, in tick-sized reads
    #expect(try await ingestor.drain(runID: "run-a") == 0)       // nothing twice
    await spool.flush()
    let stream = try #require(try await w.store.logStreams(runID: "run-a").first)
    let bytes = try await content(spool, stream.id).compactMap {
        if case .record(_, _, let data) = $0 { data } else { nil }
    }.reduce(Data(), +)
    #expect(bytes == boot)
    // A symlink is never followed by a drain either.
    let target = w.root.appendingPathComponent("elsewhere.log")
    FileManager.default.createFile(atPath: target.path, contents: Data(repeating: 7, count: 9_000))
    let link = w.root.appendingPathComponent("link.log")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    box.url = link
    #expect(try await ingestor.drain(runID: "run-a") == 0)
    #expect(await ingestor.anomalies == 1)
}

// W08D2: vm.create and vm.spec results carry authority digests; the
// projector turns them into vm.created and spec.updated rows.
@Test func definitionOperationsCarryTheGrantsDigest() async throws {
    let w = try World(); defer { w.remove() }
    try await w.live("vm-a", "run-a")
    let a = "sha256:" + String(repeating: "a", count: 64), b = "sha256:" + String(repeating: "b", count: 64)
    func operation(_ id: String, _ kind: String, _ state: OperationState, _ result: [String: Any]?,
                   error: String? = nil) async throws {
        _ = try await w.store.acceptOperation(OperationAcceptance(
            id: id, vmID: "vm-a", kind: kind, createdAt: "2027-01-01T00:00:07.000Z"))
        _ = try await w.store.advanceOperation(
            id: id, state: state, checkpoint: state == .succeeded ? "done" : "failed",
            resultJSON: try result.map { try JSONSerialization.data(withJSONObject: $0) },
            errorCode: error, completedAt: "2027-01-01T00:00:08.000Z")
    }
    try await operation("create-1", "vm.create", .succeeded, ["vmId": "vm-a", "authorityDigest": a])
    try await operation("spec-1", "vm.spec", .succeeded, ["vmId": "vm-a", "specGeneration": 2,
                                                          "authorityDigest": b, "previousAuthorityDigest": a])
    try await operation("spec-2", "vm.spec", .succeeded, ["vmId": "vm-a", "specGeneration": 3,
                                                          "authorityDigest": b, "previousAuthorityDigest": b])
    try await operation("spec-3", "vm.spec", .failed, nil, error: "INVALID_STATE")
    // An older manager's result: no digests.
    try await operation("spec-4", "vm.spec", .succeeded, ["vmId": "vm-a", "specGeneration": 4])
    // A digest outside the grammar is dropped, not the fact.
    try await operation("spec-5", "vm.spec", .succeeded, ["vmId": "vm-a", "specGeneration": 5,
                                                          "authorityDigest": "md5:x", "previousAuthorityDigest": b])
    #expect(try await AuditProjector(store: w.store).tick() > 0)
    let rows = try await w.store.auditEvents(after: 0, limit: 100).events.map(\.event)
    func row(_ id: String) -> AuditEventInput? { rows.first { $0.operationID == id } }
    #expect(row("create-1") == (try AuditEventInput(kind: .vmCreated, operationID: "create-1", vmID: "vm-a",
                                                    grantDigest: a)))
    #expect(row("spec-1") == (try AuditEventInput(kind: .specUpdated, operationID: "spec-1", vmID: "vm-a",
                                                  transition: "grants-changed", grantDigest: b, count: 2)))
    #expect(row("spec-2")?.transition == "grants-unchanged" && row("spec-2")?.count == 3)
    #expect(row("spec-3")?.kind == .operationFailed && row("spec-3")?.transition == "vm.spec")
    #expect(row("spec-4") == (try AuditEventInput(kind: .specUpdated, operationID: "spec-4", vmID: "vm-a",
                                                  count: 4)))
    #expect(row("spec-5")?.kind == .specUpdated && row("spec-5")?.grantDigest == nil)
}
