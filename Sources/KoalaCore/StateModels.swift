import Foundation

public enum VMMode: String, Codable, Sendable {
    case job, service, environment
}

public enum CleanupPolicy: String, Codable, Sendable {
    case remove, retain
}

public enum VMObservedState: String, Codable, Sendable {
    case creating = "Creating"
    case stopped = "Stopped"
    case starting = "Starting"
    case running = "Running"
    case degraded = "Degraded"
    case stopping = "Stopping"
    case terminationUnknown = "TerminationUnknown"
    case failed = "Failed"
    case deleting = "Deleting"
    case deleted = "Deleted"
}

public enum OperationState: String, Codable, Sendable {
    case pending, running, succeeded, failed, cancelled
}

public enum ExecutionKind: String, Codable, Sendable {
    case primary, exec
}

public enum ExecutionState: String, Codable, Sendable {
    case pending, running, completed, failed
}

public enum ExecutionReason: String, Codable, Sendable {
    case exited, signaled, timedOut = "timed_out", cancelled, lost
    case startFailed = "start_failed"
}

public enum DiskKind: String, Codable, Sendable {
    case writable, volume
}

public enum DiskState: String, Codable, Sendable {
    case preparing, ready, deleting, deleted
}

public enum ReservationKind: String, Codable, Sendable {
    case guestMemory = "guest_memory"
    case hostOverhead = "host_overhead"
    case preparation
    case diskGrowth = "disk_growth"
}

public struct VMCreation: Sendable {
    public let id: String
    public let name: String
    public let mode: VMMode
    public let cleanupPolicy: CleanupPolicy
    public let normalizedSpec: Data
    public let imageDigest: String
    public let runtimeDigest: String
    public let profileID: String
    public let operationID: String
    public let createdAt: String
    public let shareGrants: [ShareGrantRecord]

    public init(
        id: String, name: String, mode: VMMode, cleanupPolicy: CleanupPolicy,
        normalizedSpec: Data, imageDigest: String, runtimeDigest: String,
        profileID: String, operationID: String, createdAt: String,
        shareGrants: [ShareGrantRecord] = []
    ) {
        self.shareGrants = shareGrants
        self.id = id
        self.name = name
        self.mode = mode
        self.cleanupPolicy = cleanupPolicy
        self.normalizedSpec = normalizedSpec
        self.imageDigest = imageDigest
        self.runtimeDigest = runtimeDigest
        self.profileID = profileID
        self.operationID = operationID
        self.createdAt = createdAt
    }
}

public struct SpecAppend: Sendable {
    public let vmID: String
    public let expectedGeneration: Int64
    public let normalizedSpec: Data
    public let imageDigest: String
    public let runtimeDigest: String
    public let profileID: String
    public let createdAt: String
    public let shareGrants: [ShareGrantRecord]

    public init(
        vmID: String, expectedGeneration: Int64, normalizedSpec: Data,
        imageDigest: String, runtimeDigest: String, profileID: String, createdAt: String,
        shareGrants: [ShareGrantRecord] = []
    ) {
        self.shareGrants = shareGrants
        self.vmID = vmID
        self.expectedGeneration = expectedGeneration
        self.normalizedSpec = normalizedSpec
        self.imageDigest = imageDigest
        self.runtimeDigest = runtimeDigest
        self.profileID = profileID
        self.createdAt = createdAt
    }
}

public struct VMCurrentSpecSnapshot: Codable, Equatable, Sendable {
    public let vmID: String
    public let generation: Int64
    public let normalizedJSON: String
    public let imageDigest: String
    public let runtimeDigest: String
    public let profileID: String
    public let createdAt: String
}

public struct RuntimeUpdateRequest: Sendable {
    public let operationID: String
    public let vmID: String
    public let expectedGeneration: Int64
    public let targetRuntimeDigest: String
    public let rollback: Bool
    public let createdAt: String
    public let idempotencyScope: String?
    public let idempotencyKey: String?
    public let requestDigest: String?

