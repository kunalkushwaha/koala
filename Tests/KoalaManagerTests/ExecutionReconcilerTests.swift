import CryptoKit
import Foundation
@_spi(Testing) import KoalaCore
@testable import KoalaManager
import KoalaWorker
import Testing

private actor ReconcileExecutionClient: WorkerExecutionCommunicating {
    let status: WorkerExecutionStatus
    var queries = 0
    var abandons = 0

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

    /// C14: a worker that has the execution answers abandon as a query.
    func abandon(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        abandons += 1; return status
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
    // A pending exec no one is sending is asked with abandon (C14).
    #expect(await client.abandons == 1)
    #expect(await client.queries == 0)
    #expect(try await store.nonterminalExecutions(runID: run.id).isEmpty)
}

// MARK: C14: abandon only what was never delivered

/// A worker that has received only the IDs in `known`; it answers abandon
/// for any other ID with the fence, and fails for those in `broken`.
private actor FenceClient: WorkerExecutionCommunicating {
    let known: [String: WorkerExecutionState]
    let broken: Set<String>
    private(set) var calls: [(String, String)] = []

    init(known: [String: WorkerExecutionState], broken: Set<String> = []) {
        self.known = known; self.broken = broken
    }

    private func answer(_ id: String, _ digest: String, _ kind: WorkerExecutionKind,
                        _ state: WorkerExecutionState, _ reason: WorkerExecutionReason?) -> WorkerExecutionStatus {
        WorkerExecutionStatus(
            executionId: id, requestDigest: digest, kind: kind, state: state, reason: reason,
            exitCode: state == .completed ? 0 : nil, signal: nil,
            observedAt: state == .pending ? nil : "2027-01-01T00:00:09.000Z", lastJournalSequence: 4)
    }

    func start(_ handle: ManagedWorkerHandle, executionID: String, kind: WorkerExecutionKind,
               spec: WorkerExecutionSpec) async throws -> WorkerExecutionStatus {
        calls.append(("start", executionID)); throw ManagerError.control("unexpected start")
    }

    func query(_ handle: ManagedWorkerHandle, executionID: String, kind: WorkerExecutionKind,
               requestDigest: String) async throws -> WorkerExecutionStatus {
        calls.append(("query", executionID))
        guard !broken.contains(executionID), let state = known[executionID] else {
            throw ManagerError.control("unknown execution")
        }
        return answer(executionID, requestDigest, kind, state, state == .completed ? .exited : nil)
    }

    func abandon(_ handle: ManagedWorkerHandle, executionID: String, kind: WorkerExecutionKind,
                 requestDigest: String) async throws -> WorkerExecutionStatus {
        calls.append(("abandon", executionID))
        if broken.contains(executionID) { throw ManagerError.control("broken") }
        if let state = known[executionID] {
            return answer(executionID, requestDigest, kind, state, state == .completed ? .exited : nil)
        }
        return answer(executionID, requestDigest, kind, .failed, .startFailed)
    }

    func operations(_ id: String) -> [String] { calls.filter { $0.1 == id }.map(\.0) }
}

private struct ReconcileFixture {
    let root: URL
    let store: StateStore
    let runID: String
    let handle: ManagedWorkerHandle

    static func make() async throws -> ReconcileFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-c14-manager-\(UUID().uuidString.lowercased())")
        let store = try StateStore(root: root)
        let vmID = "vm-c14"
        _ = try await store.createVM(VMCreation(
            id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: Data("{\"profile\":\"lean\"}".utf8),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
            profileID: "lean-v1", operationID: "create-c14",
            createdAt: "2027-01-01T00:00:00.000Z"))
        _ = try await store.completeCreation(
            vmID: vmID, operationID: "create-c14", completedAt: "2027-01-01T00:00:01.000Z")
        let run = try await store.beginRun(RunCreation(
            id: "run-c14", vmID: vmID, operationID: "start-c14", ownerInstanceID: "worker-c14",
            createdAt: "2027-01-01T00:00:02.000Z", leases: [], reservations: []))
        _ = try await store.markRunReady(
            runID: run.id, ownerInstanceID: run.ownerInstanceID, completedAt: "2027-01-01T00:00:03.000Z")
        let handle = ManagedWorkerHandle(
            runID: run.id, workerInstanceID: run.ownerInstanceID, pid: 123, processStartIdentity: "123:1",
            controlSocket: root.appendingPathComponent("control.sock"),
            journal: root.appendingPathComponent("events.jsonl"),
            reconnectSecret: Data(repeating: 1, count: 32))
        return ReconcileFixture(root: root, store: store, runID: run.id, handle: handle)
    }

    /// Accepts an execution; returns its ID and digest.
    func accept(_ kind: ExecutionKind, argument: String) async throws -> (String, String) {
        let id = UUID().uuidString.lowercased()
        let request = Data("{\"argv\":[\"\(argument)\"]}".utf8)
        let digest = SHA256.hash(data: request).map { String(format: "%02x", $0) }.joined()
        _ = try await store.beginExecution(ExecutionAcceptance(
            id: id, vmID: "vm-c14", runID: runID, operationID: UUID().uuidString.lowercased(),
            kind: kind, canonicalRequest: request, requestDigest: digest,
            createdAt: "2027-01-01T00:00:04.000Z", readyGuestChannel: true))
        return (id, digest)
    }
}

