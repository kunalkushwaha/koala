import Darwin
import Foundation
import KoalaAPI
import KoalaCore
import Testing
@testable import KoalaStorage

private let capacity: Int64 = 128 * 1024 * 1024

private func root(_ name: String) throws -> URL {
    let value = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c05-\(name)-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
    return value
}

private func operation(_ store: StateStore, id: String, kind: String = "test") async throws {
    _ = try await store.acceptOperation(OperationAcceptance(
        id: id, kind: kind, createdAt: "2026-10-03T00:00:00.000Z"))
}

private func vm(_ store: StateStore, id: String, operationID: String) async throws {
    _ = try await store.createVM(VMCreation(
        id: id, name: "vm-\(id.prefix(8))", mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: Data("{}".utf8), imageDigest: "sha256:" + String(repeating: "1", count: 64),
        runtimeDigest: "sha256:" + String(repeating: "2", count: 64), profileID: "lean",
        operationID: operationID, createdAt: "2026-10-03T00:00:00.000Z"))
    try await store.markVMStopped(id)
}

@Test func volumeCreationIsSparseIndependentAndInspectable() async throws {
    let base = try root("create"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let service = try DiskStorageService(
        root: base.appendingPathComponent("storage"), state: store)
    let firstID = UUID().uuidString.lowercased(), secondID = UUID().uuidString.lowercased()
    try await operation(store, id: "create-one")
    try await operation(store, id: "create-two")
    let first = try await service.createVolume(
        id: firstID, name: "first", capacityBytes: capacity, operationID: "create-one")
    let second = try await service.createVolume(
        id: secondID, name: "second", capacityBytes: capacity, operationID: "create-two")
    #expect(first.disk.state == .ready && second.disk.state == .ready)
    #expect(first.metrics.filesystemUUID != second.metrics.filesystemUUID)
    #expect(first.metrics.logicalBytes == capacity)
    #expect(first.metrics.allocatedBytes < capacity / 4)
    let listed = try await service.volumesView()
    #expect(listed.items.map(\.name) == ["first", "second"])
    #expect(listed.items.allSatisfy { $0.capacityBytes == capacity && !$0.leased })
}

@Test func attachmentAndFileLocksBlockDeletionAndAliases() async throws {
    let base = try root("leases"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let service = try DiskStorageService(root: base.appendingPathComponent("storage"), state: store)
    let diskID = UUID().uuidString.lowercased(), vmID = UUID().uuidString.lowercased()
    try await operation(store, id: "volume-create")
    _ = try await service.createVolume(
        id: diskID, name: "attached", capacityBytes: capacity, operationID: "volume-create")
    try await vm(store, id: vmID, operationID: "vm-create")
    try await service.attachVolume(id: diskID, vmID: vmID, destination: "/data", readOnly: false)
    try await operation(store, id: "delete-attached")
    await #expect(throws: StateStoreError.self) {
        try await service.deleteVolume(id: diskID, operationID: "delete-attached")
    }

    let lease = try await service.acquireFileLease(diskID: diskID)
    let disk = base.appendingPathComponent("storage/volumes/\(diskID)/data.ext4")
    let alias = base.appendingPathComponent("alias.ext4")
    #expect(link(disk.path, alias.path) == 0)
    let aliasFD = open(alias.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    #expect(aliasFD >= 0)
    #expect(flock(aliasFD, LOCK_EX | LOCK_NB) != 0)
    close(aliasFD)
    let symlink = base.appendingPathComponent("alias-link.ext4")
    #expect(Darwin.symlink(disk.path, symlink.path) == 0)
    #expect(open(symlink.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC) < 0)
    _ = lease

    try await service.detachVolume(id: diskID, vmID: vmID)
    let stillReady = try await store.disk(id: diskID)
    #expect(stillReady.state == .ready && stillReady.attachments.isEmpty)
    try await operation(store, id: "delete-file-locked")
    await #expect(throws: StorageError.self) {
        try await service.deleteVolume(id: diskID, operationID: "delete-file-locked")
    }
    _ = lease
}

@Test func writableCleanupCannotDeleteNamedVolume() async throws {
    let base = try root("cleanup"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let service = try DiskStorageService(root: base.appendingPathComponent("storage"), state: store)
    let vmID = UUID().uuidString.lowercased(), writableID = UUID().uuidString.lowercased()
    let volumeID = UUID().uuidString.lowercased()
    try await vm(store, id: vmID, operationID: "vm-and-disk")
    _ = try await service.createWritableDisk(
        id: writableID, vmID: vmID, capacityBytes: capacity, operationID: "vm-and-disk")
    try await operation(store, id: "volume-create")
    _ = try await service.createVolume(
        id: volumeID, name: "survivor", capacityBytes: capacity, operationID: "volume-create")
    try await operation(store, id: "writable-delete")
    try await service.deleteWritableDisk(id: writableID, operationID: "writable-delete")
    #expect(try await store.disk(id: writableID).state == .deleted)
    #expect(try await store.disk(id: volumeID).state == .ready)
    #expect(FileManager.default.fileExists(
        atPath: base.appendingPathComponent("storage/volumes/\(volumeID)/data.ext4").path))
}

