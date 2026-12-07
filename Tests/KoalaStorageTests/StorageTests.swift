import KoalaSystem
import Crypto
import Foundation
import KoalaAPI
@_spi(Testing) import KoalaCore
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

private func catalogVM(
    _ store: StateStore, id: String, operationID: String,
    digest: String, relativePath: String
) async throws {
    let spec = Data("""
    {"image":{"digest":"sha256:\(String(repeating: "3", count: 64))","kind":"catalog","platform":"\(HostPlatform.guest)","reference":"ubuntu"},"labels":{},"mode":"job","name":"catalog-job","network":{"allow":[],"internet":true,"publish":[]},"process":{},"profile":"full","resources":{"diskMiB":128,"memoryMiB":1024,"vcpus":2},"runtime":{"bundleDigest":"sha256:\(String(repeating: "2", count: 64))"},"secrets":[],"shares":[],"volumes":[]}
    """.utf8)
    _ = try await store.createVM(VMCreation(
        id: id, name: "catalog-\(id.prefix(8))", mode: .job, cleanupPolicy: .remove,
        normalizedSpec: spec,
        imageDigest: "sha256:" + String(repeating: "3", count: 64),
        runtimeDigest: "sha256:" + String(repeating: "2", count: 64),
        profileID: "full", operationID: operationID,
        createdAt: "2026-10-03T00:00:00.000Z"))
    try await store.recordArtifact(ArtifactRecord(
        digest: digest, kind: "catalog-root-ext4", relativePath: relativePath,
        logicalBytes: capacity, verifiedAt: "2026-10-03T00:00:00.000Z"))
    try await store.addArtifactReference(
        digest: digest, ownerKind: .vmSpec, ownerID: "\(id):1")
}

private func catalogTemplate(_ base: URL) throws -> WritableDiskTemplateBinding {
    let url = base.appendingPathComponent("catalog-root.ext4")
    try DiskFilesystem.format(url, capacity: capacity)
    guard chmod(url.path, 0o600) == 0 else { throw StorageError.filesystem("chmod") }
    var status = stat()
    guard lstat(url.path, &status) == 0 else { throw StorageError.filesystem("lstat") }
    var hash = SHA256()
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw StorageError.filesystem("open") }
    defer { close(descriptor) }
    var bytes = [UInt8](repeating: 0, count: 1 << 20)
    while true {
        let count = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        if count == 0 { break }
        guard count > 0 else { throw StorageError.filesystem("read") }
        hash.update(data: Data(bytes.prefix(count)))
    }
    let digest = "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    return WritableDiskTemplateBinding(
        digest: digest, url: url,
        identity: DiskDescriptorIdentity(
            device: UInt64(status.st_dev), inode: UInt64(status.st_ino),
            sizeBytes: Int64(status.st_size)))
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
    #expect(LibC.symlink(disk.path, symlink.path) == 0)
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

@Test func catalogTemplateCreatesIndependentPrivateWritableDisk() async throws {
    let base = try root("catalog-clone"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let storageRoot = base.appendingPathComponent("storage")
    let service = try DiskStorageService(root: storageRoot, state: store)
    let binding = try catalogTemplate(base)
    let vmID = UUID().uuidString.lowercased(), diskID = UUID().uuidString.lowercased()
    try await catalogVM(
        store, id: vmID, operationID: "catalog-create", digest: binding.digest,
        relativePath: "bundles/catalog-root.ext4")

    let result = try await service.createWritableDisk(
        id: diskID, vmID: vmID, capacityBytes: capacity,
        operationID: "catalog-create", template: binding)
    let destination = storageRoot.appendingPathComponent("vms/\(vmID)/writable.ext4")
    var destinationStatus = stat(), sourceStatus = stat()
    #expect(lstat(destination.path, &destinationStatus) == 0)
    #expect(lstat(binding.url.path, &sourceStatus) == 0)
    #expect(result.disk.state == .ready)
    #expect(result.metrics.logicalBytes == capacity)
    #expect(destinationStatus.st_ino != sourceStatus.st_ino)
    #expect(destinationStatus.st_mode & 0o777 == 0o600)
    let output = open(destination.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
    #expect(output >= 0)
    let marker = [UInt8]("koala".utf8)
    #expect(marker.withUnsafeBytes { pwrite(output, $0.baseAddress, $0.count, off_t(capacity - 16)) }
        == marker.count)
    close(output)
    let input = open(binding.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    var observed = [UInt8](repeating: 0, count: marker.count)
    #expect(observed.withUnsafeMutableBytes {
        pread(input, $0.baseAddress, $0.count, off_t(capacity - 16))
    } == marker.count)
    close(input)
    #expect(observed != marker)
}

