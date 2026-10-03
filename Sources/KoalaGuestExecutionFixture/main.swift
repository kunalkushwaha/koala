import ContainerizationEXT4
import Darwin
import Foundation
@_spi(Testing) import KoalaWorker
import SystemPackage

private struct ExecutionEvidence: Codable {
    let id: String
    let label: String
    let kind: String
    let state: String
    let reason: String?
    let exitCode: Int32?
    let signal: Int32?
    let resultRecord: String?
}

private struct ProfileEvidence: Codable {
    let profile: String
    let bootReady: Bool
    let duplicateMarkerCount: Int
    let injectionFileAbsent: Bool
    let recoveredInFlightByQuery: Bool
    let additionalCompletionLeftReady: Bool
    let primaryTerminalBeforeTeardown: Bool
    let terminationConfirmed: Bool
    let lossExecutionID: String
    let lossStateAtStop: String
    let uncertainCommandWasNotReplayed: Bool
    let lossTerminationConfirmed: Bool
    let executions: [ExecutionEvidence]
    let journal: String
    let lossJournal: String
    let serialTailBase64: String
}

private struct Report: Encodable {
    let schemaVersion = 1
    let adapterCommit = "bc994b88df46207fad7775b0eabc51947e315881"
    let profiles: [ProfileEvidence]
}

private enum FixtureError: Error, CustomStringConvertible {
    case invalid(String)
    case timeout(String)

    var description: String {
        switch self {
        case .invalid(let value): "invalid fixture: \(value)"
        case .timeout(let value): "fixture timed out: \(value)"
        }
    }
}