    public init(
        operationID: String, vmID: String, expectedGeneration: Int64,
        targetRuntimeDigest: String, rollback: Bool, createdAt: String,
        idempotencyScope: String? = nil, idempotencyKey: String? = nil,
        requestDigest: String? = nil
    ) {
        self.operationID = operationID
        self.vmID = vmID
        self.expectedGeneration = expectedGeneration
        self.targetRuntimeDigest = targetRuntimeDigest
        self.rollback = rollback
        self.createdAt = createdAt
        self.idempotencyScope = idempotencyScope
        self.idempotencyKey = idempotencyKey
        self.requestDigest = requestDigest
    }
}

public struct RuntimeUpdateIntentSnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let operationID: String
    public let vmID: String
    public let expectedGeneration: Int64
    public let currentRuntimeDigest: String
    public let targetRuntimeDigest: String
    public let rollback: Bool
    public let createdAt: String
}

public struct RuntimeUpdateAcceptanceResult: Sendable {
    public let operation: OperationSnapshot
    public let vmID: String
    public let intent: RuntimeUpdateIntentSnapshot?
    public let replayed: Bool
}

public struct RuntimeUpdateCommitResult: Codable, Equatable, Sendable {
    public let vmId: String
    public let generation: Int64
    public let runtimeDigest: String
}

public struct LifecycleOperationRequest: Sendable {
    public let id: String
    public let vmID: String
    public let runID: String?
    public let kind: String
    public let createdAt: String

    public init(
        id: String, vmID: String, runID: String? = nil,
        kind: String, createdAt: String
    ) {
        self.id = id
        self.vmID = vmID
        self.runID = runID
        self.kind = kind
        self.createdAt = createdAt
    }
}

public enum TerminationDisposition: String, Codable, Sendable {
    case stopped
    case failed
}

public struct CleanupIntentSnapshot: Codable, Equatable, Sendable {
    public let vmID: String
    public let operationID: String?
    public let state: String
    public let checkpoint: String
    public let retryAfter: String?
    public let lastError: String?
    public let attemptCount: Int64
}

public struct DiskCreation: Sendable {
    public let id: String
    public let kind: DiskKind
    public let name: String?
    public let vmID: String?
    public let relativePath: String
    public let fileIdentity: String?
    public let capacityBytes: Int64

    public init(
        id: String, kind: DiskKind, name: String? = nil, vmID: String? = nil,
        relativePath: String, fileIdentity: String? = nil, capacityBytes: Int64
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.vmID = vmID
        self.relativePath = relativePath
        self.fileIdentity = fileIdentity
        self.capacityBytes = capacityBytes
    }
}

public struct DiskAttachmentSnapshot: Codable, Equatable, Sendable {
    public let vmID: String
    public let destination: String
    public let readOnly: Bool
}

public struct DiskSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let kind: DiskKind
    public let name: String?
    public let vmID: String?
    public let relativePath: String
    public let fileIdentity: String?
    public let capacityBytes: Int64
    public let state: DiskState
    public let operationID: String?
    public let liveLeaseCount: Int
    public let attachments: [DiskAttachmentSnapshot]
}

public struct RunLease: Sendable {
    public let id: String
    public let diskID: String
    public init(id: String, diskID: String) {
        self.id = id
        self.diskID = diskID
    }
}

public struct RunReservation: Sendable {
    public let id: String
    public let kind: ReservationKind
    public let bytes: Int64
    public init(id: String, kind: ReservationKind, bytes: Int64) {
        self.id = id
        self.kind = kind
        self.bytes = bytes
    }
}

public struct RunCreation: Sendable {
    public let id: String
    public let vmID: String
    public let operationID: String
    public let ownerInstanceID: String
    public let ownerPID: Int32?
    public let ownerStartIdentity: String?
    public let createdAt: String
    public let leases: [RunLease]
    public let reservations: [RunReservation]

    public init(
        id: String, vmID: String, operationID: String, ownerInstanceID: String,
        ownerPID: Int32? = nil, ownerStartIdentity: String? = nil,
        createdAt: String, leases: [RunLease], reservations: [RunReservation]
    ) {
        self.id = id
        self.vmID = vmID
        self.operationID = operationID
        self.ownerInstanceID = ownerInstanceID
        self.ownerPID = ownerPID
        self.ownerStartIdentity = ownerStartIdentity
        self.createdAt = createdAt
        self.leases = leases
        self.reservations = reservations
    }
}