@Test func catalogTemplatePublishRetryUsesStagedBytesAndReconcileNeverFormatsBlank() async throws {
    struct Injected: Error {}
    let base = try root("catalog-retry"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let storageRoot = base.appendingPathComponent("storage")
    let binding = try catalogTemplate(base)
    let vmID = UUID().uuidString.lowercased(), diskID = UUID().uuidString.lowercased()
    try await catalogVM(
        store, id: vmID, operationID: "catalog-retry", digest: binding.digest,
        relativePath: "bundles/catalog-root.ext4")
    let failing = try DiskStorageService(
        root: storageRoot, state: store,
        faultHandler: { if $0 == .publish { throw Injected() } })
    await #expect(throws: Injected.self) {
        try await failing.createWritableDisk(
            id: diskID, vmID: vmID, capacityBytes: capacity,
            operationID: "catalog-retry", template: binding)
    }
    #expect(try await store.disk(id: diskID).state == .preparing)
    let recovered = try DiskStorageService(root: storageRoot, state: store)
    try await recovered.reconcile()
    #expect(try await store.disk(id: diskID).state == .ready)

    let otherVM = UUID().uuidString.lowercased(), otherDisk = UUID().uuidString.lowercased()
    try await catalogVM(
        store, id: otherVM, operationID: "catalog-defer", digest: binding.digest,
        relativePath: "bundles/catalog-root.ext4")
    let preStage = try DiskStorageService(
        root: storageRoot, state: store,
        faultHandler: { if $0 == .clone { throw Injected() } })
    await #expect(throws: Injected.self) {
        try await preStage.createWritableDisk(
            id: otherDisk, vmID: otherVM, capacityBytes: capacity,
            operationID: "catalog-defer", template: binding)
    }
    try await recovered.reconcile()
    #expect(try await store.disk(id: otherDisk).state == .preparing)
    #expect(!FileManager.default.fileExists(
        atPath: storageRoot.appendingPathComponent("vms/\(otherVM)/writable.ext4").path))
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

@Test func readyWritableDiskReplayIsIdempotentAndIdentityChecked() async throws {
    let base = try root("replay"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let storageRoot = base.appendingPathComponent("storage")
    let service = try DiskStorageService(root: storageRoot, state: store)
    let vmID = UUID().uuidString.lowercased(), diskID = UUID().uuidString.lowercased()
    try await vm(store, id: vmID, operationID: "vm-replay")
    let first = try await service.createWritableDisk(
        id: diskID, vmID: vmID, capacityBytes: capacity, operationID: "vm-replay")
    let path = storageRoot.appendingPathComponent("vms/\(vmID)/writable.ext4")
    // Guest-written data must survive the replay untouched.
    let output = open(path.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
    let marker = [UInt8]("guest-data".utf8)
    #expect(marker.withUnsafeBytes { pwrite(output, $0.baseAddress, $0.count, 4096) }
        == marker.count)
    close(output)

    let replay = try await service.createWritableDisk(
        id: diskID, vmID: vmID, capacityBytes: capacity, operationID: "vm-replay")
    #expect(replay.strategy == .existing)
    #expect(replay.disk == first.disk && replay.metrics.fileIdentity == first.metrics.fileIdentity)
    let input = open(path.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    var observed = [UInt8](repeating: 0, count: marker.count)
    #expect(observed.withUnsafeMutableBytes { pread(input, $0.baseAddress, $0.count, 4096) }
        == marker.count)
    close(input)
    #expect(observed == marker)

    await #expect(throws: StorageError.self) {
        _ = try await service.createWritableDisk(
            id: diskID, vmID: vmID, capacityBytes: capacity * 2, operationID: "vm-replay")
    }
    await #expect(throws: StorageError.self) {
        _ = try await service.createWritableDisk(
            id: diskID, vmID: UUID().uuidString.lowercased(), capacityBytes: capacity,
            operationID: "vm-replay")
    }
    // A substituted file with a different identity is never adopted.
    try FileManager.default.removeItem(at: path)
    _ = FileManager.default.createFile(
        atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600])
    let handle = try FileHandle(forWritingTo: path)
    try handle.truncate(atOffset: UInt64(capacity)); try handle.close()
    await #expect(throws: StorageError.self) {
        _ = try await service.createWritableDisk(
            id: diskID, vmID: vmID, capacityBytes: capacity, operationID: "vm-replay")
    }
}

