import KoalaSystem
import Foundation
@_spi(Testing) import KoalaCore
import SQLite3
import Testing

private let grantTime = "2026-10-04T00:00:00.000Z"

private func canonical(_ url: URL) -> URL {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard realpath(url.path, &buffer) != nil else { return url }
    return URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
}

private struct GrantFixture {
    let root: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(
            "koala-w05a1-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        root = canonical(base)
    }

    func directory(_ name: String, mode: Int = 0o755) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: mode])
        #expect(chmod(url.path, mode_t(mode)) == 0)
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func share(_ url: URL, _ destination: String = "/work", readOnly: Bool = false)
    -> ShareGrantRequest
{
    ShareGrantRequest(source: url.path, destination: destination, readOnly: readOnly)
}

private func authorizationError(
    _ shares: [ShareGrantRequest], roots: [URL] = []
) -> ShareGrantError? {
    do {
        _ = try ShareGrantAuthorizer.authorize(shares, koalaRoots: roots, at: grantTime)
        return nil
    } catch let error as ShareGrantError {
        return error
    } catch {
        return nil
    }
}

private func revalidationError(_ records: [ShareGrantRecord]) -> ShareGrantError? {
    do {
        let opened = try ShareGrantAuthorizer.revalidate(records)
        for grant in opened { grant.close() }
        return nil
    } catch let error as ShareGrantError {
        return error
    } catch {
        return nil
    }
}

@Test func canonicalShareRecordsExactIdentity() throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let source = try fixture.directory("project", mode: 0o755)
    let records = try ShareGrantAuthorizer.authorize(
        [share(source)], koalaRoots: [], at: grantTime)
    var status = stat()
    #expect(lstat(source.path, &status) == 0)
    #expect(records.count == 1)
    let record = try #require(records.first)
    #expect(record.sourcePath == source.path && record.destination == "/work")
    #expect(!record.readOnly && record.inode == UInt64(status.st_ino))
    #expect(record.device == deviceNumber(status.st_dev))
    #expect(record.ownerUID == getuid() && record.mode & 0o777 == 0o755)
    let view = ShareGrantView(record)
    #expect(view.access == "RW" && view.diskAccounting == "excluded")
    #expect(view.hostTrust == "untrusted-output" && view.mode == "755")
    #expect(ShareGrantView(ShareGrantRecord(
        sourcePath: "/x", destination: "/y", readOnly: true, device: 1, inode: 2,
        ownerUID: 0, mode: 0o40755, authorizedAt: grantTime)).hostTrust == "read-only")
}

@Test func nonCanonicalAliasesAreRejected() throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let source = try fixture.directory("Project")
    let link = fixture.root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
    let nested = try fixture.directory("Project/child")
    _ = nested

    // Final symlink, symlinked intermediate component, dot-dot alias,
    // /var instead of /private/var, and a case variant.
    #expect(authorizationError([share(link)]) == .notCanonical(link.path))
    let throughLink = link.path + "/child"
    #expect(authorizationError([ShareGrantRequest(
        source: throughLink, destination: "/w", readOnly: true)])
        == .notCanonical(throughLink))
    let dotted = source.path + "/child/.."
    #expect(authorizationError([ShareGrantRequest(
        source: dotted, destination: "/w", readOnly: true)]) == .notCanonical(dotted))
    if source.path.hasPrefix("/private/") {
        let alias = String(source.path.dropFirst("/private".count))
        #expect(authorizationError([ShareGrantRequest(
            source: alias, destination: "/w", readOnly: true)]) == .notCanonical(alias))
    }
    let caseVariant = fixture.root.appendingPathComponent("project").path
    #expect(authorizationError([ShareGrantRequest(
        source: caseVariant, destination: "/w", readOnly: true)])
        == .notCanonical(caseVariant))
}

