import Darwin
import Foundation
import SQLite3
@_spi(Testing) import KoalaCore

private let timestamp = "2026-10-02T00:00:00Z"

private struct RawInfo: Codable {
    let userVersion: Int
    let userTableCount: Int
    let integrity: String
}

private struct ExerciseReport: Codable {
    let invalidJobRejected: Bool
    let duplicateNameRejected: Bool
    let generationConflictRejected: Bool
    let duplicateLiveRunRejected: Bool
    let duplicateDiskLeaseRejected: Bool
    let journalReplayAfterPruneHighWater: Int64
    let journalGapRejected: Bool
    let terminalOperationWithoutCompletionRejected: Bool
    let cleanupSkipRejected: Bool
    let journalFinalHighWater: Int64
    let cleanupState: String?
    let operationCheckpoint: String
    let liveLeaseCountBeforeTermination: Int64
    let liveReservationBytesBeforeTermination: Int64
    let liveLeaseCountAfterTermination: Int64
    let liveReservationBytesAfterTermination: Int64
    let integrity: String
    let foreignKeyViolations: Int
}

private struct FullReport: Codable {
    let databaseFullObserved: Bool
    let successfulFillMutations: Int
    let ownerRunPreserved: Bool
    let ownerLeasePreserved: Bool
    let ownerReservationBytes: Int64
    let emergencyReserveReleased: Bool
    let integrity: String
    let foreignKeyViolations: Int
}

private struct ChildResult: Codable {
    let status: Int32
    let stdout: String
    let stderr: String
}

private struct SuiteReport: Codable {
    let schemaVersion: Int
    let beforeCommitExit: Int32
    let beforeCommitVMCount: Int
    let afterCommitExit: Int32
    let afterCommitVMCount: Int
    let afterCommitCleanupCount: Int
    let migrationCrashExit: Int32
    let migrationVersionAfterCrash: Int
    let migrationTablesAfterCrash: Int
    let migratedVersion: Int
    let migrationBackupCount: Int
    let unsupportedDowngradeExit: Int32
    let lockContentionExit: Int32
    let exercise: ExerciseReport
    let databaseFull: FullReport
    let secretSentinelAbsent: Bool
    let children: [String: ChildResult]
}

private func data<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value) + Data([0x0a])
}

private func printJSON<T: Encodable>(_ value: T) throws {
    FileHandle.standardOutput.write(try data(value))
}

private func spec(_ marker: String, padding: Int = 0) -> Data {
    try! JSONSerialization.data(withJSONObject: [
        "kind": "VirtualMachine", "marker": marker,
        "padding": String(repeating: "x", count: padding),
    ], options: [.sortedKeys])
}

private func create(
    _ store: StateStore, id: String, name: String, mode: VMMode = .job,
    cleanup: CleanupPolicy = .remove, padding: Int = 0
) async throws {
    _ = try await store.createVM(VMCreation(
        id: id, name: name, mode: mode, cleanupPolicy: cleanup,
        normalizedSpec: spec(id, padding: padding), imageDigest: "sha256:image-\(id)",
        runtimeDigest: "sha256:runtime-v1", profileID: "lean-v1",
        operationID: "op-create-\(id)", createdAt: timestamp))
}

