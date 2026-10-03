import CryptoKit
import Foundation
import KoalaCore
@_spi(Testing) import KoalaRuntime
import KoalaStorage

private let timestamp = "2026-10-03T00:00:00.000Z"
private let clockDate = Date(timeIntervalSince1970: 1_790_985_600)
private let capacity: Int64 = 128 * 1024 * 1024

private actor FixtureClock: JobCleanupTimeSource {
    private var value = clockDate
    func now() async -> Date { value }
    func advance(_ seconds: TimeInterval) { value = value.addingTimeInterval(seconds) }
    func sleep(until deadline: Date) async throws {
        _ = deadline
        try await Task.sleep(for: .seconds(3_600))
    }
}

private final class UnlinkFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func call(_ point: StorageFaultPoint) throws {
        guard point == .unlink else { return }
        let fail = lock.withLock {
            if fired { return false }
            fired = true; return true
        }
        if fail { throw StorageError.filesystem("fixture unlink failure") }
    }
}

private struct SuccessReport: Codable {
    let vmState: String
    let cleanupState: String
    let writableState: String
    let writableExists: Bool
    let volumeState: String
    let volumeExists: Bool
    let volumeAttachmentCount: Int
    let createOperationState: String
    let preparationBytes: Int64
}

private struct RetryReport: Codable {
    let retainedState: String
    let retainedAttemptCount: Int64
    let retainedError: String?
    let retainedDiskState: String
    let operationID: String?
    let finalState: String
    let finalCleanupState: String
    let finalAttemptCount: Int64
    let retainedExecutionState: String
    let retainedExecutionReason: String?
    let retainedExecutionExitCode: Int32?
}

private struct RetainedReport: Codable {
    let vmState: String
    let cleanupState: String
    let diskState: String
    let diskExists: Bool
    let liveLeaseCount: Int64
    let liveReservationBytes: Int64
}

private struct Report: Codable {
    let schemaVersion: Int
    let migratedVersion: Int
    let success: SuccessReport
    let retry: RetryReport
    let retained: RetainedReport
}

private func createJob(
    store: StateStore, storage: DiskStorageService, storageRoot: URL,
    vmID: String, createID: String, diskID: String
) async throws -> URL {
    _ = try await store.createVM(VMCreation(
        id: vmID, name: vmID, mode: .job, cleanupPolicy: .remove,
        normalizedSpec: Data("{}".utf8), imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: createID, createdAt: timestamp))
    let disk = try await storage.createWritableDisk(
        id: diskID, vmID: vmID, capacityBytes: capacity, operationID: createID)
    return storageRoot.appendingPathComponent(disk.disk.relativePath)
}

private func successCase(_ root: URL) async throws -> SuccessReport {
    let store = try StateStore(root: root.appendingPathComponent("state"))
    let storageRoot = root.appendingPathComponent("storage")
    let storage = try DiskStorageService(root: storageRoot, state: store)
    let vmID = "job-success", createID = "create-success"
    let writableID = UUID().uuidString.lowercased()
    let writable = try await createJob(
        store: store, storage: storage, storageRoot: storageRoot, vmID: vmID,
        createID: createID, diskID: writableID)
    _ = try await store.reservePreparation(PreparationReservationRequest(
        id: "preparation-success", vmID: vmID, operationID: createID,
        bytes: 4_096, capacity: AdmissionCapacity(
            physicalMemoryBytes: 1, memoryReserveBytes: 0,
            filesystemCapacityBytes: 1 << 30,
            filesystemAvailableBytes: 1 << 30, diskReserveBytes: 0)))
    let volumeID = UUID().uuidString.lowercased()
    _ = try await store.acceptOperation(OperationAcceptance(
        id: "volume-success", kind: "test", createdAt: timestamp))
    let volume = try await storage.createVolume(
        id: volumeID, name: "retained-volume", capacityBytes: capacity,
        operationID: "volume-success")
    try await storage.attachVolume(
        id: volumeID, vmID: vmID, destination: "/data", readOnly: false)
    _ = try await store.failCreation(
        vmID: vmID, operationID: createID,
        errorCode: "PREPARATION_FAILED", completedAt: timestamp)
    let coordinator = JobCleanupCoordinator(
        store: store, storage: storage, time: FixtureClock())
    await coordinator.processNow(vmID: vmID)
    let finalVolume = try await store.disk(id: volumeID)
    return SuccessReport(
        vmState: try await store.vm(id: vmID).observedState.rawValue,
        cleanupState: try await store.cleanupIntent(vmID: vmID)!.state,
        writableState: try await store.disk(id: writableID).state.rawValue,
        writableExists: FileManager.default.fileExists(atPath: writable.path),
        volumeState: finalVolume.state.rawValue,
        volumeExists: FileManager.default.fileExists(atPath:
            storageRoot.appendingPathComponent(volume.disk.relativePath).path),
        volumeAttachmentCount: finalVolume.attachments.count,
        createOperationState: try await store.operation(id: createID).state.rawValue,
        preparationBytes: try await store.resourceReservations().preparationBytes)
}

