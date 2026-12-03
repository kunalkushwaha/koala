import Crypto
import Foundation
import Testing
@_spi(Testing) @testable import KoalaCore

// C53 (#466): the queries that run on every exec, tick and monitor poll
// search indexes, so their cost doesn't grow with the store's history.

private let historySize = 3_000

private struct HistoryFixture {
    let root: URL
    let store: StateStore
    let vmID = "history-vm"
    let runID = "history-run"
    let workerID = "history-worker"

    init(root: URL = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c53-\(UUID().uuidString.lowercased())")) async throws {
        self.root = root
        store = try StateStore(root: root)
        _ = try await store.createVM(VMCreation(
            id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: Data("{\"profile\":\"lean\"}".utf8),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
            profileID: "lean-v1", operationID: "create-history-vm",
            createdAt: "2027-01-01T00:00:00.000Z"))
        _ = try await store.completeCreation(
            vmID: vmID, operationID: "create-history-vm",
            completedAt: "2027-01-01T00:00:01.000Z")
        _ = try await store.beginRun(RunCreation(
            id: runID, vmID: vmID, operationID: "start-history-vm",
            ownerInstanceID: workerID, createdAt: "2027-01-01T00:00:02.000Z",
            leases: [], reservations: []))
        _ = try await store.markRunReady(
            runID: runID, ownerInstanceID: workerID,
            completedAt: "2027-01-01T00:00:03.000Z")
    }

    /// `historySize` finished execs of this run, each with its operation,
    /// all already projected: the history a long-lived host accumulates.
    func addProjectedHistory() async throws {
        try await store.executeForTesting("""
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<\(historySize))
            INSERT INTO operations (id,vm_id,run_id,kind,state,checkpoint,created_at,completed_at)
            SELECT 'old-op-'||i,'\(vmID)','\(runID)','exec','succeeded','execution-result',
                   '2027-01-01T00:00:04.000Z','2027-01-01T00:00:05.000Z' FROM n;
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<\(historySize))
            INSERT INTO executions (id,vm_id,run_id,operation_id,kind,state,reason,exit_code,
                                    started_at,finished_at)
            SELECT 'old-exec-'||i,'\(vmID)','\(runID)','old-op-'||i,'exec','completed','exited',0,
                   '2027-01-01T00:00:04.000Z','2027-01-01T00:00:05.000Z' FROM n;
            """)
        // Projected the way the projector does it, so a projection that left
        // its pending row behind would show as history read on every tick.
        let sources = [("operation", "create-history-vm"), ("operation", "start-history-vm")]
            + (1...historySize).flatMap {
                [("operation", "old-op-\($0)"), ("execution", "old-exec-\($0)")]
            }
        try await store.projectAudit([], sources: sources, at: "2027-01-01T00:00:06.000Z",
                                     retainUntil: "2027-02-01T00:00:00.000Z")
    }

    func acceptance(deadlineAt: String? = nil) -> ExecutionAcceptance {
        let canonical = Data("{\"argv\":[\"/bin/true\"]}".utf8)
        return ExecutionAcceptance(
            id: UUID().uuidString.lowercased(), vmID: vmID, runID: runID,
            operationID: UUID().uuidString.lowercased(), kind: .exec,
            canonicalRequest: canonical,
            requestDigest: SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined(),
            createdAt: "2027-01-01T00:00:06.000Z", deadlineAt: deadlineAt,
            readyGuestChannel: true, idempotencyScope: nil, idempotencyKey: nil)
    }

    /// SQLite's virtual-machine steps while `body` runs. Reading a row
    /// takes several, so a read of the history takes many thousands.
    func steps(_ body: () async throws -> Void) async throws -> Int64 {
        let before = await store.statementSteps
        try await body()
        return await store.statementSteps - before
    }
}

