import Darwin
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
    #expect(!record.readOnly && record.inode == status.st_ino)
    #expect(record.device == UInt64(UInt32(bitPattern: status.st_dev)))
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
