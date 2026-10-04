import Foundation
import KoalaCore
@_spi(Testing) @testable import KoalaRuntime
import KoalaStorage
import Testing

private let jobTime = Date(timeIntervalSince1970: 1_790_985_600)
private let jobTimestamp = "2026-10-03T00:00:00.000Z"
private let jobCapacity: Int64 = 128 * 1024 * 1024

private actor CleanupTestClock: JobCleanupTimeSource {
    private var value: Date
    init(_ value: Date = jobTime) { self.value = value }
    func now() async -> Date { value }
    func advance(_ seconds: TimeInterval) { value = value.addingTimeInterval(seconds) }
    func sleep(until deadline: Date) async throws {
        _ = deadline
        try await Task.sleep(for: .seconds(3_600))
    }
}

private final class UnlinkFailures: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    init(_ count: Int = 1) { remaining = count }
    func call(_ point: StorageFaultPoint) throws {
        guard point == .unlink else { return }
        let shouldFail = lock.withLock {
            if remaining == 0 { return false }
            remaining -= 1; return true
        }
        if shouldFail { throw StorageError.filesystem("injected unlink failure") }
    }
}

private struct PreparationFault: Error {}

private func waitForCleanup(
    _ store: StateStore, vmID: String, state expected: String,
    attempts: Int = 100
) async throws {
    for _ in 0..<attempts {
        if try await store.cleanupIntent(vmID: vmID)?.state == expected { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("cleanup did not reach \(expected) after startup rescan")
}

private struct CleanupFixture {
    let root: URL
    let store: StateStore
    let storage: DiskStorageService
    let storageRoot: URL
    let vmID: String
    let writableID: String
    let writableURL: URL

    static func make(
        _ name: String, fault: DiskStorageService.FaultHandler? = nil
    ) async throws -> CleanupFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w03b-\(name)-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try StateStore(root: root.appendingPathComponent("state"))
        let storageRoot = root.appendingPathComponent("storage")
        let storage = try DiskStorageService(
            root: storageRoot, state: store, faultHandler: fault)
        let vmID = "job-\(name)-\(UUID().uuidString.lowercased())"
        let writableID = UUID().uuidString.lowercased()
        let createID = "create-\(name)"
        _ = try await store.createVM(VMCreation(
            id: vmID, name: vmID, mode: .job, cleanupPolicy: .remove,
            normalizedSpec: Data("{}".utf8), imageDigest: "sha256:image",
            runtimeDigest: "sha256:runtime", profileID: "lean-v1",
            operationID: createID, createdAt: jobTimestamp))
        _ = try await storage.createWritableDisk(
            id: writableID, vmID: vmID, capacityBytes: jobCapacity,
            operationID: createID)
        _ = try await store.reservePreparation(PreparationReservationRequest(
            id: "preparation-\(name)", vmID: vmID, operationID: createID,
            bytes: 4_096, capacity: AdmissionCapacity(
                physicalMemoryBytes: 1, memoryReserveBytes: 0,
                filesystemCapacityBytes: 1 << 30,
                filesystemAvailableBytes: 1 << 30, diskReserveBytes: 0)))
        _ = try await store.failCreation(
            vmID: vmID, operationID: createID,
            errorCode: "PREPARATION_FAILED", completedAt: jobTimestamp)
        return CleanupFixture(
            root: root, store: store, storage: storage, storageRoot: storageRoot,
            vmID: vmID,
            writableID: writableID,
            writableURL: storageRoot.appendingPathComponent(
                "vms/\(vmID)/writable.ext4"))
    }
}

@Test func cleanupDeletesPrivateDiskAndPreservesNamedVolumeAndHistory() async throws {
    let fixture = try await CleanupFixture.make("success")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let volumeID = UUID().uuidString.lowercased()
    _ = try await fixture.store.acceptOperation(OperationAcceptance(
        id: "volume-success", kind: "test", createdAt: jobTimestamp))
    let volume = try await fixture.storage.createVolume(
        id: volumeID, name: "survivor", capacityBytes: jobCapacity,
        operationID: "volume-success")
    try await fixture.storage.attachVolume(
        id: volumeID, vmID: fixture.vmID, destination: "/data", readOnly: false)
    let clock = CleanupTestClock()
    let coordinator = JobCleanupCoordinator(
        store: fixture.store, storage: fixture.storage, time: clock)
    await coordinator.processNow(vmID: fixture.vmID)

    #expect(try await fixture.store.vm(id: fixture.vmID).observedState == .deleted)
    #expect(try await fixture.store.cleanupIntent(vmID: fixture.vmID)?.state == "done")
    #expect(try await fixture.store.disk(id: fixture.writableID).state == .deleted)
    #expect(!FileManager.default.fileExists(atPath: fixture.writableURL.path))
    let surviving = try await fixture.store.disk(id: volumeID)
    #expect(surviving.state == .ready && surviving.attachments.isEmpty)
    #expect(FileManager.default.fileExists(atPath:
        fixture.storageRoot.appendingPathComponent(volume.disk.relativePath).path))
    #expect(try await fixture.store.operation(id: "create-success").state == .failed)
    #expect(try await fixture.store.resourceReservations().preparationBytes == 0)
}

