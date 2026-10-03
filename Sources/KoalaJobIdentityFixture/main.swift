import CryptoKit
import Foundation
import KoalaConfiguration
@_spi(Testing) import KoalaCore
import KoalaExecution
import KoalaManager
import KoalaWorker

private let observed = "2027-01-15T08:00:00.000Z"

private struct CaseReport: Codable {
    let operationID: String?
    let vmID: String
    let runID: String
    let executionID: String
    let executionOperationID: String
    let executionState: String
    let jobState: String?
    let starts: Int
    let queries: Int
    let conflictRejected: Bool
}

private struct SuiteReport: Codable {
    let schemaVersion: Int
    let accepted: CaseReport
    let conflict: CaseReport
    let legacy: CaseReport
}

private actor RecordingWorker: WorkerExecutionCommunicating {
    private(set) var starts = 0
    private(set) var queries = 0

    func start(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> WorkerExecutionStatus {
        starts += 1
        return WorkerExecutionStatus(
            executionId: executionID, requestDigest: try spec.digest(), kind: kind,
            state: .completed, reason: .exited, exitCode: 0, signal: nil,
            observedAt: observed, lastJournalSequence: 0)
    }

    func query(
        _ handle: ManagedWorkerHandle, executionID: String,
        kind: WorkerExecutionKind, requestDigest: String
    ) async throws -> WorkerExecutionStatus {
        queries += 1
        return WorkerExecutionStatus(
            executionId: executionID, requestDigest: requestDigest, kind: kind,
            state: .completed, reason: .exited, exitCode: 0, signal: nil,
            observedAt: observed, lastJournalSequence: 0)
    }

    func counts() -> (Int, Int) { (starts, queries) }
}

private struct StartingRun {
    let store: StateStore
    let identity: JobIdentity
    let vm: VMSnapshot
    let run: RunSnapshot
    let spec: VMCurrentSpecSnapshot
    let handle: ManagedWorkerHandle
}

private func id() -> String { UUID().uuidString.lowercased() }

private func identity() -> JobIdentity {
    JobIdentity(
        operationID: id(), vmID: id(), runID: id(), createOperationID: id(),
        startOperationID: id(), executionID: id(), executionOperationID: id(),
        writableDiskID: id())
}

private func normalized(name: String, mode: VMMode) throws -> Data {
    try ConfigurationParser.validateVMSpec(Data("""
    {"name":"\(name)","mode":"\(mode.rawValue)","profile":"lean",
    "image":{"kind":"oci","reference":"alpine","platform":"linux/arm64"},
    "process":{"entrypoint":["/bin/true"]}}
    """.utf8)).canonicalData
}

private func makeStartingRun(
    root: URL, accepted: Bool, name: String
) async throws -> StartingRun {
    let store = try StateStore(root: root)
    let identity = identity()
    let specData = try normalized(name: name, mode: accepted ? .job : .service)
    if accepted {
        _ = try await store.acceptJob(JobAcceptance(
            identity: identity, canonicalSpec: specData,
            requestDigest: "fixture-request-digest", resultJSON: Data("{}".utf8),
            createdAt: observed))
    }
    _ = try await store.createVM(VMCreation(
        id: identity.vmID, name: name, mode: accepted ? .job : .service,
        cleanupPolicy: accepted ? .remove : .retain,
        normalizedSpec: specData, imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: identity.createOperationID, createdAt: observed))
    _ = try await store.completeCreation(
        vmID: identity.vmID, operationID: identity.createOperationID,
        completedAt: observed)
    let workerID = id()
    let run = try await store.beginRun(RunCreation(
        id: identity.runID, vmID: identity.vmID,
        operationID: identity.startOperationID, ownerInstanceID: workerID,
        createdAt: observed, leases: [], reservations: []))
    let handle = ManagedWorkerHandle(
        runID: identity.runID, workerInstanceID: workerID, pid: 101,
        processStartIdentity: "101:1",
        controlSocket: root.appendingPathComponent("control.sock"),
        journal: root.appendingPathComponent("journal.jsonl"),
        reconnectSecret: Data(repeating: 9, count: 32))
    return StartingRun(
        store: store, identity: identity,
        vm: try await store.vm(id: identity.vmID), run: run,
        spec: try await store.currentSpec(vmID: identity.vmID), handle: handle)
}

private func coordinator(
    store: StateStore, worker: RecordingWorker
) -> PrimaryExecutionCoordinator {
    PrimaryExecutionCoordinator(
        store: store,
        metadata: FixedImageProcessMetadataProvider(ImageProcessMetadata(
            process: OCIProcessConfiguration())), worker: worker)
}

private func acceptedCase(root: URL) async throws -> CaseReport {
    let worker = RecordingWorker()
    let authority = try await { () async throws -> (JobIdentity, ManagedWorkerHandle) in
        let item = try await makeStartingRun(
            root: root, accepted: true, name: "accepted")
        guard try await coordinator(store: item.store, worker: worker).startPrimary(
            vm: item.vm, run: item.run, spec: item.spec,
            handle: item.handle) == .terminal else {
            throw StateStoreError.invalidState("accepted primary did not terminate")
        }
        _ = try await item.store.completeJob(
            operationID: item.identity.operationID, state: .succeeded,
            checkpoint: "cleanup-complete", resultJSON: Data("{}".utf8),
            errorCode: nil, completedAt: observed,
            idempotencyExpiresAt: "2027-01-16T08:00:00.000Z")
        return (item.identity, item.handle)
    }()
    let reopened = try StateStore(root: root)
    let identity = authority.0, handle = authority.1
    let vm = try await reopened.vm(id: identity.vmID)
    let run = try await reopened.run(id: identity.runID)
    guard try await coordinator(store: reopened, worker: worker).queryPrimary(
        vm: vm, run: run, handle: handle) == .terminal,
          let execution = try await reopened.primaryExecution(runID: run.id) else {
        throw StateStoreError.invalidState("accepted primary restart failed")
    }
    let counts = await worker.counts()
    return CaseReport(
        operationID: identity.operationID, vmID: vm.id, runID: run.id,
        executionID: execution.id, executionOperationID: execution.operationID,
        executionState: execution.state.rawValue,
        jobState: try await reopened.jobIntent(runID: run.id)?.state,
        starts: counts.0, queries: counts.1, conflictRejected: false)
}

private func conflictCase(root: URL) async throws -> CaseReport {
    let item = try await makeStartingRun(root: root, accepted: true, name: "conflict")
    let conflicting = WorkerExecutionSpec(argv: ["/bin/false"])
    let conflictingID = id(), conflictingOperationID = id()
    _ = try await item.store.beginExecution(ExecutionAcceptance(
        id: conflictingID, vmID: item.vm.id, runID: item.run.id,
        operationID: conflictingOperationID, kind: .primary,
        canonicalRequest: try conflicting.canonicalData(),
        requestDigest: try conflicting.digest(), createdAt: observed,
        readyGuestChannel: true))
    let worker = RecordingWorker()
    var rejected = false
    do {
        _ = try await coordinator(store: item.store, worker: worker).startPrimary(
            vm: item.vm, run: item.run, spec: item.spec, handle: item.handle)
    } catch StateStoreError.invalidState { rejected = true }
    let counts = await worker.counts()
    return CaseReport(
        operationID: item.identity.operationID, vmID: item.vm.id, runID: item.run.id,
        executionID: conflictingID, executionOperationID: conflictingOperationID,
        executionState: "pending",
        jobState: try await item.store.jobIntent(runID: item.run.id)?.state,
        starts: counts.0, queries: counts.1, conflictRejected: rejected)
}

private func legacyCase(root: URL) async throws -> CaseReport {
    let item = try await makeStartingRun(root: root, accepted: false, name: "legacy")
    let worker = RecordingWorker()
    _ = try await coordinator(store: item.store, worker: worker).startPrimary(
        vm: item.vm, run: item.run, spec: item.spec, handle: item.handle)
    guard let execution = try await item.store.primaryExecution(runID: item.run.id) else {
        throw StateStoreError.notFound("legacy primary")
    }
    let counts = await worker.counts()
    return CaseReport(
        operationID: nil, vmID: item.vm.id, runID: item.run.id,
        executionID: execution.id, executionOperationID: execution.operationID,
        executionState: execution.state.rawValue, jobState: nil,
        starts: counts.0, queries: counts.1, conflictRejected: false)
}

private func stableUUID(_ input: String) -> String {
    var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x50
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    let hex = bytes.map { String(format: "%02x", $0) }.joined()
    return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count == 2, arguments[0] == "suite" else {
                throw StateStoreError.invalidInput("usage: suite <evidence>")
            }
            let evidence = URL(fileURLWithPath: arguments[1]).standardizedFileURL
            try FileManager.default.createDirectory(
                at: evidence, withIntermediateDirectories: true)
            let accepted = try await acceptedCase(
                root: evidence.appendingPathComponent("accepted"))
            let conflict = try await conflictCase(
                root: evidence.appendingPathComponent("conflict"))
            let legacy = try await legacyCase(
                root: evidence.appendingPathComponent("legacy"))
            guard accepted.executionID != legacy.executionID,
                  legacy.executionID == stableUUID("primary-execution:\(legacy.runID)"),
                  legacy.executionOperationID == stableUUID(
                    "primary-operation:\(legacy.runID)") else {
                throw StateStoreError.invalidState("legacy primary identity changed")
            }
            let report = SuiteReport(
                schemaVersion: 1, accepted: accepted,
                conflict: conflict, legacy: legacy)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(report) + Data([0x0a])
            try data.write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
            FileHandle.standardOutput.write(data)
        } catch {
            FileHandle.standardError.write(Data("koala-job-identity-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
