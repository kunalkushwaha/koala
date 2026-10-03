import CryptoKit
import Darwin
import Foundation
import KoalaConfiguration
import KoalaCore
import KoalaImage
import KoalaManager
import KoalaResources
import KoalaRuntime
import KoalaRuntimeBundle
import KoalaStorage

public protocol ProductionJobArtifactResolving: Sendable {
    func resolve(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts
}

public actor OCIProductionJobArtifactResolver: ProductionJobArtifactResolving {
    private let state: StateStore
    private let images: ImagePullService
    private let bundles: RuntimeBundleStore
    private let defaultRuntimeDigests: [String: String]
    private let expectedFilesystemDevice: UInt64

    public init(
        state: StateStore, images: ImagePullService, bundles: RuntimeBundleStore,
        defaultRuntimeDigests: [String: String], storageRoot: URL
    ) throws {
        var status = stat()
        guard lstat(storageRoot.standardizedFileURL.path, &status) == 0,
              (status.st_mode & S_IFMT) == S_IFDIR,
              status.st_uid == geteuid(), !defaultRuntimeDigests.isEmpty else {
            throw ProductionJobComponentError.definite("JOB_CONFIGURATION_INVALID")
        }
        self.state = state; self.images = images; self.bundles = bundles
        self.defaultRuntimeDigests = defaultRuntimeDigests
        self.expectedFilesystemDevice = UInt64(status.st_dev)
    }

    public func resolve(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts {
        let accepted = try ConfigurationParser.validateVMSpec(
            Data(intent.canonicalSpecJSON.utf8))
        let spec = accepted.spec
        guard spec.mode == .job else {
            throw ProductionJobComponentError.identityConflict
        }
        try Self.validateMountSupport(spec)
        guard spec.image.kind == .oci, spec.profile == .lean,
              let resources = spec.resources else {
            throw ProductionJobComponentError.definite("IMAGE_INCOMPATIBLE")
        }
        let image: ResolvedImage
        do {
            image = try await images.pull(
                reference: spec.image.reference,
                operationID: intent.identity.operationID)
        } catch {
            throw ProductionJobComponentError.definite("IMAGE_PREPARATION_FAILED")
        }
        guard image.platform == "linux/arm64",
              spec.image.digest == nil || spec.image.digest == image.manifestDigest,
              let prepared = image.prepared else {
            throw ProductionJobComponentError.definite("IMAGE_INCOMPATIBLE")
        }

        let runtimeDigest = spec.runtime?.bundleDigest
            ?? defaultRuntimeDigests[VMConfigurationProfile.lean.rawValue]
        guard let runtimeDigest else {
            throw ProductionJobComponentError.definite("RUNTIME_NOT_FOUND")
        }
        do {
            let bundle = try bundles.verify(digest: runtimeDigest)
            guard bundle.manifest.runtimeDigest == runtimeDigest,
                  bundle.manifest.platform == "linux/arm64",
                  bundle.manifest.profileFamily == .lean,
                  try await state.artifact(digest: runtimeDigest).kind == "runtime-bundle" else {
                throw ProductionJobComponentError.definite("RUNTIME_INCOMPATIBLE")
            }
        } catch let error as ProductionJobComponentError { throw error }
        catch { throw ProductionJobComponentError.definite("RUNTIME_NOT_FOUND") }

        let canonical = try Self.resolvedSpec(
            accepted.canonicalData, imageDigest: image.manifestDigest,
            runtimeDigest: runtimeDigest)
        return JobResolvedArtifacts(
            canonicalSpec: canonical, imageDigest: image.manifestDigest,
            preparedImageDigest: prepared.artifactDigest,
            runtimeDigest: runtimeDigest, profileID: "lean",
            vcpus: resources.vcpus, memoryMiB: resources.memoryMiB,
            diskMiB: resources.diskMiB,
            preparedImageBytes: prepared.allocatedBytes,
            expectedFilesystemDevice: expectedFilesystemDevice)
    }

    static func validateMountSupport(_ spec: KoalaVMSpec) throws {
        guard spec.shares.isEmpty else {
            throw ProductionJobComponentError.definite("JOB_SHARES_UNAVAILABLE")
        }
        guard spec.volumes.isEmpty else {
            throw ProductionJobComponentError.definite("JOB_VOLUMES_UNAVAILABLE")
        }
        guard spec.secrets.isEmpty else {
            throw ProductionJobComponentError.definite("JOB_SECRETS_UNAVAILABLE")
        }
    }

    private static func resolvedSpec(
        _ data: Data, imageDigest: String, runtimeDigest: String
    ) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var image = root["image"] as? [String: Any] else {
            throw ProductionJobComponentError.identityConflict
        }
        image["digest"] = imageDigest
        root["image"] = image
        root["runtime"] = ["bundleDigest": runtimeDigest]
        let encoded = try JSONSerialization.data(
            withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes])
        return try ConfigurationParser.validateVMSpec(encoded).canonicalData
    }
}