private func sqliteExec(_ database: OpaquePointer, _ sql: String) throws {
    var error: UnsafeMutablePointer<CChar>?
    let status = sqlite3_exec(database, sql, nil, nil, &error)
    guard status == SQLITE_OK else {
        let message = error.map { String(cString: $0) } ?? "SQLite error"
        sqlite3_free(error)
        throw NSError(domain: "fixture.sqlite", code: Int(status),
                      userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private func makeDatabase(root: URL, version: Int) throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let path = root.appendingPathComponent("state.sqlite3").path
    var database: OpaquePointer?
    guard sqlite3_open(path, &database) == SQLITE_OK, let database else {
        throw NSError(domain: "fixture.sqlite", code: 1)
    }
    defer { sqlite3_close_v2(database) }
    try sqliteExec(database, "CREATE TABLE marker(value TEXT); INSERT INTO marker VALUES('v'); DROP TABLE marker;")
    try sqliteExec(database, "PRAGMA user_version=\(version);")
}

private func rawInfo(root: URL) throws -> RawInfo {
    let path = root.appendingPathComponent("state.sqlite3").path
    var database: OpaquePointer?
    guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
          let database else { throw NSError(domain: "fixture.sqlite", code: 2) }
    defer { sqlite3_close_v2(database) }
    func text(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw NSError(domain: "fixture.sqlite", code: 3) }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "fixture.sqlite", code: 4)
        }
        if sqlite3_column_type(statement, 0) == SQLITE_INTEGER {
            return String(sqlite3_column_int64(statement, 0))
        }
        return String(cString: sqlite3_column_text(statement, 0))
    }
    return RawInfo(
        userVersion: Int(try text("PRAGMA user_version;"))!,
        userTableCount: Int(try text(
            "SELECT count(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%';"))!,
        integrity: try text("PRAGMA integrity_check;"))
}

