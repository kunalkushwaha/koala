import Foundation
import KoalaCore
import KoalaResources
import KoalaWorker

public enum ManagerError: Error, Equatable, Sendable, CustomStringConvertible {
    case operationInProgress(String)
    case invalidIdentity(String)
    case workerDefinitelyNotStarted(String)
    case workerOutcomeUnknown(String)
    case control(String)
    case journal(String)
    case grantRequired(String)

    public var description: String {
        switch self {
        case .operationInProgress(let vm): "operation already in progress for VM \(vm)"
        case .invalidIdentity(let value): "invalid worker identity: \(value)"
        case .workerDefinitelyNotStarted(let value): "worker did not start: \(value)"
        case .workerOutcomeUnknown(let value): "worker outcome is unknown: \(value)"
        case .control(let value): "worker control failed: \(value)"
        case .journal(let value): "worker journal failed: \(value)"
        case .grantRequired(let value): "GRANT_REQUIRED: \(value)"
        }
    }
}

public struct ManagedWorkerHandle: Sendable, Equatable {
    public let runID: String
    public let workerInstanceID: String
    public let pid: Int32
    public let processStartIdentity: String
    public let controlSocket: URL
    public let executionSocket: URL
    public let streamSocket: URL
    public let journal: URL
    public let reconnectSecret: Data

    public init(
        runID: String, workerInstanceID: String, pid: Int32,
        processStartIdentity: String, controlSocket: URL, journal: URL,
        reconnectSecret: Data, executionSocket: URL? = nil,
        streamSocket: URL? = nil
    ) {
        self.runID = runID; self.workerInstanceID = workerInstanceID
        self.pid = pid; self.processStartIdentity = processStartIdentity
        self.controlSocket = controlSocket; self.journal = journal
        self.executionSocket = executionSocket ?? controlSocket.deletingLastPathComponent()
            .appendingPathComponent("execution.sock")
        self.streamSocket = streamSocket ?? controlSocket.deletingLastPathComponent()
            .appendingPathComponent("stream.sock")
        self.reconnectSecret = reconnectSecret
    }
}

public struct WorkerLaunchRequest: Sendable, Equatable {
    public let vm: VMSnapshot
    public let run: RunSnapshot
    public let spec: VMCurrentSpecSnapshot
    /// Share grants revalidated by the manager immediately before this launch.
    public let shareGrants: [ShareGrantRecord]
    /// Secret values resolved for this launch; nil for a secret-free spec.
    /// Delivered only through the worker's `secret-input` pipe.
    public let secrets: GuestSecretMaterial?

    public init(
        vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
        shareGrants: [ShareGrantRecord] = [], secrets: GuestSecretMaterial? = nil
    ) {
        self.vm = vm; self.run = run; self.spec = spec; self.shareGrants = shareGrants
        self.secrets = secrets
    }

    /// Values never take part in equality; only the references do.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.vm == rhs.vm && lhs.run == rhs.run && lhs.spec == rhs.spec
            && lhs.shareGrants == rhs.shareGrants
            && lhs.secrets?.references == rhs.secrets?.references
    }
}

public enum WorkerLaunchFailure: Error, Equatable, Sendable {
    case definitelyNotStarted(String)
    case outcomeUnknown(String)
}

public enum WorkerLookupResult: Sendable, Equatable {
    case found(ManagedWorkerHandle)
    case confirmedAbsent(evidence: Data)
    case uncertain(String)
}

public protocol WorkerRuntimeManaging: Sendable {
    func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle
    func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult
    /// Removes a run's per-run scratch after its termination is confirmed.
    func releaseRunScratch(runID: String) async
    /// Removes scratch of every run not in `keeping` (the unterminated runs).
    func reconcileScratch(keeping runIDs: Set<String>) async
}

extension WorkerRuntimeManaging {
    public func releaseRunScratch(runID: String) async {}
    public func reconcileScratch(keeping runIDs: Set<String>) async {}
}

public protocol WorkerControlCommunicating: Sendable {
    func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse
    func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse
}

public protocol WorkerExecutionCommunicating: Sendable {
    func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus
    func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus
    func cancel(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus
}

public extension WorkerExecutionCommunicating {
    func cancel(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        throw ManagerError.control("execution cancellation unavailable")
    }
}

public protocol WorkerJournalReading: Sendable {
    func events(
        from handle: ManagedWorkerHandle, after sequence: Int64, through highWater: Int64
    ) throws -> [WorkerEventInput]
}

public enum PrimaryExecutionOutcome: Equatable, Sendable {
    case running
    case terminal
    case definitelyNotStarted
    case uncertain
}

public protocol PrimaryExecutionLaunching: Sendable {
    func startPrimary(
        vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
        handle: ManagedWorkerHandle
    ) async throws -> PrimaryExecutionOutcome

    func queryPrimary(
        vm: VMSnapshot, run: RunSnapshot, handle: ManagedWorkerHandle
    ) async throws -> PrimaryExecutionOutcome
}

public protocol JobCleanupScheduling: Sendable {
    func notifyCleanup(vmID: String) async
}

public struct ManagerStartRequest: Sendable {
    public let run: RunCreation
    public let expectedFilesystemDevice: UInt64

    public init(run: RunCreation, expectedFilesystemDevice: UInt64) {
        self.run = run; self.expectedFilesystemDevice = expectedFilesystemDevice
    }
}

public struct ManagerStopRequest: Sendable {
    public let vmID: String
    public let runID: String
    public let operationID: String
    public let kind: String

    public init(vmID: String, runID: String, operationID: String, kind: String = "stop") {
        self.vmID = vmID; self.runID = runID
        self.operationID = operationID; self.kind = kind
    }
}

public struct RecoveryResult: Sendable, Equatable {
    public let vmID: String
    public let runID: String
    public let state: VMObservedState
    public let error: String?

    public init(vmID: String, runID: String, state: VMObservedState, error: String?) {
        self.vmID = vmID; self.runID = runID; self.state = state; self.error = error
    }
}

public struct ManagerConfiguration: Sendable, Equatable {
    public let readinessAttempts: Int
    public let readinessPollNanoseconds: UInt64
    public let primaryPollNanoseconds: UInt64
    /// How long a lifecycle mutation waits for in-flight readers.
    public let readerDrainNanoseconds: UInt64

    public init(
        readinessAttempts: Int = 100,
        readinessPollNanoseconds: UInt64 = 100_000_000,
        primaryPollNanoseconds: UInt64 = 250_000_000,
        readerDrainNanoseconds: UInt64 = 2_000_000_000
    ) {
        self.readinessAttempts = readinessAttempts
        self.readinessPollNanoseconds = readinessPollNanoseconds
        self.primaryPollNanoseconds = primaryPollNanoseconds
        self.readerDrainNanoseconds = readerDrainNanoseconds
    }
}
