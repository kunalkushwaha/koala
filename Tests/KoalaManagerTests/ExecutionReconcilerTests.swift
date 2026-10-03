import CryptoKit
import Foundation
@_spi(Testing) import KoalaCore
@testable import KoalaManager
import KoalaWorker
import Testing

private actor ReconcileExecutionClient: WorkerExecutionCommunicating {
    let status: WorkerExecutionStatus
    var queries = 0

    init(status: WorkerExecutionStatus) { self.status = status }

    func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus { status }

    func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        queries += 1; return status
    }
}

@Test func executionReconcilerQueriesByIdentityAndPersistsObservedResult() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w01a-manager-\(UUID().uuidString.lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    _ = try await store.createVM(VMCreation(
        id: "vm-reconcile-execution", name: "vm-reconcile-execution",
        mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: Data("{\"profile\":\"lean\"}".utf8),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
        profileID: "lean-v1", operationID: "create-reconcile-execution",
        createdAt: "2027-01-01T00:00:00.000Z"))
    _ = try await store.completeCreation(
        vmID: "vm-reconcile-execution", operationID: "create-reconcile-execution",
        completedAt: "2027-01-01T00:00:01.000Z")
    let run = try await store.beginRun(RunCreation(
        id: "run-reconcile-execution", vmID: "vm-reconcile-execution",
        operationID: "start-reconcile-execution",
        ownerInstanceID: "worker-reconcile-execution",
        createdAt: "2027-01-01T00:00:02.000Z", leases: [], reservations: []))
    _ = try await store.markRunReady(
        runID: run.id, ownerInstanceID: run.ownerInstanceID,
        completedAt: "2027-01-01T00:00:03.000Z")
    let executionID = UUID().uuidString.lowercased()
    let request = Data("{\"argv\":[\"/bin/false\"]}".utf8)
    let digest = SHA256.hash(data: request)
        .map { String(format: "%02x", $0) }.joined()
    _ = try await store.beginExecution(ExecutionAcceptance(
        id: executionID, vmID: "vm-reconcile-execution",
        runID: run.id, operationID: UUID().uuidString.lowercased(),
        kind: .exec, canonicalRequest: request, requestDigest: digest,
        createdAt: "2027-01-01T00:00:04.000Z", readyGuestChannel: true,
        idempotencyScope: "exec:vm-reconcile-execution", idempotencyKey: "one"))
    let status = WorkerExecutionStatus(
        executionId: executionID, requestDigest: digest, kind: .exec,
        state: .completed, reason: .exited, exitCode: 19, signal: nil,
        observedAt: "2027-01-01T00:00:05.000Z", lastJournalSequence: 3)
    let client = ReconcileExecutionClient(status: status)
    let reconciler = ExecutionReconciler(store: store, client: client)
    let handle = ManagedWorkerHandle(
        runID: run.id, workerInstanceID: run.ownerInstanceID,
        pid: 123, processStartIdentity: "123:1",
        controlSocket: root.appendingPathComponent("control.sock"),
        journal: root.appendingPathComponent("events.jsonl"),
        reconnectSecret: Data(repeating: 1, count: 32))
    let results = try await reconciler.reconcile(handle)
    #expect(results.count == 1 && results[0].state == .completed)
    #expect(results[0].reason == .exited && results[0].exitCode == 19)
    #expect(await client.queries == 1)
    #expect(try await store.nonterminalExecutions(runID: run.id).isEmpty)
}