public actor LocalProductionJobComponents: ProductionJobComponents {
    private let state: StateStore
    private let artifacts: any ProductionJobArtifactResolving
    private let admission: ResourceAdmissionController
    private let storage: DiskStorageService
    private let lifecycle: LifecycleManager
    private let cleanup: JobCleanupCoordinator
    private let budget: ResourceBudget

    public init(
        state: StateStore, artifacts: any ProductionJobArtifactResolving,
        admission: ResourceAdmissionController, storage: DiskStorageService,
        lifecycle: LifecycleManager, cleanup: JobCleanupCoordinator,
        budget: ResourceBudget = .production
    ) {
        self.state = state; self.artifacts = artifacts
        self.admission = admission; self.storage = storage
        self.lifecycle = lifecycle; self.cleanup = cleanup; self.budget = budget
    }

    public func resolveArtifacts(
        _ intent: JobIntentSnapshot
    ) async throws -> JobResolvedArtifacts {
        try await artifacts.resolve(intent)
    }

    public func admitPreparation(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws {
        do {
            _ = try await admission.reservePreparation(
                id: "job-preparation-\(intent.identity.operationID)",
                vmID: nil,
                operationID: intent.identity.operationID,
                bytes: artifacts.preparedImageBytes,
                expectedFilesystemDevice: artifacts.expectedFilesystemDevice)
        } catch let error as ResourceAdmissionError {
            switch error {
            case .cancelled:
                throw CancellationError()
            default:
                throw ProductionJobComponentError.definite("RESOURCE_ADMISSION_FAILED")
            }
        }
    }

    public func ensureVM(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws -> VMSnapshot {
        let vm: VMSnapshot
        if let existing = try await existingVM(id: intent.identity.vmID) {
            let spec = try await state.currentSpec(vmID: existing.id)
            guard spec.generation == 1,
                  spec.normalizedJSON == String(decoding: artifacts.canonicalSpec, as: UTF8.self),
                  spec.imageDigest == artifacts.imageDigest,
                  spec.runtimeDigest == artifacts.runtimeDigest,
                  spec.profileID == artifacts.profileID else {
                throw ProductionJobComponentError.identityConflict
            }
            vm = existing
        } else {
            let parsed = try ConfigurationParser.validateVMSpec(
                artifacts.canonicalSpec).spec
            vm = try await state.createVM(VMCreation(
                id: intent.identity.vmID, name: parsed.name, mode: .job,
                cleanupPolicy: .remove, normalizedSpec: artifacts.canonicalSpec,
                imageDigest: artifacts.imageDigest,
                runtimeDigest: artifacts.runtimeDigest,
                profileID: artifacts.profileID,
                operationID: intent.identity.createOperationID,
                createdAt: timestamp()))
        }
        try await Self.transferPreparedImageOwnership(
            state: state, intent: intent, artifacts: artifacts)
        return vm
    }

    public func ensureStorage(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot
    ) async throws -> DiskSnapshot {
        let bytes = try Self.bytes(mib: artifacts.diskMiB)
        do {
            let disk = try await storage.createWritableDisk(
                id: intent.identity.writableDiskID, vmID: intent.identity.vmID,
                capacityBytes: bytes,
                operationID: intent.identity.createOperationID).disk
            let current = try await state.vm(id: vm.id)
            if current.observedState == .creating {
                _ = try await state.completeCreation(
                    vmID: current.id,
                    operationID: intent.identity.createOperationID,
                    completedAt: timestamp())
            }
            _ = try await state.releaseOperationReservations(
                operationID: intent.identity.operationID,
                releasedAt: timestamp())
            return disk
        } catch StorageError.identityMismatch, StorageError.unsafePath {
            throw ProductionJobComponentError.identityConflict
        } catch StorageError.hostSpaceExhausted {
            throw ProductionJobComponentError.definite("STORAGE_SPACE_EXHAUSTED")
        } catch {
            throw ProductionJobComponentError.definite("STORAGE_PREPARATION_FAILED")
        }
    }

    public func startOrObserve(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot, writableDisk: DiskSnapshot
    ) async throws -> JobExecutionObservation {
        if try await existingRun(id: intent.identity.runID) == nil {
            let profile: ResourceProfile = artifacts.profileID == "full" ? .full : .lean
            let request = RunCreation(
                id: intent.identity.runID, vmID: intent.identity.vmID,
                operationID: intent.identity.startOperationID,
                ownerInstanceID: Self.stableUUID("worker:\(intent.identity.runID)"),
                createdAt: timestamp(), leases: [
                    RunLease(
                        id: "run-disk-\(intent.identity.runID)",
                        diskID: writableDisk.id),
                ], reservations: [
                    RunReservation(
                        id: "run-memory-\(intent.identity.runID)",
                        kind: .guestMemory,
                        bytes: try Self.bytes(mib: artifacts.memoryMiB)),
                    RunReservation(
                        id: "run-overhead-\(intent.identity.runID)",
                        kind: .hostOverhead, bytes: budget.overhead(for: profile)),
                    RunReservation(
                        id: "run-growth-\(intent.identity.runID)",
                        kind: .diskGrowth, bytes: budget.growth(for: .job)),
                ])
            do {
                _ = try await lifecycle.start(ManagerStartRequest(
                    run: request,
                    expectedFilesystemDevice: artifacts.expectedFilesystemDevice))
            } catch let error as ResourceAdmissionError {
                switch error {
                case .cancelled: throw CancellationError()
                default:
                    throw ProductionJobComponentError.definite("RESOURCE_ADMISSION_FAILED")
                }
            }
        }
        return try await executionObservation(intent)
    }

    public func requestCancellation(_ intent: JobIntentSnapshot) async throws {
        guard let run = try await existingRun(id: intent.identity.runID),
              run.terminationConfirmedAt == nil else { return }
        _ = try await lifecycle.stop(ManagerStopRequest(
            vmID: intent.identity.vmID, runID: run.id,
            operationID: Self.stableUUID("job-cancel:\(intent.identity.operationID)"),
            kind: "stop"))
    }

    public func ensureTermination(
        _ intent: JobIntentSnapshot, cause: JobTerminationCause
    ) async throws -> JobTerminationObservation {
        guard let vm = try await existingVM(id: intent.identity.vmID) else {
            return JobTerminationObservation(
                identity: intent.identity, confirmed: true, vmState: nil,
                executionState: nil, executionReason: nil)
        }
        if let run = try await existingRun(id: intent.identity.runID) {
            if run.terminationConfirmedAt == nil {
                let stopped = try await lifecycle.stop(ManagerStopRequest(
                    vmID: vm.id, runID: run.id,
                    operationID: Self.stableUUID(
                        "job-termination:\(intent.identity.operationID)"),
                    kind: "stop"))
                if stopped.observedState == .terminationUnknown {
                    return JobTerminationObservation(
                        identity: intent.identity, confirmed: false,
                        vmState: stopped.observedState, executionState: nil,
                        executionReason: nil)
                }
            }
            let current = try await state.run(id: run.id)
            let execution = try await existingExecution(
                id: intent.identity.executionID)
            return JobTerminationObservation(
                identity: intent.identity,
                confirmed: current.terminationConfirmedAt != nil,
                vmState: try await state.vm(id: vm.id).observedState,
                executionState: execution?.state,
                executionReason: cause == .cancellation ? .cancelled : execution?.reason)
        }
        switch vm.observedState {
        case .creating:
            switch cause {
            case .cancellation:
                _ = try await state.cancelCreation(
                    vmID: vm.id, operationID: intent.identity.createOperationID,
                    completedAt: timestamp())
            case .infrastructureFailure(let code):
                _ = try await state.failCreation(
                    vmID: vm.id, operationID: intent.identity.createOperationID,
                    errorCode: code, completedAt: timestamp())
            case .workload:
                throw ProductionJobComponentError.identityConflict
            }
        case .stopped:
            _ = try await state.beginVMDeletion(LifecycleOperationRequest(
                id: Self.stableUUID("job-remove:\(intent.identity.operationID)"),
                vmID: vm.id, kind: "remove", createdAt: timestamp()))
        case .deleting, .deleted: break
        case .starting, .running, .degraded, .stopping, .terminationUnknown, .failed:
            throw ProductionJobComponentError.uncertain("TERMINATION_UNCERTAIN")
        }
        return JobTerminationObservation(
            identity: intent.identity, confirmed: true,
            vmState: try await state.vm(id: vm.id).observedState,
            executionState: nil,
            executionReason: cause == .cancellation ? .cancelled : nil)
    }

    public func ensureCleanup(
        _ intent: JobIntentSnapshot,
        termination: JobTerminationObservation
    ) async throws -> JobCleanupObservation {
        guard let vm = try await existingVM(id: intent.identity.vmID) else {
            try await Self.releaseOuterOwnership(
                state: state, intent: intent, releasedAt: timestamp())
            return JobCleanupObservation(
                vmID: intent.identity.vmID, done: true,
                vmState: nil, cleanupState: "done")
        }
        if vm.observedState == .deleted, vm.cleanupState == "done" {
            try await Self.releaseOuterOwnership(
                state: state, intent: intent, releasedAt: timestamp())
            return JobCleanupObservation(
                vmID: vm.id, done: true, vmState: .deleted,
                cleanupState: "done")
        }
        await cleanup.notifyCleanup(vmID: vm.id)
        let current = try await state.vm(id: vm.id)
        if current.observedState == .deleted, current.cleanupState == "done" {
            try await Self.releaseOuterOwnership(
                state: state, intent: intent, releasedAt: timestamp())
        }
        return JobCleanupObservation(
            vmID: current.id,
            done: current.observedState == .deleted && current.cleanupState == "done",
            vmState: current.observedState,
            cleanupState: current.cleanupState,
            errorCode: current.cleanupState == "done" ? nil : "CLEANUP_RETRYING")
    }

    static func transferPreparedImageOwnership(
        state: StateStore, intent: JobIntentSnapshot,
        artifacts: JobResolvedArtifacts
    ) async throws {
        try await state.addArtifactReference(
            digest: artifacts.preparedImageDigest, ownerKind: .vmSpec,
            ownerID: "\(intent.identity.vmID):1")
        _ = try await state.removeArtifactReference(
            digest: artifacts.preparedImageDigest, ownerKind: .operation,
            ownerID: intent.identity.operationID)
    }

    static func releaseOuterOwnership(
        state: StateStore, intent: JobIntentSnapshot, releasedAt: String
    ) async throws {
        _ = try await state.releaseOperationReservations(
            operationID: intent.identity.operationID, releasedAt: releasedAt)
        _ = try await state.removeArtifactReferences(
            ownerKind: .operation, ownerID: intent.identity.operationID)
    }

    private func existingVM(id: String) async throws -> VMSnapshot? {
        do { return try await state.vm(id: id) }
        catch StateStoreError.notFound { return nil }
    }

    private func existingRun(id: String) async throws -> RunSnapshot? {
        do { return try await state.run(id: id) }
        catch StateStoreError.notFound { return nil }
    }

    private func existingExecution(id: String) async throws -> ExecutionSnapshot? {
        do { return try await state.execution(id: id) }
        catch StateStoreError.notFound { return nil }
    }

    private func executionObservation(
        _ intent: JobIntentSnapshot
    ) async throws -> JobExecutionObservation {
        let vm = try await state.vm(id: intent.identity.vmID)
        let run = try await state.run(id: intent.identity.runID)
        let execution = try await existingExecution(id: intent.identity.executionID)
        let phase: JobExecutionPhase
        if vm.observedState == .terminationUnknown {
            phase = .terminationUncertain
        } else if execution?.reason == .startFailed
                    || (execution == nil && vm.observedState == .failed) {
            phase = .startFailed
        } else if let execution,
                  [.completed, .failed].contains(execution.state) {
            phase = .terminal
        } else if run.terminationConfirmedAt != nil {
            phase = .terminationUncertain
        } else {
            phase = .active
        }
        return JobExecutionObservation(
            identity: intent.identity, vmState: vm.observedState,
            executionState: execution?.state,
            executionReason: execution?.reason, phase: phase)
    }

    private static func bytes(mib: Int) throws -> Int64 {
        let (value, overflow) = Int64(mib).multipliedReportingOverflow(by: 1_048_576)
        guard !overflow else { throw ProductionJobComponentError.identityConflict }
        return value
    }

    private static func stableUUID(_ input: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
    }

    private func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
