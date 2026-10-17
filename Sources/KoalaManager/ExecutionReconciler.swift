import Foundation
import KoalaCore
import KoalaWorker

public actor ExecutionReconciler {
    private let store: StateStore
    private let client: any WorkerExecutionCommunicating

    public init(
        store: StateStore,
        client: any WorkerExecutionCommunicating = UnixWorkerExecutionClient()
    ) {
        self.store = store; self.client = client
    }

    public func reconcile(_ handle: ManagedWorkerHandle) async throws -> [ExecutionSnapshot] {
        let pending = try await store.nonterminalExecutions(runID: handle.runID)
        var output: [ExecutionSnapshot] = []
        for execution in pending {
            let intent = try await store.executionIntent(id: execution.id)
            let kind: WorkerExecutionKind = execution.kind == .primary ? .primary : .exec
            let status = try await client.query(
                handle, executionID: execution.id, kind: kind,
                requestDigest: intent.requestDigest)
            switch status.state {
            case .pending:
                output.append(execution)
            case .running:
                guard let observedAt = status.observedAt else {
                    throw ManagerError.journal("running execution lacks observation time")
                }
                output.append(try await store.markExecutionRunning(
                    id: execution.id, requestDigest: intent.requestDigest,
                    observedAt: observedAt))
            case .completed, .failed:
                guard let reason = status.reason.flatMap(Self.reason),
                      let observedAt = status.observedAt else {
                    throw ManagerError.journal("terminal execution lacks result evidence")
                }
                output.append(try await store.finishExecution(
                    id: execution.id, requestDigest: intent.requestDigest,
                    evidence: ExecutionResultEvidence(
                        reason: reason, exitCode: status.exitCode,
                        signal: status.signal, observedAt: observedAt,
                        idempotencyExpiresAt: Self.expiry(after: observedAt))))
                FaultPoints.hit("exec.finished")
            }
        }
        return output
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