private func exercise(root: URL) async throws -> ExerciseReport {
    let store = try StateStore(root: root, managerID: "exercise-manager")
    var invalidJob = false
    do { try await create(store, id: "invalid", name: "invalid", cleanup: .retain) }
    catch StateStoreError.invalidInput { invalidJob = true }

    try await create(store, id: "vm-1", name: "job-one")
    var duplicateName = false
    do { try await create(store, id: "vm-duplicate", name: "job-one") }
    catch StateStoreError.constraint { duplicateName = true }

    try await store.markVMStopped("vm-1")
    let generation = try await store.appendSpec(SpecAppend(
        vmID: "vm-1", expectedGeneration: 1, normalizedSpec: spec("generation-2"),
        imageDigest: "sha256:image-vm-1", runtimeDigest: "sha256:runtime-v2",
        profileID: "lean-v1", createdAt: timestamp))
    precondition(generation == 2)
    var generationConflict = false
    do {
        _ = try await store.appendSpec(SpecAppend(
            vmID: "vm-1", expectedGeneration: 1, normalizedSpec: spec("stale"),
            imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
            profileID: "lean-v1", createdAt: timestamp))
    } catch StateStoreError.generationConflict { generationConflict = true }

    try await store.createDisk(DiskCreation(
        id: "disk-1", kind: .writable, vmID: "vm-1", relativePath: "vms/vm-1/disk.ext4",
        fileIdentity: "1:2", capacityBytes: 1 << 30))
    _ = try await store.beginRun(RunCreation(
        id: "run-1", vmID: "vm-1", operationID: "op-start-1",
        ownerInstanceID: "owner-1", ownerPID: 123, ownerStartIdentity: "start-1",
        createdAt: timestamp, leases: [RunLease(id: "lease-1", diskID: "disk-1")],
        reservations: [
            RunReservation(id: "res-mem", kind: .guestMemory, bytes: 256 << 20),
            RunReservation(id: "res-overhead", kind: .hostOverhead, bytes: 192 << 20),
        ]))

    var duplicateRun = false
    do {
        _ = try await store.beginRun(RunCreation(
            id: "run-duplicate", vmID: "vm-1", operationID: "op-start-duplicate",
            ownerInstanceID: "owner-duplicate", createdAt: timestamp,
            leases: [], reservations: []))
    } catch StateStoreError.invalidInput { duplicateRun = true }

    try await create(store, id: "vm-2", name: "service-two", mode: .service, cleanup: .retain)
    try await store.markVMStopped("vm-2")
    var duplicateLease = false
    do {
        _ = try await store.beginRun(RunCreation(
            id: "run-2", vmID: "vm-2", operationID: "op-start-2",
            ownerInstanceID: "owner-2", createdAt: timestamp,
            leases: [RunLease(id: "lease-2", diskID: "disk-1")], reservations: []))
    } catch StateStoreError.constraint { duplicateLease = true }

    let events = [
        WorkerEventInput(sequence: 1, type: "ready", metadata: spec("event-1"), receivedAt: timestamp),
        WorkerEventInput(sequence: 2, type: "heartbeat", metadata: spec("event-2"), receivedAt: timestamp),
    ]
    _ = try await store.ingestWorkerEvents(runID: "run-1", events: events)
    _ = try await store.pruneWorkerEvents(runID: "run-1", through: 2)
    let replay = try await store.ingestWorkerEvents(runID: "run-1", events: events)
    var gap = false
    do {
        _ = try await store.ingestWorkerEvents(runID: "run-1", events: [
            WorkerEventInput(sequence: 4, type: "gap", metadata: spec("gap"), receivedAt: timestamp)
        ])
    } catch StateStoreError.journalGap { gap = true }
    let final = try await store.ingestWorkerEvents(runID: "run-1", events: [
        WorkerEventInput(sequence: 3, type: "stopping", metadata: spec("event-3"), receivedAt: timestamp)
    ])
    var terminalWithoutCompletion = false
    do {
        try await store.advanceOperation(
            id: "op-start-1", state: .succeeded, checkpoint: "invalid-terminal")
    } catch StateStoreError.invalidInput { terminalWithoutCompletion = true }
    try await store.advanceOperation(id: "op-start-1", state: .running, checkpoint: "worker-ready")
    var cleanupSkip = false
    do {
        try await store.updateCleanupIntent(
            vmID: "vm-1", state: "removing", checkpoint: "invalid-skip")
    } catch StateStoreError.invalidInput { cleanupSkip = true }
    try await store.updateCleanupIntent(
        vmID: "vm-1", state: "waiting_termination", checkpoint: "stop-requested")
    let before = try await store.run(id: "run-1")
    try await store.confirmTermination(
        runID: "run-1", at: timestamp, evidence: spec("confirmed"), operationID: "op-start-1")
    let after = try await store.run(id: "run-1")
    let operation = try await store.operation(id: "op-start-1")
    let vm = try await store.vm(id: "vm-1")
    let inspection = try await store.inspect()
    return ExerciseReport(
        invalidJobRejected: invalidJob, duplicateNameRejected: duplicateName,
        generationConflictRejected: generationConflict,
        duplicateLiveRunRejected: duplicateRun,
        duplicateDiskLeaseRejected: duplicateLease,
        journalReplayAfterPruneHighWater: replay, journalGapRejected: gap,
        terminalOperationWithoutCompletionRejected: terminalWithoutCompletion,
        cleanupSkipRejected: cleanupSkip, journalFinalHighWater: final,
        cleanupState: vm.cleanupState,
        operationCheckpoint: operation.checkpoint,
        liveLeaseCountBeforeTermination: before.liveLeaseCount,
        liveReservationBytesBeforeTermination: before.liveReservationBytes,
        liveLeaseCountAfterTermination: after.liveLeaseCount,
        liveReservationBytesAfterTermination: after.liveReservationBytes,
        integrity: inspection.integrityCheck,
        foreignKeyViolations: inspection.foreignKeyViolationCount)
}

