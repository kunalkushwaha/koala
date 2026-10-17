import Foundation
import KoalaCore
import KoalaWorker

public actor ExecutionReconciler {
    private let store: StateStore
    private let client: any WorkerExecutionCommunicating
    private let dispatches: ExecutionDispatches

    public init(
        store: StateStore,
        client: any WorkerExecutionCommunicating = UnixWorkerExecutionClient(),
        dispatches: ExecutionDispatches = .shared
    ) {
        self.store = store; self.client = client; self.dispatches = dispatches
    }

    /// Settles what the worker can answer for. One execution it can't answer
    /// for (a broken request, an older worker) doesn't stop the others; the
    /// result holds the ones settled or still pending.
    public func reconcile(_ handle: ManagedWorkerHandle) async throws -> [ExecutionSnapshot] {
        let pending = try await store.nonterminalExecutions(runID: handle.runID)
        var output: [ExecutionSnapshot] = []
        for execution in pending {
            if let settled = try? await reconcile(execution, handle: handle) {
                output.append(settled)
            }
        }
        return output
    }

    private func reconcile(
        _ execution: ExecutionSnapshot, handle: ManagedWorkerHandle
    ) async throws -> ExecutionSnapshot {
        let intent = try await store.executionIntent(id: execution.id)
        let kind: WorkerExecutionKind = execution.kind == .primary ? .primary : .exec
        // C14: a pending exec that this process isn't sending was accepted,
        // but perhaps never delivered (the manager stopped in between). The
        // worker answers abandon as a query if it has it; if not, it never
        // will, and the execution ends as never started. A worker from an
        // earlier version refuses abandon and is queried, as before. A
        // primary is sent again by its job instead (`PrimaryExecutionCoordinator`).
        let query = { [client] in
            try await client.query(
                handle, executionID: execution.id, kind: kind,
                requestDigest: intent.requestDigest)
        }
        let status: WorkerExecutionStatus
        if execution.kind == .exec, execution.state == .pending,
           !dispatches.contains(execution.id) {
            do {
                status = try await client.abandon(
                    handle, executionID: execution.id, kind: kind,
                    requestDigest: intent.requestDigest)
            } catch { status = try await query() }
        } else {
            status = try await query()
        }
        switch status.state {
        case .pending:
            return execution
        case .running:
            guard let observedAt = status.observedAt else {
                throw ManagerError.journal("running execution lacks observation time")
            }
            return try await store.markExecutionRunning(
                id: execution.id, requestDigest: intent.requestDigest,
                observedAt: observedAt)
        case .completed, .failed:
            guard let reason = status.reason.flatMap(Self.reason),
                  let observedAt = status.observedAt else {
                throw ManagerError.journal("terminal execution lacks result evidence")
            }
            let finished = try await store.finishExecution(
                id: execution.id, requestDigest: intent.requestDigest,
                evidence: ExecutionResultEvidence(
                    reason: reason, exitCode: status.exitCode,
                    signal: status.signal, observedAt: observedAt,
                    idempotencyExpiresAt: Self.expiry(after: observedAt)))
            FaultPoints.hit("exec.finished")
            return finished
        }
    }

    public func confirmedRunLoss(
        runID: String, observedAt: String
    ) async throws -> [ExecutionSnapshot] {
        try await store.markNonterminalExecutionsLost(
            runID: runID, observedAt: observedAt,
            idempotencyExpiresAt: Self.expiry(after: observedAt))
    }

    private static func reason(_ value: WorkerExecutionReason) -> ExecutionReason? {
        ExecutionReason(rawValue: value.rawValue)
    }

    private static func expiry(after value: String) throws -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: value) ?? {
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.date(from: value)
        }()
        guard let date else { throw ManagerError.journal("invalid execution timestamp") }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date.addingTimeInterval(24 * 60 * 60))
    }
}