@Test func onlyAPendingExecNoOneIsSendingIsAbandoned() async throws {
    let fixture = try await ReconcileFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (undelivered, _) = try await fixture.accept(.exec, argument: "/bin/undelivered")
    let (sending, _) = try await fixture.accept(.exec, argument: "/bin/sending")
    let (received, _) = try await fixture.accept(.exec, argument: "/bin/received")
    let (running, runningDigest) = try await fixture.accept(.exec, argument: "/bin/running")
    let (primary, _) = try await fixture.accept(.primary, argument: "/bin/primary")
    _ = try await fixture.store.markExecutionRunning(
        id: running, requestDigest: runningDigest, observedAt: "2027-01-01T00:00:05.000Z")
    let dispatches = ExecutionDispatches()
    dispatches.begin(sending)
    let client = FenceClient(known: [received: .pending, running: .running])
    let reconciler = ExecutionReconciler(store: fixture.store, client: client, dispatches: dispatches)
    _ = try await reconciler.reconcile(fixture.handle)

    // Never delivered, and no one is sending it: fenced, and settled.
    #expect(await client.operations(undelivered) == ["abandon"])
    let settled = try await fixture.store.execution(id: undelivered)
    #expect(settled.state == .failed && settled.reason == .startFailed)
    // Being sent: only asked about. Received: abandon is its query.
    #expect(await client.operations(sending) == ["query"])
    #expect(try await fixture.store.execution(id: sending).state == .pending)
    #expect(await client.operations(received) == ["abandon"])
    #expect(try await fixture.store.execution(id: received).state == .pending)
    // Running, or a job's primary: never abandoned.
    #expect(await client.operations(running) == ["query"])
    #expect(await client.operations(primary) == ["query"])
    #expect(try await fixture.store.execution(id: primary).state == .pending)

    // Once the sender is done, the same execution is settled by the next pass.
    dispatches.end(sending)
    _ = try await reconciler.reconcile(fixture.handle)
    #expect(await client.operations(sending) == ["query", "abandon"])
    #expect(try await fixture.store.execution(id: sending).reason == .startFailed)
}

@Test func oneExecutionTheWorkerCannotAnswerForDoesNotStopThePass() async throws {
    let fixture = try await ReconcileFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (broken, _) = try await fixture.accept(.exec, argument: "/bin/broken")
    let (finished, _) = try await fixture.accept(.exec, argument: "/bin/finished")
    let client = FenceClient(known: [finished: .completed], broken: [broken])
    let results = try await ExecutionReconciler(
        store: fixture.store, client: client, dispatches: ExecutionDispatches()).reconcile(fixture.handle)
    #expect(results.map(\.id) == [finished])
    #expect(try await fixture.store.execution(id: finished).state == .completed)
    #expect(try await fixture.store.execution(id: broken).state == .pending)
}

/// A worker from before C14: it has no abandon, and answers queries.
private actor OlderWorkerClient: WorkerExecutionCommunicating {
    private(set) var queries = 0
    func start(_ handle: ManagedWorkerHandle, executionID: String, kind: WorkerExecutionKind,
               spec: WorkerExecutionSpec) async throws -> WorkerExecutionStatus {
        throw ManagerError.control("unexpected start")
    }
    func query(_ handle: ManagedWorkerHandle, executionID: String, kind: WorkerExecutionKind,
               requestDigest: String) async throws -> WorkerExecutionStatus {
        queries += 1
        return WorkerExecutionStatus(
            executionId: executionID, requestDigest: requestDigest, kind: kind, state: .running,
            reason: nil, exitCode: nil, signal: nil, observedAt: "2027-01-01T00:00:09.000Z",
            lastJournalSequence: 4)
    }
}

@Test func anOlderWorkerIsStillQueried() async throws {
    let fixture = try await ReconcileFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let (pending, _) = try await fixture.accept(.exec, argument: "/bin/pending")
    let client = OlderWorkerClient()
    _ = try await ExecutionReconciler(
        store: fixture.store, client: client, dispatches: ExecutionDispatches()).reconcile(fixture.handle)
    #expect(await client.queries == 1)
    #expect(try await fixture.store.execution(id: pending).state == .running)
}
