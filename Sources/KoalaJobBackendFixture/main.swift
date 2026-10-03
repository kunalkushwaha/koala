import CryptoKit
import Foundation
import KoalaConfiguration
@_spi(Testing) import KoalaCore
import KoalaJobs

private let observed = "2027-01-21T08:00:00.000Z"

private struct CaseResult: Codable {
    let operationID: String
    let vmID: String
    let runID: String
    let executionID: String
    let outcome: String
    let checkpoint: String
    let infrastructureState: String
    let errorCode: String?
}

private struct Report: Codable {
    let schemaVersion: Int
    let stageReplays: [String: CaseResult]
    let success: CaseResult
    let replay: CaseResult
    let definiteFailure: CaseResult
    let uncertainty: CaseResult
    let cleanupRetry: CaseResult
    let cancellation: CaseResult
}

private enum Stage: String { case resolve, admit, vm, storage, execution, termination, cleanup, cancel }

private enum ReplayCheckpoint: String, CaseIterable {
    case accepted
    case artifactsReady = "artifacts-ready"
    case preparationAdmitted = "preparation-admitted"
    case vmCreated = "vm-created"
    case storageReady = "storage-ready"
    case executionActive = "execution-active"
    case terminationConfirmed = "termination-confirmed"
    case cleanupComplete = "cleanup-complete"
}