/// C59 (#480): deleting a VM's writable disk removes its `vms/ID` folder, and
/// the start-up reconcile removes empty folders no live disk uses, and
/// nothing else.
@Test func aDeletedVMLeavesNoStorageFolderAndStartupClearsOldOnes() async throws {
    let base = try root("vm-folders"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let storage = base.appendingPathComponent("storage")
    let service = try DiskStorageService(root: storage, state: store)
    let vms = storage.appendingPathComponent("vms")
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: vms.appendingPathComponent(name).path) }

    // A deleted disk: its folder goes with it.
    let gone = UUID().uuidString.lowercased(), goneDisk = UUID().uuidString.lowercased()
    try await vm(store, id: gone, operationID: "create-gone")
    _ = try await service.createWritableDisk(id: goneDisk, vmID: gone, capacityBytes: capacity, operationID: "create-gone")
    #expect(exists(gone))
    try await operation(store, id: "delete-gone")
    try await service.deleteWritableDisk(id: goneDisk, operationID: "delete-gone")
    #expect(!exists(gone))

    // A live VM's folder, an old empty folder, one with a file, and a link.
    let live = UUID().uuidString.lowercased(), liveDisk = UUID().uuidString.lowercased()
    try await vm(store, id: live, operationID: "create-live")
    _ = try await service.createWritableDisk(id: liveDisk, vmID: live, capacityBytes: capacity, operationID: "create-live")
    try FileManager.default.createDirectory(at: vms.appendingPathComponent("old-empty"), withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: vms.appendingPathComponent("old-with-file"), withIntermediateDirectories: false)
    try Data("x".utf8).write(to: vms.appendingPathComponent("old-with-file/note"))
    let outside = base.appendingPathComponent("outside-empty")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
    try FileManager.default.createSymbolicLink(at: vms.appendingPathComponent("a-link"), withDestinationURL: outside)

    try await service.reconcile()
    #expect(!exists("old-empty"), "an empty folder no disk uses is removed")
    #expect(exists("old-with-file"), "a folder with anything in it stays")
    #expect(exists(live) && exists("\(live)/writable.ext4"), "a live VM's folder stays")
    #expect(exists("a-link") && FileManager.default.fileExists(atPath: outside.path), "a link and its target stay")
    #expect(try await store.disk(id: liveDisk).state == .ready)
}

