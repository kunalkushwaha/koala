import Crypto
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
        ready: Bool = true, idempotencyKey: String? = nil,
        deadlineAt: String? = nil
    ) -> ExecutionAcceptance {
        let canonical = Data("{\"argv\":[\"/bin/echo\",\"\(marker)\"]}".utf8)
        return ExecutionAcceptance(
            id: id, vmID: vmID, runID: runID, operationID: operationID,
            kind: kind, canonicalRequest: canonical,
            requestDigest: Self.digest(canonical),
            createdAt: "2027-01-01T00:00:04.000Z", deadlineAt: deadlineAt,
            readyGuestChannel: ready,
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
    // C46 (#422): a normal stop's confirmation closes it; nothing is left.
    let lost = try await fixture.store.execution(id: request.id)
    #expect(lost.state == .failed && lost.reason == .lost && lost.exitCode == nil)
    #expect(lost.finishedAt == "2027-01-01T00:00:09.000Z")
    #expect(try await fixture.store.markNonterminalExecutionsLost(
        runID: fixture.runID, observedAt: "2027-01-01T00:00:09.000Z",
        idempotencyExpiresAt: "2027-01-02T00:00:09.000Z").isEmpty)

    let pressure = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: pressure.root) }
    let pressureRequest = pressure.acceptance(idempotencyKey: "pressure-lost")
    _ = try await pressure.store.beginExecution(pressureRequest)
    _ = try await pressure.store.beginStop(LifecycleOperationRequest(
        id: "pressure-stop-execution-vm", vmID: pressure.vmID,
        runID: pressure.runID, kind: "pressure-stop",
        createdAt: "2027-01-01T00:00:08.000Z"))
    _ = try await pressure.store.confirmLifecycleTermination(
        runID: pressure.runID, ownerInstanceID: pressure.workerID,
        at: "2027-01-01T00:00:09.000Z", evidence: Data("{\"confirmed\":true}".utf8),
        operationID: "pressure-stop-execution-vm", disposition: .stopped)
    let pressureLost = try await pressure.store.execution(id: pressureRequest.id)
    #expect(pressureLost.state == .failed && pressureLost.reason == .lost)
    #expect(pressureLost.exitCode == nil && pressureLost.signal == nil)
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
    #expect(try await fixture.store.inspect().schemaVersion == StateStore.supportedSchemaVersion)
}

@Test func stateV3MigrationMatchesContractAndPersistsImmutableDeadline() async throws {
    let file = URL(fileURLWithPath: #filePath)
    let repository = file.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 3) == Data(contentsOf:
        repository.appendingPathComponent("docs/contracts/state-v3.sql")))
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let first = fixture.acceptance(
        idempotencyKey: "deadline",
        deadlineAt: "2027-01-01T00:01:04.000Z")
    let accepted = try await fixture.store.beginExecution(first)
    let replayed = try await fixture.store.beginExecution(fixture.acceptance(
        idempotencyKey: "deadline",
        deadlineAt: "2027-01-01T01:00:04.000Z"))
    #expect(accepted.execution.deadlineAt == "2027-01-01T00:01:04.000Z")
    #expect(replayed.replayed)
    #expect(replayed.execution.id == accepted.execution.id)
    #expect(replayed.execution.deadlineAt == accepted.execution.deadlineAt)
    #expect(try await fixture.store.nonterminalExecutionsWithDeadlines().map(\.id)
        == [accepted.execution.id])
}

