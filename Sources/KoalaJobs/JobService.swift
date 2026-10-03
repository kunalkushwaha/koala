import Foundation
import KoalaAPI
import KoalaConfiguration
import KoalaCore

public actor JobService {
    public static let scope = "POST /v1/jobs"

    private let store: StateStore
    private let coordinator: JobOrchestrationCoordinator
    private let clock: any JobOrchestrationClock

    public init(
        store: StateStore, coordinator: JobOrchestrationCoordinator,
        clock: any JobOrchestrationClock = SystemJobOrchestrationClock()
    ) {
        self.store = store; self.coordinator = coordinator; self.clock = clock
    }

    public func submit(_ request: APIRequest) async throws -> JobReceipt {
        let validated = try ConfigurationParser.validateVMSpec(request.body)
        guard validated.spec.mode == .job else {
            throw ConfigurationError(
                code: "INVALID_SPEC", pointer: "/mode",
                message: "The jobs endpoint requires mode job.")
        }
        let identity = Self.makeIdentity()
        let initial = JobOperationResult(
            identity: identity, infrastructureState: "accepted")
        let resultJSON = try Self.encode(initial)
        let digest = OperationService.requestDigest(
            scope: Self.scope, canonicalRequest: validated.canonicalData)
        let key = request.headers["idempotency-key"]
        let accepted = try await store.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: validated.canonicalData,
            requestDigest: digest, resultJSON: resultJSON,
            createdAt: Self.timestamp(clock.now()),
            idempotencyScope: key == nil ? nil : Self.scope,
            idempotencyKey: key))
        await coordinator.schedule(operationID: accepted.operation.id)
        return JobReceipt(
            operationId: accepted.operation.id,
            vmId: accepted.intent.identity.vmID,
            runId: accepted.intent.identity.runID,
            executionId: accepted.intent.identity.executionID,
            state: accepted.operation.state.rawValue,
            checkpoint: accepted.operation.checkpoint,
            replayed: accepted.replayed)
    }

    private static func makeIdentity() -> JobIdentity {
        func id() -> String { UUID().uuidString.lowercased() }
        return JobIdentity(
            operationID: id(), vmID: id(), runID: id(), createOperationID: id(),
            startOperationID: id(), executionID: id(), executionOperationID: id(),
            writableDiskID: id())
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
}
