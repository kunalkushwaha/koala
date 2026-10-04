import Foundation
import Testing
@_spi(Testing) @testable import KoalaCore

private let cleanupTime = "2026-10-03T00:00:00.000Z"

private func cleanupRoot(_ name: String) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w03b-core-\(name)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func cleanupJob(_ store: StateStore, id: String) async throws {
    _ = try await store.createVM(VMCreation(
        id: id, name: id, mode: .job, cleanupPolicy: .remove,
        normalizedSpec: Data("{}".utf8), imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: "create-\(id)", createdAt: cleanupTime))
}

@Test func stateV4MigrationMatchesContractAndPersistsCleanupAttempts() async throws {
    let testFile = URL(fileURLWithPath: #filePath)
    let repo = testFile.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 4) == Data(
        contentsOf: repo.appendingPathComponent("docs/contracts/state-v4.sql")))
    let root = try cleanupRoot("migration")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    try await cleanupJob(store, id: "job-v4")
    _ = try await store.failCreation(
        vmID: "job-v4", operationID: "create-job-v4",
        errorCode: "PREP_FAILED", completedAt: cleanupTime)
    let failed = try await store.recordCleanupFailure(
        vmID: "job-v4", checkpoint: "creation-failed",
        retryAfter: "2026-10-03T00:00:02.000Z", errorCode: "CLEANUP_FAILED")
    #expect(failed.attemptCount == 1)
    #expect(failed.lastError == "CLEANUP_FAILED")
    #expect(try await store.inspect().schemaVersion == StateStore.supportedSchemaVersion)
}

@Test func cleanupStateKeepsTerminationGateAndReleasesOnlyOperationResources() async throws {
    let root = try cleanupRoot("gate")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    try await cleanupJob(store, id: "job-gate")
    _ = try await store.completeCreation(
        vmID: "job-gate", operationID: "create-job-gate", completedAt: cleanupTime)
    _ = try await store.beginAdmittedRun(RunCreation(
        id: "run-gate", vmID: "job-gate", operationID: "start-gate",
        ownerInstanceID: "owner-gate", createdAt: cleanupTime,
        leases: [], reservations: [
            RunReservation(id: "memory-gate", kind: .guestMemory, bytes: 64),
            RunReservation(id: "overhead-gate", kind: .hostOverhead, bytes: 16),
            RunReservation(id: "growth-gate", kind: .diskGrowth, bytes: 16),
        ]), capacity: AdmissionCapacity(
            physicalMemoryBytes: 1024, memoryReserveBytes: 0,
            filesystemCapacityBytes: 1024, filesystemAvailableBytes: 1024,
            diskReserveBytes: 0))
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "stop-gate", vmID: "job-gate", runID: "run-gate",
        kind: "cancel-start", createdAt: cleanupTime))
    _ = try await store.recordTerminationUnknown(
        runID: "run-gate", ownerInstanceID: "owner-gate",
        operationID: "stop-gate", errorCode: "WORKER_UNKNOWN",
        recordedAt: cleanupTime)
    await #expect(throws: StateStoreError.self) {
        try await store.markCleanupRemovingIfTerminated(
            vmID: "job-gate", checkpoint: "unsafe")
    }
    #expect(try await store.run(id: "run-gate").liveReservationBytes == 96)
    #expect(try await store.cleanupIntent(vmID: "job-gate")?.state
            == "waiting_termination")
}
