import Foundation
import KoalaCore
import Testing

private let time = "2026-10-03T00:00:00Z"
private let later = "2026-10-03T00:01:00Z"

private func root(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c09a-\(name)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@discardableResult
private func create(
    _ store: StateStore, id: String, mode: VMMode = .environment
) async throws -> VMSnapshot {
    let operation = "create-\(id)"
    _ = try await store.createVM(VMCreation(
        id: id, name: "name-\(id)", mode: mode,
        cleanupPolicy: mode == .job ? .remove : .retain,
        normalizedSpec: Data("{\"name\":\"\(id)\"}".utf8),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
        profileID: "lean-v1", operationID: operation, createdAt: time))
    return try await store.completeCreation(
        vmID: id, operationID: operation, completedAt: time)
}

@discardableResult
private func start(
    _ store: StateStore, id: String, owner: String = "owner"
) async throws -> RunSnapshot {
    try await store.beginAdmittedRun(RunCreation(
        id: "run-\(id)", vmID: id, operationID: "start-\(id)",
        ownerInstanceID: owner, ownerPID: 4321, ownerStartIdentity: "start-identity",
        createdAt: time, leases: [], reservations: [
            RunReservation(id: "guest-\(id)", kind: .guestMemory, bytes: 512),
            RunReservation(id: "overhead-\(id)", kind: .hostOverhead, bytes: 128),
            RunReservation(id: "growth-\(id)", kind: .diskGrowth, bytes: 64),
        ]), capacity: AdmissionCapacity(
            physicalMemoryBytes: 1_000_000, memoryReserveBytes: 0,
            filesystemCapacityBytes: 1_000_000,
            filesystemAvailableBytes: 1_000_000, diskReserveBytes: 0))
}

@Test func lifecycleUncertaintyRetainsUntilExactOwnerConfirms() async throws {
    let directory = try root("uncertain")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    try await create(store, id: "persistent")
    try await start(store, id: "persistent")
    _ = try await store.markRunReady(
        runID: "run-persistent", ownerInstanceID: "owner", completedAt: time)
    _ = try await store.markRunDegraded(
        runID: "run-persistent", ownerInstanceID: "owner")
    _ = try await store.markRunRecovered(
        runID: "run-persistent", ownerInstanceID: "owner")
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "stop-1", vmID: "persistent", runID: "run-persistent",
        kind: "stop", createdAt: time))
    let unknown = try await store.recordTerminationUnknown(
        runID: "run-persistent", ownerInstanceID: "owner",
        operationID: "stop-1", errorCode: "WORKER_UNREACHABLE", recordedAt: later)
    #expect(unknown.observedState == .terminationUnknown)
    let retained = try await store.run(id: "run-persistent")
    #expect(retained.liveReservationBytes == 704)
    await #expect(throws: StateStoreError.self) {
        try await store.beginAdmittedRun(RunCreation(
            id: "replacement", vmID: "persistent", operationID: "start-replacement",
            ownerInstanceID: "other", createdAt: later,
            leases: [], reservations: []), capacity: AdmissionCapacity(
                physicalMemoryBytes: 1, memoryReserveBytes: 0,
                filesystemCapacityBytes: 1, filesystemAvailableBytes: 1,
                diskReserveBytes: 0))
    }
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "stop-2", vmID: "persistent", runID: "run-persistent",
        kind: "stop", createdAt: later))
    await #expect(throws: StateStoreError.self) {
        try await store.confirmLifecycleTermination(
            runID: "run-persistent", ownerInstanceID: "wrong", at: later,
            evidence: Data("{\"observed\":\"stopped\"}".utf8), operationID: "stop-2",
            disposition: .stopped)
    }
    let stopped = try await store.confirmLifecycleTermination(
        runID: "run-persistent", ownerInstanceID: "owner", at: later,
        evidence: Data("{\"observed\":\"stopped\"}".utf8), operationID: "stop-2",
        disposition: .stopped)
    #expect(stopped.observedState == .stopped)
    #expect(try await store.run(id: "run-persistent").liveReservationBytes == 0)
}

@Test func jobConfirmationEntersCleanupAndDeletionIsExplicitlyProven() async throws {
    let directory = try root("job")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    try await create(store, id: "job", mode: .job)
    try await start(store, id: "job")
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "cancel-job", vmID: "job", runID: "run-job",
        kind: "cancel-start", createdAt: time))
    let deleting = try await store.confirmLifecycleTermination(
        runID: "run-job", ownerInstanceID: "owner", at: later,
        evidence: Data("{\"observed\":\"stopped\"}".utf8),
        operationID: "cancel-job", disposition: .failed,
        failureCode: "BOOT_CANCELLED")
    #expect(deleting.observedState == .deleting)
    #expect(try await store.cleanupIntent(vmID: "job")?.state == "removing")
    _ = try await store.beginVMDeletion(LifecycleOperationRequest(
        id: "remove-job", vmID: "job", kind: "remove", createdAt: later))
    let deleted = try await store.finishVMDeletion(
        vmID: "job", operationID: "remove-job", completedAt: later)
    #expect(deleted.observedState == .deleted)
    #expect(try await store.cleanupIntent(vmID: "job")?.state == "done")
}