@Test func volumeRoutesExposeAsyncStrictInputFailure() async throws {
    let base = try root("routes"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let storage = try DiskStorageService(root: base.appendingPathComponent("storage"), state: store)
    let operations = OperationService(store: store)
    let router = APIRouter(routes: VolumeRoutes.make(storage: storage, operations: operations))
    let response = await router.route(APIRequest(
        method: "POST", path: "/v1/volumes", headers: ["content-type": "application/json"],
        body: Data("{\"name\":\"bad/name\",\"sizeMiB\":128}".utf8)))
    #expect(response.status == 202)
    let receipt = try JSONDecoder().decode(OperationReceipt.self, from: response.body)
    for _ in 0..<100 {
        let view = try await operations.operation(id: receipt.operationId)
        if view.state == "failed" { #expect(view.errorCode == "INVALID_ARGUMENT"); return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("invalid volume operation did not terminate")
}

@Test func volumeRoutesCreateReplayListAndDelete() async throws {
    let base = try root("routes-success"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let storage = try DiskStorageService(root: base.appendingPathComponent("storage"), state: store)
    let operations = OperationService(store: store)
    let router = APIRouter(routes: VolumeRoutes.make(storage: storage, operations: operations))
    let create = APIRequest(
        method: "POST", path: "/v1/volumes",
        headers: ["content-type": "application/json", "idempotency-key": "volume-one"],
        body: Data("{\"name\":\"api-volume\",\"sizeMiB\":128}".utf8))
    let accepted = await router.route(create)
    #expect(accepted.status == 202)
    let receipt = try JSONDecoder().decode(OperationReceipt.self, from: accepted.body)
    let replay = try JSONDecoder().decode(
        OperationReceipt.self, from: await router.route(create).body)
    #expect(replay.operationId == receipt.operationId && replay.replayed)
    for _ in 0..<200 {
        if try await operations.operation(id: receipt.operationId).state == "succeeded" { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try await operations.operation(id: receipt.operationId).state == "succeeded")
    let listed = await router.route(APIRequest(method: "GET", path: "/v1/volumes"))
    let volumes = try JSONDecoder().decode(VolumeList.self, from: listed.body)
    #expect(listed.status == 200 && volumes.items.map(\.name) == ["api-volume"])

    let volumeID = try #require(receipt.resourceId)
    let removed = await router.route(APIRequest(
        method: "DELETE", path: "/v1/volumes/\(volumeID)",
        headers: ["idempotency-key": "remove-volume-one"]))
    #expect(removed.status == 202)
    let removeReceipt = try JSONDecoder().decode(OperationReceipt.self, from: removed.body)
    for _ in 0..<200 {
        if try await operations.operation(id: removeReceipt.operationId).state == "succeeded" { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(try await operations.operation(id: removeReceipt.operationId).state == "succeeded")
    let empty = await router.route(APIRequest(method: "GET", path: "/v1/volumes"))
    #expect(try JSONDecoder().decode(VolumeList.self, from: empty.body).items.isEmpty)
}
