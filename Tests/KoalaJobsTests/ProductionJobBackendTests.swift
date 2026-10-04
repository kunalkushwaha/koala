import CryptoKit
import Foundation
import KoalaConfiguration
@_spi(Testing) import KoalaCore
@_spi(Testing) @testable import KoalaJobs
import Testing

private let backendObserved = "2027-01-20T08:00:00.000Z"

private enum BackendStage: String, Sendable {
    case resolve, admit, vm, storage, execution, termination, cleanup, cancel
}

private struct BackendCounts: Sendable {
    var calls: [BackendStage: Int] = [:]
    var effects: [BackendStage: Int] = [:]
}

private actor ScriptedProductionComponents: ProductionJobComponents {
    let store: StateStore
    let artifacts: JobResolvedArtifacts
    var phase: JobExecutionPhase
    var reason: ExecutionReason?
    var terminationConfirmed: Bool
    var cleanupDone: Bool
    var failureStage: BackendStage?
    var failure: ProductionJobComponentError?
    private var counts = BackendCounts()
    private var completedEffects = Set<BackendStage>()

    init(
        store: StateStore, artifacts: JobResolvedArtifacts,
        phase: JobExecutionPhase = .terminal, reason: ExecutionReason? = .exited,
        terminationConfirmed: Bool = true, cleanupDone: Bool = true,
        failureStage: BackendStage? = nil,
        failure: ProductionJobComponentError? = nil
    ) {
        self.store = store; self.artifacts = artifacts; self.phase = phase
        self.reason = reason; self.terminationConfirmed = terminationConfirmed
        self.cleanupDone = cleanupDone; self.failureStage = failureStage
        self.failure = failure
    }

    func snapshot() -> BackendCounts { counts }
    func setCleanupDone(_ value: Bool) { cleanupDone = value }
    func setTerminationConfirmed(_ value: Bool) { terminationConfirmed = value }

    func resolveArtifacts(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts {
        try call(.resolve); return artifacts
    }

    func admitPreparation(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws { try call(.admit) }

    func ensureVM(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws -> VMSnapshot {
        try call(.vm)
        if let existing = try? await store.vm(id: intent.identity.vmID) { return existing }
        effect(.vm)
        return try await store.createVM(VMCreation(
            id: intent.identity.vmID, name: "backend-job", mode: .job,
            cleanupPolicy: .remove, normalizedSpec: artifacts.canonicalSpec,
            imageDigest: artifacts.imageDigest,
            runtimeDigest: artifacts.runtimeDigest,
            profileID: artifacts.profileID,
            operationID: intent.identity.createOperationID,
            createdAt: backendObserved))
    }

    func ensureStorage(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot
    ) async throws -> DiskSnapshot {
        try call(.storage)
        if let existing = try? await store.disk(id: intent.identity.writableDiskID) {
            if vm.observedState == .creating {
                _ = try await store.completeCreation(
                    vmID: vm.id, operationID: intent.identity.createOperationID,
                    completedAt: backendObserved)
            }
            return existing
        }
        effect(.storage)
        let capacity = Int64(artifacts.diskMiB) * 1_048_576
        try await store.createDisk(DiskCreation(
            id: intent.identity.writableDiskID, kind: .writable,
            vmID: intent.identity.vmID,
            relativePath: "vms/\(intent.identity.vmID)/writable.ext4",
            fileIdentity: "fixture-file", capacityBytes: capacity))
        _ = try await store.completeCreation(
            vmID: vm.id, operationID: intent.identity.createOperationID,
            completedAt: backendObserved)
        return try await store.disk(id: intent.identity.writableDiskID)
    }

    func startOrObserve(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot, writableDisk: DiskSnapshot
    ) async throws -> JobExecutionObservation {
        try call(.execution)
        if (try? await store.run(id: intent.identity.runID)) == nil {
            effect(.execution)
            _ = try await store.beginRun(RunCreation(
                id: intent.identity.runID, vmID: intent.identity.vmID,
                operationID: intent.identity.startOperationID,
                ownerInstanceID: "worker-\(intent.identity.runID)",
                createdAt: backendObserved, leases: [], reservations: []))
        }
        let request = Data("{\"argv\":[\"/bin/true\"]}".utf8)
        let digest = SHA256.hash(data: request).map { String(format: "%02x", $0) }.joined()
        if (try? await store.execution(id: intent.identity.executionID)) == nil {
            _ = try await store.beginExecution(ExecutionAcceptance(
                id: intent.identity.executionID, vmID: intent.identity.vmID,
                runID: intent.identity.runID,
                operationID: intent.identity.executionOperationID,
                kind: .primary, canonicalRequest: request,
                requestDigest: digest, createdAt: backendObserved,
                readyGuestChannel: true))
        }
        var execution = try await store.execution(id: intent.identity.executionID)
        if execution.state == .pending {
            switch phase {
            case .active:
                execution = try await store.markExecutionRunning(
                    id: execution.id, requestDigest: digest,
                    observedAt: backendObserved)
            case .terminal:
                if reason != .lost {
                    execution = try await store.finishExecution(
                        id: execution.id, requestDigest: digest,
                        evidence: ExecutionResultEvidence(
                            reason: reason ?? .exited,
                            exitCode: reason == .exited ? 7 : nil,
                            signal: reason == .signaled ? 15 : nil,
                            observedAt: backendObserved))
                }
            case .startFailed:
                execution = try await store.finishExecution(
                    id: execution.id, requestDigest: digest,
                    evidence: ExecutionResultEvidence(
                        reason: .startFailed, observedAt: backendObserved))
            case .terminationUncertain: break
            }
        }
        return JobExecutionObservation(
            identity: intent.identity,
            vmState: phase == .terminationUncertain ? .terminationUnknown : .running,
            executionState: execution.state,
            executionReason: execution.reason ?? reason, phase: phase)
    }

    func requestCancellation(_ intent: JobIntentSnapshot) async throws {
        try call(.cancel); effect(.cancel)
    }

    func ensureTermination(
        _ intent: JobIntentSnapshot, cause: JobTerminationCause
    ) async throws -> JobTerminationObservation {
        try call(.termination)
        guard terminationConfirmed else {
            return JobTerminationObservation(
                identity: intent.identity, confirmed: false,
                vmState: .terminationUnknown, executionState: nil,
                executionReason: nil)
        }
        let run = try? await store.run(id: intent.identity.runID)
        if let run, run.terminationConfirmedAt == nil {
            effect(.termination)
            let failed: String?
            if case .infrastructureFailure(let code) = cause { failed = code }
            else { failed = nil }
            _ = try await store.confirmLifecycleTermination(
                runID: run.id, ownerInstanceID: run.ownerInstanceID,
                at: backendObserved, evidence: Data("{\"source\":\"fixture\"}".utf8),
                operationID: intent.identity.startOperationID,
                disposition: failed == nil ? .stopped : .failed,
                failureCode: failed)
        } else if run == nil,
                  let vm = try? await store.vm(id: intent.identity.vmID),
                  vm.observedState == .creating {
            effect(.termination)
            let code: String
            if case .infrastructureFailure(let value) = cause {
                code = value
            } else {
                code = "CREATION_CANCELLED"
            }
            _ = try await store.failCreation(
                vmID: vm.id, operationID: intent.identity.createOperationID,
                errorCode: code, completedAt: backendObserved)
        }
        let execution = try? await store.execution(id: intent.identity.executionID)
        return JobTerminationObservation(
            identity: intent.identity, confirmed: true,
            vmState: run == nil ? nil : .deleting,
            executionState: execution?.state,
            executionReason: cause == .cancellation ? .cancelled : execution?.reason)
    }

    func ensureCleanup(
        _ intent: JobIntentSnapshot,
        termination: JobTerminationObservation
    ) async throws -> JobCleanupObservation {
        try call(.cleanup)
        guard cleanupDone else {
            return JobCleanupObservation(
                vmID: intent.identity.vmID, done: false,
                vmState: termination.vmState, cleanupState: "removing",
                errorCode: "STORAGE_BUSY")
        }
        guard let vm = try? await store.vm(id: intent.identity.vmID) else {
            return JobCleanupObservation(
                vmID: intent.identity.vmID, done: true,
                vmState: nil, cleanupState: "done")
        }
        if vm.observedState != .deleted {
            effect(.cleanup)
            let removal = "remove-\(intent.identity.vmID)"
            _ = try await store.beginVMDeletion(LifecycleOperationRequest(
                id: removal, vmID: vm.id, kind: "remove",
                createdAt: backendObserved))
            _ = try await store.releaseOperationReservationsForCleanup(
                vmID: vm.id, releasedAt: backendObserved)
            try await store.recordCleanupCheckpoint(
                vmID: vm.id, checkpoint: "operation-reservations-released")
            _ = try await store.detachVolumeAttachmentsForCleanup(vmID: vm.id)
            try await store.recordCleanupCheckpoint(
                vmID: vm.id, checkpoint: "attachments-detached")
            if let disk = try? await store.disk(id: intent.identity.writableDiskID),
               disk.state == .ready {
                _ = try await store.beginWritableDiskDeletion(
                    id: disk.id, operationID: removal,
                    ownerInstanceID: store.managerID, createdAt: backendObserved)
                _ = try await store.finishDiskDeletion(
                    id: disk.id, completedAt: backendObserved)
            }
            try await store.recordCleanupCheckpoint(
                vmID: vm.id, checkpoint: "writable-disks-deleted")
            _ = try await store.finishVMDeletion(
                vmID: vm.id, operationID: removal,
                completedAt: backendObserved)
        }
        return JobCleanupObservation(
            vmID: intent.identity.vmID, done: true,
            vmState: .deleted, cleanupState: "done")
    }

    private func call(_ stage: BackendStage) throws {
        counts.calls[stage, default: 0] += 1
        if failureStage == stage { throw failure ?? .definite("STAGE_FAILED") }
    }

    private func effect(_ stage: BackendStage) {
        if completedEffects.insert(stage).inserted {
            counts.effects[stage, default: 0] += 1
        }
    }
}

private struct BackendFixture {
    let root: URL
    let store: StateStore
    let identity: JobIdentity
    let artifacts: JobResolvedArtifacts

    static func make() async throws -> BackendFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w03c2b-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try StateStore(root: root.appendingPathComponent("state"))
        func id() -> String { UUID().uuidString.lowercased() }
        let identity = JobIdentity(
            operationID: id(), vmID: id(), runID: id(), createOperationID: id(),
            startOperationID: id(), executionID: id(), executionOperationID: id(),
            writableDiskID: id())
        let accepted = try ConfigurationParser.validateVMSpec(Data("""
        {"name":"backend-job","mode":"job","image":{"kind":"oci",
        "reference":"alpine","platform":"linux/arm64"},
        "process":{"entrypoint":["/bin/true"]}}
        """.utf8))
        let image = "sha256:" + String(repeating: "a", count: 64)
        let runtime = "sha256:" + String(repeating: "b", count: 64)
        let resolved = try ConfigurationParser.validateVMSpec(Data("""
        {"name":"backend-job","mode":"job","profile":"lean",
        "image":{"kind":"oci","reference":"alpine","platform":"linux/arm64",
        "digest":"\(image)"},"runtime":{"bundleDigest":"\(runtime)"},
        "resources":{"vcpus":1,"memoryMiB":256,"diskMiB":1024},
        "process":{"entrypoint":["/bin/true"]}}
        """.utf8))
        _ = try await store.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: accepted.canonicalData,
            requestDigest: "backend-request", resultJSON: Data("{}".utf8),
            createdAt: backendObserved))
        return BackendFixture(
            root: root, store: store, identity: identity,
            artifacts: JobResolvedArtifacts(
                canonicalSpec: resolved.canonicalData, imageDigest: image,
                preparedImageDigest: "sha256:" + String(repeating: "d", count: 64),
                runtimeDigest: runtime, profileID: "lean", vcpus: 1,
                memoryMiB: 256, diskMiB: 1024,
                preparedImageBytes: 4096, expectedFilesystemDevice: 1))
    }

    func intent() async throws -> JobIntentSnapshot {
        try await store.jobIntent(operationID: identity.operationID)
    }
}

