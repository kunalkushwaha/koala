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
    /// C52 (#463): the journal's first kept record is past the read's
    /// boundary: another request ingested and released those records.
    case journalReleased(String)
    case grantRequired(String)

    public var description: String {
        switch self {
        case .operationInProgress(let vm): "operation already in progress for VM \(vm)"
        case .invalidIdentity(let value): "invalid worker identity: \(value)"
        case .workerDefinitelyNotStarted(let value): "worker did not start: \(value)"
        case .workerOutcomeUnknown(let value): "worker outcome is unknown: \(value)"
        case .control(let value): "worker control failed: \(value)"
        case .journal(let value): "worker journal failed: \(value)"
        case .journalReleased(let value): "worker journal failed: \(value)"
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

/// S01B2A: an activated network session for one run. The packet endpoint
/// is the worker's only network authority (inherited as `network-packet`).
public struct RunNetworkAttachment: @unchecked Sendable {
    public let packet: FileHandle
    public let policyDigest: String
    /// The listeners the helper bound, as canonical JSON.
    public let publishedJSON: String

    public init(packet: FileHandle, policyDigest: String, publishedJSON: String) {
        self.packet = packet; self.policyDigest = policyDigest; self.publishedJSON = publishedJSON
    }
}

public enum RunNetworkError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No helper is configured, or it could not be started or activated.
    case unavailable(String)
    /// The spec does not compile into a session activation.
    case policyInvalid(pointer: String, reason: String)
    /// B01A2b: koala-broker refused a broker grant (an unknown or disabled
    /// policy, or limits that loosen it), like a missing secret.
    case grantRequired(String)

    public var code: String {
        switch self {
        case .unavailable: "NETWORK_UNAVAILABLE"
        case .policyInvalid: "NETWORK_POLICY_INVALID"
        case .grantRequired: "GRANT_REQUIRED"
        }
    }

    public var description: String {
        switch self {
        case .unavailable(let reason): "network unavailable: \(reason)"
        case .policyInvalid(let pointer, let reason): "network policy invalid at \(pointer): \(reason)"
        case .grantRequired(let reason): "grant required: \(reason)"
        }
    }
}

/// Dedicated per-run network sessions, owned by the manager (S01B2A).
public protocol RunNetworkSessions: Sendable {
    /// Opens and activates the run's session: nil means the run gets no NIC
    /// (no helper configured and the spec requests no grant or publication).
    func open(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot) async throws
        -> RunNetworkAttachment?
    /// Closes the run's session; idempotent.
    func close(runID: String) async
    /// Drains helper events and returns the runs whose session has failed.
    func failedRuns() async -> [String]
    func hasSession(runID: String) async -> Bool
    /// B01A2b: guest environment from the run's broker grants (non-secret).
    func brokerEnvironment(runID: String) async -> [String: String]
    /// C09F1: a new session for a live run whose session was lost with a
    /// previous manager. Publications keep their recorded host ports when
    /// those are free. nil: not supported, or the run has no network.
    func reopen(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
                publishedJSON: String) async throws -> RunNetworkAttachment?
}

extension RunNetworkSessions {
    public func brokerEnvironment(runID: String) async -> [String: String] { [:] }
    public func reopen(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
                       publishedJSON: String) async throws -> RunNetworkAttachment? { nil }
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
    /// The run's activated network session, if any.
    public let network: RunNetworkAttachment?

    public init(
        vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
        shareGrants: [ShareGrantRecord] = [], secrets: GuestSecretMaterial? = nil,
        network: RunNetworkAttachment? = nil
    ) {
        self.vm = vm; self.run = run; self.spec = spec; self.shareGrants = shareGrants
        self.secrets = secrets; self.network = network
    }

    /// Values never take part in equality; only the references do.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.vm == rhs.vm && lhs.run == rhs.run && lhs.spec == rhs.spec
            && lhs.shareGrants == rhs.shareGrants
            && lhs.secrets?.references == rhs.secrets?.references
            && lhs.network?.policyDigest == rhs.network?.policyDigest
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
    /// S04A2A: where a run's worker journal is, to read it after the worker
    /// has ended; nil if this runtime has none.
    func journalLocation(runID: String) async -> URL?
    /// C18: removes a terminated run's directory (and its hypervisor
    /// directory); true when it no longer exists.
    func removeRunDirectory(runID: String) async -> Bool
    /// C18: the runs that have a directory under the runtime root.
    func runDirectories() async -> [String]
}

extension WorkerRuntimeManaging {
    public func releaseRunScratch(runID: String) async {}
    public func reconcileScratch(keeping runIDs: Set<String>) async {}
    public func journalLocation(runID: String) async -> URL? { nil }
    public func removeRunDirectory(runID: String) async -> Bool { true }
    public func runDirectories() async -> [String] { [] }
}

public protocol WorkerControlCommunicating: Sendable {
    func status(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse
    func stop(_ handle: ManagedWorkerHandle) async throws -> WorkerControlResponse
    /// C09F1: hands the running worker a new packet endpoint for its NIC.
    func reattachNetwork(_ handle: ManagedWorkerHandle, packet: Int32) async throws -> WorkerControlResponse
}

extension WorkerControlCommunicating {
    public func reattachNetwork(_ handle: ManagedWorkerHandle, packet: Int32) async throws -> WorkerControlResponse {
        throw ManagerError.control("network reattach is not supported")
    }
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
    /// C14: a query for an execution the worker has; for one it never
    /// received, a fence that records it as never started.
    func abandon(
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

    func abandon(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        throw ManagerError.control("execution abandonment unavailable")
    }
}

public protocol WorkerJournalReading: Sendable {
    func events(
        from handle: ManagedWorkerHandle, after sequence: Int64, through highWater: Int64
    ) throws -> [WorkerEventInput]
    /// S04A2A: the records of a run whose worker has ended, after SEQUENCE,
    /// to the journal's last complete record. No worker can vouch for a
    /// high-water any more, so a torn final line is left out.
    func eventsAfterEnd(
        journal: URL, runID: String, workerInstanceID: String, after sequence: Int64
    ) throws -> [WorkerEventInput]
    /// C43 (#427): frees the journal's space holding records through
    /// SEQUENCE, which the store has ingested; the worker keeps appending.
    func release(from handle: ManagedWorkerHandle, through sequence: Int64) throws
}

extension WorkerJournalReading {
    public func eventsAfterEnd(
        journal: URL, runID: String, workerInstanceID: String, after sequence: Int64
    ) throws -> [WorkerEventInput] { [] }
    public func release(from handle: ManagedWorkerHandle, through sequence: Int64) throws {}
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

    /// W10B: why the run's primary did not start, if known.
    func startFailureReason(runID: String) async -> String?
}

extension PrimaryExecutionLaunching {
    public func startFailureReason(runID: String) async -> String? { nil }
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
