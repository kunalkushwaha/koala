import Foundation
import KoalaAPI
import KoalaCore

public actor JobOrchestrationCoordinator: OperationCancellationObserving {
    private let store: StateStore
    private let backend: any JobOrchestrationBackend
    private let clock: any JobOrchestrationClock
    private var tasks: [String: Task<Void, Never>] = [:]
    private var cancellationDelivered: Set<String> = []

    public init(
        store: StateStore, backend: any JobOrchestrationBackend,
        clock: any JobOrchestrationClock = SystemJobOrchestrationClock()
    ) {
        self.store = store; self.backend = backend; self.clock = clock
    }

    public func start() async throws {
        for intent in try await store.pendingJobIntents() { schedule(intent) }
    }

    public func schedule(operationID: String) async {
        guard tasks[operationID] == nil,
              let intent = try? await store.jobIntent(operationID: operationID),
              intent.state != "done" else { return }
        schedule(intent)
    }

    public func operationCancellationRequested(id: String) async {
        guard let intent = try? await store.jobIntent(operationID: id),
              intent.state != "done" else { return }
        await backend.cancel(intent)
        cancellationDelivered.insert(id)
        if let task = tasks[id] {
            task.cancel()
            Task { [weak self] in
                await task.value
                await self?.schedule(operationID: id)
            }
        } else {
            schedule(intent)
        }
    }

    @_spi(Testing) public func waitUntilIdle() async {
        var emptyObservations = 0
        while emptyObservations < 3 {
            emptyObservations = tasks.isEmpty ? emptyObservations + 1 : 0
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @_spi(Testing) public func activeOperationCount() -> Int { tasks.count }

    private func schedule(_ intent: JobIntentSnapshot) {
        let id = intent.identity.operationID
        guard tasks[id] == nil else { return }
        tasks[id] = Task { [weak self] in await self?.runOne(operationID: id) }
    }

    private func runOne(operationID: String) async {
        var shouldReschedule = false
        do {
            var intent = try await store.jobIntent(operationID: operationID)
            if let retryAfter = intent.retryAfter,
               let date = Self.parseTimestamp(retryAfter), date > clock.now() {
                try await clock.sleep(until: date)
                intent = try await store.jobIntent(operationID: operationID)
            }
            guard intent.state != "done" else {
                tasks[operationID] = nil
                cancellationDelivered.remove(operationID)
                return
            }
            if intent.cancelRequested && !cancellationDelivered.contains(operationID) {
                await backend.cancel(intent)
                cancellationDelivered.insert(operationID)
            }
            let outcome = await backend.run(intent)
            let now = clock.now()
            switch outcome {
            case .terminal(let state, let checkpoint, let result, let errorCode):
                guard Self.matches(result, identity: intent.identity),
                      Self.validTerminalResult(result, state: state) else {
                    throw JobCoordinatorError.invalidBackendOutcome
                }
                _ = try await store.completeJob(
                    operationID: operationID, state: state, checkpoint: checkpoint,
                    resultJSON: try Self.encode(result), errorCode: errorCode,
                    completedAt: Self.timestamp(now),
                    idempotencyExpiresAt: Self.timestamp(
                        now.addingTimeInterval(OperationService.idempotencyRetentionSeconds)))
                FaultPoints.hit("job.completed")
            case .retry(let checkpoint, let result, let errorCode):
                guard Self.matches(result, identity: intent.identity),
                      ["running", "termination-uncertain", "cleanup-retrying"]
                        .contains(result.infrastructureState) else {
                    throw JobCoordinatorError.invalidBackendOutcome
                }
                let exponent = min(intent.attemptCount, 8)
                let seconds = min(pow(2.0, Double(exponent)), 300)
                _ = try await store.recordJobRetry(
                    operationID: operationID, checkpoint: checkpoint,
                    retryAfter: Self.timestamp(now.addingTimeInterval(seconds)),
                    errorCode: errorCode, resultJSON: try Self.encode(result),
                    updatedAt: Self.timestamp(now))
                shouldReschedule = true
            }
        } catch is CancellationError {
            tasks[operationID] = nil
            return
        } catch {
            guard let intent = try? await store.jobIntent(operationID: operationID),
                  intent.state != "done" else {
                tasks[operationID] = nil
                cancellationDelivered.remove(operationID)
                return
            }
            let now = clock.now()
            let result = JobOperationResult(
                identity: intent.identity, infrastructureState: "running")
            let persisted = try? await store.recordJobRetry(
                operationID: operationID, checkpoint: intent.checkpoint,
                retryAfter: Self.timestamp(now.addingTimeInterval(1)),
                errorCode: "JOB_COORDINATOR_FAILED",
                resultJSON: (try? Self.encode(result)) ?? Data("{}".utf8),
                updatedAt: Self.timestamp(now))
            if persisted == nil { try? await Task.sleep(for: .seconds(1)) }
            shouldReschedule = true
        }
        tasks[operationID] = nil
        if shouldReschedule,
           let intent = try? await store.jobIntent(operationID: operationID),
           intent.state != "done" {
            schedule(intent)
        } else if !shouldReschedule {
            cancellationDelivered.remove(operationID)
        }
    }

    private static func encode(_ result: JobOperationResult) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(result)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private static func parseTimestamp(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }

    private static func matches(
        _ result: JobOperationResult, identity: JobIdentity
    ) -> Bool {
        result.schemaVersion == 1 && result.vmId == identity.vmID
            && result.runId == identity.runID
            && result.executionId == identity.executionID
    }

    private static func validTerminalResult(
        _ result: JobOperationResult, state: OperationState
    ) -> Bool {
        switch state {
        case .succeeded: result.infrastructureState == "completed"
        case .failed: result.infrastructureState == "failed"
        case .cancelled: result.infrastructureState == "cancelled"
        case .pending, .running: false
        }
    }
}

private enum JobCoordinatorError: Error {
    case invalidBackendOutcome
}