@Test func productionBackendCompletesOnlyAfterTerminationAndCleanup() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let components = ScriptedProductionComponents(
        store: fixture.store, artifacts: fixture.artifacts)
    let outcome = await ProductionJobBackend(
        store: fixture.store, components: components).run(try await fixture.intent())
    guard case .terminal(let state, let checkpoint, let result, let error) = outcome else {
        Issue.record("expected terminal result"); return
    }
    #expect(state == .succeeded && checkpoint == "cleanup-complete" && error == nil)
    #expect(result.infrastructureState == "completed")
    #expect(result.vmId == fixture.identity.vmID)
    #expect(result.executionId == fixture.identity.executionID)
    #expect(result.vmState == VMObservedState.deleted.rawValue)
    #expect(result.executionReason == ExecutionReason.exited.rawValue)
    #expect(try await fixture.store.vm(id: fixture.identity.vmID).observedState == .deleted)
    #expect(try await fixture.store.cleanupIntent(vmID: fixture.identity.vmID)?.state == "done")
    let counts = await components.snapshot()
    #expect(counts.effects[.vm] == 1 && counts.effects[.storage] == 1)
    #expect(counts.effects[.execution] == 1 && counts.effects[.cleanup] == 1)
}

@Test func productionBackendCompletesOuterCoordinatorOperation() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let components = ScriptedProductionComponents(
        store: fixture.store, artifacts: fixture.artifacts)
    let backend = ProductionJobBackend(store: fixture.store, components: components)
    let coordinator = JobOrchestrationCoordinator(
        store: fixture.store, backend: backend)

    await coordinator.schedule(operationID: fixture.identity.operationID)
    await coordinator.waitUntilIdle()

    let operation = try await fixture.store.operation(id: fixture.identity.operationID)
    let intent = try await fixture.intent()
    #expect(operation.state == .succeeded)
    #expect(intent.state == "done")
    #expect(intent.checkpoint == "cleanup-complete")
    #expect(intent.attemptCount == 0)
    let result = try #require(operation.resultJSON)
    let decoded = try JSONDecoder().decode(
        JobOperationResult.self, from: Data(result.utf8))
    #expect(decoded.infrastructureState == "completed")
    #expect(decoded.vmId == fixture.identity.vmID)
    #expect(decoded.runId == fixture.identity.runID)
    #expect(decoded.executionId == fixture.identity.executionID)
}