@Test func enforcementFirstReasonWinsAndPreservesGuestSignalEvidence() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let request = fixture.acceptance(idempotencyKey: "work")
    _ = try await fixture.store.beginExecution(request)
    let cancelID = "11111111-1111-4111-8111-111111111111"
    let accepted = try await fixture.store.beginExecutionEnforcement(
        ExecutionEnforcementAcceptance(
            executionID: request.id, operationID: cancelID,
            reason: .cancelled, requestedAt: "2027-01-01T00:00:05.000Z",
            idempotencyScope: "execution-cancel:\(request.id)",
            idempotencyKey: "cancel", requestDigest: String(repeating: "a", count: 64)))
    #expect(!accepted.replayed && accepted.enforcement.checkpoint == .accepted)
    let timeoutReplay = try await fixture.store.beginExecutionEnforcement(
        ExecutionEnforcementAcceptance(
            executionID: request.id,
            operationID: "22222222-2222-4222-8222-222222222222",
            reason: .timedOut, requestedAt: "2027-01-01T00:00:06.000Z"))
    #expect(timeoutReplay.replayed)
    #expect(timeoutReplay.enforcement.reason == .cancelled)
    #expect(timeoutReplay.operation.id == cancelID)
    _ = try await fixture.store.advanceExecutionEnforcement(
        executionID: request.id, checkpoint: .termSent)
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.advanceExecutionEnforcement(
            executionID: request.id, checkpoint: .accepted)
    }
    _ = try await fixture.store.finishExecution(
        id: request.id, requestDigest: request.requestDigest,
        evidence: ExecutionResultEvidence(
            reason: .signaled, signal: 15,
            observedAt: "2027-01-01T00:00:07.000Z",
            idempotencyExpiresAt: "2027-01-02T00:00:07.000Z"))
    let pending = try await fixture.store.execution(id: request.id)
    #expect(pending.state == .pending)
    #expect(pending.exitCode == nil && pending.signal == nil)
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.finishExecution(
            id: request.id, requestDigest: request.requestDigest,
            evidence: ExecutionResultEvidence(
                reason: .signaled, signal: 9,
                observedAt: "2027-01-01T00:00:07.000Z",
                idempotencyExpiresAt: "2027-01-02T00:00:07.000Z"))
    }
    let completed = try await fixture.store.completeExecutionEnforcement(
        executionID: request.id, requestDigest: request.requestDigest,
        observedAt: "2027-01-01T00:00:08.000Z",
        vmStopped: false, idempotencyExpiresAt: "2027-01-02T00:00:08.000Z")
    #expect(completed.state == .failed && completed.reason == .cancelled)
    #expect(completed.exitCode == nil && completed.signal == 15)
    #expect(!completed.vmStoppedForEnforcement)
    #expect(try await fixture.store.executionEnforcement(executionID: request.id)?.checkpoint
        == .completed)
    #expect(try await fixture.store.operation(id: cancelID).state == .succeeded)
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
    #expect(inspection.schemaVersion == StateStore.supportedSchemaVersion && inspection.backupCount == 1)
    #expect(inspection.integrityCheck == "ok" && inspection.foreignKeyViolationCount == 0)
}

// W09A1: a host-managed deadline labels the reason independently of the
// observed signal, whichever side delivered the signal first.
@Test func aSignalAtOrAfterTheDeadlineIsLabelledTimedOut() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let deadline = "2027-01-01T00:00:10.000Z"
    func finish(_ request: ExecutionAcceptance, _ evidence: ExecutionResultEvidence) async throws -> ExecutionSnapshot {
        _ = try await fixture.store.beginExecution(request)
        _ = try await fixture.store.markExecutionRunning(
            id: request.id, requestDigest: request.requestDigest, observedAt: "2027-01-01T00:00:05.000Z")
        return try await fixture.store.finishExecution(id: request.id, requestDigest: request.requestDigest, evidence: evidence)
    }
    let late = fixture.acceptance(deadlineAt: deadline)
    let timedOut = try await finish(late, ExecutionResultEvidence(
        reason: .signaled, signal: 15, observedAt: "2027-01-01T00:00:10Z",  // no fractional seconds
        idempotencyExpiresAt: "2027-01-02T00:00:10.000Z"))
    #expect(timedOut.state == .failed && timedOut.reason == .timedOut)
    #expect(timedOut.signal == 15 && timedOut.exitCode == nil, "the observed signal is kept as the observation")
    #expect(try await fixture.store.operation(id: late.operationID).state == .failed)
    // The same evidence replays idempotently.
    _ = try await fixture.store.finishExecution(id: late.id, requestDigest: late.requestDigest, evidence: ExecutionResultEvidence(
        reason: .signaled, signal: 15, observedAt: "2027-01-01T00:00:10Z", idempotencyExpiresAt: "2027-01-02T00:00:10.000Z"))
    // Before the deadline a signal is a signal; after it an exit is an exit.
    let early = try await finish(fixture.acceptance(deadlineAt: deadline), ExecutionResultEvidence(
        reason: .signaled, signal: 9, observedAt: "2027-01-01T00:00:09.999Z", idempotencyExpiresAt: "2027-01-02T00:00:09.999Z"))
    #expect(early.state == .completed && early.reason == .signaled && early.signal == 9)
    let exited = try await finish(fixture.acceptance(deadlineAt: deadline), ExecutionResultEvidence(
        reason: .exited, exitCode: 3, observedAt: "2027-01-01T00:00:11.000Z", idempotencyExpiresAt: "2027-01-02T00:00:11.000Z"))
    #expect(exited.state == .completed && exited.reason == .exited && exited.exitCode == 3)
    // Without a deadline nothing changes.
    let plain = try await finish(fixture.acceptance(), ExecutionResultEvidence(
        reason: .signaled, signal: 15, observedAt: "2027-01-01T00:00:12.000Z", idempotencyExpiresAt: "2027-01-02T00:00:12.000Z"))
    #expect(plain.reason == .signaled && plain.state == .completed)
}

