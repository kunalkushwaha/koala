import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaRuntimeBundle
import KoalaStorage

public struct JobResolvedVolume: Equatable, Sendable {
    public let diskID: String
    public let name: String
    public let destination: String
    public let readOnly: Bool
    public let capacityBytes: Int64
    public let fileIdentity: String

    public init(
        diskID: String, name: String, destination: String, readOnly: Bool,
        capacityBytes: Int64, fileIdentity: String
    ) {
        self.diskID = diskID; self.name = name; self.destination = destination
        self.readOnly = readOnly; self.capacityBytes = capacityBytes
        self.fileIdentity = fileIdentity
    }
}

public struct JobResolvedArtifacts: Equatable, Sendable {
    public let canonicalSpec: Data
    public let imageDigest: String
    public let preparedImageDigest: String
    public let runtimeDigest: String
    public let profileID: String
    public let vcpus: Int
    public let memoryMiB: Int
    public let diskMiB: Int
    public let writableDiskBytes: Int64
    public let preparedImageBytes: Int64
    public let expectedFilesystemDevice: UInt64
    public let writableTemplate: WritableDiskTemplateBinding?
    public let volumes: [JobResolvedVolume]

    public init(
        canonicalSpec: Data, imageDigest: String, preparedImageDigest: String,
        runtimeDigest: String,
        profileID: String, vcpus: Int, memoryMiB: Int, diskMiB: Int,
        preparedImageBytes: Int64, expectedFilesystemDevice: UInt64,
        writableDiskBytes: Int64? = nil,
        writableTemplate: WritableDiskTemplateBinding? = nil,
        volumes: [JobResolvedVolume] = []
    ) {
        self.canonicalSpec = canonicalSpec
        self.imageDigest = imageDigest
        self.preparedImageDigest = preparedImageDigest
        self.runtimeDigest = runtimeDigest
        self.profileID = profileID; self.vcpus = vcpus
        self.memoryMiB = memoryMiB; self.diskMiB = diskMiB
        if let writableDiskBytes {
            self.writableDiskBytes = writableDiskBytes
        } else {
            let (bytes, overflow) = Int64(diskMiB)
                .multipliedReportingOverflow(by: 1_048_576)
            self.writableDiskBytes = overflow ? -1 : bytes
        }
        self.preparedImageBytes = preparedImageBytes
        self.expectedFilesystemDevice = expectedFilesystemDevice
        self.writableTemplate = writableTemplate
        self.volumes = volumes
    }
}

public enum JobExecutionPhase: String, Codable, Sendable {
    case active
    case terminal
    case startFailed = "start-failed"
    case terminationUncertain = "termination-uncertain"
}

public struct JobExecutionObservation: Equatable, Sendable {
    public let vmID: String
    public let runID: String
    public let startOperationID: String
    public let executionID: String
    public let executionOperationID: String
    public let vmState: VMObservedState
    public let executionState: ExecutionState?
    public let executionReason: ExecutionReason?
    public let phase: JobExecutionPhase

    public init(
        identity: JobIdentity, vmState: VMObservedState,
        executionState: ExecutionState?, executionReason: ExecutionReason?,
        phase: JobExecutionPhase
    ) {
        self.vmID = identity.vmID; self.runID = identity.runID
        self.startOperationID = identity.startOperationID
        self.executionID = identity.executionID
        self.executionOperationID = identity.executionOperationID
        self.vmState = vmState; self.executionState = executionState
        self.executionReason = executionReason; self.phase = phase
    }
}

public enum JobTerminationCause: Equatable, Sendable {
    case workload
    case infrastructureFailure(String)
    case cancellation
}

public struct JobTerminationObservation: Equatable, Sendable {
    public let vmID: String
    public let runID: String
    public let confirmed: Bool
    public let vmState: VMObservedState?
    public let executionState: ExecutionState?
    public let executionReason: ExecutionReason?

    public init(
        identity: JobIdentity, confirmed: Bool, vmState: VMObservedState?,
        executionState: ExecutionState?, executionReason: ExecutionReason?
    ) {
        self.vmID = identity.vmID; self.runID = identity.runID
        self.confirmed = confirmed; self.vmState = vmState
        self.executionState = executionState
        self.executionReason = executionReason
    }
}