private func fill(root: URL) async throws -> FullReport {
    let store = try StateStore(
        root: root, managerID: "full-manager",
        testing: StateStoreTestingOptions(maximumPageCount: 96))
    try await create(store, id: "owner", name: "owner", mode: .service, cleanup: .retain)
    try await store.markVMStopped("owner")
    try await store.createDisk(DiskCreation(
        id: "owner-disk", kind: .writable, vmID: "owner", relativePath: "owner.ext4",
        capacityBytes: 1 << 30))
    _ = try await store.beginRun(RunCreation(
        id: "owner-run", vmID: "owner", operationID: "owner-start",
        ownerInstanceID: "owner-instance", createdAt: timestamp,
        leases: [RunLease(id: "owner-lease", diskID: "owner-disk")],
        reservations: [RunReservation(id: "owner-res", kind: .guestMemory, bytes: 256 << 20)]))
    var count = 0
    var full = false
    while count < 1000 {
        do {
            try await create(
                store, id: "fill-\(count)", name: "fill-\(count)", mode: .service,
                cleanup: .retain, padding: 16 * 1024)
            count += 1
        } catch StateStoreError.databaseFull {
            full = true
            break
        }
    }
    let owner = try await store.run(id: "owner-run")
    let released = try await store.releaseEmergencyReserve()
    let inspection = try await store.inspect()
    return FullReport(
        databaseFullObserved: full, successfulFillMutations: count,
        ownerRunPreserved: owner.terminationConfirmedAt == nil,
        ownerLeasePreserved: owner.liveLeaseCount == 1,
        ownerReservationBytes: owner.liveReservationBytes,
        emergencyReserveReleased: released, integrity: inspection.integrityCheck,
        foreignKeyViolations: inspection.foreignKeyViolationCount)
}

private func runChild(_ arguments: [String]) throws -> ChildResult {
    let process = Process()
    let output = Pipe()
    let error = Pipe()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = error
    try process.run()
    let stdout = output.fileHandleForReading.readDataToEndOfFile()
    let stderr = error.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return ChildResult(
        status: process.terminationStatus,
        stdout: String(decoding: stdout, as: UTF8.self),
        stderr: String(decoding: stderr, as: UTF8.self))
}

private func decode<T: Decodable>(_ type: T.Type, _ result: ChildResult) throws -> T {
    try JSONDecoder().decode(type, from: Data(result.stdout.utf8))
}

private func containsSentinel(_ root: URL, sentinel: Data) -> Bool {
    guard let enumerator = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return false }
    for case let url as URL in enumerator {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let bytes = try? Data(contentsOf: url) else { continue }
        if bytes.range(of: sentinel) != nil { return true }
    }
    return false
}

private func suite(evidence: URL) throws {
    try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
    let work = evidence.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    var children: [String: ChildResult] = [:]
    func child(_ name: String, _ args: [String]) throws -> ChildResult {
        let result = try runChild(args)
        children[name] = result
        return result
    }

    let beforeRoot = work.appendingPathComponent("crash-before")
    let before = try child("crash-before", ["crash-create", beforeRoot.path, "before"])
    let beforeState = try decode(StateStoreInspection.self, try child(
        "crash-before-inspect", ["inspect", beforeRoot.path]))

    let afterRoot = work.appendingPathComponent("crash-after")
    let after = try child("crash-after", ["crash-create", afterRoot.path, "after"])
    let afterState = try decode(StateStoreInspection.self, try child(
        "crash-after-inspect", ["inspect", afterRoot.path]))

    let migrationRoot = work.appendingPathComponent("migration")
    _ = try child("make-v0", ["make-version", migrationRoot.path, "0"])
    let migrationCrash = try child("migration-crash", ["crash-migrate", migrationRoot.path])
    let migrationRaw = try decode(RawInfo.self, try child(
        "migration-raw-after-crash", ["raw-info", migrationRoot.path]))
    let migrated = try decode(StateStoreInspection.self, try child(
        "migration-recovery", ["inspect", migrationRoot.path]))

    let newerRoot = work.appendingPathComponent("newer")
    // One version beyond what this build supports, whatever that is.
    _ = try child("make-newer", [
        "make-version", newerRoot.path, String(StateStore.supportedSchemaVersion + 1),
    ])
    let newer = try child("unsupported-downgrade", ["inspect", newerRoot.path])

    let lockRoot = work.appendingPathComponent("lock")
    let ready = work.appendingPathComponent("lock.ready")
    let holder = Process()
    holder.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    holder.arguments = ["hold-lock", lockRoot.path, ready.path]
    holder.standardOutput = FileHandle.nullDevice
    holder.standardError = FileHandle.nullDevice
    try holder.run()
    for _ in 0..<200 {
        if FileManager.default.fileExists(atPath: ready.path) { break }
        usleep(10_000)
    }
    let contention = try child("lock-contention", ["inspect", lockRoot.path])
    holder.terminate()
    holder.waitUntilExit()

    let exerciseReport = try decode(ExerciseReport.self, try child(
        "exercise", ["exercise", work.appendingPathComponent("exercise").path]))
    let fullReport = try decode(FullReport.self, try child(
        "database-full", ["fill", work.appendingPathComponent("full").path]))
    let sentinel = Data("KOALA-C01-MUST-NOT-PERSIST-SECRET".utf8)
    let report = SuiteReport(
        schemaVersion: 1,
        beforeCommitExit: before.status, beforeCommitVMCount: beforeState.vmCount,
        afterCommitExit: after.status, afterCommitVMCount: afterState.vmCount,
        afterCommitCleanupCount: afterState.cleanupIntentCount,
        migrationCrashExit: migrationCrash.status,
        migrationVersionAfterCrash: migrationRaw.userVersion,
        migrationTablesAfterCrash: migrationRaw.userTableCount,
        migratedVersion: migrated.schemaVersion, migrationBackupCount: migrated.backupCount,
        unsupportedDowngradeExit: newer.status, lockContentionExit: contention.status,
        exercise: exerciseReport, databaseFull: fullReport,
        secretSentinelAbsent: !containsSentinel(work, sentinel: sentinel), children: children)
    try data(report).write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
    try printJSON(report)
}

