import CryptoKit
import Foundation
import SQLite3
@_spi(Testing) import KoalaCore

private let executionID = "11111111-1111-4111-8111-111111111111"
private let operationID = "22222222-2222-4222-8222-222222222222"
private let vmID = "w01a-vm"
private let runID = "w01a-run"
private let workerID = "w01a-worker"

private struct Inspection: Codable {
    let accepted: Bool
    let operationState: String?
    let intentDigest: String?
    let replayed: Bool?
}

private struct RawMigration: Codable {
    let version: Int
    let intentTableCount: Int
}

private struct EnforcementInspection: Codable {
    let deadlineAt: String?
    let replayPreservedDeadline: Bool
    let reason: String?
    let observedSignal: Int32?
    let checkpoint: String?
    let operationState: String?
}

private struct Report: Codable {
    let schemaVersion: Int
    let beforeCrashExit: Int32
    let before: Inspection
    let afterCrashExit: Int32
    let after: Inspection
    let migrationCrashExit: Int32
    let migrationAfterCrash: RawMigration
    let migratedVersion: Int
    let migrationBackupCount: Int
    let migrationIntegrity: String
    let enforcement: EnforcementInspection
}

private func canonicalRequest() -> Data {
    Data("{\"argv\":[\"/bin/echo\",\"w01a\"]}".utf8)
}

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func acceptance(deadlineAt: String? = nil) -> ExecutionAcceptance {
    let request = canonicalRequest()
    return ExecutionAcceptance(
        id: executionID, vmID: vmID, runID: runID, operationID: operationID,
        kind: .primary, canonicalRequest: request, requestDigest: digest(request),
        createdAt: "2027-01-01T00:00:04.000Z", deadlineAt: deadlineAt,
        readyGuestChannel: true,
        idempotencyScope: "execution:\(vmID)", idempotencyKey: "w01a-key")
}

private func exerciseEnforcement(_ root: URL) async throws -> EnforcementInspection {
    let store = try StateStore(root: root)
    let deadline = "2027-01-01T00:01:04.000Z"
    _ = try await store.beginExecution(acceptance(deadlineAt: deadline))
    let replay = try await store.beginExecution(
        acceptance(deadlineAt: "2027-01-01T01:00:04.000Z"))
    let enforcementID = "44444444-4444-4444-8444-444444444444"
    _ = try await store.beginExecutionEnforcement(ExecutionEnforcementAcceptance(
        executionID: executionID, operationID: enforcementID,
        reason: .cancelled, requestedAt: "2027-01-01T00:00:05.000Z"))
    _ = try await store.advanceExecutionEnforcement(
        executionID: executionID, checkpoint: .termSent)
    _ = try await store.finishExecution(
        id: executionID, requestDigest: digest(canonicalRequest()),
        evidence: ExecutionResultEvidence(
            reason: .signaled, signal: 15,
            observedAt: "2027-01-01T00:00:06.000Z",
            idempotencyExpiresAt: "2027-01-02T00:00:06.000Z"))
    let result = try await store.completeExecutionEnforcement(
        executionID: executionID, requestDigest: digest(canonicalRequest()),
        observedAt: "2027-01-01T00:00:07.000Z", observedSignal: 15,
        vmStopped: false, idempotencyExpiresAt: "2027-01-02T00:00:07.000Z")
    let enforcement = try await store.executionEnforcement(executionID: executionID)
    let operation = try await store.operation(id: enforcementID)
    return EnforcementInspection(
        deadlineAt: result.deadlineAt,
        replayPreservedDeadline: replay.execution.deadlineAt == deadline,
        reason: result.reason?.rawValue, observedSignal: result.signal,
        checkpoint: enforcement?.checkpoint.rawValue,
        operationState: operation.state.rawValue)
}

private func prepare(_ root: URL) async throws {
    let store = try StateStore(root: root)
    _ = try await store.createVM(VMCreation(
        id: vmID, name: vmID, mode: .environment, cleanupPolicy: .retain,
        normalizedSpec: Data("{\"profile\":\"lean\"}".utf8),
        imageDigest: "sha256:image", runtimeDigest: "sha256:runtime",
        profileID: "lean-v1", operationID: "create-w01a",
        createdAt: "2027-01-01T00:00:00.000Z"))
    _ = try await store.completeCreation(
        vmID: vmID, operationID: "create-w01a",
        completedAt: "2027-01-01T00:00:01.000Z")
    _ = try await store.beginRun(RunCreation(
        id: runID, vmID: vmID, operationID: "start-w01a",
        ownerInstanceID: workerID, createdAt: "2027-01-01T00:00:02.000Z",
        leases: [], reservations: []))
    _ = try await store.markRunReady(
        runID: runID, ownerInstanceID: workerID,
        completedAt: "2027-01-01T00:00:03.000Z")
}