public struct JobCleanupObservation: Equatable, Sendable {
    public let vmID: String
    public let done: Bool
    public let vmState: VMObservedState?
    public let cleanupState: String?
    public let errorCode: String?

    public init(
        vmID: String, done: Bool, vmState: VMObservedState?,
        cleanupState: String?, errorCode: String? = nil
    ) {
        self.vmID = vmID; self.done = done; self.vmState = vmState
        self.cleanupState = cleanupState; self.errorCode = errorCode
    }
}

public enum ProductionJobComponentError: Error, Equatable, Sendable {
    case definite(String)
    /// C32: definite, with the reason a person needs (a refused share's path
    /// and cause), which a create operation reports.
    case refused(code: String, reason: String)
    case uncertain(String)
    case identityConflict

    /// C36 (#398): a runtime that fails its check. A damaged one names the
    /// command that repairs it; the others keep their code.
    static func runtime(_ error: RuntimeBundleError) -> ProductionJobComponentError {
        guard case .corrupt = error else { return .definite(error.code) }
        return .refused(code: error.code, reason: damagedRuntime)
    }

    /// A catalog entry (the full runtime's) that fails its check, as above.
    static func runtime(_ error: CatalogEntryError) -> ProductionJobComponentError {
        guard case .corrupt = error else { return .definite(error.code) }
        return .refused(code: error.code, reason: damagedRuntime)
    }

    static let damagedRuntime = "a file of the VM's runtime is damaged (it no longer matches its digest); "
        + "nothing was created. Fix: koala system install"
}