@Test func productionBackendReplaysActiveStageWithoutDuplicateEffects() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let components = ScriptedProductionComponents(
        store: fixture.store, artifacts: fixture.artifacts,
        phase: .active, reason: nil)
    let first = await ProductionJobBackend(
        store: fixture.store, components: components).run(try await fixture.intent())
    guard case .retry(let checkpoint, let result, let code) = first else {
        Issue.record("expected active retry"); return
    }
    #expect(checkpoint == "execution-active" && code == "JOB_RUNNING")
    #expect(result.infrastructureState == "running")
    let replacement = ProductionJobBackend(store: fixture.store, components: components)
    _ = await replacement.run(try await fixture.intent())
    let counts = await components.snapshot()
    #expect(counts.calls[.vm] == 2 && counts.calls[.storage] == 2)
    #expect(counts.effects[.vm] == 1 && counts.effects[.storage] == 1)
    #expect(counts.effects[.execution] == 1)
    #expect(try await fixture.store.jobIntent(
        operationID: fixture.identity.operationID).checkpoint == "execution-active")
}

@Test func productionBackendResumesCleanupWithoutRepeatingEarlierStages() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let components = ScriptedProductionComponents(
        store: fixture.store, artifacts: fixture.artifacts,
        cleanupDone: false)
    let backend = ProductionJobBackend(store: fixture.store, components: components)

    let first = await backend.run(try await fixture.intent())
    guard case .retry(let checkpoint, _, _) = first else {
        Issue.record("expected cleanup retry"); return
    }
    #expect(checkpoint == "cleanup-retrying")
    _ = try await fixture.store.recordJobRetry(
        operationID: fixture.identity.operationID,
        checkpoint: "cleanup-retrying",
        retryAfter: "2027-01-20T08:00:01.000Z",
        errorCode: "CLEANUP_RETRYING",
        resultJSON: Data("{\"infrastructureState\":\"cleanup-retrying\"}".utf8),
        updatedAt: backendObserved)
    let before = await components.snapshot()
    await components.setCleanupDone(true)

    let second = await ProductionJobBackend(
        store: fixture.store, components: components).run(
            try await fixture.intent())
    guard case .terminal(let state, let finalCheckpoint, _, _) = second else {
        Issue.record("expected cleanup completion"); return
    }
    #expect(state == .succeeded && finalCheckpoint == "cleanup-complete")
    let after = await components.snapshot()
    #expect(after.calls[.resolve] == before.calls[.resolve])
    #expect(after.calls[.admit] == before.calls[.admit])
    #expect(after.calls[.vm] == before.calls[.vm])
    #expect(after.calls[.storage] == before.calls[.storage])
    #expect(after.calls[.execution] == before.calls[.execution])
    #expect(after.calls[.cleanup] == (before.calls[.cleanup] ?? 0) + 1)
}