@Test func cleanupHandlesAbsentAndStagedPreparationWithoutLeaking() async throws {
    for faultPoint in [StorageFaultPoint.clone, .publish] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w03b-partial-\(faultPoint.rawValue)-\(UUID().uuidString.lowercased())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try StateStore(root: root.appendingPathComponent("state"))
        let storageRoot = root.appendingPathComponent("storage")
        let storage = try DiskStorageService(
            root: storageRoot, state: store,
            faultHandler: { point in
                if point == faultPoint { throw PreparationFault() }
            })
        let suffix = faultPoint.rawValue
        let vmID = "job-partial-\(suffix)"
        let createID = "create-partial-\(suffix)"
        let diskID = UUID().uuidString.lowercased()
        _ = try await store.createVM(VMCreation(
            id: vmID, name: vmID, mode: .job, cleanupPolicy: .remove,
            normalizedSpec: Data("{}".utf8), imageDigest: "sha256:image",
            runtimeDigest: "sha256:runtime", profileID: "lean-v1",
            operationID: createID, createdAt: jobTimestamp))
        await #expect(throws: PreparationFault.self) {
            _ = try await storage.createWritableDisk(
                id: diskID, vmID: vmID, capacityBytes: jobCapacity,
                operationID: createID)
        }
        #expect(try await store.disk(id: diskID).state == .preparing)
        _ = try await store.failCreation(
            vmID: vmID, operationID: createID,
            errorCode: "PREPARATION_FAILED", completedAt: jobTimestamp)
        let recoveredStorage = try DiskStorageService(root: storageRoot, state: store)
        let coordinator = JobCleanupCoordinator(
            store: store, storage: recoveredStorage, time: CleanupTestClock())
        await coordinator.processNow(vmID: vmID)
        #expect(try await store.vm(id: vmID).observedState == .deleted)
        #expect(try await store.disk(id: diskID).state == .deleted)
        #expect(!FileManager.default.fileExists(atPath:
            storageRoot.appendingPathComponent("vms/\(vmID)/writable.ext4").path))
    }
}