private func inspect(_ root: URL, replay: Bool) async throws -> Inspection {
    let store = try StateStore(root: root)
    let execution = try? await store.execution(id: executionID)
    let operation = try? await store.operation(id: operationID)
    let intent = try? await store.executionIntent(id: executionID)
    var replayed: Bool?
    if replay, execution != nil {
        replayed = try await store.beginExecution(acceptance()).replayed
    }
    return Inspection(
        accepted: execution != nil, operationState: operation?.state.rawValue,
        intentDigest: intent?.requestDigest, replayed: replayed)
}

private func sqliteExec(_ database: OpaquePointer, _ sql: String) throws {
    var error: UnsafeMutablePointer<CChar>?
    let status = sqlite3_exec(database, sql, nil, nil, &error)
    let message = error.map { String(cString: $0) }
    sqlite3_free(error)
    guard status == SQLITE_OK else {
        throw StateStoreError.invalidInput(message ?? "fixture sqlite")
    }
}

private func makeV1(_ root: URL) throws {
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    var database: OpaquePointer?
    guard sqlite3_open(root.appendingPathComponent("state.sqlite3").path, &database)
            == SQLITE_OK, let database else {
        throw StateStoreError.invalidInput("fixture v1 open")
    }
    defer { sqlite3_close(database) }
    try sqliteExec(database, String(
        decoding: try StateStore.bundledSchemaData(), as: UTF8.self))
}

private func rawMigration(_ root: URL) throws -> RawMigration {
    var database: OpaquePointer?
    guard sqlite3_open_v2(
        root.appendingPathComponent("state.sqlite3").path, &database,
        SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database else {
        throw StateStoreError.invalidInput("fixture raw open")
    }
    defer { sqlite3_close(database) }
    func integer(_ sql: String) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw StateStoreError.invalidInput("fixture raw query") }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw StateStoreError.invalidInput("fixture raw row")
        }
        return Int(sqlite3_column_int64(statement, 0))
    }
    return RawMigration(
        version: try integer("PRAGMA user_version;"),
        intentTableCount: try integer(
            "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='execution_intents';"))
}

private func child(_ arguments: [String]) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run(); process.waitUntilExit()
    return process.terminationStatus
}

private func suite(_ root: URL) async throws -> Report {
    try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
    let beforeRoot = root.appendingPathComponent("before")
    let afterRoot = root.appendingPathComponent("after")
    let migrationRoot = root.appendingPathComponent("migration")
    let enforcementRoot = root.appendingPathComponent("enforcement")
    guard try child(["prepare", beforeRoot.path]) == 0,
          try child(["prepare", afterRoot.path]) == 0,
          try child(["prepare", enforcementRoot.path]) == 0,
          try child(["make-v1", migrationRoot.path]) == 0 else {
        throw StateStoreError.invalidInput("fixture preparation")
    }
    let beforeExit = try child(["crash-accept", beforeRoot.path, "before"])
    let afterExit = try child(["crash-accept", afterRoot.path, "after"])
    let migrationExit = try child(["crash-migrate", migrationRoot.path])
    let migrationAfterCrash = try rawMigration(migrationRoot)
    let migrated = try StateStore(root: migrationRoot)
    let migrationInspection = try await migrated.inspect()
    return Report(
        schemaVersion: 1, beforeCrashExit: beforeExit,
        before: try await inspect(beforeRoot, replay: false),
        afterCrashExit: afterExit, after: try await inspect(afterRoot, replay: true),
        migrationCrashExit: migrationExit, migrationAfterCrash: migrationAfterCrash,
        migratedVersion: migrationInspection.schemaVersion,
        migrationBackupCount: migrationInspection.backupCount,
        migrationIntegrity: migrationInspection.integrityCheck,
        enforcement: try await exerciseEnforcement(enforcementRoot))
}

private func write<T: Encodable>(_ value: T, to url: URL? = nil) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    var data = try encoder.encode(value); data.append(0x0a)
    if let url { try data.write(to: url) }
    FileHandle.standardOutput.write(data)
}

@main struct Main {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard let command = args.first else {
                throw StateStoreError.invalidInput("fixture command")
            }
            switch command {
            case "prepare" where args.count == 2:
                try await prepare(URL(fileURLWithPath: args[1]))
            case "crash-accept" where args.count == 3:
                let point: StoreFaultPoint = args[2] == "before"
                    ? .afterExecutionAcceptanceRowsBeforeCommit
                    : .afterExecutionAcceptanceCommit
                let store = try StateStore(
                    root: URL(fileURLWithPath: args[1]),
                    testing: StateStoreTestingOptions(faultPoint: point))
                _ = try await store.beginExecution(acceptance())
            case "make-v1" where args.count == 2:
                try makeV1(URL(fileURLWithPath: args[1]))
            case "crash-migrate" where args.count == 2:
                _ = try StateStore(
                    root: URL(fileURLWithPath: args[1]),
                    testing: StateStoreTestingOptions(
                        faultPoint: .afterMigrationDDLBeforeCommit))
            case "suite" where args.count == 2:
                let root = URL(fileURLWithPath: args[1])
                let report = try await suite(root)
                try write(report, to: root.appendingPathComponent("report.json"))
            default: throw StateStoreError.invalidInput("fixture arguments")
            }
        } catch {
            FileHandle.standardError.write(Data("koala-execution-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