/// W01D: a guest result journalled after the enforcement completed (a USR2
/// escalation) is kept as an observation; it neither conflicts nor relabels.
@Test func aGuestResultAfterCompletedEnforcementIsAnObservation() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let request = fixture.acceptance(idempotencyKey: "late")
    _ = try await fixture.store.beginExecution(request)
    _ = try await fixture.store.beginExecutionEnforcement(
        ExecutionEnforcementAcceptance(
            executionID: request.id, operationID: "33333333-3333-4333-8333-333333333333",
            reason: .cancelled, requestedAt: "2027-01-01T00:00:05.000Z"))
    _ = try await fixture.store.advanceExecutionEnforcement(
        executionID: request.id, checkpoint: .termSent)
    let completed = try await fixture.store.completeExecutionEnforcement(
        executionID: request.id, requestDigest: request.requestDigest,
        observedAt: "2027-01-01T00:00:08.000Z", observedSignal: 9,
        vmStopped: false, idempotencyExpiresAt: "2027-01-02T00:00:08.000Z")
    #expect(completed.reason == .cancelled && completed.signal == 9)
    let late = ExecutionResultEvidence(
        reason: .signaled, signal: 9, observedAt: "2027-01-01T00:00:07.900Z",
        idempotencyExpiresAt: "2027-01-02T00:00:07.900Z")
    let after = try await fixture.store.finishExecution(
        id: request.id, requestDigest: request.requestDigest, evidence: late)
    #expect(after.state == .failed && after.reason == .cancelled && after.signal == 9)
    // Replays are idempotent; a different observation still conflicts.
    _ = try await fixture.store.finishExecution(
        id: request.id, requestDigest: request.requestDigest, evidence: late)
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.finishExecution(
            id: request.id, requestDigest: request.requestDigest,
            evidence: ExecutionResultEvidence(
                reason: .exited, exitCode: 0, observedAt: "2027-01-01T00:00:07.900Z",
                idempotencyExpiresAt: "2027-01-02T00:00:07.900Z"))
    }
}

// C40 (#423): the worker's direct response can record an execution's start
// and result before the journal's records for it are ingested. Ingesting
// them afterwards must advance the journal, not stop it for the whole run.
private func journal(
    _ request: ExecutionAcceptance, from sequence: Int64, started: String, finished: String,
    exitCode: String = "0"
) throws -> [WorkerEventInput] {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    func metadata(_ value: [String: String]) throws -> Data { try encoder.encode(value) }
    return [
        WorkerEventInput(
            sequence: sequence, type: "execution-intent",
            metadata: try metadata([
                "executionId": request.id, "requestDigest": request.requestDigest, "kind": "exec",
            ]), receivedAt: started),
        WorkerEventInput(
            sequence: sequence + 1, type: "execution-started",
            metadata: try metadata([
                "executionId": request.id, "requestDigest": request.requestDigest,
                "observedAt": started,
            ]), receivedAt: started),
        WorkerEventInput(
            sequence: sequence + 2, type: "execution-result",
            metadata: try metadata([
                "executionId": request.id, "requestDigest": request.requestDigest,
                "state": "completed", "reason": "exited", "exitCode": exitCode,
                "signal": "null", "observedAt": finished,
            ]), receivedAt: finished),
    ]
}

@Test func theJournalAdvancesPastAnExecutionTheDirectResponseFinishedFirst() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let started = "2027-01-01T00:00:05.147Z", finished = "2027-01-01T00:00:05.148Z"
    let first = fixture.acceptance(marker: "first", idempotencyKey: "direct-first")
    _ = try await fixture.store.beginExecution(first)
    _ = try await fixture.store.markExecutionRunning(
        id: first.id, requestDigest: first.requestDigest, observedAt: started)
    _ = try await fixture.store.finishExecution(
        id: first.id, requestDigest: first.requestDigest,
        evidence: ExecutionResultEvidence(
            reason: .exited, exitCode: 0, observedAt: finished,
            idempotencyExpiresAt: "2027-01-02T00:00:05.148Z"))

    // Before C40 this threw "terminal execution cannot start" and the
    // journal stayed at 0, so every later execution on the VM failed.
    #expect(try await fixture.store.ingestWorkerEvents(
        runID: fixture.runID,
        events: try journal(first, from: 1, started: started, finished: finished)) == 3)
    let execution = try await fixture.store.execution(id: first.id)
    #expect(execution.state == .completed && execution.exitCode == 0)
    #expect(execution.startedAt == started && execution.finishedAt == finished)
    #expect(try await fixture.store.operation(id: first.operationID).state == .succeeded)

    // The next execution on the run goes through the journal as usual.
    let next = fixture.acceptance(marker: "next", idempotencyKey: "after")
    _ = try await fixture.store.beginExecution(next)
    #expect(try await fixture.store.ingestWorkerEvents(
        runID: fixture.runID,
        events: try journal(next, from: 4, started: "2027-01-01T00:01:05.000Z",
                            finished: "2027-01-01T00:01:05.001Z", exitCode: "3")) == 6)
    let second = try await fixture.store.execution(id: next.id)
    #expect(second.state == .completed && second.exitCode == 3)
}