private func retryCase(_ root: URL) async throws -> RetryReport {
    let store = try StateStore(root: root.appendingPathComponent("state"))
    let failure = UnlinkFailure()
    let storageRoot = root.appendingPathComponent("storage")
    let storage = try DiskStorageService(
        root: storageRoot, state: store, faultHandler: failure.call)
    let vmID = "job-retry", createID = "create-retry"
    let writableID = UUID().uuidString.lowercased()
    _ = try await createJob(
        store: store, storage: storage, storageRoot: storageRoot, vmID: vmID,
        createID: createID, diskID: writableID)
    _ = try await store.completeCreation(
        vmID: vmID, operationID: createID, completedAt: timestamp)
    _ = try await store.beginAdmittedRun(RunCreation(
        id: "run-retry", vmID: vmID, operationID: "start-retry",
        ownerInstanceID: "owner-retry", createdAt: timestamp,
        leases: [RunLease(id: "lease-retry", diskID: writableID)],
        reservations: [
            RunReservation(id: "memory-retry", kind: .guestMemory, bytes: 64),
            RunReservation(id: "overhead-retry", kind: .hostOverhead, bytes: 16),
            RunReservation(id: "growth-retry", kind: .diskGrowth, bytes: 16),
        ]), capacity: AdmissionCapacity(
            physicalMemoryBytes: 1 << 30, memoryReserveBytes: 0,
            filesystemCapacityBytes: 1 << 30,
            filesystemAvailableBytes: 1 << 30, diskReserveBytes: 0))
    let executionID = "11111111-1111-4111-8111-111111111111"
    let executionOperationID = "22222222-2222-4222-8222-222222222222"
    let canonicalRequest = Data("{\"argv\":[\"/bin/true\"]}".utf8)
    let digest = SHA256.hash(data: canonicalRequest)
        .map { String(format: "%02x", $0) }.joined()
    _ = try await store.beginExecution(ExecutionAcceptance(
        id: executionID, vmID: vmID, runID: "run-retry",
        operationID: executionOperationID, kind: .primary,
        canonicalRequest: canonicalRequest,
        requestDigest: digest, createdAt: timestamp, readyGuestChannel: true))
    _ = try await store.finishExecution(
        id: executionID, requestDigest: digest,
        evidence: ExecutionResultEvidence(
            reason: .exited, exitCode: 7, observedAt: timestamp))
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "stop-retry", vmID: vmID, runID: "run-retry",
        kind: "cancel-start", createdAt: timestamp))
    _ = try await store.confirmLifecycleTermination(
        runID: "run-retry", ownerInstanceID: "owner-retry", at: timestamp,
        evidence: Data("{\"source\":\"fixture\"}".utf8),
        operationID: "stop-retry", disposition: .stopped)
    let clock = FixtureClock()
    let first = JobCleanupCoordinator(store: store, storage: storage, time: clock)
    await first.processNow(vmID: vmID)
    let retained = try await store.cleanupIntent(vmID: vmID)!
    let retainedDisk = try await store.disk(id: writableID)
    await clock.advance(3)
    let recovered = try DiskStorageService(root: storageRoot, state: store)
    let restarted = JobCleanupCoordinator(store: store, storage: recovered, time: clock)
    await restarted.processNow(vmID: vmID)
    let final = try await store.cleanupIntent(vmID: vmID)!
    let execution = try await store.execution(id: executionID)
    return RetryReport(
        retainedState: retained.state,
        retainedAttemptCount: retained.attemptCount,
        retainedError: retained.lastError,
        retainedDiskState: retainedDisk.state.rawValue,
        operationID: retained.operationID,
        finalState: try await store.vm(id: vmID).observedState.rawValue,
        finalCleanupState: final.state, finalAttemptCount: final.attemptCount,
        retainedExecutionState: execution.state.rawValue,
        retainedExecutionReason: execution.reason?.rawValue,
        retainedExecutionExitCode: execution.exitCode)
}