@Test func productionBackendFailsNonWorkloadTerminalExecutionReasons() async throws {
    let cases: [(ExecutionReason, String)] = [
        (.timedOut, "EXECUTION_TIMED_OUT"),
        (.lost, "EXECUTION_LOST"),
        (.cancelled, "EXECUTION_CANCELLED"),
        (.startFailed, "EXEC_START_FAILED"),
    ]
    for (reason, expectedCode) in cases {
        let fixture = try await BackendFixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let components = ScriptedProductionComponents(
            store: fixture.store, artifacts: fixture.artifacts,
            phase: reason == .startFailed ? .startFailed : .terminal,
            reason: reason)
        let outcome = await ProductionJobBackend(
            store: fixture.store, components: components).run(
                try await fixture.intent())
        guard case .terminal(let state, _, let result, let code) = outcome else {
            Issue.record("expected failed terminal result for \(reason.rawValue)")
            continue
        }
        #expect(state == .failed && code == expectedCode)
        #expect(result.infrastructureState == "failed")
        #expect(result.executionReason == reason.rawValue)
        #expect(result.cleanupState == "done")
    }
}

@Test func productionBackendRecoversCleanedStartFailureWithoutExecution() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let identity = fixture.identity
    _ = try await fixture.store.createVM(VMCreation(
        id: identity.vmID, name: "backend-job", mode: .job,
        cleanupPolicy: .remove, normalizedSpec: fixture.artifacts.canonicalSpec,
        imageDigest: fixture.artifacts.imageDigest,
        runtimeDigest: fixture.artifacts.runtimeDigest,
        profileID: fixture.artifacts.profileID,
        operationID: identity.createOperationID, createdAt: backendObserved))
    try await fixture.store.createDisk(DiskCreation(
        id: identity.writableDiskID, kind: .writable, vmID: identity.vmID,
        relativePath: "vms/\(identity.vmID)/writable.ext4",
        fileIdentity: "fixture-file", capacityBytes: 1024 * 1_048_576))
    _ = try await fixture.store.completeCreation(
        vmID: identity.vmID, operationID: identity.createOperationID,
        completedAt: backendObserved)
    let run = try await fixture.store.beginRun(RunCreation(
        id: identity.runID, vmID: identity.vmID,
        operationID: identity.startOperationID,
        ownerInstanceID: "worker-\(identity.runID)",
        createdAt: backendObserved, leases: [], reservations: []))
    _ = try await fixture.store.confirmLifecycleTermination(
        runID: run.id, ownerInstanceID: run.ownerInstanceID,
        at: backendObserved, evidence: Data("{\"source\":\"launch\"}".utf8),
        operationID: identity.startOperationID, disposition: .failed,
        failureCode: "WORKER_NOT_STARTED")
    let components = ScriptedProductionComponents(
        store: fixture.store, artifacts: fixture.artifacts)
    _ = try await components.ensureCleanup(
        try await fixture.intent(),
        termination: JobTerminationObservation(
            identity: identity, confirmed: true, vmState: .failed,
            executionState: nil, executionReason: nil))

    let outcome = await ProductionJobBackend(
        store: fixture.store, components: components).run(try await fixture.intent())
    guard case .terminal(let state, let checkpoint, let result, let code) = outcome else {
        Issue.record("expected recovered start failure"); return
    }
    #expect(state == .failed)
    #expect(checkpoint == "cleanup-complete")
    #expect(code == "EXEC_START_FAILED")
    #expect(result.infrastructureState == "failed")
    #expect(result.cleanupState == "done")
    #expect(try await fixture.store.vm(id: identity.vmID).observedState == .deleted)
    await #expect(throws: StateStoreError.self) {
        _ = try await fixture.store.execution(id: identity.executionID)
    }
}

