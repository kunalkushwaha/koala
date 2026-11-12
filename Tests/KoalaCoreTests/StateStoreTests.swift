import Foundation
import SQLite3
import Testing
@_spi(Testing) @testable import KoalaCore

private let fixedTime = "2026-10-02T00:00:00Z"

private func temporaryRoot(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-c01-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func json(_ marker: String) -> Data {
    Data("{\"z\":\"\(marker)\",\"a\":1}".utf8)
}

private func request(
    id: String = "vm-1", name: String = "vm-one", mode: VMMode = .job,
    cleanup: CleanupPolicy = .remove
) -> VMCreation {
    VMCreation(
        id: id, name: name, mode: mode, cleanupPolicy: cleanup,
        normalizedSpec: json(id), imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: "op-\(id)", createdAt: fixedTime)
}

@Test func bundledSchemaMatchesFrozenContract() throws {
    let testFile = URL(fileURLWithPath: #filePath)
    let repo = testFile.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let contract = try Data(contentsOf: repo.appendingPathComponent("docs/contracts/state.sql"))
    #expect(try StateStore.bundledSchemaData() == contract)
}

/// R02K: the compiled-in migrations are exactly Resources/state-v1…N.sql.
@Test func embeddedMigrationsMatchTheirSQLFiles() throws {
    let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/KoalaCore/Resources")
    let files = try FileManager.default.contentsOfDirectory(atPath: resources.path).filter { $0.hasSuffix(".sql") }
    #expect(Set(files) == Set((1...StateStore.supportedSchemaVersion).map { "state-v\($0).sql" }))
    #expect(Set(StateMigrations.sql.keys) == Set(1...StateStore.supportedSchemaVersion))
    for version in 1...StateStore.supportedSchemaVersion {
        let file = try Data(contentsOf: resources.appendingPathComponent("state-v\(version).sql"))
        let embedded = version == 1 ? try StateStore.bundledSchemaData()
                                    : try StateStore.bundledMigrationData(version: version)
        #expect(embedded == file, "state-v\(version).sql differs: run scripts/embed-state-migrations.py")
    }
    #expect(throws: StateStoreError.self) { try StateStore.bundledMigrationData(version: StateStore.supportedSchemaVersion + 1) }
}

@Test func newStoreUsesDurablePragmasAndSchema() async throws {
    let root = try temporaryRoot("pragmas")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root, managerID: "test-manager")
    let inspection = try await store.inspect()
    #expect(inspection.schemaVersion == StateStore.supportedSchemaVersion)
    #expect(inspection.journalMode.lowercased() == "wal")
    #expect(inspection.integrityCheck == "ok")
    #expect(inspection.foreignKeyViolationCount == 0)
    #expect(FileManager.default.fileExists(
        atPath: root.appendingPathComponent("emergency.reserve").path))
}

@Test func jobCreationIsAtomicAndRequiresCleanup() async throws {
    let root = try temporaryRoot("create")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    var rejected = false
    do { _ = try await store.createVM(request(cleanup: .retain)) }
    catch StateStoreError.invalidInput { rejected = true }
    #expect(rejected)
    #expect(try await store.inspect().vmCount == 0)

    let vm = try await store.createVM(request())
    #expect(vm.cleanupState == "armed")
    #expect(try await store.inspect().operationCount == 1)
    #expect(try await store.inspect().cleanupIntentCount == 1)
}

@Test func managerLockRejectsConcurrentOwner() async throws {
    let root = try temporaryRoot("lock")
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try StateStore(root: root, managerID: "first\"manager")
    _ = try await first.inspect()
    let recordData = try Data(contentsOf: root.appendingPathComponent("manager.lock"))
    let record = try #require(
        JSONSerialization.jsonObject(with: recordData) as? [String: Any])
    #expect(record["managerID"] as? String == "first\"manager")
    #expect(record["pid"] as? Int == Int(getpid()))
    var rejected = false
    do { _ = try StateStore(root: root, managerID: "second") }
    catch StateStoreError.managerAlreadyRunning { rejected = true }
    #expect(rejected)
}

@Test func specGenerationIsImmutableAndCompareAndSwap() async throws {
    let root = try temporaryRoot("spec")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    _ = try await store.createVM(request())
    var runningEditRejected = false
    do {
        _ = try await store.appendSpec(SpecAppend(
            vmID: "vm-1", expectedGeneration: 1, normalizedSpec: json("too-early"),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime-2",
            profileID: "lean-v1", createdAt: fixedTime))
    } catch StateStoreError.invalidInput { runningEditRejected = true }
    #expect(runningEditRejected)
    try await store.markVMStopped("vm-1")
    var profileChangeRejected = false
    do {
        _ = try await store.appendSpec(SpecAppend(
            vmID: "vm-1", expectedGeneration: 1, normalizedSpec: json("wrong-profile"),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime-2",
            profileID: "full-v1", createdAt: fixedTime))
    } catch StateStoreError.invalidInput { profileChangeRejected = true }
    #expect(profileChangeRejected)
    let second = try await store.appendSpec(SpecAppend(
        vmID: "vm-1", expectedGeneration: 1, normalizedSpec: json("second"),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime-2",
        profileID: "lean-v1", createdAt: fixedTime))
    #expect(second == 2)
    var conflict = false
    do {
        _ = try await store.appendSpec(SpecAppend(
            vmID: "vm-1", expectedGeneration: 1, normalizedSpec: json("stale"),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime-3",
            profileID: "lean-v1", createdAt: fixedTime))
    } catch StateStoreError.generationConflict { conflict = true }
    #expect(conflict)
    #expect(try await store.vm(id: "vm-1").currentSpecGeneration == 2)
}