@Test func stoppedSpecReplacementIsSingleGenerationAndIdentityPreserving() async throws {
    let directory = try root("spec")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    try await create(store, id: "spec")
    let outcomes = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
        for marker in ["a", "b"] {
            group.addTask {
                do {
                    _ = try await store.replaceStoppedSpec(SpecAppend(
                        vmID: "spec", expectedGeneration: 1,
                        normalizedSpec: Data("{\"marker\":\"\(marker)\"}".utf8),
                        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
                        profileID: "lean-v1", createdAt: later))
                    return true
                } catch { return false }
            }
        }
        var values: [Bool] = []
        for await value in group { values.append(value) }
        return values
    }
    #expect(outcomes.filter { $0 }.count == 1)
    #expect(try await store.currentSpec(vmID: "spec").generation == 2)
    for changed in [
        ("sha256:different", "sha256:runtime", "lean-v1"),
        ("sha256:image", "sha256:different", "lean-v1"),
        ("sha256:image", "sha256:runtime", "full-v1"),
    ] {
        await #expect(throws: StateStoreError.self) {
            try await store.replaceStoppedSpec(SpecAppend(
                vmID: "spec", expectedGeneration: 2, normalizedSpec: Data("{}".utf8),
                imageDigest: changed.0, runtimeDigest: changed.1,
                profileID: changed.2, createdAt: later))
        }
    }
}

@Test func recoveryInventoryBindsOwnerAndHasNoDesiredState() async throws {
    let directory = try root("inventory")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    try await create(store, id: "z-last")
    try await create(store, id: "a-first")
    try await start(store, id: "z-last", owner: "worker-instance")
    let inventory = try await store.recoveryInventory()
    let item = try #require(inventory.first)
    #expect(inventory.count == 1)
    #expect(item.vm.id == "z-last")
    #expect(item.run.ownerInstanceID == "worker-instance")
    #expect(item.run.ownerPID == 4321)
    #expect(item.run.ownerStartIdentity == "start-identity")
    #expect(item.run.bootSpecGeneration == item.run.appliedNetworkSpecGeneration)
    #expect(try await store.vms().map(\.id) == ["a-first", "z-last"])
}

@Test func creationFailureRoutesJobAndPersistentDifferently() async throws {
    let directory = try root("creation-failure")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    _ = try await store.createVM(VMCreation(
        id: "job", name: "job", mode: .job, cleanupPolicy: .remove,
        normalizedSpec: Data("{}".utf8), imageDigest: "image", runtimeDigest: "runtime",
        profileID: "lean", operationID: "create-job", createdAt: time))
    _ = try await store.createVM(VMCreation(
        id: "service", name: "service", mode: .service, cleanupPolicy: .retain,
        normalizedSpec: Data("{}".utf8), imageDigest: "image", runtimeDigest: "runtime",
        profileID: "lean", operationID: "create-service", createdAt: time))
    #expect(try await store.failCreation(
        vmID: "job", operationID: "create-job", errorCode: "PREPARE_FAILED",
        completedAt: later).observedState == .deleting)
    #expect(try await store.failCreation(
        vmID: "service", operationID: "create-service", errorCode: "PREPARE_FAILED",
        completedAt: later).observedState == .failed)

    _ = try await store.createVM(VMCreation(
        id: "cancelled", name: "cancelled", mode: .environment,
        cleanupPolicy: .retain, normalizedSpec: Data("{}".utf8),
        imageDigest: "image", runtimeDigest: "runtime", profileID: "lean",
        operationID: "create-cancelled", createdAt: time))
    let cancelled = try await store.cancelCreation(
        vmID: "cancelled", operationID: "create-cancelled", completedAt: later)
    #expect(cancelled.observedState == .deleting)
    #expect(try await store.operation(id: "create-cancelled").state == .cancelled)
    #expect(try await store.cleanupIntent(vmID: "cancelled")?.state == "removing")
    try await store.createDisk(DiskCreation(
        id: "named-volume", kind: .volume, name: "named-volume",
        relativePath: "volumes/named.ext4", capacityBytes: 4096))
    try await store.attachDisk(
        diskID: "named-volume", vmID: "cancelled", destination: "/data",
        readOnly: false)
    _ = try await store.beginVMDeletion(LifecycleOperationRequest(
        id: "remove-cancelled", vmID: "cancelled", kind: "remove", createdAt: later))
    await #expect(throws: StateStoreError.self) {
        try await store.finishVMDeletion(
            vmID: "cancelled", operationID: "remove-cancelled", completedAt: later)
    }
    try await store.detachDisk(diskID: "named-volume", vmID: "cancelled")
    #expect(try await store.finishVMDeletion(
        vmID: "cancelled", operationID: "remove-cancelled",
        completedAt: later).observedState == .deleted)
    #expect(try await store.disk(id: "named-volume").state == .ready)
}