@Test func productionBackendKeepsSignalAsSuccessfulWorkloadOutcome() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let components = ScriptedProductionComponents(
        store: fixture.store, artifacts: fixture.artifacts,
        phase: .terminal, reason: .signaled)
    let outcome = await ProductionJobBackend(
        store: fixture.store, components: components).run(
            try await fixture.intent())
    guard case .terminal(let state, _, let result, let code) = outcome else {
        Issue.record("expected signaled workload result"); return
    }
    #expect(state == .succeeded && code == nil)
    #expect(result.executionReason == ExecutionReason.signaled.rawValue)
    #expect(result.infrastructureState == "completed")
}

@Test func ociResolverAllowsSharesAndRejectsSecretsBeforeArtifactWork() throws {
    func spec(_ field: String) throws -> KoalaVMSpec {
        try ConfigurationParser.validateVMSpec(Data("""
        {"name":"mount-check","mode":"job","image":{"kind":"oci",
        "reference":"alpine","platform":"linux/arm64"},\(field)}
        """.utf8)).spec
    }
    // Shares are authorized with the VM (W05B1); secrets still need W06B.
    try OCIProductionJobArtifactResolver.validateMountSupport(try spec(
        "\"shares\":[{\"source\":\"/tmp/source\",\"destination\":\"/src\",\"readOnly\":true}]"))
    do {
        try OCIProductionJobArtifactResolver.validateMountSupport(try spec(
            "\"secrets\":[{\"name\":\"token\",\"destination\":\"/run/secrets/token\",\"mode\":\"file\"}]"))
        Issue.record("expected JOB_SECRETS_UNAVAILABLE")
    } catch let error as ProductionJobComponentError {
        #expect(error == .definite("JOB_SECRETS_UNAVAILABLE"))
    }
}