@Test func aJournalStartForAFinishedExecutionMustMatchOrFillTheStart() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let finished = "2027-01-01T00:00:05.148Z"
    func finish(_ request: ExecutionAcceptance, start: String?, reason: ExecutionReason = .exited) async throws {
        _ = try await fixture.store.beginExecution(request)
        if let start {
            _ = try await fixture.store.markExecutionRunning(
                id: request.id, requestDigest: request.requestDigest, observedAt: start)
        }
        _ = try await fixture.store.finishExecution(
            id: request.id, requestDigest: request.requestDigest,
            evidence: ExecutionResultEvidence(
                reason: reason, exitCode: reason == .exited ? 0 : nil, observedAt: finished,
                idempotencyExpiresAt: "2027-01-02T00:00:05.148Z"))
    }

    // A different start for the same execution is still a conflict, and
    // the journal doesn't advance past it.
    let conflicting = fixture.acceptance(marker: "conflicting", idempotencyKey: "conflicting")
    try await finish(conflicting, start: "2027-01-01T00:00:05.147Z")
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.ingestWorkerEvents(
            runID: fixture.runID,
            events: try journal(conflicting, from: 1, started: "2027-01-01T00:00:05.100Z", finished: finished))
    }
    let unchanged = try await fixture.store.execution(id: conflicting.id)
    #expect(unchanged.startedAt == "2027-01-01T00:00:05.147Z")

    // With the journal's matching start the same records go through. A
    // result recorded with no start keeps the journal's start as an
    // observation; the state and result don't change.
    let unstarted = fixture.acceptance(marker: "unstarted", idempotencyKey: "unstarted")
    try await finish(unstarted, start: nil)
    #expect(try await fixture.store.execution(id: unstarted.id).startedAt == nil)
    #expect(try await fixture.store.ingestWorkerEvents(
        runID: fixture.runID,
        events: try journal(conflicting, from: 1, started: "2027-01-01T00:00:05.147Z", finished: finished)
            + journal(unstarted, from: 4, started: "2027-01-01T00:00:05.120Z", finished: finished)) == 6)
    let filled = try await fixture.store.execution(id: unstarted.id)
    #expect(filled.state == .completed && filled.exitCode == 0)
    #expect(filled.startedAt == "2027-01-01T00:00:05.120Z" && filled.finishedAt == finished)

    // An execution that failed to start can't have started.
    let rejected = fixture.acceptance(marker: "rejected", idempotencyKey: "rejected")
    try await finish(rejected, start: nil, reason: .startFailed)
    await #expect(throws: StateStoreError.self) {
        try await fixture.store.ingestWorkerEvents(
            runID: fixture.runID,
            events: try journal(rejected, from: 7, started: "2027-01-01T00:00:05.130Z", finished: finished))
    }
    #expect(try await fixture.store.execution(id: rejected.id).startedAt == nil)
}