@main struct Main {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            switch (args.first, args.count) {
            case ("inspect", 2):
                let root = args[1]
                let store = try StateStore(root: URL(fileURLWithPath: root))
                try await printJSON(store.inspect())
            case ("crash-create", 3):
                let root = args[1]
                let phase = args[2]
                let point: StoreFaultPoint = phase == "before"
                    ? .afterCreateRowsBeforeCommit : .afterCreateCommit
                let store = try StateStore(
                    root: URL(fileURLWithPath: root), managerID: "crash-manager",
                    testing: StateStoreTestingOptions(faultPoint: point))
                try await create(store, id: "crash-vm", name: "crash-vm")
            case ("crash-migrate", 2):
                let root = args[1]
                _ = try StateStore(
                    root: URL(fileURLWithPath: root), managerID: "migration-crash",
                    testing: StateStoreTestingOptions(faultPoint: .afterMigrationDDLBeforeCommit))
            case ("make-version", 3):
                let root = args[1]
                let version = args[2]
                try makeDatabase(root: URL(fileURLWithPath: root), version: Int(version)!)
            case ("raw-info", 2):
                let root = args[1]
                try printJSON(rawInfo(root: URL(fileURLWithPath: root)))
            case ("hold-lock", 3):
                let root = args[1]
                let ready = args[2]
                let store = try StateStore(root: URL(fileURLWithPath: root), managerID: "lock-holder")
                try Data("ready\n".utf8).write(to: URL(fileURLWithPath: ready))
                while true {
                    _ = try await store.inspect()
                    sleep(1)
                }
            case ("exercise", 2):
                let root = args[1]
                try await printJSON(exercise(root: URL(fileURLWithPath: root)))
            case ("fill", 2):
                let root = args[1]
                try await printJSON(fill(root: URL(fileURLWithPath: root)))
            case ("suite", 2):
                let evidence = args[1]
                try suite(evidence: URL(fileURLWithPath: evidence))
            default:
                throw StateStoreError.invalidInput("unknown fixture command")
            }
        } catch StateStoreError.managerAlreadyRunning {
            FileHandle.standardError.write(Data("manager already running\n".utf8))
            exit(73)
        } catch StateStoreError.unsupportedDowngrade {
            FileHandle.standardError.write(Data("unsupported downgrade\n".utf8))
            exit(74)
        } catch {
            FileHandle.standardError.write(Data("koala-state-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