private actor FixtureComponents: ProductionJobComponents {
    let store: StateStore
    let artifacts: JobResolvedArtifacts
    let journal: URL
    var phase: JobExecutionPhase
    var cleanupDone: Bool
    var failure: (Stage, ProductionJobComponentError)?

    init(
        store: StateStore, artifacts: JobResolvedArtifacts, journal: URL,
        phase: JobExecutionPhase = .terminal, cleanupDone: Bool = true,
        failure: (Stage, ProductionJobComponentError)? = nil
    ) {
        self.store = store; self.artifacts = artifacts; self.journal = journal
        self.phase = phase; self.cleanupDone = cleanupDone; self.failure = failure
    }

    func resolveArtifacts(_ intent: JobIntentSnapshot) async throws -> JobResolvedArtifacts {
        try note(.resolve); return artifacts
    }
    func admitPreparation(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws { try note(.admit) }

    func ensureVM(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts
    ) async throws -> VMSnapshot {
        try note(.vm)
        if let vm = try? await store.vm(id: intent.identity.vmID) { return vm }
        effect(.vm, identity: intent.identity)
        return try await store.createVM(VMCreation(
            id: intent.identity.vmID, name: "backend-fixture", mode: .job,
            cleanupPolicy: .remove, normalizedSpec: artifacts.canonicalSpec,
            imageDigest: artifacts.imageDigest, runtimeDigest: artifacts.runtimeDigest,
            profileID: artifacts.profileID,
            operationID: intent.identity.createOperationID, createdAt: observed))
    }

    func ensureStorage(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot
    ) async throws -> DiskSnapshot {
        try note(.storage)
        if let disk = try? await store.disk(id: intent.identity.writableDiskID) {
            if vm.observedState == .creating {
                _ = try await store.completeCreation(
                    vmID: vm.id, operationID: intent.identity.createOperationID,
                    completedAt: observed)
            }
            return disk
        }
        effect(.storage, identity: intent.identity)
        try await store.createDisk(DiskCreation(
            id: intent.identity.writableDiskID, kind: .writable,
            vmID: intent.identity.vmID,
            relativePath: "vms/\(intent.identity.vmID)/writable.ext4",
            fileIdentity: "fixture", capacityBytes: Int64(artifacts.diskMiB) * 1_048_576))
        _ = try await store.completeCreation(
            vmID: vm.id, operationID: intent.identity.createOperationID,
            completedAt: observed)
        return try await store.disk(id: intent.identity.writableDiskID)
    }

    func startOrObserve(
        _ intent: JobIntentSnapshot, artifacts: JobResolvedArtifacts,
        vm: VMSnapshot, writableDisk: DiskSnapshot
    ) async throws -> JobExecutionObservation {
        try note(.execution)
        if (try? await store.run(id: intent.identity.runID)) == nil {
            effect(.execution, identity: intent.identity)
            _ = try await store.beginRun(RunCreation(
                id: intent.identity.runID, vmID: intent.identity.vmID,
                operationID: intent.identity.startOperationID,
                ownerInstanceID: "worker-\(intent.identity.runID)",
                createdAt: observed, leases: [], reservations: []))
        }
        let request = Data("{\"argv\":[\"/bin/true\"]}".utf8)
        let digest = SHA256.hash(data: request).map { String(format: "%02x", $0) }.joined()
        if (try? await store.execution(id: intent.identity.executionID)) == nil {
            _ = try await store.beginExecution(ExecutionAcceptance(
                id: intent.identity.executionID, vmID: intent.identity.vmID,
                runID: intent.identity.runID,
                operationID: intent.identity.executionOperationID,
                kind: .primary, canonicalRequest: request,
                requestDigest: digest, createdAt: observed,
                readyGuestChannel: true))
        }
        var execution = try await store.execution(id: intent.identity.executionID)
        if execution.state == .pending, phase == .active {
                execution = try await store.markExecutionRunning(
                    id: execution.id, requestDigest: digest, observedAt: observed)
        } else if [.pending, .running].contains(execution.state), phase == .terminal {
            execution = try await store.finishExecution(
                id: execution.id, requestDigest: digest,
                evidence: ExecutionResultEvidence(
                    reason: .exited, exitCode: 0, observedAt: observed))
        }
        return JobExecutionObservation(
            identity: intent.identity,
            vmState: phase == .terminationUncertain ? .terminationUnknown : .running,
            executionState: execution.state,
            executionReason: execution.reason, phase: phase)
    }

    func requestCancellation(_ intent: JobIntentSnapshot) async throws {
        try note(.cancel); effect(.cancel, identity: intent.identity)
    }

    func ensureTermination(
        _ intent: JobIntentSnapshot, cause: JobTerminationCause
    ) async throws -> JobTerminationObservation {
        try note(.termination)
        if phase == .terminationUncertain {
            return JobTerminationObservation(
                identity: intent.identity, confirmed: false,
                vmState: .terminationUnknown, executionState: nil,
                executionReason: nil)
        }
        let run = try? await store.run(id: intent.identity.runID)
        if let run, run.terminationConfirmedAt == nil {
            effect(.termination, identity: intent.identity)
            let failureCode: String?
            if case .infrastructureFailure(let code) = cause { failureCode = code }
            else { failureCode = nil }
            _ = try await store.confirmLifecycleTermination(
                runID: run.id, ownerInstanceID: run.ownerInstanceID, at: observed,
                evidence: Data("{\"source\":\"fixture\"}".utf8),
                operationID: intent.identity.startOperationID,
                disposition: failureCode == nil ? .stopped : .failed,
                failureCode: failureCode)
        } else if run == nil,
                  let vm = try? await store.vm(id: intent.identity.vmID),
                  vm.observedState == .creating {
            effect(.termination, identity: intent.identity)
            let code: String
            if case .infrastructureFailure(let value) = cause { code = value }
            else { code = "CREATION_CANCELLED" }
            _ = try await store.failCreation(
                vmID: vm.id, operationID: intent.identity.createOperationID,
                errorCode: code, completedAt: observed)
        }
        let execution = try? await store.execution(id: intent.identity.executionID)
        let currentVM = try? await store.vm(id: intent.identity.vmID)
        return JobTerminationObservation(
            identity: intent.identity, confirmed: true,
            vmState: run == nil && currentVM == nil
                ? nil : .deleting,
            executionState: execution?.state,
            executionReason: cause == .cancellation ? .cancelled : execution?.reason)
    }

    func ensureCleanup(
        _ intent: JobIntentSnapshot,
        termination: JobTerminationObservation
    ) async throws -> JobCleanupObservation {
        try note(.cleanup)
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
            effect(.cleanup, identity: intent.identity)
            let removal = "remove-\(intent.identity.vmID)"
            _ = try await store.beginVMDeletion(LifecycleOperationRequest(
                id: removal, vmID: vm.id, kind: "remove", createdAt: observed))
            _ = try await store.releaseOperationReservationsForCleanup(
                vmID: vm.id, releasedAt: observed)
            try await store.recordCleanupCheckpoint(
                vmID: vm.id, checkpoint: "operation-reservations-released")
            _ = try await store.detachVolumeAttachmentsForCleanup(vmID: vm.id)
            try await store.recordCleanupCheckpoint(
                vmID: vm.id, checkpoint: "attachments-detached")
            if let disk = try? await store.disk(id: intent.identity.writableDiskID),
               disk.state == .ready {
                _ = try await store.beginWritableDiskDeletion(
                    id: disk.id, operationID: removal,
                    ownerInstanceID: store.managerID, createdAt: observed)
                _ = try await store.finishDiskDeletion(id: disk.id, completedAt: observed)
            }
            try await store.recordCleanupCheckpoint(
                vmID: vm.id, checkpoint: "writable-disks-deleted")
            _ = try await store.finishVMDeletion(
                vmID: vm.id, operationID: removal, completedAt: observed)
        }
        return JobCleanupObservation(
            vmID: vm.id, done: true, vmState: .deleted, cleanupState: "done")
    }

    private func note(_ stage: Stage) throws {
        append("call \(stage.rawValue)")
        if failure?.0 == stage { throw failure!.1 }
    }

    private func effect(_ stage: Stage, identity: JobIdentity) {
        append("effect \(stage.rawValue) \(identity.vmID) \(identity.runID) \(identity.executionID)")
    }

    private func append(_ line: String) {
        let data = Data((line + "\n").utf8)
        if !FileManager.default.fileExists(atPath: journal.path) {
            FileManager.default.createFile(atPath: journal.path, contents: data)
        } else if let handle = try? FileHandle(forWritingTo: journal) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data)
        }
    }
}

