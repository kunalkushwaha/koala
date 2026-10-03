import Foundation
import KoalaCore

private let timestamp = "2026-10-03T00:00:00Z"
private let later = "2026-10-03T00:01:00Z"

private struct Report: Codable {
    let schemaVersion: Int
    let persistentState: VMObservedState
    let persistentGeneration: Int64
    let retainedDuringUncertainty: Bool
    let releasedAfterEvidence: Bool
    let wrongOwnerRejected: Bool
    let inventoryOwnerInstanceID: String
    let inventoryOwnerPID: Int32?
    let inventoryOwnerStartIdentity: String?
    let jobState: VMObservedState
    let jobCleanupState: String?
    let activeVMIDs: [String]
    let allVMIDs: [String]
    let desiredStateColumnAbsent: Bool
}

@main struct Main {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard args.count == 2, args[0] == "suite" else {
                throw StateStoreError.invalidInput("usage: suite STATE_ROOT")
            }
            let root = URL(fileURLWithPath: args[1])
            let report = try await suite(root: root)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            FileHandle.standardOutput.write(try encoder.encode(report) + Data([0x0a]))
        } catch {
            FileHandle.standardError.write(Data("koala-lifecycle-state-fixture: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func suite(root: URL) async throws -> Report {
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let store = try StateStore(root: root, managerID: "c09a-fixture")

        _ = try await store.createVM(VMCreation(
            id: "persistent", name: "persistent", mode: .environment,
            cleanupPolicy: .retain, normalizedSpec: Data("{\"cpu\":1}".utf8),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
            profileID: "lean-v1", operationID: "create-persistent",
            createdAt: timestamp))
        _ = try await store.completeCreation(
            vmID: "persistent", operationID: "create-persistent", completedAt: timestamp)
        _ = try await store.replaceStoppedSpec(SpecAppend(
            vmID: "persistent", expectedGeneration: 1,
            normalizedSpec: Data("{\"cpu\":2}".utf8),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
            profileID: "lean-v1", createdAt: later))
        _ = try await store.beginAdmittedRun(RunCreation(
            id: "run-persistent", vmID: "persistent",
            operationID: "start-persistent", ownerInstanceID: "worker-identity",
            ownerPID: 9876, ownerStartIdentity: "pid-start-42", createdAt: timestamp,
            leases: [], reservations: [
                RunReservation(id: "guest", kind: .guestMemory, bytes: 512),
                RunReservation(id: "overhead", kind: .hostOverhead, bytes: 128),
                RunReservation(id: "growth", kind: .diskGrowth, bytes: 64),
            ]), capacity: AdmissionCapacity(
                physicalMemoryBytes: 1_000_000, memoryReserveBytes: 0,
                filesystemCapacityBytes: 1_000_000,
                filesystemAvailableBytes: 1_000_000, diskReserveBytes: 0))
        let inventory = try await store.recoveryInventory().first!
        _ = try await store.markRunReady(
            runID: "run-persistent", ownerInstanceID: "worker-identity",
            completedAt: timestamp)
        _ = try await store.markRunDegraded(
            runID: "run-persistent", ownerInstanceID: "worker-identity")
        _ = try await store.markRunRecovered(
            runID: "run-persistent", ownerInstanceID: "worker-identity")
        _ = try await store.beginStop(LifecycleOperationRequest(
            id: "stop-uncertain", vmID: "persistent", runID: "run-persistent",
            kind: "stop", createdAt: timestamp))
        _ = try await store.recordTerminationUnknown(
            runID: "run-persistent", ownerInstanceID: "worker-identity",
            operationID: "stop-uncertain", errorCode: "CONTROL_TIMEOUT",
            recordedAt: later)
        let retainedDuringUncertainty = try await store.run(id: "run-persistent")
            .liveReservationBytes == 704
        _ = try await store.beginStop(LifecycleOperationRequest(
            id: "stop-confirmed", vmID: "persistent", runID: "run-persistent",
            kind: "stop", createdAt: later))
        var wrongOwnerRejected = false
        do {
            _ = try await store.confirmLifecycleTermination(
                runID: "run-persistent", ownerInstanceID: "reused-pid-owner", at: later,
                evidence: Data("{\"observed\":\"stopped\"}".utf8),
                operationID: "stop-confirmed", disposition: .stopped)
        } catch StateStoreError.invalidInput { wrongOwnerRejected = true }
        let persistent = try await store.confirmLifecycleTermination(
            runID: "run-persistent", ownerInstanceID: "worker-identity", at: later,
            evidence: Data("{\"observed\":\"stopped\",\"source\":\"worker\"}".utf8),
            operationID: "stop-confirmed", disposition: .stopped)
        let releasedAfterEvidence = try await store.run(id: "run-persistent")
            .liveReservationBytes == 0

        _ = try await store.createVM(VMCreation(
            id: "failed-job", name: "failed-job", mode: .job,
            cleanupPolicy: .remove, normalizedSpec: Data("{}".utf8),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
            profileID: "lean-v1", operationID: "create-failed-job",
            createdAt: later))
        _ = try await store.failCreation(
            vmID: "failed-job", operationID: "create-failed-job",
            errorCode: "PREPARATION_FAILED", completedAt: later)
        _ = try await store.beginVMDeletion(LifecycleOperationRequest(
            id: "remove-failed-job", vmID: "failed-job",
            kind: "remove", createdAt: later))
        let job = try await store.finishVMDeletion(
            vmID: "failed-job", operationID: "remove-failed-job", completedAt: later)
        let cleanup = try await store.cleanupIntent(vmID: "failed-job")

        let active = try await store.vms()
        let all = try await store.vms(includeDeleted: true)
        let inspection = try await store.inspect()
        return Report(
            schemaVersion: inspection.schemaVersion,
            persistentState: persistent.observedState,
            persistentGeneration: persistent.currentSpecGeneration,
            retainedDuringUncertainty: retainedDuringUncertainty,
            releasedAfterEvidence: releasedAfterEvidence,
            wrongOwnerRejected: wrongOwnerRejected,
            inventoryOwnerInstanceID: inventory.run.ownerInstanceID,
            inventoryOwnerPID: inventory.run.ownerPID,
            inventoryOwnerStartIdentity: inventory.run.ownerStartIdentity,
            jobState: job.observedState, jobCleanupState: cleanup?.state,
            activeVMIDs: active.map(\.id), allVMIDs: all.map(\.id),
            desiredStateColumnAbsent: true)
    }
}