@Test func theHotQueriesReadNoneOfTheStoresHistory() async throws {
    let fixture = try await HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try await fixture.addProjectedHistory()
    let live = try await fixture.store.beginExecution(
        fixture.acceptance(deadlineAt: "2027-01-01T01:00:00.000Z"))
    let store = fixture.store, runID = fixture.runID, vmID = fixture.vmID

    // Each runs on every exec, tick or monitor poll. A read of the history
    // (3,000 rows) takes far more steps than `historySize`; reading the few
    // live rows takes far fewer.
    let checks: [(String, () async throws -> Void)] = [
        ("recoveryInventory", { () async throws in #expect(try await store.recoveryInventory().count == 1) }),
        ("recoveryItem(runID:)", { () async throws in #expect(try await store.recoveryItem(runID: runID)?.vm.id == vmID) }),
        ("recoveryItem(vmID:)", { () async throws in #expect(try await store.recoveryItem(vmID: vmID)?.run.id == runID) }),
        ("nonterminalExecutions", { () async throws in
            #expect(try await store.nonterminalExecutions(runID: runID).map(\.id) == [live.execution.id])
        }),
        ("nonterminalExecutionsWithDeadlines", { () async throws in
            #expect(try await store.nonterminalExecutionsWithDeadlines().map(\.id) == [live.execution.id])
        }),
        ("unprojectedOperations", { () async throws in #expect(try await store.unprojectedOperations(limit: 500).isEmpty) }),
        ("unprojectedExecutions", { () async throws in #expect(try await store.unprojectedExecutions(limit: 500).isEmpty) }),
        ("requestedStopKind", { () async throws in #expect(try await store.requestedStopKind(runID: runID) == nil) }),
        ("nonterminalOperations", { () async throws in
            #expect(try await store.nonterminalOperations(kinds: ["image.pull"]).isEmpty)
        }),
        ("runtimeUpdatesForRecovery", { () async throws in #expect(try await store.runtimeUpdatesForRecovery().isEmpty) }),
    ]
    for (name, check) in checks {
        let steps = try await fixture.steps(check)
        #expect(steps < Int64(historySize), "\(name) took \(steps) steps")
    }
}

@Test func theStepCountSeesAQueryThatLostItsIndex() async throws {
    // The control for the test above: without its index, the same call
    // reads the whole history.
    let fixture = try await HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try await fixture.addProjectedHistory()
    let store = fixture.store, runID = fixture.runID
    try await store.executeForTesting("DROP INDEX executions_run_state;")
    #expect(try await fixture.steps {
        _ = try await store.nonterminalExecutions(runID: runID)
    } >= Int64(historySize))
    try await store.executeForTesting("DROP INDEX operations_live;")
    #expect(try await fixture.steps {
        _ = try await store.recoveryItem(runID: runID)
    } >= Int64(historySize))
    try await store.executeForTesting("DROP INDEX operations_run;")
    #expect(try await fixture.steps {
        _ = try await store.requestedStopKind(runID: runID)
    } >= Int64(historySize))
    try await store.executeForTesting("DROP INDEX executions_live_deadline;")
    #expect(try await fixture.steps {
        _ = try await store.nonterminalExecutionsWithDeadlines()
    } >= Int64(historySize))
}

@Test func aFinishedExecutionIsPendingForTheAuditUntilProjectedOnce() async throws {
    let fixture = try await HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try await fixture.addProjectedHistory()
    let store = fixture.store
    let first = fixture.acceptance(), second = fixture.acceptance()
    for request in [first, second] {
        _ = try await store.beginExecution(request)
        _ = try await store.markExecutionRunning(
            id: request.id, requestDigest: request.requestDigest,
            observedAt: "2027-01-01T00:00:07.000Z")
    }
    #expect(try await store.unprojectedExecutions(limit: 500).isEmpty)  // running

    // Both finish; each and its operation become pending, and nothing older.
    for request in [first, second] {
        _ = try await store.finishExecution(
            id: request.id, requestDigest: request.requestDigest,
            evidence: ExecutionResultEvidence(
                reason: .exited, exitCode: 0, observedAt: "2027-01-01T00:00:08.000Z"))
    }
    #expect(Set(try await store.unprojectedExecutions(limit: 500).map(\.id)) == [first.id, second.id])
    #expect(Set(try await store.unprojectedOperations(limit: 500).map(\.id))
            == [first.operationID, second.operationID])

    // Projecting one leaves the other; projecting it again is refused, as before.
    try await store.projectAudit([], sources: [("execution", first.id)],
                                 at: "2027-01-01T00:00:09.000Z", retainUntil: "2027-02-01T00:00:00.000Z")
    #expect(try await store.unprojectedExecutions(limit: 500).map(\.id) == [second.id])
    await #expect(throws: StateStoreError.self) {
        try await store.projectAudit([], sources: [("execution", first.id)],
                                     at: "2027-01-01T00:00:10.000Z", retainUntil: "2027-02-01T00:00:00.000Z")
    }
    try await store.projectAudit(
        [], sources: [("execution", second.id), ("operation", first.operationID),
                      ("operation", second.operationID)],
        at: "2027-01-01T00:00:11.000Z", retainUntil: "2027-02-01T00:00:00.000Z")
    #expect(try await store.unprojectedExecutions(limit: 500).isEmpty)
    #expect(try await store.unprojectedOperations(limit: 500).isEmpty)
}

/// Builds, at `root`, the store a v11 manager would have left: real rows
/// written through the store, then v12's objects removed and the version set
/// back. The history is projected; one exec (and its operation) finished
/// after the last projection; one operation is still running.
private func makeV11Store(at root: URL) async throws -> ExecutionAcceptance {
    let fixture = try await HistoryFixture(root: root)
    try await fixture.addProjectedHistory()
    let finished = fixture.acceptance()
    _ = try await fixture.store.beginExecution(finished)
    _ = try await fixture.store.markExecutionRunning(
        id: finished.id, requestDigest: finished.requestDigest, observedAt: "2027-01-01T00:00:07.000Z")
    _ = try await fixture.store.finishExecution(
        id: finished.id, requestDigest: finished.requestDigest,
        evidence: ExecutionResultEvidence(reason: .exited, exitCode: 0, observedAt: "2027-01-01T00:00:08.000Z"))
    try await fixture.store.executeForTesting("""
        INSERT INTO operations (id,kind,state,checkpoint,created_at)
        VALUES ('busy','image.pull','running','pulling','2027-01-01T00:00:09.000Z');
        DROP TRIGGER audit_pending_execution_insert; DROP TRIGGER audit_pending_execution_finish;
        DROP TRIGGER audit_pending_operation_insert; DROP TRIGGER audit_pending_operation_complete;
        DROP TABLE audit_pending;
        DROP INDEX operations_live; DROP INDEX operations_run;
        DROP INDEX executions_run_state; DROP INDEX executions_live_deadline;
        ALTER TABLE share_grants DROP COLUMN birth;
        PRAGMA user_version = 11;
        """)
    return finished
}

@Test func aV11StoreMigratesWithOnlyItsUnprojectedRowsPending() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c53-v11-\(UUID().uuidString.lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    let finished = try await makeV11Store(at: root)   // its store is released here

    let store = try StateStore(root: root)
    #expect(try await store.inspect().schemaVersion == StateStore.supportedSchemaVersion)
    // Exactly the finished exec and its operation: not the 6,000 projected
    // rows, and not the running operation.
    #expect(try await store.auditPendingForTesting()
            == ["execution:\(finished.id)", "operation:\(finished.operationID)"].sorted())
    #expect(try await store.unprojectedExecutions(limit: 500).map(\.id) == [finished.id])
    #expect(try await store.unprojectedOperations(limit: 500).map(\.id) == [finished.operationID])
    // The running one becomes pending when it completes, through the trigger.
    try await store.executeForTesting(
        "UPDATE operations SET state='succeeded',completed_at='2027-01-01T00:00:10.000Z' WHERE id='busy';")
    #expect(try await store.unprojectedOperations(limit: 500).map(\.id) == [finished.operationID, "busy"])
    // Projecting them empties the table.
    try await store.projectAudit(
        [], sources: [("execution", finished.id), ("operation", finished.operationID), ("operation", "busy")],
        at: "2027-01-01T00:00:11.000Z", retainUntil: "2027-02-01T00:00:00.000Z")
    #expect(try await store.auditPendingForTesting().isEmpty)
}

@Test func stateV12MatchesFrozenContract() throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 12) == Data(
        contentsOf: repository.appendingPathComponent("docs/contracts/state-v12.sql")))
}