@Test func typeAccessAndWritableOwnershipAreEnforced() throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let file = fixture.root.appendingPathComponent("file.txt")
    #expect(FileManager.default.createFile(atPath: file.path, contents: Data("x".utf8)))
    #expect(authorizationError([share(file)]) == .notDirectory(file.path))

    let locked = try fixture.directory("locked", mode: 0o000)
    defer { chmod(locked.path, 0o700) }
    #expect(authorizationError([share(locked, readOnly: true)]) == .inaccessible(locked.path))

    let groupWritable = try fixture.directory("group", mode: 0o775)
    #expect(authorizationError([share(groupWritable)]) == .unsafeWritable(groupWritable.path))
    // A read-only grant does not require write safety.
    #expect(authorizationError([share(groupWritable, readOnly: true)]) == nil)
    let noUserWrite = try fixture.directory("nowrite", mode: 0o555)
    #expect(authorizationError([share(noUserWrite)]) == .unsafeWritable(noUserWrite.path))

    // A foreign-owned directory can be shared read-only but never writable.
    let system = URL(fileURLWithPath: "/usr/share", isDirectory: true)
    #expect(authorizationError([share(system, readOnly: true)]) == nil)
    #expect(authorizationError([share(system)]) == .unsafeWritable(system.path))
}

@Test func koalaRootsAndConflictingAliasesAreRejected() throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let koala = try fixture.directory("Koala/state")
    let inside = try fixture.directory("Koala/state/vms")
    let ancestor = fixture.root.appendingPathComponent("Koala", isDirectory: true)
    // Roots are compared canonically even when supplied through an alias
    // (/var for /private/var) or a not-yet-created child path.
    let aliasedRoot = URL(fileURLWithPath: koala.path.replacingOccurrences(
        of: "/private/var/", with: "/var/"), isDirectory: true)
    let futureRoot = fixture.root.appendingPathComponent("Koala/runtime/next")
    for roots in [[koala], [aliasedRoot]] {
        #expect(authorizationError([share(koala, readOnly: true)], roots: roots)
            == .koalaRoot(koala.path))
        #expect(authorizationError([share(inside, readOnly: true)], roots: roots)
            == .koalaRoot(inside.path))
        #expect(authorizationError([share(ancestor, readOnly: true)], roots: roots)
            == .koalaRoot(ancestor.path))
    }
    #expect(authorizationError([share(ancestor, readOnly: true)], roots: [futureRoot])
        == .koalaRoot(ancestor.path))
    let sibling = try fixture.directory("Koala-other")
    #expect(authorizationError([share(sibling, readOnly: true)], roots: [koala]) == nil)

    let project = try fixture.directory("project")
    #expect(authorizationError([
        share(project, "/a", readOnly: true), share(project, "/b", readOnly: false),
    ]) == .conflictingAlias(project.path))
    #expect(authorizationError([
        share(project, "/a", readOnly: true), share(project, "/b", readOnly: true),
    ]) == nil)
}

@Test func revalidationRejectsEverySourceMutation() throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    func grant(_ name: String, mode: Int = 0o755, readOnly: Bool = false) throws
        -> (URL, ShareGrantRecord)
    {
        let url = try fixture.directory(name, mode: mode)
        let record = try #require(try ShareGrantAuthorizer.authorize(
            [share(url, readOnly: readOnly)], koalaRoots: [], at: grantTime).first)
        return (url, record)
    }

    let (stable, stableRecord) = try grant("stable")
    let opened = try ShareGrantAuthorizer.revalidate([stableRecord])
    var held = stat()
    #expect(fstat(opened[0].descriptor, &held) == 0 && held.st_ino == stableRecord.inode)
    opened[0].close()
    _ = stable

    let (renamed, renamedRecord) = try grant("renamed")
    try FileManager.default.moveItem(
        at: renamed, to: fixture.root.appendingPathComponent("renamed-away"))
    #expect(revalidationError([renamedRecord]) != nil)
    _ = try fixture.directory("renamed")
    #expect(revalidationError([renamedRecord]) == .identityChanged(renamed.path))

    let (swapped, swappedRecord) = try grant("swapped")
    let target = fixture.root.appendingPathComponent("swapped-target")
    try FileManager.default.moveItem(at: swapped, to: target)
    try FileManager.default.createSymbolicLink(at: swapped, withDestinationURL: target)
    #expect(revalidationError([swappedRecord]) == .notCanonical(swapped.path))

    let (readOnly, readOnlyRecord) = try grant("readonly", mode: 0o755, readOnly: true)
    #expect(chmod(readOnly.path, 0o775) == 0)
    #expect(revalidationError([readOnlyRecord]) == .identityChanged(readOnly.path))
    #expect(chmod(readOnly.path, 0o750) == 0)
    #expect(revalidationError([readOnlyRecord]) == nil)

    let (writable, writableRecord) = try grant("writable", mode: 0o700)
    #expect(chmod(writable.path, 0o770) == 0)
    #expect(revalidationError([writableRecord]) == .unsafeWritable(writable.path))

    let (replaced, replacedRecord) = try grant("replaced")
    try FileManager.default.removeItem(at: replaced)
    #expect(FileManager.default.createFile(atPath: replaced.path, contents: Data()))
    #expect(revalidationError([replacedRecord]) == .notDirectory(replaced.path))

    #expect(ShareGrantError.identityChanged("x").code == "GRANT_REQUIRED")
}