@Test func creationCompletionAndCancellationRaceCommitsOneOutcome() async throws {
    let directory = try root("create-race")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    _ = try await store.createVM(VMCreation(
        id: "race", name: "race", mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: Data("{}".utf8), imageDigest: "image", runtimeDigest: "runtime",
        profileID: "lean", operationID: "create-race", createdAt: time))
    let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
        group.addTask {
            do {
                _ = try await store.completeCreation(
                    vmID: "race", operationID: "create-race", completedAt: later)
                return true
            } catch { return false }
        }
        group.addTask {
            do {
                _ = try await store.cancelCreation(
                    vmID: "race", operationID: "create-race", completedAt: later)
                return true
            } catch { return false }
        }
        var values: [Bool] = []
        for await value in group { values.append(value) }
        return values
    }
    #expect(results.filter { $0 }.count == 1)
    let vm = try await store.vm(id: "race")
    let operation = try await store.operation(id: "create-race")
    #expect(
        (vm.observedState == .stopped && operation.state == .succeeded)
            || (vm.observedState == .deleting && operation.state == .cancelled))
}

@Test func confirmedFailedPersistentVMStartsAgainWithFreshAdmission() async throws {
    let directory = try root("restart-failed")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    let capacity = AdmissionCapacity(
        physicalMemoryBytes: 1_000_000, memoryReserveBytes: 0,
        filesystemCapacityBytes: 1_000_000, filesystemAvailableBytes: 1_000_000,
        diskReserveBytes: 0)
    func again(_ id: String, run: String) async throws -> RunSnapshot {
        try await store.beginAdmittedRun(RunCreation(
            id: run, vmID: id, operationID: "start-\(run)",
            ownerInstanceID: "owner-2", createdAt: later, leases: [], reservations: [
                RunReservation(id: "guest-\(run)", kind: .guestMemory, bytes: 512),
                RunReservation(id: "overhead-\(run)", kind: .hostOverhead, bytes: 128),
                RunReservation(id: "growth-\(run)", kind: .diskGrowth, bytes: 64),
            ]), capacity: capacity)
    }

    // A crashed run confirmed absent: the VM is Failed and owns nothing.
    try await create(store, id: "crashed")
    try await start(store, id: "crashed")
    _ = try await store.markRunReady(runID: "run-crashed", ownerInstanceID: "owner", completedAt: time)
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "stop-crashed", vmID: "crashed", runID: "run-crashed", kind: "stop", createdAt: time))
    let failed = try await store.confirmLifecycleTermination(
        runID: "run-crashed", ownerInstanceID: "owner", at: later,
        evidence: Data("{\"source\":\"test\"}".utf8), operationID: "stop-crashed",
        disposition: .failed, failureCode: "WORKER_LOST")
    #expect(failed.observedState == .failed)
    let restarted = try await again("crashed", run: "run-crashed-2")
    #expect(restarted.liveReservationBytes == 704)
    #expect(try await store.vm(id: "crashed").observedState == .starting)

    // Unconfirmed termination keeps the VM unstartable.
    try await create(store, id: "uncertain")
    try await start(store, id: "uncertain")
    _ = try await store.markRunReady(runID: "run-uncertain", ownerInstanceID: "owner", completedAt: time)
    _ = try await store.beginStop(LifecycleOperationRequest(
        id: "stop-uncertain", vmID: "uncertain", runID: "run-uncertain", kind: "stop", createdAt: time))
    _ = try await store.recordTerminationUnknown(
        runID: "run-uncertain", ownerInstanceID: "owner", operationID: "stop-uncertain",
        errorCode: "WORKER_UNREACHABLE", recordedAt: later)
    await #expect(throws: StateStoreError.self) { _ = try await again("uncertain", run: "run-uncertain-2") }
}

@Test func specReplacementCarriesTheImageRootReferencesOnly() async throws {
    // W01F: the launch resolver looks up a VM's prepared image (or catalog
    // root) by "<vmID>:<generation>", so a new generation must keep it.
    let directory = try root("carry")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try StateStore(root: directory)
    try await create(store, id: "carry")
    let kinds = ["prepared-ext4": "7", "catalog-root-ext4": "8", "oci-layer": "9"]
    for (kind, character) in kinds {
        let digest = "sha256:" + String(repeating: character, count: 64)
        try await store.recordArtifact(ArtifactRecord(
            digest: digest, kind: kind, relativePath: "\(kind)/\(character)", logicalBytes: 1, verifiedAt: time))
        try await store.addArtifactReference(digest: digest, ownerKind: .vmSpec, ownerID: "carry:1")
    }
    _ = try await store.replaceStoppedSpec(SpecAppend(
        vmID: "carry", expectedGeneration: 1, normalizedSpec: Data("{\"marker\":\"b\"}".utf8),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime", profileID: "lean-v1", createdAt: later))
    let second = try await store.artifactReferences(ownerKind: .vmSpec, ownerID: "carry:2").map(\.kind).sorted()
    #expect(second == ["catalog-root-ext4", "prepared-ext4"])
    #expect(try await store.artifactReferences(ownerKind: .vmSpec, ownerID: "carry:1").count == 3,
            "the previous generation keeps its references until deletion")
}