/// C61 (#488): a writable disk whose file is already gone is deleted (there's
/// nothing to remove), so its VM can be removed; anything else at its path is
/// still refused, as before.
@Test func aDiskWhoseFileIsGoneIsDeletedButAnythingElseAtItsPathIsRefused() async throws {
    let base = try root("gone"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let storage = base.appendingPathComponent("storage")
    let service = try DiskStorageService(root: storage, state: store)
    func make(_ label: String) async throws -> (vm: String, disk: String, file: URL) {
        let vmID = UUID().uuidString.lowercased(), diskID = UUID().uuidString.lowercased()
        try await vm(store, id: vmID, operationID: "create-\(label)")
        _ = try await service.createWritableDisk(id: diskID, vmID: vmID, capacityBytes: capacity,
                                                 operationID: "create-\(label)")
        return (vmID, diskID, storage.appendingPathComponent("vms/\(vmID)/writable.ext4"))
    }

    // The file is gone: the deletion is recorded, and the VM's folder goes too.
    let gone = try await make("gone")
    try FileManager.default.removeItem(at: gone.file)
    try await operation(store, id: "delete-gone")
    try await service.deleteWritableDisk(id: gone.disk, operationID: "delete-gone")
    #expect(try await store.disk(id: gone.disk).state == .deleted)
    #expect(!FileManager.default.fileExists(atPath: gone.file.deletingLastPathComponent().path))

    // A different file at the path: refused, and nothing changes.
    let other = try await make("other")
    try FileManager.default.removeItem(at: other.file)
    try Data(count: Int(capacity)).write(to: other.file)
    try await operation(store, id: "delete-other")
    await #expect(throws: StorageError.self) {
        try await service.deleteWritableDisk(id: other.disk, operationID: "delete-other")
    }
    #expect(try await store.disk(id: other.disk).state == .ready)
    #expect(FileManager.default.fileExists(atPath: other.file.path))

    // A link at the path: refused, and its target is untouched.
    let linked = try await make("linked")
    try FileManager.default.removeItem(at: linked.file)
    let target = base.appendingPathComponent("elsewhere.ext4")
    try Data("keep".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: linked.file, withDestinationURL: target)
    try await operation(store, id: "delete-linked")
    await #expect(throws: StorageError.self) {
        try await service.deleteWritableDisk(id: linked.disk, operationID: "delete-linked")
    }
    #expect(try await store.disk(id: linked.disk).state == .ready)
    #expect(try String(contentsOf: target, encoding: .utf8) == "keep")
}

// C64 (#521): a disk is its file by inode and birth time, on the storage
// root's filesystem; the device number recorded with it is ignored, because
// it isn't stable across boots (macOS numbers APFS volumes in mount order).
private func recordDevice(
    _ store: StateStore, disk id: String, as device: String
) async throws -> String {
    let recorded = try #require(try await store.disk(id: id).fileIdentity)
    var fields = recorded.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    #expect(fields.count == 5 && fields[1] != device)
    fields[1] = device
    try await store.executeForTesting(
        "UPDATE disks SET file_identity='\(fields.joined(separator: ":"))' WHERE id='\(id)';")
    return recorded
}

private func recordIdentity(_ store: StateStore, disk id: String, _ identity: String) async throws {
    try await store.executeForTesting("UPDATE disks SET file_identity='\(identity)' WHERE id='\(id)';")
}