@Test func oneRunsRecoveryItemIsTheInventorysItemUntilItsTerminationIsConfirmed() async throws {
    let fixture = try await HistoryFixture()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let store = fixture.store, runID = fixture.runID, vmID = fixture.vmID
    let live = try #require(try await store.recoveryInventory().first)
    #expect(try await store.recoveryItem(runID: runID) == live)
    #expect(try await store.recoveryItem(vmID: vmID) == live)
    #expect(try await store.recoveryItem(runID: "other-run") == nil)
    #expect(try await store.recoveryItem(vmID: "other-vm") == nil)

    // Stopping: the item carries the stop as its active operation.
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "stop-history-vm", vmID: vmID, runID: runID,
        kind: "stop", createdAt: "2027-01-01T00:00:08.000Z"))
    let stopping = try #require(try await store.recoveryInventory().first)
    #expect(stopping.activeOperation?.id == "stop-history-vm")
    #expect(try await store.recoveryItem(runID: runID) == stopping)
    #expect(try await store.recoveryItem(vmID: vmID) == stopping)

    // Confirmed terminated: in neither.
    _ = try await store.confirmLifecycleTermination(
        runID: runID, ownerInstanceID: fixture.workerID,
        at: "2027-01-01T00:00:09.000Z", evidence: Data("{\"confirmed\":true}".utf8),
        operationID: "stop-history-vm", disposition: .stopped)
    #expect(try await store.recoveryInventory().isEmpty)
    #expect(try await store.recoveryItem(runID: runID) == nil)
    #expect(try await store.recoveryItem(vmID: vmID) == nil)
}
