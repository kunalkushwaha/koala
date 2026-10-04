import Foundation
import SQLite3
import Testing
@_spi(Testing) @testable import KoalaCore

@Test func existingStateV6MigratesToV7WithBackupAndTransferLedger() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "koala-w04a1-v6-\(UUID().uuidString.lowercased())")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    var database: OpaquePointer?
    guard sqlite3_open(root.appendingPathComponent("state.sqlite3").path, &database) == SQLITE_OK,
          let database else {
        throw StateStoreError.invalidInput("test v6 database")
    }
    var scripts = [try StateStore.bundledSchemaData()]
    for version in 2...6 { scripts.append(try StateStore.bundledMigrationData(version: version)) }
    for script in scripts {
        let status = sqlite3_exec(database, String(decoding: script, as: UTF8.self), nil, nil, nil)
        #expect(status == SQLITE_OK)
    }
    var statement: OpaquePointer?
    sqlite3_prepare_v2(database, "PRAGMA user_version;", -1, &statement, nil)
    sqlite3_step(statement)
    #expect(sqlite3_column_int(statement, 0) == 6)
    sqlite3_finalize(statement); sqlite3_close(database)

    let store = try StateStore(root: root)
    let inspection = try await store.inspect()
    #expect(inspection.schemaVersion == StateStore.supportedSchemaVersion && inspection.backupCount == 1)
    #expect(inspection.integrityCheck == "ok" && inspection.foreignKeyViolationCount == 0)
    await #expect(throws: StateStoreError.self) { _ = try await store.fileTransfer(id: "missing") }
    #expect(try await store.failInterruptedFileTransfers(at: "t", retainUntil: "u").isEmpty)
}