private func retainedCase(_ root: URL) async throws -> RetainedReport {
    let store = try StateStore(root: root.appendingPathComponent("state"))
    let storageRoot = root.appendingPathComponent("storage")
    let storage = try DiskStorageService(root: storageRoot, state: store)
    let vmID = "job-retained", createID = "create-retained"
    let diskID = UUID().uuidString.lowercased()
    let disk = try await createJob(
        store: store, storage: storage, storageRoot: storageRoot, vmID: vmID,
        createID: createID, diskID: diskID)
    _ = try await store.completeCreation(
        vmID: vmID, operationID: createID, completedAt: timestamp)
    _ = try await store.beginAdmittedRun(RunCreation(
        id: "run-retained", vmID: vmID, operationID: "start-retained",
        ownerInstanceID: "owner-retained", createdAt: timestamp,
        leases: [RunLease(id: "lease-retained", diskID: diskID)],
        reservations: [
            RunReservation(id: "memory-retained", kind: .guestMemory, bytes: 64),
            RunReservation(id: "overhead-retained", kind: .hostOverhead, bytes: 16),
            RunReservation(id: "growth-retained", kind: .diskGrowth, bytes: 16),
        ]), capacity: AdmissionCapacity(
            physicalMemoryBytes: 1 << 30, memoryReserveBytes: 0,
            filesystemCapacityBytes: 1 << 30,
            filesystemAvailableBytes: 1 << 30, diskReserveBytes: 0))
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "stop-retained", vmID: vmID, runID: "run-retained",
        kind: "cancel-start", createdAt: timestamp))
    _ = try await store.recordTerminationUnknown(
        runID: "run-retained", ownerInstanceID: "owner-retained",
        operationID: "stop-retained", errorCode: "WORKER_UNKNOWN",
        recordedAt: timestamp)
    let coordinator = JobCleanupCoordinator(
        store: store, storage: storage, time: FixtureClock())
    await coordinator.processNow(vmID: vmID)
    let run = try await store.run(id: "run-retained")
    return RetainedReport(
        vmState: try await store.vm(id: vmID).observedState.rawValue,
        cleanupState: try await store.cleanupIntent(vmID: vmID)!.state,
        diskState: try await store.disk(id: diskID).state.rawValue,
        diskExists: FileManager.default.fileExists(atPath: disk.path),
        liveLeaseCount: run.liveLeaseCount,
        liveReservationBytes: run.liveReservationBytes)
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard arguments.count == 2, arguments[0] == "suite" else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let evidence = URL(fileURLWithPath: arguments[1], isDirectory: true)
            try FileManager.default.createDirectory(
                at: evidence, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let successRoot = evidence.appendingPathComponent("success")
            let retryRoot = evidence.appendingPathComponent("retry")
            let retainedRoot = evidence.appendingPathComponent("retained")
            for root in [successRoot, retryRoot, retainedRoot] {
                try FileManager.default.createDirectory(
                    at: root, withIntermediateDirectories: true)
            }
            let success = try await successCase(successRoot)
            let retry = try await retryCase(retryRoot)
            let retained = try await retainedCase(retainedRoot)
            let store = try StateStore(root: evidence.appendingPathComponent("version-state"))
            let report = Report(
                schemaVersion: 1, migratedVersion: try await store.inspect().schemaVersion,
                success: success, retry: retry, retained: retained)
            let data = try JSONEncoder().encode(report)
            try data.write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
            FileHandle.standardOutput.write(data + Data("\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("koala-cleanup-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
