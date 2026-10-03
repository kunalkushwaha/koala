import CryptoKit
import Foundation
import SQLite3
import Testing
@_spi(Testing) @testable import KoalaCore

private struct ExecutionStateFixture {
    let root: URL
    let store: StateStore
    let vmID = "execution-vm"
    let runID = "execution-run"
    let workerID = "execution-worker"

    init() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w01a-state-\(UUID().uuidString.lowercased())")
        store = try StateStore(root: root)
        _ = try await store.createVM(VMCreation(
            id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: Data("{\"profile\":\"lean\"}".utf8),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
            profileID: "lean-v1", operationID: "create-execution-vm",
            createdAt: "2027-01-01T00:00:00.000Z"))
        _ = try await store.completeCreation(
            vmID: vmID, operationID: "create-execution-vm",
            completedAt: "2027-01-01T00:00:01.000Z")
        _ = try await store.beginRun(RunCreation(
            id: runID, vmID: vmID, operationID: "start-execution-vm",
            ownerInstanceID: workerID, createdAt: "2027-01-01T00:00:02.000Z",
            leases: [], reservations: []))
        _ = try await store.markRunReady(
            runID: runID, ownerInstanceID: workerID,
            completedAt: "2027-01-01T00:00:03.000Z")
    }

    func acceptance(
        id: String = UUID().uuidString.lowercased(),
        operationID: String = UUID().uuidString.lowercased(),
        kind: ExecutionKind = .exec, marker: String = "one",
        ready: Bool = true, idempotencyKey: String? = nil
    ) -> ExecutionAcceptance {
        let canonical = Data("{\"argv\":[\"/bin/echo\",\"\(marker)\"]}".utf8)
        return ExecutionAcceptance(
            id: id, vmID: vmID, runID: runID, operationID: operationID,
            kind: kind, canonicalRequest: canonical,
            requestDigest: Self.digest(canonical),
            createdAt: "2027-01-01T00:00:04.000Z", readyGuestChannel: ready,
            idempotencyScope: idempotencyKey.map { _ in "execution:\(vmID)" },
            idempotencyKey: idempotencyKey)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

@Test func executionAcceptanceIsAtomicReplayableAndPrimaryIsUnique() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let id = UUID().uuidString.lowercased()
    let first = fixture.acceptance(id: id, kind: .primary, idempotencyKey: "same")
    let accepted = try await fixture.store.beginExecution(first)
    #expect(!accepted.replayed && accepted.execution.state == .pending)
    #expect(accepted.operation.state == .pending)
    let intent = try await fixture.store.executionIntent(id: id)
    #expect(intent.canonicalRequestJSON == "{\"argv\":[\"/bin/echo\",\"one\"]}")
    #expect(intent.requestDigest == first.requestDigest)

    let replay = try await fixture.store.beginExecution(fixture.acceptance(
        id: UUID().uuidString.lowercased(),
        operationID: UUID().uuidString.lowercased(), kind: .primary,
        ready: false, idempotencyKey: "same"))
    #expect(replay.replayed && replay.execution.id == id)
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.beginExecution(fixture.acceptance(
            kind: .exec, idempotencyKey: "same"))
    }
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.beginExecution(fixture.acceptance(
            kind: .primary, marker: "second"))
    }
}

@Test func executionJournalAdvancesStateAndRejectsConflictingEvidence() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let request = fixture.acceptance(idempotencyKey: "journal")
    _ = try await fixture.store.beginExecution(request)
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    func metadata(_ value: [String: String]) throws -> Data { try encoder.encode(value) }
    let events = [
        WorkerEventInput(
            sequence: 1, type: "execution-intent",
            metadata: try metadata([
                "executionId": request.id, "requestDigest": request.requestDigest,
                "kind": "exec",
            ]), receivedAt: "2027-01-01T00:00:05.000Z"),
        WorkerEventInput(
            sequence: 2, type: "execution-started",
            metadata: try metadata([
                "executionId": request.id, "requestDigest": request.requestDigest,
                "observedAt": "2027-01-01T00:00:06.000Z",
            ]), receivedAt: "2027-01-01T00:00:06.000Z"),
        WorkerEventInput(
            sequence: 3, type: "execution-result",
            metadata: try metadata([
                "executionId": request.id, "requestDigest": request.requestDigest,
                "state": "completed", "reason": "exited", "exitCode": "7",
                "signal": "null", "observedAt": "2027-01-01T00:00:07.000Z",
            ]), receivedAt: "2027-01-01T00:00:07.000Z"),
    ]
    #expect(try await fixture.store.ingestWorkerEvents(
        runID: fixture.runID, events: events) == 3)
    let execution = try await fixture.store.execution(id: request.id)
    #expect(execution.state == .completed && execution.reason == .exited)
    #expect(execution.exitCode == 7 && execution.signal == nil)
    #expect(try await fixture.store.operation(id: request.operationID).state == .succeeded)
    #expect(try await fixture.store.ingestWorkerEvents(
        runID: fixture.runID, events: events) == 3)

    var conflict = events[2]
    conflict = WorkerEventInput(
        sequence: 3, type: conflict.type,
        metadata: try metadata([
            "executionId": request.id, "requestDigest": request.requestDigest,
            "state": "completed", "reason": "exited", "exitCode": "0",
            "signal": "null", "observedAt": "2027-01-01T00:00:07.000Z",
        ]), receivedAt: conflict.receivedAt)
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.ingestWorkerEvents(
            runID: fixture.runID, events: [conflict])
    }
}