public protocol ProductionJobComponents: Sendable {
    func resolveArtifacts(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts
    func admitPreparation(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws
    func ensureVM(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws -> VMSnapshot
    func ensureStorage(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot
    ) async throws -> DiskSnapshot
    func startOrObserve(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot, writableDisk: DiskSnapshot
    ) async throws -> JobExecutionObservation
    func requestCancellation(_ intent: JobIntentSnapshot) async throws
    func ensureTermination(
        _ intent: JobIntentSnapshot, cause: JobTerminationCause
    ) async throws -> JobTerminationObservation
    func ensureCleanup(
        _ intent: JobIntentSnapshot,
        termination: JobTerminationObservation
    ) async throws -> JobCleanupObservation
    /// A requirement (not only an extension member) so calls through
    /// `any ProductionJobComponents` reach the conforming implementation.
    func resumePendingEnforcement(_ intent: JobIntentSnapshot) async throws -> Bool
}

extension ProductionJobComponents {
    /// Drives a durable execution enforcement that is still pending after its
    /// own escalation could not confirm termination. Returns true when one was
    /// pending. Components without an enforcer have nothing to resume.
    public func resumePendingEnforcement(_ intent: JobIntentSnapshot) async throws -> Bool {
        false
    }
}

public actor ProductionJobBackend: JobOrchestrationBackend {
    private let store: StateStore
    private let components: any ProductionJobComponents
    private let clock: any JobOrchestrationClock

    public init(
        store: StateStore, components: any ProductionJobComponents,
        clock: any JobOrchestrationClock = SystemJobOrchestrationClock()
    ) {
        self.store = store; self.components = components; self.clock = clock
    }

    public func run(_ intent: JobIntentSnapshot) async -> JobBackendOutcome {
        if intent.cancelRequested { return await finishCancellation(intent) }
        if let resumed = await resumeTerminationIfNeeded(intent) { return resumed }
        do {
            let artifacts = try await components.resolveArtifacts(intent)
            try Self.validate(artifacts, accepted: intent)
            try await progress(intent, checkpoint: "artifacts-ready")

            try await components.admitPreparation(intent, artifacts: artifacts)
            try await progress(intent, checkpoint: "preparation-admitted")

            let vm = try await components.ensureVM(intent, artifacts: artifacts)
            try Self.validate(vm, identity: intent.identity)
            try await progress(
                intent, checkpoint: "vm-created", vmState: vm.observedState)

            let disk = try await components.ensureStorage(
                intent, artifacts: artifacts, vm: vm)
            try Self.validate(
                disk, identity: intent.identity,
                capacityBytes: artifacts.writableDiskBytes)
            try await progress(
                intent, checkpoint: "storage-ready", vmState: vm.observedState)

            let execution = try await components.startOrObserve(
                intent, artifacts: artifacts, vm: vm, writableDisk: disk)
            try Self.validate(execution, identity: intent.identity)
            switch execution.phase {
            case .active:
                try await progress(
                    intent, checkpoint: "execution-active",
                    vmState: execution.vmState,
                    executionState: execution.executionState,
                    executionReason: execution.executionReason)
                return .retry(
                    checkpoint: "execution-active",
                    result: result(
                        intent, vmState: execution.vmState,
                        executionState: execution.executionState,
                        executionReason: execution.executionReason,
                        infrastructure: "running"),
                    errorCode: "JOB_RUNNING")
            case .terminationUncertain:
                return retry(
                    intent, checkpoint: "termination-uncertain",
                    vmState: execution.vmState,
                    executionState: execution.executionState,
                    executionReason: execution.executionReason,
                    infrastructure: "termination-uncertain",
                    code: "TERMINATION_UNCERTAIN")
            case .startFailed:
                // C33: when the command never got as far as an execution,
                // the VM's own failure (BOOT_FAILED, …) says why.
                let started = (try? await store.execution(id: intent.identity.executionID)) != nil
                let failure = started ? nil : try? await store.latestFailure(vmID: intent.identity.vmID)
                return await finishFailure(intent, code: failure?.code ?? "EXEC_START_FAILED")
            case .terminal:
                return await finishTerminalExecution(intent, execution: execution)
            }
        } catch let failure as ProductionJobComponentError {
            switch failure {
            case .definite(let code), .refused(let code, _):
                return await finishFailure(intent, code: Self.code(code))
            case .uncertain(let code):
                return retry(
                    intent, checkpoint: "termination-uncertain",
                    infrastructure: "termination-uncertain", code: Self.code(code))
            case .identityConflict:
                return retry(
                    intent, checkpoint: "termination-uncertain",
                    infrastructure: "termination-uncertain",
                    code: "JOB_IDENTITY_CONFLICT")
            }
        } catch is CancellationError {
            return retry(
                intent, checkpoint: intent.checkpoint,
                infrastructure: "running", code: "JOB_CANCEL_INTERRUPTED")
        } catch {
            return retry(
                intent, checkpoint: "termination-uncertain",
                infrastructure: "termination-uncertain",
                code: "JOB_COMPONENT_UNCERTAIN")
        }
    }

    public func cancel(_ intent: JobIntentSnapshot) async {
        try? await components.requestCancellation(intent)
    }

    private func finishTerminalExecution(
        _ intent: JobIntentSnapshot, execution: JobExecutionObservation
    ) async -> JobBackendOutcome {
        switch execution.executionReason {
        case .exited, .signaled:
            return await finishAfterTermination(
                intent, cause: .workload, terminalState: .succeeded,
                failureCode: nil, fallbackVMState: execution.vmState,
                executionState: execution.executionState,
                executionReason: execution.executionReason)
        case .startFailed:
            return await finishFailure(
                intent, code: "EXEC_START_FAILED", execution: execution)
        case .timedOut:
            return await finishFailure(
                intent, code: "EXECUTION_TIMED_OUT", execution: execution)
        case .lost:
            return await finishFailure(
                intent, code: "EXECUTION_LOST", execution: execution)
        case .cancelled:
            return await finishFailure(
                intent, code: "EXECUTION_CANCELLED", execution: execution)
        case nil:
            return retry(
                intent, checkpoint: "termination-uncertain",
                vmState: execution.vmState,
                executionState: execution.executionState,
                infrastructure: "termination-uncertain",
                code: "EXECUTION_RESULT_UNCERTAIN")
        }
    }

    private func finishFailure(
        _ intent: JobIntentSnapshot, code: String,
        execution: JobExecutionObservation? = nil
    ) async -> JobBackendOutcome {
        await finishAfterTermination(
            intent, cause: .infrastructureFailure(code), terminalState: .failed,
            failureCode: code, fallbackVMState: execution?.vmState,
            executionState: execution?.executionState,
            executionReason: execution?.executionReason)
    }

    private func resumeTerminationIfNeeded(
        _ intent: JobIntentSnapshot
    ) async -> JobBackendOutcome? {
        let vm: VMSnapshot
        do {
            vm = try await store.vm(id: intent.identity.vmID)
        } catch StateStoreError.notFound {
            return nil
        } catch {
            return retry(
                intent, checkpoint: "termination-uncertain",
                infrastructure: "termination-uncertain",
                code: "JOB_COMPONENT_UNCERTAIN")
        }
        do {
            let cleanup = try await store.cleanupIntent(vmID: vm.id)
            let cleanupStarted = cleanup.map {
                ["waiting_termination", "removing", "done"].contains($0.state)
            } ?? false
            guard cleanupStarted || vm.observedState == .deleting
                    || vm.observedState == .deleted else { return nil }

            let execution: ExecutionSnapshot?
            do {
                execution = try await store.execution(
                    id: intent.identity.executionID)
            } catch StateStoreError.notFound {
                execution = nil
            }
            if let execution {
                guard execution.vmID == intent.identity.vmID,
                      execution.runID == intent.identity.runID,
                      execution.operationID == intent.identity.executionOperationID else {
                    return retry(
                        intent, checkpoint: "termination-uncertain",
                        infrastructure: "termination-uncertain",
                        code: "JOB_IDENTITY_CONFLICT")
                }
                var current = execution
                if [.pending, .running].contains(execution.state) {
                    // An enforcement whose own VM stop was uncertain resumes
                    // here once the worker is reachable again.
                    guard try await components.resumePendingEnforcement(intent) else {
                        return retry(
                            intent, checkpoint: "termination-uncertain",
                            vmState: vm.observedState, executionState: execution.state,
                            infrastructure: "termination-uncertain",
                            code: "EXECUTION_RESULT_UNCERTAIN")
                    }
                    current = try await store.execution(id: intent.identity.executionID)
                    guard ![.pending, .running].contains(current.state) else {
                        return retry(
                            intent, checkpoint: "termination-uncertain",
                            vmState: try await store.vm(id: vm.id).observedState,
                            executionState: current.state,
                            infrastructure: "termination-uncertain",
                            code: "EXECUTION_ENFORCEMENT_PENDING")
                    }
                }
                let observation = JobExecutionObservation(
                    identity: intent.identity, vmState: try await store.vm(id: vm.id).observedState,
                    executionState: current.state,
                    executionReason: current.reason, phase: .terminal)
                return await finishTerminalExecution(intent, execution: observation)
            }
            let start: OperationSnapshot?
            do {
                start = try await store.operation(id: intent.identity.startOperationID)
            } catch StateStoreError.notFound {
                start = nil
            }
            if let start, start.state == .failed {
                return await finishFailure(intent, code: "EXEC_START_FAILED")
            }
            let creation: OperationSnapshot?
            do {
                creation = try await store.operation(
                    id: intent.identity.createOperationID)
            } catch StateStoreError.notFound {
                creation = nil
            }
            if let creation, creation.state == .failed {
                return await finishFailure(
                    intent, code: Self.code(
                        creation.errorCode ?? "VM_CREATION_FAILED"))
            }
            if intent.checkpoint == "cleanup-retrying", let code = intent.lastError {
                return await finishFailure(intent, code: Self.code(code))
            }
            return retry(
                intent, checkpoint: "termination-uncertain",
                vmState: vm.observedState,
                infrastructure: "termination-uncertain",
                code: "TERMINAL_DISPOSITION_UNCERTAIN")
        } catch {
            return retry(
                intent, checkpoint: "termination-uncertain",
                vmState: vm.observedState,
                infrastructure: "termination-uncertain",
                code: "JOB_COMPONENT_UNCERTAIN")
        }
    }

    private func finishCancellation(_ intent: JobIntentSnapshot) async -> JobBackendOutcome {
        do { try await components.requestCancellation(intent) }
        catch let error as ProductionJobComponentError {
            if case .identityConflict = error {
                return retry(
                    intent, checkpoint: "termination-uncertain",
                    infrastructure: "termination-uncertain",
                    code: "JOB_IDENTITY_CONFLICT")
            }
            return retry(
                intent, checkpoint: "termination-uncertain",
                infrastructure: "termination-uncertain",
                code: "CANCEL_TERMINATION_UNCERTAIN")
        } catch {
            return retry(
                intent, checkpoint: "termination-uncertain",
                infrastructure: "termination-uncertain",
                code: "CANCEL_TERMINATION_UNCERTAIN")
        }
        return await finishAfterTermination(
            intent, cause: .cancellation, terminalState: .cancelled,
            failureCode: nil, fallbackVMState: nil,
            executionState: nil, executionReason: .cancelled)
    }

    private func finishAfterTermination(
        _ intent: JobIntentSnapshot, cause: JobTerminationCause,
        terminalState: OperationState, failureCode: String?,
        fallbackVMState: VMObservedState?, executionState: ExecutionState?,
        executionReason: ExecutionReason?
    ) async -> JobBackendOutcome {
        do {
            let termination = try await components.ensureTermination(intent, cause: cause)
            try Self.validate(termination, identity: intent.identity)
            guard termination.confirmed else {
                return retry(
                    intent, checkpoint: "termination-uncertain",
                    vmState: termination.vmState ?? fallbackVMState,
                    executionState: termination.executionState ?? executionState,
                    executionReason: termination.executionReason ?? executionReason,
                    infrastructure: "termination-uncertain",
                    code: "TERMINATION_UNCERTAIN")
            }
            try await progress(
                intent, checkpoint: "termination-confirmed",
                vmState: termination.vmState ?? fallbackVMState,
                executionState: termination.executionState ?? executionState,
                executionReason: termination.executionReason ?? executionReason)
            let cleanup: JobCleanupObservation
            do {
                cleanup = try await components.ensureCleanup(
                    intent, termination: termination)
            } catch let failure as ProductionJobComponentError {
                if case .identityConflict = failure {
                    return retry(
                        intent, checkpoint: "termination-uncertain",
                        infrastructure: "termination-uncertain",
                        code: "JOB_IDENTITY_CONFLICT")
                }
                let code: String
                switch failure {
                case .definite(let value), .uncertain(let value), .refused(let value, _): code = value
                case .identityConflict: code = "JOB_IDENTITY_CONFLICT"
                }
                return retry(
                    intent, checkpoint: "cleanup-retrying",
                    vmState: termination.vmState ?? fallbackVMState,
                    executionState: termination.executionState ?? executionState,
                    executionReason: termination.executionReason ?? executionReason,
                    cleanupState: "removing",
                    infrastructure: "cleanup-retrying",
                    code: failureCode ?? Self.code(code))
            } catch {
                return retry(
                    intent, checkpoint: "cleanup-retrying",
                    vmState: termination.vmState ?? fallbackVMState,
                    executionState: termination.executionState ?? executionState,
                    executionReason: termination.executionReason ?? executionReason,
                    cleanupState: "removing",
                    infrastructure: "cleanup-retrying",
                    code: failureCode ?? "CLEANUP_RETRYING")
            }
            try Self.validate(cleanup, identity: intent.identity)
            guard cleanup.done else {
                return retry(
                    intent, checkpoint: "cleanup-retrying",
                    vmState: cleanup.vmState ?? termination.vmState ?? fallbackVMState,
                    executionState: termination.executionState ?? executionState,
                    executionReason: termination.executionReason ?? executionReason,
                    cleanupState: cleanup.cleanupState,
                    infrastructure: "cleanup-retrying",
                    code: failureCode
                        ?? Self.code(cleanup.errorCode ?? "CLEANUP_RETRYING"))
            }
            guard cleanup.cleanupState == "done",
                  cleanup.vmState == nil || cleanup.vmState == .deleted else {
                throw ProductionJobComponentError.identityConflict
            }
            let infrastructure: String
            switch terminalState {
            case .succeeded: infrastructure = "completed"
            case .failed: infrastructure = "failed"
            case .cancelled: infrastructure = "cancelled"
            case .pending, .running: infrastructure = "termination-uncertain"
            }
            return .terminal(
                state: terminalState, checkpoint: "cleanup-complete",
                result: result(
                    intent, vmState: cleanup.vmState,
                    executionState: termination.executionState ?? executionState,
                    executionReason: termination.executionReason ?? executionReason,
                    cleanupState: cleanup.cleanupState,
                    infrastructure: infrastructure),
                errorCode: failureCode)
        } catch let failure as ProductionJobComponentError {
            switch failure {
            case .identityConflict:
                return retry(
                    intent, checkpoint: "termination-uncertain",
                    infrastructure: "termination-uncertain",
                    code: "JOB_IDENTITY_CONFLICT")
            case .definite(let code), .uncertain(let code), .refused(let code, _):
                return retry(
                    intent, checkpoint: "termination-uncertain",
                    infrastructure: "termination-uncertain", code: Self.code(code))
            }
        } catch {
            return retry(
                intent, checkpoint: "termination-uncertain",
                infrastructure: "termination-uncertain",
                code: "JOB_COMPONENT_UNCERTAIN")
        }
    }

    private func progress(
        _ accepted: JobIntentSnapshot, checkpoint: String,
        vmState: VMObservedState? = nil,
        executionState: ExecutionState? = nil,
        executionReason: ExecutionReason? = nil
    ) async throws {
        let current = try await store.jobIntent(operationID: accepted.identity.operationID)
        guard Self.rank(checkpoint) > Self.rank(current.checkpoint) else { return }
        _ = try await store.recordJobProgress(
            operationID: accepted.identity.operationID, checkpoint: checkpoint,
            resultJSON: try Self.encode(result(
                accepted, vmState: vmState, executionState: executionState,
                executionReason: executionReason, infrastructure: "running")),
            updatedAt: Self.timestamp(clock.now()))
    }

    private func retry(
        _ intent: JobIntentSnapshot, checkpoint: String,
        vmState: VMObservedState? = nil,
        executionState: ExecutionState? = nil,
        executionReason: ExecutionReason? = nil,
        cleanupState: String? = nil,
        infrastructure: String, code: String
    ) -> JobBackendOutcome {
        .retry(
            checkpoint: checkpoint,
            result: result(
                intent, vmState: vmState, executionState: executionState,
                executionReason: executionReason, cleanupState: cleanupState,
                infrastructure: infrastructure),
            errorCode: Self.code(code))
    }

    private func result(
        _ intent: JobIntentSnapshot, vmState: VMObservedState? = nil,
        executionState: ExecutionState? = nil,
        executionReason: ExecutionReason? = nil,
        cleanupState: String? = nil, infrastructure: String
    ) -> JobOperationResult {
        JobOperationResult(
            identity: intent.identity, vmState: vmState?.rawValue,
            executionState: executionState?.rawValue,
            executionReason: executionReason?.rawValue,
            cleanupState: cleanupState, infrastructureState: infrastructure)
    }

    private static func validate(
        _ artifacts: JobResolvedArtifacts, accepted: JobIntentSnapshot
    ) throws {
        let original = try ConfigurationParser.validateVMSpec(
            Data(accepted.canonicalSpecJSON.utf8)).spec
        let resolved = try ConfigurationParser.validateVMSpec(artifacts.canonicalSpec).spec
        guard original.mode == .job, resolved.mode == .job,
              original.name == resolved.name,
              original.image.kind == resolved.image.kind,
              original.image.reference == resolved.image.reference,
              original.image.platform == resolved.image.platform,
              original.image.digest == nil || original.image.digest == artifacts.imageDigest,
              resolved.image.digest == artifacts.imageDigest,
              original.runtime == nil
                || original.runtime?.bundleDigest == artifacts.runtimeDigest,
              resolved.runtime?.bundleDigest == artifacts.runtimeDigest,
              original.profile == nil || original.profile?.rawValue == artifacts.profileID,
              resolved.profile?.rawValue == artifacts.profileID,
              original.resources == nil || original.resources == resolved.resources,
              resolved.resources?.vcpus == artifacts.vcpus,
              resolved.resources?.memoryMiB == artifacts.memoryMiB,
              resolved.resources?.diskMiB == artifacts.diskMiB,
              original.process == resolved.process,
              original.network == resolved.network,
              original.shares == resolved.shares,
              original.volumes == resolved.volumes,
              original.secrets == resolved.secrets,
              original.labels == resolved.labels,
              !artifacts.preparedImageDigest.isEmpty,
              artifacts.preparedImageBytes >= 0,
              artifacts.expectedFilesystemDevice > 0 else {
            throw ProductionJobComponentError.identityConflict
        }
        let requestedVolumes = original.volumes.map {
            ($0.name, $0.destination, $0.readOnly)
        }
        let resolvedVolumes = artifacts.volumes.map {
            ($0.name, $0.destination, $0.readOnly)
        }
        guard requestedVolumes.elementsEqual(resolvedVolumes, by: ==),
              Set(artifacts.volumes.map(\.diskID)).count == artifacts.volumes.count,
              Set(artifacts.volumes.map(\.destination)).count == artifacts.volumes.count,
              artifacts.volumes.allSatisfy({
                  !$0.diskID.isEmpty && !$0.name.isEmpty && !$0.fileIdentity.isEmpty
                      && $0.capacityBytes >= 128 * 1_048_576
                      && $0.capacityBytes % 4096 == 0
              }) else {
            throw ProductionJobComponentError.identityConflict
        }
        let (minimumBytes, overflow) = Int64(artifacts.diskMiB)
            .multipliedReportingOverflow(by: 1_048_576)
        guard !overflow, artifacts.writableDiskBytes >= minimumBytes,
              artifacts.writableDiskBytes % 4096 == 0 else {
            throw ProductionJobComponentError.identityConflict
        }
        switch artifacts.profileID {
        case VMConfigurationProfile.lean.rawValue:
            guard artifacts.writableTemplate == nil else {
                throw ProductionJobComponentError.identityConflict
            }
        case VMConfigurationProfile.full.rawValue:
            guard let template = artifacts.writableTemplate,
                  template.digest == artifacts.preparedImageDigest,
                  template.identity.device > 0,
                  template.identity.sizeBytes == artifacts.writableDiskBytes else {
                throw ProductionJobComponentError.identityConflict
            }
        default:
            throw ProductionJobComponentError.identityConflict
        }
    }

    private static func validate(_ vm: VMSnapshot, identity: JobIdentity) throws {
        guard vm.id == identity.vmID, vm.mode == .job,
              vm.cleanupPolicy == .remove, vm.observedState != .deleted else {
            throw ProductionJobComponentError.identityConflict
        }
    }

    private static func validate(
        _ disk: DiskSnapshot, identity: JobIdentity, capacityBytes: Int64
    ) throws {
        guard disk.id == identity.writableDiskID,
              disk.kind == .writable, disk.vmID == identity.vmID,
              disk.capacityBytes == capacityBytes, disk.state == .ready else {
            throw ProductionJobComponentError.identityConflict
        }
    }

    private static func validate(
        _ execution: JobExecutionObservation, identity: JobIdentity
    ) throws {
        guard execution.vmID == identity.vmID,
              execution.runID == identity.runID,
              execution.startOperationID == identity.startOperationID,
              execution.executionID == identity.executionID,
              execution.executionOperationID == identity.executionOperationID else {
            throw ProductionJobComponentError.identityConflict
        }
    }

    private static func validate(
        _ termination: JobTerminationObservation, identity: JobIdentity
    ) throws {
        guard termination.vmID == identity.vmID,
              termination.runID == identity.runID else {
            throw ProductionJobComponentError.identityConflict
        }
    }

    private static func validate(
        _ cleanup: JobCleanupObservation, identity: JobIdentity
    ) throws {
        guard cleanup.vmID == identity.vmID else {
            throw ProductionJobComponentError.identityConflict
        }
    }

    private static func rank(_ checkpoint: String) -> Int {
        switch checkpoint {
        case "accepted": 0
        case "artifacts-ready": 10
        case "preparation-admitted": 20
        case "vm-created": 30
        case "storage-ready": 40
        case "execution-active": 50
        case "termination-uncertain": 55
        case "termination-confirmed": 60
        case "cleanup-retrying": 65
        case "cleanup-complete": 70
        default: -1
        }
    }

    private static func code(_ value: String) -> String {
        guard !value.isEmpty, value.utf8.count <= 64,
              value.utf8.allSatisfy({
                  ($0 >= 65 && $0 <= 90) || ($0 >= 48 && $0 <= 57) || $0 == 95
              }) else { return "JOB_COMPONENT_FAILED" }
        return value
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