@Test func localOwnershipTransferIsReplayableAndDeletionReleasesPins() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let prepared = fixture.artifacts.preparedImageDigest
    try await fixture.store.recordArtifact(ArtifactRecord(
        digest: prepared, kind: "prepared-ext4",
        relativePath: "prepared/fixture.ext4", logicalBytes: 4096,
        verifiedAt: backendObserved))
    try await fixture.store.addArtifactReference(
        digest: prepared, ownerKind: .operation,
        ownerID: fixture.identity.operationID)
    let components = ScriptedProductionComponents(
        store: fixture.store, artifacts: fixture.artifacts)
    _ = try await components.ensureVM(
        try await fixture.intent(), artifacts: fixture.artifacts)

    try await LocalProductionJobComponents.transferPreparedImageOwnership(
        state: fixture.store, intent: try await fixture.intent(),
        artifacts: fixture.artifacts)
    try await LocalProductionJobComponents.transferPreparedImageOwnership(
        state: fixture.store, intent: try await fixture.intent(),
        artifacts: fixture.artifacts)
    #expect(try await fixture.store.protectedArtifactDigests().contains(prepared))
    #expect(try await fixture.store.removeArtifactReference(
        digest: prepared, ownerKind: .operation,
        ownerID: fixture.identity.operationID) == 0)

    _ = await ProductionJobBackend(
        store: fixture.store, components: components).run(
            try await fixture.intent())
    #expect(!((try await fixture.store.protectedArtifactDigests()).contains(prepared)))
}