@Test func stateRootSymlinkIsRejected() throws {
    let parent = try temporaryRoot("symlink")
    defer { try? FileManager.default.removeItem(at: parent) }
    let target = parent.appendingPathComponent("target")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    let link = parent.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    var rejected = false
    do { _ = try StateStore(root: link) }
    catch StateStoreError.invalidInput { rejected = true }
    #expect(rejected)
}

@Test func artifactReferencesPreventConditionalDeletion() async throws {
    let root = try temporaryRoot("artifact-refs")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    let artifact = ArtifactRecord(
        digest: "sha256:" + String(repeating: "a", count: 64),
        kind: "prepared-ext4", relativePath: "prepared/blobs/sha256/a",
        logicalBytes: 4096, verifiedAt: fixedTime)
    try await store.recordArtifact(artifact)
    try await store.addArtifactReference(
        digest: artifact.digest, ownerKind: .rollback, ownerID: "rollback-1")
    #expect(try await store.protectedArtifactDigests() == [artifact.digest])
    #expect(try await store.deleteArtifactIfUnreferenced(digest: artifact.digest) == false)
    #expect(try await store.removeArtifactReference(
        digest: artifact.digest, ownerKind: .rollback, ownerID: "rollback-1") == 1)
    #expect(try await store.deleteArtifactIfUnreferenced(digest: artifact.digest))
    await #expect(throws: StateStoreError.self) { try await store.artifact(digest: artifact.digest) }
}

// C51 (#433): an operation's reference protects its artifact only while the
// operation runs; once it has ended, prune can remove the artifact (and the
// reference goes with it). Other owners, and a missing operation, still protect.
@Test func anEndedOperationsReferenceNoLongerProtectsItsArtifact() async throws {
    let root = try temporaryRoot("artifact-op-refs")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try StateStore(root: root)
    func artifact(_ fill: Character) async throws -> String {
        let digest = "sha256:" + String(repeating: fill, count: 64)
        try await store.recordArtifact(ArtifactRecord(
            digest: digest, kind: "prepared-ext4", relativePath: "prepared/blobs/sha256/\(fill)",
            logicalBytes: 4096, verifiedAt: fixedTime))
        return digest
    }
    let pulled = try await artifact("b"), pulling = try await artifact("c")
    let orphaned = try await artifact("d"), shared = try await artifact("e")
    _ = try await store.acceptOperation(OperationAcceptance(
        id: "pull-done", kind: "image.pull", createdAt: fixedTime))
    _ = try await store.acceptOperation(OperationAcceptance(
        id: "pull-running", kind: "image.pull", createdAt: fixedTime))
    try await store.addArtifactReference(digest: pulled, ownerKind: .operation, ownerID: "pull-done")
    try await store.addArtifactReference(digest: shared, ownerKind: .operation, ownerID: "pull-done")
    try await store.addArtifactReference(digest: pulling, ownerKind: .operation, ownerID: "pull-running")
    try await store.addArtifactReference(digest: shared, ownerKind: .rollback, ownerID: "rollback-1")
    try await store.addArtifactReference(digest: orphaned, ownerKind: .operation, ownerID: "no-such-operation")
    #expect(try await store.protectedArtifactDigests() == [pulled, pulling, orphaned, shared])

    try await store.advanceOperation(
        id: "pull-done", state: .succeeded, checkpoint: "done", completedAt: fixedTime)
    #expect(try await store.protectedArtifactDigests() == [pulling, orphaned, shared])
    #expect(try await store.deleteArtifactIfUnreferenced(digest: pulling) == false, "a running operation's")
    #expect(try await store.deleteArtifactIfUnreferenced(digest: orphaned) == false, "a missing operation's")
    #expect(try await store.deleteArtifactIfUnreferenced(digest: shared) == false, "another owner's")
    #expect(try await store.deleteArtifactIfUnreferenced(digest: pulled))
    await #expect(throws: StateStoreError.self) { try await store.artifact(digest: pulled) }
    #expect(try await store.artifactReferences(ownerKind: .operation, ownerID: "pull-done").map(\.digest) == [shared])

    try await store.advanceOperation(
        id: "pull-running", state: .failed, checkpoint: "failed",
        errorCode: "IMAGE_NOT_FOUND", completedAt: fixedTime)
    #expect(try await store.deleteArtifactIfUnreferenced(digest: pulling))
}
