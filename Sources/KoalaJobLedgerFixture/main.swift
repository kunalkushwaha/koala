import Darwin
import Foundation
@_spi(Testing) import KoalaCore

private let createdAt = "2027-01-15T08:00:00.000Z"

private struct ChildResult: Codable {
    let status: Int32
    let stdout: String
    let stderr: String
}

private struct Inspection: Codable {
    let schemaVersion: Int
    let pendingCount: Int
    let operationID: String?
    let vmID: String?
    let runID: String?
    let executionID: String?
    let state: String?
    let checkpoint: String?
    let attemptCount: Int64?
    let integrity: String
    let foreignKeyViolations: Int
}

private struct SuiteReport: Codable {
    let schemaVersion: Int
    let beforeCommitExit: Int32
    let beforeCommit: Inspection
    let afterCommitExit: Int32
    let afterCommit: Inspection
    let progressExit: Int32
    let afterProgress: Inspection
    let replayedIdentityStable: Bool
    let children: [String: ChildResult]
}

private func identity(_ suffix: String) -> JobIdentity {
    JobIdentity(
        operationID: "operation-\(suffix)", vmID: "vm-\(suffix)",
        runID: "run-\(suffix)", createOperationID: "create-\(suffix)",
        startOperationID: "start-\(suffix)", executionID: "execution-\(suffix)",
        executionOperationID: "execution-operation-\(suffix)",
        writableDiskID: "disk-\(suffix)")
}

private func acceptance(_ suffix: String, identity: JobIdentity? = nil) -> JobAcceptance {
    JobAcceptance(
        identity: identity ?? selfIdentity(suffix),
        canonicalSpec: Data("{\"mode\":\"job\",\"name\":\"fixture\"}".utf8),
        requestDigest: "fixture-digest", resultJSON: Data((
            "{\"executionId\":\"execution-\(suffix)\",\"infrastructureState\":" +
            "\"accepted\",\"schemaVersion\":1,\"vmId\":\"vm-\(suffix)\"}"
        ).utf8), createdAt: createdAt, idempotencyScope: "POST /v1/jobs",
        idempotencyKey: "fixture-key")
}

private func selfIdentity(_ suffix: String) -> JobIdentity { identity(suffix) }

private func encoded<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value) + Data([0x0a])
}

private func printJSON<T: Encodable>(_ value: T) throws {
    FileHandle.standardOutput.write(try encoded(value))
}

private func inspect(_ root: URL) async throws -> Inspection {
    let store = try StateStore(root: root)
    let state = try await store.inspect()
    let pending = try await store.pendingJobIntents()
    let first = pending.first
    return Inspection(
        schemaVersion: state.schemaVersion, pendingCount: pending.count,
        operationID: first?.identity.operationID, vmID: first?.identity.vmID,
        runID: first?.identity.runID, executionID: first?.identity.executionID,
        state: first?.state, checkpoint: first?.checkpoint,
        attemptCount: first?.attemptCount, integrity: state.integrityCheck,
        foreignKeyViolations: state.foreignKeyViolationCount)
}

private func runChild(_ arguments: [String]) throws -> ChildResult {
    let process = Process()
    let output = Pipe(); let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = arguments
    process.standardOutput = output; process.standardError = errors
    try process.run(); process.waitUntilExit()
    return ChildResult(
        status: process.terminationStatus,
        stdout: String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
        stderr: String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}

private func suite(_ evidence: URL) async throws {
    try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
    let work = evidence.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    var children: [String: ChildResult] = [:]
    func child(_ name: String, _ arguments: [String]) throws -> ChildResult {
        let value = try runChild(arguments)
        children[name] = value
        return value
    }

    let beforeRoot = work.appendingPathComponent("before")
    let before = try child("before", ["crash-accept", beforeRoot.path, "before"])
    let beforeInspection = try await inspect(beforeRoot)

    let afterRoot = work.appendingPathComponent("after")
    let after = try child("after", ["crash-accept", afterRoot.path, "after"])
    let afterInspection = try await inspect(afterRoot)

    let progressRoot = work.appendingPathComponent("progress")
    let progress = try child("progress", ["progress-exit", progressRoot.path])
    let progressInspection = try await inspect(progressRoot)
    let progressStore = try StateStore(root: progressRoot)
    let original = try await progressStore.jobIntent(operationID: "operation-progress")
    let replay = try await progressStore.acceptJob(acceptance(
        "replacement", identity: identity("replacement")))
    let stable = replay.replayed && replay.intent.identity == original.identity

    let report = SuiteReport(
        schemaVersion: 1, beforeCommitExit: before.status,
        beforeCommit: beforeInspection, afterCommitExit: after.status,
        afterCommit: afterInspection, progressExit: progress.status,
        afterProgress: progressInspection, replayedIdentityStable: stable,
        children: children)
    try encoded(report).write(to: evidence.appendingPathComponent("report.json"), options: .atomic)
    try printJSON(report)
}

@main struct Main {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            switch (arguments.first, arguments.count) {
            case ("crash-accept", 3):
                let point: StoreFaultPoint = arguments[2] == "before"
                    ? .afterJobAcceptanceRowsBeforeCommit : .afterJobAcceptanceCommit
                let store = try StateStore(
                    root: URL(fileURLWithPath: arguments[1]),
                    testing: StateStoreTestingOptions(faultPoint: point))
                _ = try await store.acceptJob(acceptance("crash"))
            case ("progress-exit", 2):
                let store = try StateStore(root: URL(fileURLWithPath: arguments[1]))
                _ = try await store.acceptJob(acceptance("progress"))
                _ = try await store.recordJobProgress(
                    operationID: "operation-progress", checkpoint: "vm-created",
                    resultJSON: Data("{\"infrastructureState\":\"running\"}".utf8),
                    updatedAt: "2027-01-15T08:00:01.000Z")
                do {
                    _ = try await store.recordJobRetry(
                        operationID: "operation-progress", checkpoint: "vm-created",
                        retryAfter: "2027-01-15T08:00:02.000Z",
                        errorCode: "KOALA_W03C1_SECRET_SENTINEL-value",
                        resultJSON: Data("{\"infrastructureState\":\"running\"}".utf8),
                        updatedAt: "2027-01-15T08:00:01.000Z")
                    throw StateStoreError.invalidInput("secret-shaped error code was accepted")
                } catch StateStoreError.invalidInput(let message)
                    where message == "invalid fixed error code" {}
                Darwin._exit(87)
            case ("inspect", 2):
                try await printJSON(inspect(URL(fileURLWithPath: arguments[1])))
            case ("suite", 2):
                try await suite(URL(fileURLWithPath: arguments[1]))
            default:
                throw StateStoreError.invalidInput("unknown fixture command")
            }
        } catch {
            FileHandle.standardError.write(Data("koala-job-ledger-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