public struct AdmissionCapacity: Codable, Equatable, Sendable {
    public let physicalMemoryBytes: Int64
    public let memoryReserveBytes: Int64
    public let filesystemCapacityBytes: Int64
    public let filesystemAvailableBytes: Int64
    public let diskReserveBytes: Int64

    public init(
        physicalMemoryBytes: Int64, memoryReserveBytes: Int64,
        filesystemCapacityBytes: Int64, filesystemAvailableBytes: Int64,
        diskReserveBytes: Int64
    ) {
        self.physicalMemoryBytes = physicalMemoryBytes
        self.memoryReserveBytes = memoryReserveBytes
        self.filesystemCapacityBytes = filesystemCapacityBytes
        self.filesystemAvailableBytes = filesystemAvailableBytes
        self.diskReserveBytes = diskReserveBytes
    }
}

public struct PreparationReservationRequest: Sendable {
    public let id: String
    public let vmID: String?
    public let operationID: String
    public let bytes: Int64
    public let capacity: AdmissionCapacity

    public init(
        id: String, vmID: String?, operationID: String, bytes: Int64,
        capacity: AdmissionCapacity
    ) {
        self.id = id
        self.vmID = vmID
        self.operationID = operationID
        self.bytes = bytes
        self.capacity = capacity
    }
}

public struct LiveRunReservation: Codable, Equatable, Sendable {
    public let runID: String
    public let vmID: String
    public let mode: VMMode
    public let startedAt: String
    public let guestMemoryBytes: Int64
    public let hostOverheadBytes: Int64
    public let diskGrowthBytes: Int64
}

public struct ResourceReservationSnapshot: Codable, Equatable, Sendable {
    public let guestMemoryBytes: Int64
    public let hostOverheadBytes: Int64
    public let preparationBytes: Int64
    public let diskGrowthBytes: Int64
    public let runs: [LiveRunReservation]

    public init(
        guestMemoryBytes: Int64, hostOverheadBytes: Int64,
        preparationBytes: Int64, diskGrowthBytes: Int64,
        runs: [LiveRunReservation]
    ) {
        self.guestMemoryBytes = guestMemoryBytes
        self.hostOverheadBytes = hostOverheadBytes
        self.preparationBytes = preparationBytes
        self.diskGrowthBytes = diskGrowthBytes
        self.runs = runs
    }
}

public struct WorkerEventInput: Sendable {
    public let sequence: Int64
    public let type: String
    public let metadata: Data
    public let receivedAt: String
    public init(sequence: Int64, type: String, metadata: Data, receivedAt: String) {
        self.sequence = sequence
        self.type = type
        self.metadata = metadata
        self.receivedAt = receivedAt
    }
}

public struct VMSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let mode: VMMode
    public let currentSpecGeneration: Int64
    public let observedState: VMObservedState
    public let cleanupPolicy: CleanupPolicy
    public let cleanupState: String?
}

public struct RunSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let vmID: String
    public let bootSpecGeneration: Int64
    public let ownerInstanceID: String
    public let ownerPID: Int32?
    public let ownerStartIdentity: String?
    public let appliedNetworkSpecGeneration: Int64?
    public let terminationConfirmedAt: String?
    public let lastIngestedSequence: Int64
    public let liveLeaseCount: Int64
    public let liveReservationBytes: Int64
}

public struct RecoveryRunSnapshot: Codable, Equatable, Sendable {
    public let vm: VMSnapshot
    public let run: RunSnapshot
    public let cleanup: CleanupIntentSnapshot?
    public let activeOperation: OperationSnapshot?

    /// S04A1: the same item, with its run's newly bound process identity.
    public func with(run: RunSnapshot) -> RecoveryRunSnapshot {
        RecoveryRunSnapshot(vm: vm, run: run, cleanup: cleanup, activeOperation: activeOperation)
    }
}

public struct OperationSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let vmID: String?
    public let runID: String?
    public let kind: String
    public let state: OperationState
    public let checkpoint: String
    public let cancelRequested: Bool
    public let resultJSON: String?
    public let errorCode: String?
    public let completedAt: String?
}