private func shareSpec(_ shares: [ShareGrantRequest]) -> Data {
    let list = shares.map {
        ["source": $0.source, "destination": $0.destination, "readOnly": $0.readOnly] as [String: Any]
    }
    return try! JSONSerialization.data(
        withJSONObject: ["name": "share-vm", "shares": list], options: [.sortedKeys])
}

private func creation(_ id: String, shares: [ShareGrantRequest], grants: [ShareGrantRecord])
    -> VMCreation
{
    VMCreation(
        id: id, name: id, mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: shareSpec(shares), imageDigest: "sha256:image",
        runtimeDigest: "sha256:runtime", profileID: "lean-v1",
        operationID: "create-\(id)", createdAt: grantTime, shareGrants: grants)
}

@Test func storeBindsGrantsToImmutableSpecGenerations() async throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let first = try fixture.directory("first")
    let second = try fixture.directory("second")
    let firstShares = [share(first, "/a", readOnly: true)]
    let firstGrants = try ShareGrantAuthorizer.authorize(
        firstShares, koalaRoots: [], at: grantTime)
    let stateRoot = fixture.root.appendingPathComponent("state")
    let store = try StateStore(root: stateRoot)

    // Shares without matching grants are never persisted.
    await #expect(throws: StateStoreError.self) {
        _ = try await store.createVM(creation("missing", shares: firstShares, grants: []))
    }
    let wrong = ShareGrantRecord(
        sourcePath: first.path, destination: "/a", readOnly: false,
        device: firstGrants[0].device, inode: firstGrants[0].inode,
        ownerUID: firstGrants[0].ownerUID, mode: firstGrants[0].mode, authorizedAt: grantTime)
    await #expect(throws: StateStoreError.self) {
        _ = try await store.createVM(creation("wrong", shares: firstShares, grants: [wrong]))
    }

    _ = try await store.createVM(creation("vm", shares: firstShares, grants: firstGrants))
    _ = try await store.completeCreation(
        vmID: "vm", operationID: "create-vm", completedAt: grantTime)
    #expect(try await store.shareGrants(vmID: "vm") == firstGrants)
    #expect(try await store.bootShareGrants(vmID: "vm") == firstGrants)

    let secondShares = [share(second, "/b")]
    let secondGrants = try ShareGrantAuthorizer.authorize(
        secondShares, koalaRoots: [], at: grantTime)
    let generation = try await store.replaceStoppedSpec(SpecAppend(
        vmID: "vm", expectedGeneration: 1, normalizedSpec: shareSpec(secondShares),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
        profileID: "lean-v1", createdAt: grantTime, shareGrants: secondGrants))
    #expect(generation == 2)
    #expect(try await store.shareGrants(vmID: "vm") == secondGrants)
    #expect(try await store.shareGrants(vmID: "vm", generation: 1) == firstGrants)
    let inspection = try await store.inspect()
    #expect(inspection.schemaVersion == StateStore.supportedSchemaVersion && inspection.integrityCheck == "ok")
}