@main
private struct KoalaGuestExecutionFixture {
    static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 6, arguments[1] == "suite" else {
            throw FixtureError.invalid(
                "usage: koala-guest-execution-fixture suite OUTPUT F02 F08 WRAPPER")
        }
        let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let f02 = URL(fileURLWithPath: arguments[3], isDirectory: true)
        let f08 = URL(fileURLWithPath: arguments[4], isDirectory: true)
        let wrapper = URL(fileURLWithPath: arguments[5])
        try FileManager.default.createDirectory(
            at: output, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let runner = Runner(output: output, f02: f02, f08: f08, wrapper: wrapper)
        let report = Report(profiles: [
            try await runner.run(profile: .lean),
            try await runner.run(profile: .full),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(report); data.append(0x0a)
        try data.write(to: output.appendingPathComponent("report.json"), options: .atomic)
    }
}

private struct Runner {
    let output: URL
    let f02: URL
    let f08: URL
    let wrapper: URL

    func run(profile: WorkerProfile) async throws -> ProfileEvidence {
        let root = output.appendingPathComponent(profile.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let main = try makeWorker(profile: profile, root: root, suffix: "main")
        let ready = try await main.worker.start()
        var evidence: [ExecutionEvidence] = []

        let markerID = UUID().uuidString.lowercased()
        let markerSpec = WorkerExecutionSpec(
            argv: [
                "/bin/sh", "-c",
                "test \"$W01C_VALUE\" = literal && test \"$PWD\" = /tmp && " +
                "test \"$(id -u)\" = 0 && printf 'once\\n' >>/tmp/koala-w01c-marker",
            ], environment: ["W01C_VALUE": "literal"], cwd: "/tmp", user: "0:0")
        evidence.append(try await execute(
            engine: main.worker.executionEngine, id: markerID, label: "structured-marker",
            kind: .exec, spec: markerSpec))
        let duplicate = try await main.worker.executionEngine.start(
            executionID: markerID, kind: .exec,
            requestDigest: markerSpec.digest(), spec: markerSpec)
        guard duplicate.state == .completed else {
            throw FixtureError.invalid("duplicate did not retain terminal result")
        }

        evidence.append(try await execute(
            engine: main.worker.executionEngine, label: "numeric-user", kind: .exec,
            spec: WorkerExecutionSpec(
                argv: ["/bin/sh", "-c", "test \"$(id -u)\" = 65534"],
                cwd: "/tmp", user: "65534:65534")))
        evidence.append(try await execute(
            engine: main.worker.executionEngine, label: "nonzero", kind: .exec,
            spec: WorkerExecutionSpec(argv: ["/bin/sh", "-c", "exit 23"])))
        evidence.append(try await execute(
            engine: main.worker.executionEngine, label: "exit-137", kind: .exec,
            spec: WorkerExecutionSpec(argv: ["/bin/sh", "-c", "exit 137"])))
        evidence.append(try await execute(
            engine: main.worker.executionEngine, label: "signal-9", kind: .exec,
            spec: WorkerExecutionSpec(argv: ["/bin/sh", "-c", "kill -9 $$"])))
        evidence.append(try await execute(
            engine: main.worker.executionEngine, label: "missing", kind: .exec,
            spec: WorkerExecutionSpec(argv: ["/definitely/missing"])))
        evidence.append(try await execute(
            engine: main.worker.executionEngine, label: "no-shell-expansion", kind: .exec,
            spec: WorkerExecutionSpec(
                argv: ["/usr/bin/printf", "$(touch /tmp/koala-w01c-injected)"])))

        let recoveryID = UUID().uuidString.lowercased()
        let recoverySpec = WorkerExecutionSpec(
            argv: ["/bin/sh", "-c", "sleep 1; exit 17"])
        let recoveryDigest = try recoverySpec.digest()
        _ = try await main.worker.executionEngine.start(
            executionID: recoveryID, kind: .exec,
            requestDigest: recoveryDigest, spec: recoverySpec)
        let recoveredStatus = try await terminal(
            engine: main.worker.executionEngine, id: recoveryID, digest: recoveryDigest)
        evidence.append(Self.executionEvidence(
            recoveredStatus, label: "journal-recovery", resultRecord: nil))

        let beforePrimary = await main.worker.observation()
        let primary = try await execute(
            engine: main.worker.executionEngine, label: "primary", kind: .primary,
            spec: WorkerExecutionSpec(argv: ["/bin/true"]))
        evidence.append(primary)
        let afterAdditional = await main.worker.observation()
        let marker = try await main.backend.readGuestFile("/tmp/koala-w01c-marker")
        let injection: Data?
        do { injection = try await main.backend.readGuestFile("/tmp/koala-w01c-injected") }
        catch { injection = nil }
        var records: [ExecutionEvidence] = []
        for item in evidence {
            let record = try await main.backend.readGuestFile(
                "/var/lib/koala/executions/\(item.id).result")
            records.append(ExecutionEvidence(
                id: item.id, label: item.label, kind: item.kind, state: item.state,
                reason: item.reason, exitCode: item.exitCode, signal: item.signal,
                resultRecord: String(decoding: record, as: UTF8.self)))
        }
        evidence = records
        let stopped = await main.worker.stop(force: false, graceSeconds: 20)

        let loss = try makeWorker(profile: profile, root: root, suffix: "loss")
        _ = try await loss.worker.start()
        let lossID = UUID().uuidString.lowercased()
        let lossSpec = WorkerExecutionSpec(
            argv: ["/bin/sh", "-c", "sleep 20; printf replayed >/tmp/koala-w01c-replayed"])
        let lossDigest = try lossSpec.digest()
        let accepted = try await loss.worker.executionEngine.start(
            executionID: lossID, kind: .exec,
            requestDigest: lossDigest, spec: lossSpec)
        guard accepted.state == .running else {
            throw FixtureError.invalid("loss command did not start")
        }
        let lossStopped = await loss.worker.stop(force: true)
        let serial = await main.worker.observation().serialTail
        return ProfileEvidence(
            profile: profile.rawValue, bootReady: ready.phase == .ready,
            duplicateMarkerCount: Self.lineCount(marker),
            injectionFileAbsent: injection == nil,
            recoveredInFlightByQuery: recoveredStatus.state == .completed &&
                recoveredStatus.exitCode == 17,
            additionalCompletionLeftReady: beforePrimary.phase == .ready &&
                afterAdditional.phase == .ready,
            primaryTerminalBeforeTeardown: primary.state == "completed",
            terminationConfirmed: stopped.confirmed,
            lossExecutionID: lossID, lossStateAtStop: accepted.state.rawValue,
            uncertainCommandWasNotReplayed: lossStopped.confirmed,
            lossTerminationConfirmed: lossStopped.confirmed,
            executions: evidence, journal: main.journal.path,
            lossJournal: loss.journal.path,
            serialTailBase64: serial.base64EncodedString())
    }

    private func makeWorker(
        profile: WorkerProfile, root: URL, suffix: String
    ) throws -> (
        worker: ProductionVZWorker, backend: ContainerizationVZBackend,
        journal: URL, runID: String, workerID: String, initial: URL, writable: URL
    ) {
        let stem = "\(profile.rawValue)-\(suffix)"
        let initial: URL
        let writable: URL
        if profile == .lean {
            initial = f02.appendingPathComponent("init.ext4")
            writable = root.appendingPathComponent("\(stem)-writable.ext4")
            try makeLeanWritable(at: writable)
        } else {
            initial = root.appendingPathComponent("\(stem)-root.ext4")
            try clone(f08.appendingPathComponent("root-8192.ext4"), to: initial)
            writable = root.appendingPathComponent("\(stem)-control.ext4")
            try clone(f02.appendingPathComponent("writable.ext4"), to: writable)
        }
        let kernel = profile == .lean
            ? f02.appendingPathComponent("vmlinux.container")
            : f08.appendingPathComponent("vmlinux.container")
        let base = f02.appendingPathComponent("base.ext4")
        let digest = "sha256:" + String(repeating: profile == .lean ? "a" : "b", count: 64)
        let plan = WorkerLaunchPlan(
            profile: profile, runtimeDigest: digest,
            kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
            initialFilesystemPath: initial.path,
            initialFilesystemIdentity: try .capture(path: initial.path),
            rootFilesystemPath: base.path,
            rootFilesystemIdentity: try .capture(path: base.path),
            writableFilesystemPath: writable.path,
            writableFilesystemIdentity: try .capture(path: writable.path),
            cpuCount: profile == .lean ? 1 : 2,
            memoryMiB: profile == .lean ? 512 : 2048,
            bootTimeoutSeconds: profile == .lean ? 30 : 120)
        let runID = "run-\(stem)"
        let workerID = "worker-\(stem)"
        let bootstrap = WorkerBootstrap(
            vmId: "vm-\(stem)", runId: runID, workerInstanceId: workerID,
            specGeneration: 1, runtimeDigest: digest,
            descriptors: [
                "bootstrap-manifest": 3, "auth-secret": 4, "control-listener": 5,
                "serial-output": 6, "event-output": 7, "execution-listener": 8,
                "stream-listener": 9,
            ])
        let journal = root.appendingPathComponent("\(stem)-events.jsonl")
        let backend = ContainerizationVZBackend()
        let worker = try ProductionVZWorker(
            bootstrap: bootstrap, plan: plan, journalURL: journal,
            backend: backend, executionBackend: backend)
        return (worker, backend, journal, runID, workerID, initial, writable)
    }

    private func makeLeanWritable(at url: URL) throws {
        let data = try Data(contentsOf: wrapper)
        guard !data.isEmpty else { throw FixtureError.invalid("empty guest wrapper") }
        let formatter = try EXT4.Formatter(
            FilePath(url.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
        let stream = InputStream(data: data); stream.open()
        defer { stream.close() }
        try formatter.create(
            path: FilePath("/diff/usr/local/sbin/koala-exec-status"),
            mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: stream)
        try formatter.close()
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func clone(_ source: URL, to destination: URL) throws {
        guard clonefile(source.path, destination.path, 0) == 0,
              chmod(destination.path, 0o600) == 0 else {
            throw FixtureError.invalid("clone failed with errno \(errno)")
        }
    }

    private func execute(
        engine: WorkerExecutionEngine, id: String = UUID().uuidString.lowercased(),
        label: String, kind: WorkerExecutionKind, spec: WorkerExecutionSpec
    ) async throws -> ExecutionEvidence {
        let digest = try spec.digest()
        _ = try await engine.start(
            executionID: id, kind: kind, requestDigest: digest, spec: spec)
        return Self.executionEvidence(
            try await terminal(engine: engine, id: id, digest: digest),
            label: label, resultRecord: nil)
    }

    private func terminal(
        engine: WorkerExecutionEngine, id: String, digest: String
    ) async throws -> WorkerExecutionStatus {
        for _ in 0..<600 {
            let status = try await engine.query(executionID: id, requestDigest: digest)
            if status.state == .completed || status.state == .failed { return status }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw FixtureError.timeout(id)
    }

    private static func executionEvidence(
        _ status: WorkerExecutionStatus, label: String, resultRecord: String?
    ) -> ExecutionEvidence {
        ExecutionEvidence(
            id: status.executionId, label: label, kind: status.kind.rawValue,
            state: status.state.rawValue, reason: status.reason?.rawValue,
            exitCode: status.exitCode, signal: status.signal,
            resultRecord: resultRecord)
    }

    private static func lineCount(_ data: Data) -> Int {
        String(decoding: data, as: UTF8.self).split(separator: "\n").count
    }
}