public struct ExecutionAcceptance: Sendable {
    public let id: String
    public let vmID: String
    public let runID: String
    public let operationID: String
    public let kind: ExecutionKind
    public let canonicalRequest: Data
    public let requestDigest: String
    public let createdAt: String
    public let deadlineAt: String?
    public let readyGuestChannel: Bool
    public let idempotencyScope: String?
    public let idempotencyKey: String?

    public init(
        id: String, vmID: String, runID: String, operationID: String,
        kind: ExecutionKind, canonicalRequest: Data, requestDigest: String,
        createdAt: String, deadlineAt: String? = nil, readyGuestChannel: Bool,
        idempotencyScope: String? = nil, idempotencyKey: String? = nil
    ) {
        self.id = id; self.vmID = vmID; self.runID = runID
        self.operationID = operationID; self.kind = kind
        self.canonicalRequest = canonicalRequest; self.requestDigest = requestDigest
        self.createdAt = createdAt; self.deadlineAt = deadlineAt
        self.readyGuestChannel = readyGuestChannel
        self.idempotencyScope = idempotencyScope; self.idempotencyKey = idempotencyKey
    }
}

public enum ExecutionEnforcementCheckpoint: String, Codable, Sendable {
    case accepted
    case termSent = "term-sent"
    case killSent = "kill-sent"
    case vmStopping = "vm-stopping"
    case completed
}

public struct ExecutionEnforcementSnapshot: Codable, Equatable, Sendable {
    public let executionID: String
    public let operationID: String
    public let reason: ExecutionReason
    public let checkpoint: ExecutionEnforcementCheckpoint
    public let requestedAt: String
    public let completedAt: String?
}

public struct ExecutionEnforcementAcceptance: Sendable {
    public let executionID: String
    public let operationID: String
    public let reason: ExecutionReason
    public let requestedAt: String
    public let idempotencyScope: String?
    public let idempotencyKey: String?
    public let requestDigest: String?

    public init(
        executionID: String, operationID: String, reason: ExecutionReason,
        requestedAt: String, idempotencyScope: String? = nil,
        idempotencyKey: String? = nil, requestDigest: String? = nil
    ) {
        self.executionID = executionID; self.operationID = operationID
        self.reason = reason; self.requestedAt = requestedAt
        self.idempotencyScope = idempotencyScope; self.idempotencyKey = idempotencyKey
        self.requestDigest = requestDigest
    }
}

public struct ExecutionEnforcementAcceptanceResult: Sendable {
    public let enforcement: ExecutionEnforcementSnapshot
    public let operation: OperationSnapshot
    public let replayed: Bool
}

public struct ExecutionSnapshot: Codable, Equatable, Sendable {
    public let id: String
    public let vmID: String
    public let runID: String
    public let operationID: String
    public let kind: ExecutionKind
    public let state: ExecutionState
    public let reason: ExecutionReason?
    public let exitCode: Int32?
    public let signal: Int32?
    public let deadlineAt: String?
    public let startedAt: String?
    public let finishedAt: String?
    public let logsTruncated: Bool
    public let vmStoppedForEnforcement: Bool
}

public struct ExecutionIntentSnapshot: Codable, Equatable, Sendable {
    public let executionID: String
    public let canonicalRequestJSON: String
    public let requestDigest: String
    public let createdAt: String
}

public struct ExecutionAcceptanceResult: Sendable {
    public let execution: ExecutionSnapshot
    public let operation: OperationSnapshot
    public let replayed: Bool
}

public struct ExecutionResultEvidence: Sendable {
    public let reason: ExecutionReason
    public let exitCode: Int32?
    public let signal: Int32?
    public let observedAt: String
    public let idempotencyExpiresAt: String?

    public init(
        reason: ExecutionReason, exitCode: Int32? = nil, signal: Int32? = nil,
        observedAt: String, idempotencyExpiresAt: String? = nil
    ) {
        self.reason = reason; self.exitCode = exitCode; self.signal = signal
        self.observedAt = observedAt
        self.idempotencyExpiresAt = idempotencyExpiresAt
    }
}

public struct OperationAcceptance: Sendable {
    public let id: String
    public let vmID: String?
    public let runID: String?
    public let kind: String
    public let createdAt: String
    public let resultJSON: Data?
    public let idempotencyScope: String?
    public let idempotencyKey: String?
    public let requestDigest: String?