@Test func specWithSharesButNoGrantRowsCannotBoot() async throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let source = try fixture.directory("legacy")
    let shares = [share(source, "/legacy", readOnly: true)]
    let stateRoot = fixture.root.appendingPathComponent("state")
    do {
        let store = try StateStore(root: stateRoot)
        _ = try await store.createVM(creation(
            "legacy", shares: shares,
            grants: try ShareGrantAuthorizer.authorize(shares, koalaRoots: [], at: grantTime)))
    }
    // Model a spec persisted before v6, which has shares but no grant rows.
    var database: OpaquePointer?
    #expect(sqlite3_open(stateRoot.appendingPathComponent("state.sqlite3").path, &database)
        == SQLITE_OK)
    #expect(sqlite3_exec(database, "DELETE FROM share_grants;", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(database)
    let reopened = try StateStore(root: stateRoot)
    await #expect(throws: ShareGrantError.missingGrant(source.path)) {
        _ = try await reopened.bootShareGrants(vmID: "legacy")
    }
}

@Test func stateV6MigrationMatchesFrozenContract() throws {
    let file = URL(fileURLWithPath: #filePath)
    let repository = file.deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 6) == Data(
        contentsOf: repository.appendingPathComponent("docs/contracts/state-v6.sql")))
}

// C64 (#521): a grant is its folder by inode and birth time (and the
// canonical path it is opened by); the recorded device number isn't compared,
// because it isn't stable across boots.

private func record(
    _ base: ShareGrantRecord, device: UInt64? = nil, inode: UInt64? = nil,
    birth: String?? = .none
) -> ShareGrantRecord {
    ShareGrantRecord(
        sourcePath: base.sourcePath, destination: base.destination, readOnly: base.readOnly,
        device: device ?? base.device, inode: inode ?? base.inode, ownerUID: base.ownerUID,
        mode: base.mode, authorizedAt: base.authorizedAt,
        birth: birth ?? base.birth)
}

private func folderBirth(_ url: URL) throws -> String {
    let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    try #require(descriptor >= 0); defer { close(descriptor) }
    var status = stat()
    try #require(fstat(descriptor, &status) == 0)
    let born = try #require(birthTime(descriptor, status))
    return "\(born.seconds):\(born.nanoseconds)"
}

@Test func aGrantRecordsItsFoldersBirthTimeAndIsRecognisedUnderAnotherDeviceNumber() throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let source = try fixture.directory("output", mode: 0o700)
    let granted = try #require(try ShareGrantAuthorizer.authorize(
        [share(source)], koalaRoots: [], at: grantTime).first)
    #expect(granted.birth == (try folderBirth(source)))

    // Recorded under another device number (a reboot renumbered the volume).
    let renumbered = record(granted, device: granted.device &+ 2)
    #expect(revalidationError([renumbered]) == nil)
    let opened = try ShareGrantAuthorizer.revalidate([renumbered])
    // The launch gets the folder as it is now, not the recorded number.
    #expect(opened[0].record.device == granted.device && opened[0].record.birth == granted.birth)
    opened.forEach { $0.close() }
    #expect(try ShareAllocationScanner.scan(renumbered).directories == 1)
    #expect(ShareInspectionView.inspect(renumbered).allocationError == nil)
}

@Test func aGrantWithAnotherInodeOrBirthTimeIsRefused() throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let source = try fixture.directory("output", mode: 0o700)
    let granted = try #require(try ShareGrantAuthorizer.authorize(
        [share(source)], koalaRoots: [], at: grantTime).first)
    let birth = try #require(granted.birth)
    let parts = birth.split(separator: ":").map { Int64($0)! }
    for changed in [
        record(granted, device: granted.device &+ 2, inode: granted.inode &+ 1),
        record(granted, birth: "\(parts[0] - 1):\(parts[1])"),
        record(granted, birth: "\(parts[0]):\((parts[1] + 1) % 1_000_000_000)"),
    ] {
        #expect(revalidationError([changed]) == .identityChanged(source.path))
        #expect(throws: ShareAllocationError.rootUnavailable(source.path)) {
            _ = try ShareAllocationScanner.scan(changed)
        }
    }

    // The folder removed and made again at the same path is a new folder,
    // even when Linux gives it the old inode number at once.
    try FileManager.default.removeItem(at: source)
    _ = try fixture.directory("output", mode: 0o700)
    #expect(revalidationError([granted]) == .identityChanged(source.path))
}