@Test func preVMOperationOwnershipCanBeReleasedWithoutMaterialization() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let prepared = fixture.artifacts.preparedImageDigest
    try await fixture.store.recordArtifact(ArtifactRecord(
        digest: prepared, kind: "prepared-ext4",
        relativePath: "prepared/unmaterialized.ext4", logicalBytes: 4096,
        verifiedAt: backendObserved))
    try await fixture.store.addArtifactReference(
        digest: prepared, ownerKind: .operation,
        ownerID: fixture.identity.operationID)
    _ = try await fixture.store.recordJobProgress(
        operationID: fixture.identity.operationID, checkpoint: "artifacts-ready",
        resultJSON: Data("{}".utf8), updatedAt: backendObserved)
    _ = try await fixture.store.reservePreparation(PreparationReservationRequest(
        id: "job-preparation-\(fixture.identity.operationID)", vmID: nil,
        operationID: fixture.identity.operationID, bytes: 4096,
        capacity: AdmissionCapacity(
            physicalMemoryBytes: 8192, memoryReserveBytes: 0,
            filesystemCapacityBytes: 8192,
            filesystemAvailableBytes: 8192, diskReserveBytes: 0)))

    try await LocalProductionJobComponents.releaseOuterOwnership(
        state: fixture.store, intent: try await fixture.intent(),
        releasedAt: backendObserved)

    #expect(try await fixture.store.resourceReservations().preparationBytes == 0)
    #expect(!((try await fixture.store.protectedArtifactDigests()).contains(prepared)))
    await #expect(throws: StateStoreError.self) {
        _ = try await fixture.store.vm(id: fixture.identity.vmID)
    }
}

@Test func productionBackendMapsDefiniteFailureOnlyAfterCleanup() async throws {
    for stage in [BackendStage.resolve, .admit, .vm, .storage, .execution] {
        let fixture = try await BackendFixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let components = ScriptedProductionComponents(
            store: fixture.store, artifacts: fixture.artifacts,
            failureStage: stage, failure: .definite("IMAGE_PREPARATION_FAILED"))
        let outcome = await ProductionJobBackend(
            store: fixture.store, components: components).run(try await fixture.intent())
        guard case .terminal(let state, _, let result, let code) = outcome else {
            Issue.record("expected compensated failure at \(stage.rawValue)"); continue
        }
        #expect(state == .failed && code == "IMAGE_PREPARATION_FAILED")
        #expect(result.infrastructureState == "failed")
        #expect(result.cleanupState == "done")
        let counts = await components.snapshot()
        #expect(counts.calls[.termination] == 1 && counts.calls[.cleanup] == 1)
    }
}