@Test func aDiskRecordedUnderAnotherDeviceNumberIsStillLeasedReplayedAndDeleted() async throws {
    let base = try root("device"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let storage = base.appendingPathComponent("storage")
    let service = try DiskStorageService(root: storage, state: store)

    // A volume: leased (as every launch and file lease is), then deleted.
    let volumeID = UUID().uuidString.lowercased()
    try await operation(store, id: "volume-create")
    _ = try await service.createVolume(
        id: volumeID, name: "data", capacityBytes: capacity, operationID: "volume-create")
    _ = try await recordDevice(store, disk: volumeID, as: "16777231")
    _ = try await service.acquireFileLease(diskID: volumeID)

    // A VM's writable disk: an identical replay returns it unchanged.
    let vmID = UUID().uuidString.lowercased(), writableID = UUID().uuidString.lowercased()
    try await vm(store, id: vmID, operationID: "vm-create")
    _ = try await service.createWritableDisk(
        id: writableID, vmID: vmID, capacityBytes: capacity, operationID: "vm-create")
    _ = try await recordDevice(store, disk: writableID, as: "4294967295")
    let replay = try await service.createWritableDisk(
        id: writableID, vmID: vmID, capacityBytes: capacity, operationID: "vm-create")
    #expect(replay.strategy == .existing)

    try await operation(store, id: "volume-delete")
    try await service.deleteVolume(id: volumeID, operationID: "volume-delete")
    #expect(try await store.disk(id: volumeID).state == .deleted)
    try await operation(store, id: "writable-delete")
    try await service.deleteWritableDisk(id: writableID, operationID: "writable-delete")
    #expect(try await store.disk(id: writableID).state == .deleted)
}

@Test func aDiskWithAnotherInodeOrBirthTimeIsRefusedAndNamed() async throws {
    let base = try root("other-file"); defer { try? FileManager.default.removeItem(at: base) }
    let store = try StateStore(root: base.appendingPathComponent("state"))
    let storage = base.appendingPathComponent("storage")
    let service = try DiskStorageService(root: storage, state: store)
    let volumeID = UUID().uuidString.lowercased()
    try await operation(store, id: "volume-create")
    _ = try await service.createVolume(
        id: volumeID, name: "data", capacityBytes: capacity, operationID: "volume-create")
    let recorded = try #require(try await store.disk(id: volumeID).fileIdentity)
    let fields = recorded.split(separator: ":", omittingEmptySubsequences: false).map(String.init)

    func variant(_ index: Int, _ value: String) -> String {
        var copy = fields; copy[index] = value; return copy.joined(separator: ":")
    }
    let expected = StorageError.identityMismatch(
        "volume data (\(volumeID)): it isn't the file Koala recorded (its inode or creation time changed)")
    for (index, changed) in [
        variant(2, String(UInt64(fields[2])! + 1)),             // another inode
        variant(3, String(Int64(fields[3])! - 1)),              // born a second earlier
        variant(4, String((Int64(fields[4])! + 1) % 1_000_000_000)),  // a nanosecond apart
        "v2:" + fields.dropFirst().joined(separator: ":"),       // an unknown version
    ].enumerated() {
        try await recordIdentity(store, disk: volumeID, changed)
        await #expect(throws: expected) { _ = try await service.acquireFileLease(diskID: volumeID) }
        try await operation(store, id: "delete-\(index)")
        await #expect(throws: expected) {
            try await service.deleteVolume(id: volumeID, operationID: "delete-\(index)")
        }
        #expect(try await store.disk(id: volumeID).state == .ready)
    }

    // The writable replay names the disk's file and the reason too.
    let vmID = UUID().uuidString.lowercased(), writableID = UUID().uuidString.lowercased()
    try await vm(store, id: vmID, operationID: "vm-create")
    _ = try await service.createWritableDisk(
        id: writableID, vmID: vmID, capacityBytes: capacity, operationID: "vm-create")
    let writable = try #require(try await store.disk(id: writableID).fileIdentity)
    var other = writable.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    other[2] = String(UInt64(other[2])! + 1)
    try await recordIdentity(store, disk: writableID, other.joined(separator: ":"))
    await #expect(throws: StorageError.identityMismatch(
        "writable disk replay file \(writableID): it isn't the file Koala recorded "
            + "(its inode or creation time changed)")) {
        _ = try await service.createWritableDisk(
            id: writableID, vmID: vmID, capacityBytes: capacity, operationID: "vm-create")
    }
}

@Test func aDiskFileOnAnotherFilesystemThanTheStorageRootIsRefused() throws {
    let base = try root("root-device"); defer { try? FileManager.default.removeItem(at: base) }
    let file = base.appendingPathComponent("disk.ext4")
    try Data(count: 4096).write(to: file)
    let descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
    #expect(descriptor >= 0); defer { close(descriptor) }
    var status = stat()
    #expect(fstat(descriptor, &status) == 0)
    let observed = try DiskFilesystem.identity(status, descriptor: descriptor)
    // Its own root: the same file, on the root's filesystem.
    #expect(try DiskFilesystem.mismatch(observed, recorded: observed, root: base) == nil)
    // Recorded under another device number: still the same file.
    var moved = observed.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    moved[1] = "12345"
    #expect(try DiskFilesystem.mismatch(observed, recorded: moved.joined(separator: ":"), root: base) == nil)
    // A root on another filesystem (/dev is devfs or a tmpfs on both
    // platforms): the file isn't on Koala's storage any more.
    var dev = stat(), here = stat()
    #expect(stat("/dev", &dev) == 0 && stat(base.path, &here) == 0)
    try #require(dev.st_dev != here.st_dev)
    #expect(try DiskFilesystem.mismatch(observed, recorded: observed, root: URL(fileURLWithPath: "/dev"))
            == "it is on another filesystem than Koala's storage")
}