@Test func terminationUnknownRetainsThenConfirmedTerminationCleans() async throws {
    let fixture = try await CleanupFixture.make("unknown")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    // Recreate a lifecycle-shaped job because the shared fixture models preparation failure.
    let vmID = "job-live-\(UUID().uuidString.lowercased())"
    let createID = "create-live"
    let diskID = UUID().uuidString.lowercased()
    _ = try await fixture.store.createVM(VMCreation(
        id: vmID, name: vmID, mode: .job, cleanupPolicy: .remove,
        normalizedSpec: Data("{}".utf8), imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: createID, createdAt: jobTimestamp))
    _ = try await fixture.storage.createWritableDisk(
        id: diskID, vmID: vmID, capacityBytes: jobCapacity, operationID: createID)
    _ = try await fixture.store.completeCreation(
        vmID: vmID, operationID: createID, completedAt: jobTimestamp)
    _ = try await fixture.store.beginAdmittedRun(RunCreation(
        id: "run-live", vmID: vmID, operationID: "start-live",
        ownerInstanceID: "owner-live", createdAt: jobTimestamp,
        leases: [RunLease(id: "lease-live", diskID: diskID)],
        reservations: [RunReservation(
            id: "memory-live", kind: .guestMemory, bytes: 64),
            RunReservation(id: "overhead-live", kind: .hostOverhead, bytes: 16),
            RunReservation(id: "growth-live", kind: .diskGrowth, bytes: 16)]),
        capacity: AdmissionCapacity(
            physicalMemoryBytes: 1 << 30, memoryReserveBytes: 0,
            filesystemCapacityBytes: 1 << 30,
            filesystemAvailableBytes: 1 << 30,
            diskReserveBytes: 0))
    _ = try await fixture.store.beginStop(LifecycleOperationRequest(
        id: "stop-live", vmID: vmID, runID: "run-live",
        kind: "cancel-start", createdAt: jobTimestamp))
    _ = try await fixture.store.recordTerminationUnknown(
        runID: "run-live", ownerInstanceID: "owner-live",
        operationID: "stop-live", errorCode: "WORKER_UNKNOWN",
        recordedAt: jobTimestamp)
    let coordinator = JobCleanupCoordinator(
        store: fixture.store, storage: fixture.storage, time: CleanupTestClock())
    await coordinator.processNow(vmID: vmID)
    #expect(try await fixture.store.vm(id: vmID).observedState == .terminationUnknown)
    #expect(try await fixture.store.disk(id: diskID).state == .ready)
    #expect(try await fixture.store.run(id: "run-live").liveLeaseCount == 1)

    _ = try await fixture.store.beginStop(LifecycleOperationRequest(
        id: "stop-live-confirmed", vmID: vmID, runID: "run-live",
        kind: "stop", createdAt: jobTimestamp))
    _ = try await fixture.store.confirmLifecycleTermination(
        runID: "run-live", ownerInstanceID: "owner-live", at: jobTimestamp,
        evidence: Data("{\"source\":\"test\"}".utf8),
        operationID: "stop-live-confirmed", disposition: .stopped)
    await coordinator.processNow(vmID: vmID)
    #expect(try await fixture.store.vm(id: vmID).observedState == .deleted)
    #expect(try await fixture.store.run(id: "run-live").liveLeaseCount == 0)
}

@Test func cleanupRetrySurvivesCoordinatorRestartAfterUnlinkFailure() async throws {
    let failure = UnlinkFailures()
    let fixture = try await CleanupFixture.make("retry", fault: failure.call)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let clock = CleanupTestClock()
    let first = JobCleanupCoordinator(
        store: fixture.store, storage: fixture.storage, time: clock)
    await first.processNow(vmID: fixture.vmID)
    let retained = try #require(await fixture.store.cleanupIntent(vmID: fixture.vmID))
    #expect(retained.state == "removing" && retained.attemptCount == 1)
    #expect(retained.retryAfter != nil && retained.lastError == "CLEANUP_FAILED")
    #expect(try await fixture.store.disk(id: fixture.writableID).state == .deleting)

    await clock.advance(3)
    let recoveredStorage = try DiskStorageService(
        root: fixture.storageRoot, state: fixture.store)
    let restarted = JobCleanupCoordinator(
        store: fixture.store, storage: recoveredStorage, time: clock)
    try await restarted.start()
    try await waitForCleanup(fixture.store, vmID: fixture.vmID, state: "done")
    #expect(try await fixture.store.vm(id: fixture.vmID).observedState == .deleted)
    #expect(try await fixture.store.cleanupIntent(vmID: fixture.vmID)?.attemptCount == 0)
}