    public init(
        id: String, vmID: String? = nil, runID: String? = nil, kind: String,
        createdAt: String, resultJSON: Data? = nil,
        idempotencyScope: String? = nil, idempotencyKey: String? = nil,
        requestDigest: String? = nil
    ) {
        self.id = id
        self.vmID = vmID
        self.runID = runID
        self.kind = kind
        self.createdAt = createdAt
        self.resultJSON = resultJSON
        self.idempotencyScope = idempotencyScope
        self.idempotencyKey = idempotencyKey
        self.requestDigest = requestDigest
    }
}

public struct OperationAcceptanceResult: Sendable {
    public let operation: OperationSnapshot
    public let replayed: Bool
}

public struct OperationCancellationResult: Sendable {
    public let operation: OperationSnapshot
    public let cancellationAccepted: Bool
}

public struct JobIdentity: Codable, Equatable, Sendable {
    public let operationID: String
    public let vmID: String
    public let runID: String
    public let createOperationID: String
    public let startOperationID: String
    public let executionID: String
    public let executionOperationID: String
    public let writableDiskID: String

    public init(
        operationID: String, vmID: String, runID: String,
        createOperationID: String, startOperationID: String,
        executionID: String, executionOperationID: String,
        writableDiskID: String
    ) {
        self.operationID = operationID; self.vmID = vmID; self.runID = runID
        self.createOperationID = createOperationID
        self.startOperationID = startOperationID
        self.executionID = executionID
        self.executionOperationID = executionOperationID
        self.writableDiskID = writableDiskID
    }
}

public struct JobAcceptance: Sendable {
    public let identity: JobIdentity
    public let canonicalSpec: Data
    public let requestDigest: String
    public let resultJSON: Data
    public let createdAt: String
    public let idempotencyScope: String?
    public let idempotencyKey: String?

    public init(
        identity: JobIdentity, canonicalSpec: Data, requestDigest: String,
        resultJSON: Data, createdAt: String,
        idempotencyScope: String? = nil, idempotencyKey: String? = nil
    ) {
        self.identity = identity; self.canonicalSpec = canonicalSpec
        self.requestDigest = requestDigest; self.resultJSON = resultJSON
        self.createdAt = createdAt; self.idempotencyScope = idempotencyScope
        self.idempotencyKey = idempotencyKey
    }
}

public struct JobIntentSnapshot: Codable, Equatable, Sendable {
    public let identity: JobIdentity
    public let canonicalSpecJSON: String
    public let requestDigest: String
    public let state: String
    public let checkpoint: String
    public let retryAfter: String?
    public let lastError: String?
    public let attemptCount: Int64
    public let cancelRequested: Bool
    public let createdAt: String
    public let updatedAt: String

    public init(
        identity: JobIdentity, canonicalSpecJSON: String, requestDigest: String,
        state: String, checkpoint: String, retryAfter: String?, lastError: String?,
        attemptCount: Int64, cancelRequested: Bool, createdAt: String, updatedAt: String
    ) {
        self.identity = identity; self.canonicalSpecJSON = canonicalSpecJSON
        self.requestDigest = requestDigest; self.state = state; self.checkpoint = checkpoint
        self.retryAfter = retryAfter; self.lastError = lastError
        self.attemptCount = attemptCount; self.cancelRequested = cancelRequested
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

public struct JobAcceptanceResult: Sendable {
    public let intent: JobIntentSnapshot
    public let operation: OperationSnapshot
    public let replayed: Bool
}

public struct ArtifactRecord: Codable, Equatable, Sendable {
    public let digest: String
    public let kind: String
    public let relativePath: String
    public let logicalBytes: Int64
    public let verifiedAt: String

    public init(
        digest: String, kind: String, relativePath: String,
        logicalBytes: Int64, verifiedAt: String
    ) {
        self.digest = digest
        self.kind = kind
        self.relativePath = relativePath
        self.logicalBytes = logicalBytes
        self.verifiedAt = verifiedAt
    }
}

public enum ArtifactOwnerKind: String, Codable, Sendable {
    case vmSpec = "vm_spec"
    case run
    case operation
    case rollback
}

public struct StateStoreInspection: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let journalMode: String
    public let integrityCheck: String
    public let foreignKeyViolationCount: Int
    public let vmCount: Int
    public let operationCount: Int
    public let cleanupIntentCount: Int
    public let liveRunCount: Int
    public let liveLeaseCount: Int
    public let liveReservationBytes: Int64
    public let backupCount: Int
}

public enum StateStoreError: Error, Equatable, Sendable, CustomStringConvertible {
    case managerAlreadyRunning
    case unsupportedDowngrade(found: Int, supported: Int)
    case databaseFull
    case busy
    case constraint(String)
    case invalidInput(String)
    case notFound(String)
    case generationConflict(expected: Int64, actual: Int64)
    case journalGap(expected: Int64, found: Int64)
    case journalConflict(sequence: Int64)
    case idempotencyConflict
    case invalidState(String)
    case artifactUnavailable
    case rollbackNotRetained
    case insufficientMemory(requested: Int64, available: Int64)
    case insufficientDisk(requested: Int64, available: Int64)
    case arithmeticOverflow
    case sqlite(code: Int32, message: String)
    case migrationFailed(String)