@Test func aGrantFromBeforeC64IsRecognisedByInodeAndPathWithoutTheDevice() throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let source = try fixture.directory("legacy", mode: 0o700)
    let granted = try #require(try ShareGrantAuthorizer.authorize(
        [share(source)], koalaRoots: [], at: grantTime).first)
    let legacy = record(granted, device: granted.device &+ 2, birth: .some(nil))
    #expect(legacy.birth == nil)
    #expect(revalidationError([legacy]) == nil)
    #expect(try ShareAllocationScanner.scan(legacy).directories == 1)
    let otherInode = record(legacy, inode: granted.inode &+ 1)
    #expect(revalidationError([otherInode]) == .identityChanged(source.path))
    // Its path is still required to be the folder's own.
    let away = fixture.root.appendingPathComponent("legacy-away")
    try FileManager.default.moveItem(at: source, to: away)
    try FileManager.default.createSymbolicLink(at: source, withDestinationURL: away)
    #expect(revalidationError([legacy]) == .notCanonical(source.path))
}

#if os(Linux)
@Test func aFolderOnAFilesystemWithNoBirthTimeIsRefusedAtGrantTime() throws {
    // procfs records no birth time (statx leaves STATX_BTIME out).
    let descriptor = open("/proc", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    try #require(descriptor >= 0)
    var status = stat()
    try #require(fstat(descriptor, &status) == 0)
    let born = birthTime(descriptor, status)
    close(descriptor)
    try #require(born == nil, "this kernel reports a birth time for /proc")
    #expect(authorizationError([share(URL(fileURLWithPath: "/proc"), readOnly: true)])
            == .noBirthTime("/proc"))
    #expect(ShareGrantError.noBirthTime("/proc").code == "GRANT_REQUIRED")
    #expect(ShareGrantError.noBirthTime("/proc").reason.hasPrefix(
        "the shared folder's filesystem doesn't record when the folder was created"))
}
#endif

/// C64: a v12 store's grants migrate with no birth time, and still boot.
@Test func aV12StoresGrantsMigrateToV13WithNoBirthTimeAndStillRevalidate() async throws {
    let fixture = try GrantFixture(); defer { fixture.remove() }
    let source = try fixture.directory("project")
    let shares = [share(source, "/project", readOnly: true)]
    let grants = try ShareGrantAuthorizer.authorize(shares, koalaRoots: [], at: grantTime)
    let stateRoot = fixture.root.appendingPathComponent("state")
    do {
        let store = try StateStore(root: stateRoot)
        _ = try await store.createVM(creation("vm", shares: shares, grants: grants))
        _ = try await store.completeCreation(vmID: "vm", operationID: "create-vm", completedAt: grantTime)
    }
    // Make it the v12 store rc.4 wrote: no birth column, and a device number
    // from an earlier boot.
    var database: OpaquePointer?
    #expect(sqlite3_open(stateRoot.appendingPathComponent("state.sqlite3").path, &database) == SQLITE_OK)
    #expect(sqlite3_exec(database, """
        ALTER TABLE share_grants DROP COLUMN birth;
        UPDATE share_grants SET device=device+2;
        PRAGMA user_version = 12;
        """, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(database)

    let store = try StateStore(root: stateRoot)
    let inspection = try await store.inspect()
    #expect(inspection.schemaVersion == 13 && inspection.integrityCheck == "ok")
    #expect(inspection.backupCount == 1)
    let migrated = try await store.bootShareGrants(vmID: "vm")
    #expect(migrated == [record(grants[0], device: grants[0].device &+ 2, birth: .some(nil))])
    let opened = try ShareGrantAuthorizer.revalidate(migrated)
    opened.forEach { $0.close() }
    // The column only takes '<seconds>:<nanoseconds>'.
    await #expect(throws: (any Error).self) {
        try await store.executeForTesting("UPDATE share_grants SET birth='yesterday';")
    }
}

@Test func stateV13MatchesFrozenContract() throws {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    #expect(try StateStore.bundledMigrationData(version: 13) == Data(
        contentsOf: repository.appendingPathComponent("docs/contracts/state-v13.sql")))
}