// C46 (#422): once a run's termination is confirmed, none of its executions
// stays open, whatever ended the run; a result recorded before it stays.
@Test func aNormalStopEndsTheRunsOpenExecutionsLostAndKeepsRecordedResults() async throws {
    let fixture = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let primary = fixture.acceptance(kind: .primary, marker: "primary")
    let finished = fixture.acceptance(marker: "finished", idempotencyKey: "finished")
    let pending = fixture.acceptance(marker: "pending")
    for request in [primary, finished, pending] { _ = try await fixture.store.beginExecution(request) }
    _ = try await fixture.store.markExecutionRunning(
        id: primary.id, requestDigest: primary.requestDigest,
        observedAt: "2027-01-01T00:00:05.000Z")
    _ = try await fixture.store.finishExecution(
        id: finished.id, requestDigest: finished.requestDigest,
        evidence: ExecutionResultEvidence(
            reason: .exited, exitCode: 3, observedAt: "2027-01-01T00:00:06.000Z",
            idempotencyExpiresAt: "2027-01-02T00:00:06.000Z"))
    _ = try await fixture.store.beginStop(LifecycleOperationRequest(
        id: "stop-execution-vm", vmID: fixture.vmID, runID: fixture.runID,
        kind: "stop", createdAt: "2027-01-01T00:00:08.000Z"))
    let vm = try await fixture.store.confirmLifecycleTermination(
        runID: fixture.runID, ownerInstanceID: fixture.workerID,
        at: "2027-01-01T00:00:09.000Z", evidence: Data("{\"source\":\"worker-control\"}".utf8),
        operationID: "stop-execution-vm", disposition: .stopped)
    #expect(vm.observedState == .stopped)

    for request in [primary, pending] {
        let execution = try await fixture.store.execution(id: request.id)
        #expect(execution.state == .failed && execution.reason == .lost)
        #expect(execution.exitCode == nil && execution.signal == nil)
        #expect(execution.finishedAt == "2027-01-01T00:00:09.000Z")
        let operation = try await fixture.store.operation(id: request.operationID)
        #expect(operation.state == .failed && operation.completedAt == "2027-01-01T00:00:09.000Z")
    }
    let kept = try await fixture.store.execution(id: finished.id)
    #expect(kept.state == .completed && kept.reason == .exited && kept.exitCode == 3)
    #expect(try await fixture.store.nonterminalExecutions(runID: fixture.runID).isEmpty)
}

// C46 (#422): what managers before C46 left open in ended runs is closed at
// startup, observed at each run's termination; a live run's executions and
// one whose cancel is still being enforced are left alone.
@Test func startupClosesOnlyTheOpenExecutionsOfEndedRuns() async throws {
    let ended = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: ended.root) }
    let primary = ended.acceptance(kind: .primary, marker: "primary", idempotencyKey: "primary")
    let exec = ended.acceptance(marker: "exec")
    let cancelling = ended.acceptance(marker: "cancelling")
    for request in [primary, exec, cancelling] { _ = try await ended.store.beginExecution(request) }
    _ = try await ended.store.markExecutionRunning(
        id: primary.id, requestDigest: primary.requestDigest,
        observedAt: "2027-01-01T00:00:05.000Z")
    _ = try await ended.store.beginExecutionEnforcement(ExecutionEnforcementAcceptance(
        executionID: cancelling.id, operationID: "22222222-2222-4222-8222-222222222222",
        reason: .cancelled, requestedAt: "2027-01-01T00:00:06.000Z",
        idempotencyScope: "execution-cancel:\(cancelling.id)",
        idempotencyKey: "cancel", requestDigest: String(repeating: "b", count: 64)))
    // As a manager before C46 ended it: termination confirmed, executions open.
    _ = try await ended.store.beginStop(LifecycleOperationRequest(
        id: "stop-execution-vm", vmID: ended.vmID, runID: ended.runID,
        kind: "stop", createdAt: "2027-01-01T00:00:08.000Z"))
    try await ended.store.confirmTermination(
        runID: ended.runID, at: "2027-01-01T00:00:09Z", evidence: Data("{}".utf8),
        operationID: "stop-execution-vm", idempotencyExpiresAt: "2027-01-02T00:00:09Z")
    #expect(try await ended.store.nonterminalExecutions(runID: ended.runID).count == 3)

    let closed = try await ended.store.closeExecutionsOfEndedRuns()
    #expect(Set(closed.map(\.id)) == [primary.id, exec.id])
    for request in [primary, exec] {
        let execution = try await ended.store.execution(id: request.id)
        #expect(execution.state == .failed && execution.reason == .lost)
        #expect(execution.exitCode == nil && execution.signal == nil)
        #expect(execution.finishedAt == "2027-01-01T00:00:09Z")
        #expect(try await ended.store.operation(id: request.operationID).state == .failed)
    }
    #expect(try await ended.store.nonterminalExecutions(runID: ended.runID).map(\.id)
        == [cancelling.id])
    #expect(try await ended.store.closeExecutionsOfEndedRuns().isEmpty)

    let live = try await ExecutionStateFixture()
    defer { try? FileManager.default.removeItem(at: live.root) }
    let running = live.acceptance(marker: "live")
    _ = try await live.store.beginExecution(running)
    #expect(try await live.store.closeExecutionsOfEndedRuns().isEmpty)
    #expect(try await live.store.execution(id: running.id).state == .pending)
}