    public var description: String {
        switch self {
        case .managerAlreadyRunning: "manager already owns the state store"
        case .unsupportedDowngrade(let found, let supported):
            "database schema \(found) is newer than supported schema \(supported)"
        case .databaseFull: "database capacity exhausted"
        case .busy: "database is busy"
        case .constraint(let message): "database constraint: \(message)"
        case .invalidInput(let message): "invalid input: \(message)"
        case .notFound(let value): "not found: \(value)"
        case .generationConflict(let expected, let actual):
            "spec generation conflict: expected \(expected), actual \(actual)"
        case .journalGap(let expected, let found):
            "worker journal gap: expected \(expected), found \(found)"
        case .journalConflict(let sequence): "worker journal conflict at \(sequence)"
        case .idempotencyConflict: "idempotency key was used for a different request"
        case .invalidState(let state): "operation is invalid while VM is \(state)"
        case .artifactUnavailable: "required artifact is unavailable"
        case .rollbackNotRetained: "runtime rollback target is not retained"
        case .insufficientMemory(let requested, let available):
            "insufficient memory: requested \(requested), available \(available)"
        case .insufficientDisk(let requested, let available):
            "insufficient disk: requested \(requested), available \(available)"
        case .arithmeticOverflow: "resource accounting overflow"
        case .sqlite(let code, let message): "SQLite \(code): \(message)"
        case .migrationFailed(let message): "migration failed: \(message)"
        }
    }
}

@_spi(Testing) public enum StoreFaultPoint: String, Sendable {
    case afterCreateRowsBeforeCommit
    case afterCreateCommit
    case afterMigrationDDLBeforeCommit
    case afterRuntimeUpdateAcceptanceRowsBeforeCommit
    case afterRuntimeUpdateAcceptanceCommit
    case afterRuntimeUpdateCommitRowsBeforeCommit
    case afterRuntimeUpdateCommitCommit
    case afterExecutionAcceptanceRowsBeforeCommit
    case afterExecutionAcceptanceCommit
    case afterJobAcceptanceRowsBeforeCommit
    case afterJobAcceptanceCommit
}

@_spi(Testing) public struct StateStoreTestingOptions: Sendable {
    public let faultPoint: StoreFaultPoint?
    public let maximumPageCount: Int32?
    public let emergencyReserveBytes: Int

    public init(
        faultPoint: StoreFaultPoint? = nil, maximumPageCount: Int32? = nil,
        emergencyReserveBytes: Int = 1024 * 1024
    ) {
        self.faultPoint = faultPoint
        self.maximumPageCount = maximumPageCount
        self.emergencyReserveBytes = emergencyReserveBytes
    }
}

/// W10B: why a VM last failed (`koala inspect`'s `lastFailure`).
public struct OperationFailureSnapshot: Codable, Equatable, Sendable {
    public let operationID: String
    public let code: String
    public let reason: String?
    public let completedAt: String?

    public init(operationID: String, code: String, reason: String?, completedAt: String?) {
        self.operationID = operationID; self.code = code; self.reason = reason
        self.completedAt = completedAt
    }
}