@Test func repeatedFailureAdvancesBackoffWithoutReplayingCompletedCheckpoints() async throws {
    let failure = UnlinkFailures(2)
    let fixture = try await CleanupFixture.make("backoff", fault: failure.call)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let clock = CleanupTestClock()
    let coordinator = JobCleanupCoordinator(
        store: fixture.store, storage: fixture.storage, time: clock)
    await coordinator.processNow(vmID: fixture.vmID)
    #expect(try await fixture.store.cleanupIntent(vmID: fixture.vmID)?.attemptCount == 1)
    await clock.advance(3)
    await coordinator.processNow(vmID: fixture.vmID)
    let second = try #require(await fixture.store.cleanupIntent(vmID: fixture.vmID))
    #expect(second.attemptCount == 2)
    #expect(second.checkpoint == "attachments-detached")
    await clock.advance(5)
    let recovered = try DiskStorageService(
        root: fixture.storageRoot, state: fixture.store)
    let restarted = JobCleanupCoordinator(
        store: fixture.store, storage: recovered, time: clock)
    await restarted.processNow(vmID: fixture.vmID)
    #expect(try await fixture.store.cleanupIntent(vmID: fixture.vmID)?.state == "done")
}

@Test func symlinkSubstitutionRetainsJobAndRecordsRedactedFailure() async throws {
    let fixture = try await CleanupFixture.make("symlink")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let sensitive = fixture.root.appendingPathComponent("sensitive")
    try Data("retain".utf8).write(to: sensitive)
    try FileManager.default.removeItem(at: fixture.writableURL)
    try FileManager.default.createSymbolicLink(
        at: fixture.writableURL, withDestinationURL: sensitive)
    let coordinator = JobCleanupCoordinator(
        store: fixture.store, storage: fixture.storage, time: CleanupTestClock())
    await coordinator.processNow(vmID: fixture.vmID)
    let intent = try #require(await fixture.store.cleanupIntent(vmID: fixture.vmID))
    #expect(intent.state == "removing")
    #expect(intent.lastError == "STORAGE_IDENTITY_MISMATCH")
    #expect(try Data(contentsOf: sensitive) == Data("retain".utf8))
    #expect(try await fixture.store.disk(id: fixture.writableID).state == .ready)
}

@Test func explicitRemovalFinishesItsOwnRemoveOperation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w07b1-remove-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root.appendingPathComponent("state"))
    let storage = try DiskStorageService(root: root.appendingPathComponent("storage"), state: store)
    let vmID = "env-\(UUID().uuidString.lowercased())"
    _ = try await store.createVM(VMCreation(
        id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: Data("{}".utf8), imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: "create-env", createdAt: jobTimestamp))
    _ = try await storage.createWritableDisk(
        id: UUID().uuidString.lowercased(), vmID: vmID, capacityBytes: jobCapacity,
        operationID: "create-env")
    _ = try await store.completeCreation(vmID: vmID, operationID: "create-env", completedAt: jobTimestamp)
    // DELETE /v1/vms/{id} records the removal under its own operation.
    _ = try await store.beginVMDeletion(LifecycleOperationRequest(
        id: "remove-requested", vmID: vmID, kind: "remove", createdAt: jobTimestamp))
    let coordinator = JobCleanupCoordinator(store: store, storage: storage, time: CleanupTestClock())
    await coordinator.processNow(vmID: vmID)
    #expect(try await store.vm(id: vmID).observedState == .deleted)
    #expect(try await store.operation(id: "remove-requested").state == .succeeded)
    #expect(try await store.nonterminalOperations(kinds: ["remove"]).isEmpty)
    await #expect(throws: StateStoreError.self) {
        _ = try await store.operation(id: JobCleanupCoordinator.stableUUID("job-cleanup:\(vmID)"))
    }
}