private struct FixtureCase {
    let root: URL
    let identity: JobIdentity
    let artifacts: JobResolvedArtifacts
}

private func id() -> String { UUID().uuidString.lowercased() }

private func makeCase(at root: URL) async throws -> FixtureCase {
    let state = try StateStore(root: root)
    let identity = JobIdentity(
        operationID: id(), vmID: id(), runID: id(), createOperationID: id(),
        startOperationID: id(), executionID: id(), executionOperationID: id(),
        writableDiskID: id())
    let accepted = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"backend-fixture","mode":"job","image":{"kind":"oci",
    "reference":"alpine","platform":"linux/arm64"},
    "process":{"entrypoint":["/bin/true"]}}
    """.utf8))
    let image = "sha256:" + String(repeating: "a", count: 64)
    let prepared = "sha256:" + String(repeating: "c", count: 64)
    let runtime = "sha256:" + String(repeating: "b", count: 64)
    let resolved = try ConfigurationParser.validateVMSpec(Data("""
    {"name":"backend-fixture","mode":"job","profile":"lean",
    "image":{"kind":"oci","reference":"alpine","platform":"linux/arm64",
    "digest":"\(image)"},"runtime":{"bundleDigest":"\(runtime)"},
    "resources":{"vcpus":1,"memoryMiB":256,"diskMiB":1024},
    "process":{"entrypoint":["/bin/true"]}}
    """.utf8))
    _ = try await state.acceptJob(JobAcceptance(
        identity: identity, canonicalSpec: accepted.canonicalData,
        requestDigest: "fixture", resultJSON: Data("{}".utf8),
        createdAt: observed))
    return FixtureCase(
        root: root, identity: identity,
        artifacts: JobResolvedArtifacts(
            canonicalSpec: resolved.canonicalData, imageDigest: image,
            preparedImageDigest: prepared, runtimeDigest: runtime,
            profileID: "lean", vcpus: 1, memoryMiB: 256, diskMiB: 1024,
            preparedImageBytes: 4096, expectedFilesystemDevice: 1))
}

private func summarize(_ outcome: JobBackendOutcome, identity: JobIdentity) -> CaseResult {
    switch outcome {
    case .terminal(let state, let checkpoint, let result, let code):
        return CaseResult(
            operationID: identity.operationID, vmID: identity.vmID,
            runID: identity.runID, executionID: identity.executionID,
            outcome: state.rawValue, checkpoint: checkpoint,
            infrastructureState: result.infrastructureState, errorCode: code)
    case .retry(let checkpoint, let result, let code):
        return CaseResult(
            operationID: identity.operationID, vmID: identity.vmID,
            runID: identity.runID, executionID: identity.executionID,
            outcome: "retry", checkpoint: checkpoint,
            infrastructureState: result.infrastructureState, errorCode: code)
    }
}

private func runCase(
    _ fixture: FixtureCase, phase: JobExecutionPhase = .terminal,
    cleanupDone: Bool = true,
    failure: (Stage, ProductionJobComponentError)? = nil,
    cancel: Bool = false
) async throws -> CaseResult {
    let store = try StateStore(root: fixture.root)
    if cancel { _ = try await store.requestOperationCancellation(id: fixture.identity.operationID) }
    let intent = try await store.jobIntent(operationID: fixture.identity.operationID)
    let components = FixtureComponents(
        store: store, artifacts: fixture.artifacts,
        journal: fixture.root.appendingPathComponent("components.log"),
        phase: phase, cleanupDone: cleanupDone, failure: failure)
    let outcome = await ProductionJobBackend(
        store: store, components: components).run(intent)
    return summarize(outcome, identity: fixture.identity)
}

private func prepareReplay(
    _ fixture: FixtureCase, through checkpoint: ReplayCheckpoint
) async throws {
    guard checkpoint != .accepted else { return }
    let store = try StateStore(root: fixture.root)
    let intent = try await store.jobIntent(operationID: fixture.identity.operationID)
    let components = FixtureComponents(
        store: store, artifacts: fixture.artifacts,
        journal: fixture.root.appendingPathComponent("components.log"),
        phase: checkpoint == .executionActive ? .active : .terminal)
    let artifacts = try await components.resolveArtifacts(intent)
    guard checkpoint != .artifactsReady else { return }
    try await components.admitPreparation(intent, artifacts: artifacts)
    guard checkpoint != .preparationAdmitted else { return }
    let vm = try await components.ensureVM(intent, artifacts: artifacts)
    guard checkpoint != .vmCreated else { return }
    let disk = try await components.ensureStorage(
        intent, artifacts: artifacts, vm: vm)
    guard checkpoint != .storageReady else { return }
    let execution = try await components.startOrObserve(
        intent, artifacts: artifacts, vm: vm, writableDisk: disk)
    guard checkpoint != .executionActive else { return }
    let termination = try await components.ensureTermination(
        intent, cause: .workload)
    guard checkpoint != .terminationConfirmed else { return }
    _ = execution
    _ = try await components.ensureCleanup(intent, termination: termination)
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count == 2, arguments[0] == "suite" else {
                throw ProductionJobComponentError.definite("USAGE")
            }
            let evidence = URL(fileURLWithPath: arguments[1]).standardizedFileURL
            try FileManager.default.createDirectory(
                at: evidence, withIntermediateDirectories: true)
            func fixture(_ name: String) async throws -> FixtureCase {
                try await makeCase(at: evidence.appendingPathComponent(name))
            }
            let successFixture = try await fixture("success")
            let success = try await runCase(successFixture)

            var stageReplays: [String: CaseResult] = [:]
            for checkpoint in ReplayCheckpoint.allCases {
                let stageFixture = try await fixture(
                    "stage-replay-\(checkpoint.rawValue)")
                try await prepareReplay(stageFixture, through: checkpoint)
                stageReplays[checkpoint.rawValue] = try await runCase(stageFixture)
            }

            let replayFixture = try await fixture("replay")
            _ = try await runCase(replayFixture, phase: .active)
            let replay = try await runCase(replayFixture, phase: .active)

            let failureFixture = try await fixture("definite-failure")
            let definiteFailure = try await runCase(
                failureFixture,
                failure: (.storage, .definite("STORAGE_PREPARATION_FAILED")))

            let uncertainFixture = try await fixture("uncertainty")
            let uncertainty = try await runCase(
                uncertainFixture,
                failure: (.execution, .uncertain("LAUNCH_OUTCOME_UNKNOWN")))

            let cleanupFixture = try await fixture("cleanup-retry")
            _ = try await runCase(cleanupFixture, cleanupDone: false)
            let cleanupRetry = try await runCase(cleanupFixture)

            let cancellationFixture = try await fixture("cancellation")
            let cancellation = try await runCase(cancellationFixture, cancel: true)

            let report = Report(
                schemaVersion: 1, stageReplays: stageReplays,
                success: success, replay: replay,
                definiteFailure: definiteFailure, uncertainty: uncertainty,
                cleanupRetry: cleanupRetry, cancellation: cancellation)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(report) + Data([0x0a])
            try data.write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
            FileHandle.standardOutput.write(data)
        } catch {
            FileHandle.standardError.write(Data("koala-job-backend-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