@Test func executionLossRequiresConfirmedRunTermination() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let request = fixture.acceptance(idempotencyKey: "lost")
    _ = try await fixture.store.beginExecution(request)
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.finishExecution(
            id: request.id, requestDigest: request.requestDigest,
            evidence: ExecutionResultEvidence(
                reason: .lost, observedAt: "2027-01-01T00:00:08.000Z",
                idempotencyExpiresAt: "2027-01-02T00:00:08.000Z"))
    }
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.markNonterminalExecutionsLost(
            runID: fixture.runID, observedAt: "2027-01-01T00:00:08.000Z",
            idempotencyExpiresAt: "2027-01-02T00:00:08.000Z")
    }
    _ = try await fixture.store.beginStop(LifecycleOperationRequest(
        id: "stop-execution-vm", vmID: fixture.vmID, runID: fixture.runID,
        kind: "stop", createdAt: "2027-01-01T00:00:08.000Z"))
    _ = try await fixture.store.confirmLifecycleTermination(
        runID: fixture.runID, ownerInstanceID: fixture.workerID,
        at: "2027-01-01T00:00:09.000Z", evidence: Data("{\"confirmed\":true}".utf8),
        operationID: "stop-execution-vm", disposition: .stopped)
    let lost = try await fixture.store.markNonterminalExecutionsLost(
        runID: fixture.runID, observedAt: "2027-01-01T00:00:09.000Z",
        idempotencyExpiresAt: "2027-01-02T00:00:09.000Z")
    #expect(lost.count == 1 && lost[0].reason == .lost && lost[0].exitCode == nil)
}

@Test func executionAcceptanceRejectsUnreadyStaleAndDigestMismatch() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.beginExecution(fixture.acceptance(ready: false))
    }
    let valid = fixture.acceptance(idempotencyKey: "conflict")
    _ = try await fixture.store.beginExecution(valid)
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.beginExecution(fixture.acceptance(
            marker: "changed", idempotencyKey: "conflict"))
    }
    let wrong = ExecutionAcceptance(
        id: UUID().uuidString.lowercased(), vmID: fixture.vmID,
        runID: fixture.runID, operationID: UUID().uuidString.lowercased(),
        kind: .exec, canonicalRequest: Data("{}".utf8),
        requestDigest: String(repeating: "0", count: 64),
        createdAt: "2027-01-01T00:00:10.000Z", readyGuestChannel: true)
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.beginExecution(wrong)
    }
    let malformedOperation = fixture.acceptance(operationID: "not-a-uuid")
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.beginExecution(malformedOperation)
    }
}

@Test func stateV2MigrationMatchesContractAndCreatesIntentIndex() async throws {
    let file = URL(fileURLWithPath: #filePath)
    let repository = file.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 2) == Data(contentsOf:
        repository.appendingPathComponent("docs/contracts/state-v2.sql")))
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    #expect(try await fixture.store.inspect().schemaVersion == 2)
}

@Test func existingStateV1MigratesWithBackupAndPrimaryIndex() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w01a-v1-\(UUID().uuidString.lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    let path = root.appendingPathComponent("state.sqlite3").path
    var database: OpaquePointer?
    guard sqlite3_open(path, &database) == SQLITE_OK, let database else {
        throw StateStoreError.invalidInput("test v1 database")
    }
    let schema = String(decoding: try StateStore.bundledSchemaData(), as: UTF8.self)
    var error: UnsafeMutablePointer<CChar>?
    let status = sqlite3_exec(database, schema, nil, nil, &error)
    let message = error.map { String(cString: $0) }
    sqlite3_free(error); sqlite3_close(database)
    guard status == SQLITE_OK else {
        throw StateStoreError.invalidInput(message ?? "test v1 schema")
    }
    let store = try StateStore(root: root)
    let inspection = try await store.inspect()
    #expect(inspection.schemaVersion == 2 && inspection.backupCount == 1)
    #expect(inspection.integrityCheck == "ok" && inspection.foreignKeyViolationCount == 0)
}