@Test func productionBackendRetainsUncertaintyAndRetriesCleanup() async throws {
    let uncertain = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: uncertain.root) }
    let uncertainComponents = ScriptedProductionComponents(
        store: uncertain.store, artifacts: uncertain.artifacts,
        failureStage: .execution, failure: .uncertain("LAUNCH_OUTCOME_UNKNOWN"))
    let uncertainOutcome = await ProductionJobBackend(
        store: uncertain.store, components: uncertainComponents).run(
            try await uncertain.intent())
    guard case .retry(let checkpoint, let result, let code) = uncertainOutcome else {
        Issue.record("expected uncertain retry"); return
    }
    #expect(checkpoint == "termination-uncertain")
    #expect(result.infrastructureState == "termination-uncertain")
    #expect(code == "LAUNCH_OUTCOME_UNKNOWN")
    #expect((await uncertainComponents.snapshot()).calls[.cleanup] == nil)

    let retrying = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: retrying.root) }
    let retryingComponents = ScriptedProductionComponents(
        store: retrying.store, artifacts: retrying.artifacts,
        cleanupDone: false)
    let retryingOutcome = await ProductionJobBackend(
        store: retrying.store, components: retryingComponents).run(
            try await retrying.intent())
    guard case .retry(let cleanupCheckpoint, let cleanupResult, let cleanupCode)
        = retryingOutcome else {
        Issue.record("expected cleanup retry"); return
    }
    #expect(cleanupCheckpoint == "cleanup-retrying")
    #expect(cleanupResult.infrastructureState == "cleanup-retrying")
    #expect(cleanupCode == "STORAGE_BUSY")
    #expect(try await retrying.store.vm(id: retrying.identity.vmID).observedState == .deleting)

    let throwing = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: throwing.root) }
    let throwingComponents = ScriptedProductionComponents(
        store: throwing.store, artifacts: throwing.artifacts,
        failureStage: .cleanup, failure: .definite("STORAGE_SPACE_EXHAUSTED"))
    let throwingOutcome = await ProductionJobBackend(
        store: throwing.store, components: throwingComponents).run(
            try await throwing.intent())
    guard case .retry(let failureCheckpoint, let failureResult, let failureCode)
        = throwingOutcome else {
        Issue.record("expected thrown cleanup retry"); return
    }
    #expect(failureCheckpoint == "cleanup-retrying")
    #expect(failureResult.infrastructureState == "cleanup-retrying")
    #expect(failureCode == "STORAGE_SPACE_EXHAUSTED")
}

@Test func productionBackendCancellationWaitsForConfirmationAndCleanup() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = try await fixture.store.requestOperationCancellation(id: fixture.identity.operationID)
    let components = ScriptedProductionComponents(
        store: fixture.store, artifacts: fixture.artifacts,
        terminationConfirmed: false)
    let backend = ProductionJobBackend(store: fixture.store, components: components)
    let first = await backend.run(try await fixture.intent())
    guard case .retry(_, let retained, _) = first else {
        Issue.record("expected retained cancellation"); return
    }
    #expect(retained.infrastructureState == "termination-uncertain")
    await components.setTerminationConfirmed(true)
    let second = await backend.run(try await fixture.intent())
    guard case .terminal(let state, _, let result, let error) = second else {
        Issue.record("expected completed cancellation"); return
    }
    #expect(state == .cancelled && error == nil)
    #expect(result.infrastructureState == "cancelled")
    #expect(result.cleanupState == "done")
    #expect((await components.snapshot()).effects[.cancel] == 1)
}

@Test func productionBackendRejectsResolvedIdentityDriftBeforeVMCreation() async throws {
    let fixture = try await BackendFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let changed = JobResolvedArtifacts(
        canonicalSpec: fixture.artifacts.canonicalSpec,
        imageDigest: "sha256:" + String(repeating: "c", count: 64),
        preparedImageDigest: fixture.artifacts.preparedImageDigest,
        runtimeDigest: fixture.artifacts.runtimeDigest,
        profileID: fixture.artifacts.profileID, vcpus: 1,
        memoryMiB: 256, diskMiB: 1024,
        preparedImageBytes: 1, expectedFilesystemDevice: 1)
    let components = ScriptedProductionComponents(
        store: fixture.store, artifacts: changed)
    let outcome = await ProductionJobBackend(
        store: fixture.store, components: components).run(try await fixture.intent())
    guard case .retry(_, let result, let code) = outcome else {
        Issue.record("expected identity conflict"); return
    }
    #expect(code == "JOB_IDENTITY_CONFLICT")
    #expect(result.infrastructureState == "termination-uncertain")
    #expect((await components.snapshot()).calls[.vm] == nil)
}
