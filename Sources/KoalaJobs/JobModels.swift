import Foundation
import KoalaCore

public struct JobReceipt: Codable, Equatable, Sendable {
    public let operationId: String
    public let vmId: String
    public let runId: String
    public let executionId: String
    public let state: String
    public let checkpoint: String
    public let replayed: Bool

    public init(
        operationId: String, vmId: String, runId: String, executionId: String,
        state: String, checkpoint: String, replayed: Bool
    ) {
        self.operationId = operationId; self.vmId = vmId; self.runId = runId
        self.executionId = executionId; self.state = state
        self.checkpoint = checkpoint; self.replayed = replayed
    }
}

public struct JobOperationResult: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let vmId: String
    public let runId: String
    public let executionId: String
    public let vmState: String?
    public let executionState: String?
    public let executionReason: String?
    public let cleanupState: String?
    public let infrastructureState: String

    public init(
        identity: JobIdentity, vmState: String? = nil,
        executionState: String? = nil, executionReason: String? = nil,
        cleanupState: String? = nil, infrastructureState: String
    ) {
        self.schemaVersion = 1
        self.vmId = identity.vmID; self.runId = identity.runID
        self.executionId = identity.executionID; self.vmState = vmState
        self.executionState = executionState; self.executionReason = executionReason
        self.cleanupState = cleanupState; self.infrastructureState = infrastructureState
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, vmId, runId, executionId, vmState, executionState
        case executionReason, cleanupState, infrastructureState
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(vmId, forKey: .vmId)
        try values.encode(runId, forKey: .runId)
        try values.encode(executionId, forKey: .executionId)
        if let vmState { try values.encode(vmState, forKey: .vmState) }
        else { try values.encodeNil(forKey: .vmState) }
        if let executionState { try values.encode(executionState, forKey: .executionState) }
        else { try values.encodeNil(forKey: .executionState) }
        if let executionReason { try values.encode(executionReason, forKey: .executionReason) }
        else { try values.encodeNil(forKey: .executionReason) }
        if let cleanupState { try values.encode(cleanupState, forKey: .cleanupState) }
        else { try values.encodeNil(forKey: .cleanupState) }
        try values.encode(infrastructureState, forKey: .infrastructureState)
    }
}

public enum JobBackendOutcome: Sendable {
    case terminal(
        state: OperationState, checkpoint: String,
        result: JobOperationResult, errorCode: String?
    )
    case retry(
        checkpoint: String, result: JobOperationResult, errorCode: String
    )
}

public protocol JobOrchestrationBackend: Sendable {
    func run(_ intent: JobIntentSnapshot) async -> JobBackendOutcome
    func cancel(_ intent: JobIntentSnapshot) async
}

public protocol JobOrchestrationClock: Sendable {
    func now() -> Date
    func sleep(until deadline: Date) async throws
}

public struct SystemJobOrchestrationClock: JobOrchestrationClock {
    public init() {}
    public func now() -> Date { Date() }
    public func sleep(until deadline: Date) async throws {
        let delay = max(0, deadline.timeIntervalSinceNow)
        try await Task.sleep(for: .seconds(delay))
    }
}
