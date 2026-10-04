import ContainerizationEXT4
import Darwin
import Foundation
@_spi(Testing) import KoalaCore
import KoalaManager
import KoalaResources
import KoalaRuntime
import KoalaWorker
import SystemPackage

// W06B1: the real signed worker, spawned by ProductionWorkerRuntime under
// sandbox-exec, receives resolved secrets only on its `secret-input` pipe.
//
//   koala-secret-delivery-fixture suite OUTPUT F02 CANARY_FILE
//   koala-secret-delivery-fixture worker --run-dir PATH

private enum FixtureError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String { switch self { case .invalid(let value): "fixture: \(value)" } }
}

private struct CaseResult: Codable {
    let name: String
    let passed: Bool
    let detail: String
    let observations: [String: String]
}

private let mib: Int64 = 1 << 20
private let fixedTime = "2026-10-05T00:00:00.000Z"

private struct Sample: HostResourceSampling {
    let device: UInt64
    func sample(root: URL, pressure: MemoryPressureSignal) throws -> HostResourceSample {
        HostResourceSample(
            sampledAt: Date(), physicalMemoryBytes: 32 * 1024 * mib,
            availableMemoryBytes: 30 * 1024 * mib, memoryPressure: pressure,
            filesystemCapacityBytes: 512 * 1024 * mib, filesystemAvailableBytes: 400 * 1024 * mib,
            filesystemDevice: device)
    }
}

/// A lean F02 plan with a fresh writable layer per run.
private struct LeanResolver: WorkerLaunchPlanResolving {
    let f02: URL
    let scratch: URL

    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        let directory = scratch.appendingPathComponent(request.run.id)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let writable = directory.appendingPathComponent("writable.ext4")
        let formatter = try EXT4.Formatter(
            FilePath(writable.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
        try formatter.close()
        guard chmod(writable.path, 0o600) == 0 else { throw FixtureError.invalid("chmod") }
        let kernel = f02.appendingPathComponent("vmlinux.container")
        let initial = f02.appendingPathComponent("init.ext4")
        let base = f02.appendingPathComponent("base.ext4")
        return WorkerLaunchPlan(
            profile: .lean, runtimeDigest: request.spec.runtimeDigest,
            kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
            initialFilesystemPath: initial.path,
            initialFilesystemIdentity: try .capture(path: initial.path),
            rootFilesystemPath: base.path, rootFilesystemIdentity: try .capture(path: base.path),
            writableFilesystemPath: writable.path,
            writableFilesystemIdentity: try .capture(path: writable.path),
            cpuCount: 1, memoryMiB: 512, bootTimeoutSeconds: 30)
    }
}

private actor Resolver: GuestSecretResolving {
    private(set) var lookups: [String] = []
    let values: [String: String]

    init(values: [String: String]) { self.values = values }

    func resolve(_ references: [GuestSecretReference]) async throws -> GuestSecretMaterial {
        lookups += references.map(\.name)
        let values = self.values
        return try await NamedGuestSecretResolver { name in
            guard let value = values[name] else { throw CocoaError(.fileNoSuchFile) }
            return Data(value.utf8)
        }.resolve(references)
    }
}

private func run(_ path: String, _ arguments: [String]) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

private func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

/// Descriptor numbers of pipes whose other end is outside the process.
/// lsof prints a pipe as `FD PIPE ADDRESS SIZE ->PEER`; a pipe the worker
/// created itself has its peer among its own addresses.
private func externalPipes(_ lsof: String) -> Set<String> {
    let pipes = lsof.split(separator: "\n").compactMap { line -> (String, String, String)? in
        let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard fields.count >= 8, fields[4] == "PIPE" || fields[4] == "FIFO",
              let peer = fields.last, peer.hasPrefix("->") else { return nil }
        return (String(fields[3].prefix { $0.isNumber }), fields[5], String(peer.dropFirst(2)))
    }
    let local = Set(pipes.map(\.1))
    return Set(pipes.filter { !local.contains($0.2) }.map(\.0))
}

private struct Suite {
    let output: URL
    let f02: URL
    let canaries: [String: String]
    let executable: URL
    let runtimeRoot: URL

    func vmSpec(_ name: String, secrets: Bool) throws -> Data {
        var object: [String: Any] = ["name": name, "mode": "environment", "profile": "lean"]
        if secrets {
            object["secrets"] = [
                ["name": "db-token", "mode": "file", "destination": "/run/secrets/db"],
                ["name": "api-key", "mode": "environment", "variable": "API_KEY"],
            ]
        }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Starts one environment VM through LifecycleManager and the real runtime.
    func start(_ name: String, secrets: Bool, resolver: Resolver?, delay: Duration,
               whileWaiting: ((Int32, URL) async -> [String: String])? = nil) async throws
        -> (error: String?, vm: VMSnapshot?, store: StateStore, lifecycle: LifecycleManager,
            observations: [String: String], runDirectory: URL) {
        let root = output.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let store = try StateStore(root: root.appendingPathComponent("state"), managerID: "w06b1-\(name)")
        _ = try await store.createVM(VMCreation(
            id: name, name: name, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: try vmSpec(name, secrets: secrets),
            imageDigest: "sha256:" + String(repeating: "1", count: 64),
            runtimeDigest: "sha256:" + String(repeating: "e", count: 64),
            profileID: "lean-v1", operationID: "create-\(name)", createdAt: fixedTime))
        _ = try await store.completeCreation(vmID: name, operationID: "create-\(name)",
                                             completedAt: fixedTime)
        let runtime = try ProductionWorkerRuntime(
            configuration: ProductionWorkerRuntimeConfiguration(
                runtimeRoot: runtimeRoot, executable: executable,
                codeIdentifier: "dev.koala.secret-delivery-fixture",
                secretDeliveryDelay: delay),
            resolver: LeanResolver(f02: f02, scratch: root.appendingPathComponent("scratch")))
        var info = stat()
        guard lstat(root.path, &info) == 0 else { throw FixtureError.invalid("stat root") }
        let admission = try ResourceAdmissionController(
            store: store, root: root, sampler: Sample(device: UInt64(info.st_dev)),
            budget: ResourceBudget(
                minimumHostMemoryReserveBytes: 0, hostMemoryReservePercent: 0,
                minimumDiskReserveBytes: 0, diskReservePercent: 0,
                leanOverheadBytes: 64 * mib, fullOverheadBytes: 64 * mib,
                jobGrowthBytes: 64 * mib, persistentGrowthBytes: 64 * mib,
                maximumConcurrentStarts: 1, maximumConcurrentPreparations: 1,
                sampleMaximumAgeSeconds: 10, pressureStopConcurrency: 1,
                pressureStopDeadlineSeconds: 5))
        let lifecycle = LifecycleManager(
            store: store, admission: admission, runtime: runtime,
            configuration: ManagerConfiguration(
                readinessAttempts: 800, readinessPollNanoseconds: 50_000_000),
            secrets: resolver)
        let runID = "run-\(name)"
        let runDirectory = runtimeRoot.appendingPathComponent(runID)
        let request = ManagerStartRequest(run: RunCreation(
            id: runID, vmID: name, operationID: "start-\(name)",
            ownerInstanceID: "worker-\(name)", createdAt: fixedTime, leases: [],
            reservations: [
                RunReservation(id: "m-\(name)", kind: .guestMemory, bytes: 512 * mib),
                RunReservation(id: "o-\(name)", kind: .hostOverhead, bytes: 64 * mib),
                RunReservation(id: "g-\(name)", kind: .diskGrowth, bytes: 64 * mib),
            ]), expectedFilesystemDevice: UInt64(info.st_dev))
        let started = Task { () -> (String?, VMSnapshot?) in
            do { return (nil, try await lifecycle.start(request)) }
            catch { return ("\(error)", nil) }
        }
        var observations: [String: String] = [:]
        if let whileWaiting {
            let record = runDirectory.appendingPathComponent("process.json")
            if await waitFor(30, { FileManager.default.fileExists(atPath: record.path) }),
               let data = try? Data(contentsOf: record),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let pid = object["pid"] as? Int {
                observations = await whileWaiting(Int32(pid), runDirectory)
            } else {
                observations["process"] = "absent"
            }
        }
        let (error, vm) = await started.value
        return (error, vm, store, lifecycle, observations, runDirectory)
    }

    func descriptors(_ pid: Int32) -> String {
        run("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-d", "0-64"])
    }

    func journal(_ runDirectory: URL) -> [[String: Any]] {
        guard let text = try? String(contentsOf: runDirectory.appendingPathComponent("events.jsonl"),
                                     encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        }
    }

    func kinds(_ runDirectory: URL) -> [String] {
        journal(runDirectory).compactMap { $0["kind"] as? String ?? $0["type"] as? String }
    }

    func payloads(_ runDirectory: URL) -> String {
        (try? String(contentsOf: runDirectory.appendingPathComponent("events.jsonl"),
                     encoding: .utf8)) ?? ""
    }
}

private func runSuite(output: URL, f02: URL, canaryFile: URL) async throws -> [CaseResult] {
    let canaries = try JSONSerialization.jsonObject(with: Data(contentsOf: canaryFile)) as? [String: String] ?? [:]
    guard let executable = Bundle.main.executableURL else { throw FixtureError.invalid("executable") }
    let runtimeRoot = URL(fileURLWithPath: "/tmp/koala-w06b1-\(UUID().uuidString.prefix(8).lowercased())")
    let suite = Suite(output: output, f02: f02, canaries: canaries, executable: executable,
                      runtimeRoot: runtimeRoot)
    try Data(runtimeRoot.path.utf8).write(to: output.appendingPathComponent("runtime-root.txt"))
    var results: [CaseResult] = []
    func record(_ name: String, _ passed: Bool, _ detail: String, _ observations: [String: String] = [:]) {
        FileHandle.standardError.write(Data("[w06b1] \(passed ? "PASS" : "FAIL") \(name): \(detail)\n".utf8))
        results.append(CaseResult(name: name, passed: passed, detail: detail, observations: observations))
    }

    // AC2: the worker receives the bundle on descriptor 11 only, then refuses
    // to boot without guest delivery (W06B2).
    do {
        let resolver = Resolver(values: canaries)
        let result = try await suite.start(
            "valid", secrets: true, resolver: resolver, delay: .seconds(3)) { pid, _ in
            [
                "lsof": suite.descriptors(pid),
                "ps": run("/bin/ps", ["-ww", "-E", "-o", "command=", "-p", "\(pid)"]),
            ]
        }
        let lsof = result.observations["lsof"] ?? ""
        let fifo = externalPipes(lsof).contains("11")
        let kinds = suite.kinds(result.runDirectory)
        let journal = suite.payloads(result.runDirectory)
        let bootstrap = (try? String(contentsOf: result.runDirectory.appendingPathComponent("bootstrap.json"),
                                     encoding: .utf8)) ?? ""
        let refused = journal.contains("SECRET_DELIVERY_UNSUPPORTED") && kinds.contains("secrets-received")
            && journal.contains("\"count\":\"2\"") && !kinds.contains("ready")
        let notReady = result.vm?.observedState == .failed
        let lookups = await resolver.lookups
        record("valid-bundle-on-descriptor-11",
               fifo && refused && notReady && bootstrap.contains("\"secret-input\":11")
                   && lookups == ["db-token", "api-key"],
               "fifo=\(fifo) refused=\(refused) state=\(result.vm?.observedState.rawValue ?? result.error ?? "-") " +
               "lookups=\(lookups) kinds=\(kinds)", result.observations)
    }

    // AC2: a bundle that arrives after the worker's deadline stops it before boot.
    do {
        let result = try await suite.start(
            "late", secrets: true, resolver: Resolver(values: canaries), delay: .seconds(13))
        let journal = suite.payloads(result.runDirectory)
        record("late-bundle-refused",
               journal.contains("SECRET_INPUT_INVALID") && !suite.kinds(result.runDirectory).contains("ready")
                   && result.vm?.observedState == .failed,
               "state=\(result.vm?.observedState.rawValue ?? result.error ?? "-") kinds=\(suite.kinds(result.runDirectory))")
    }

    // AC1: a missing value fails before admission: no run, no worker.
    do {
        var partial = canaries; partial.removeValue(forKey: "api-key")
        let resolver = Resolver(values: partial)
        let result = try await suite.start("missing", secrets: true, resolver: resolver, delay: .zero)
        let run = try? await result.store.run(id: "run-missing")
        let spawned = FileManager.default.fileExists(atPath: result.runDirectory.path)
        record("missing-grant-before-admission",
               result.error?.contains("GRANT_REQUIRED") == true && run == nil && !spawned,
               "error=\(result.error ?? "-") run=\(run != nil) spawned=\(spawned)")
    }

    // AC3: a secret-free start looks nothing up, has no descriptor 11 and boots.
    do {
        let resolver = Resolver(values: canaries)
        let result = try await suite.start(
            "secret-free", secrets: false, resolver: resolver, delay: .zero) { pid, _ in
            ["lsof": suite.descriptors(pid)]
        }
        let lsof = result.observations["lsof"] ?? ""
        let noEleven = externalPipes(lsof).isEmpty
        let bootstrap = (try? String(contentsOf: result.runDirectory.appendingPathComponent("bootstrap.json"),
                                     encoding: .utf8)) ?? ""
        let ready = result.vm?.observedState == .running
        var stopped = false
        if ready {
            let vm = try await result.lifecycle.stop(ManagerStopRequest(
                vmID: "secret-free", runID: "run-secret-free", operationID: "stop-secret-free"))
            stopped = vm.observedState == .stopped
        }
        let lookups = await resolver.lookups
        record("secret-free-start",
               lookups.isEmpty && noEleven && !bootstrap.contains("secret-input") && ready && stopped
                   && !suite.kinds(result.runDirectory).contains("secrets-received"),
               "lookups=\(lookups.count) no-external-pipe=\(noEleven) ready=\(ready) stopped=\(stopped) " +
               "error=\(result.error ?? "-")", result.observations)
    }
    return results
}

@main
struct SecretDeliveryFixture {
    static func main() async {
        let arguments = CommandLine.arguments
        do {
            if arguments.count == 4, arguments[1] == "worker", arguments[2] == "--run-dir" {
                try await ProductionWorkerProcess.run(
                    runDirectory: URL(fileURLWithPath: arguments[3], isDirectory: true)
                        .standardizedFileURL)
                exit(0)
            }
            guard arguments.count == 5, arguments[1] == "suite" else {
                throw FixtureError.invalid("usage")
            }
            let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let results = try await runSuite(
                output: output, f02: URL(fileURLWithPath: arguments[3], isDirectory: true),
                canaryFile: URL(fileURLWithPath: arguments[4]))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(results).write(to: output.appendingPathComponent("report.json"))
            for item in results { print("\(item.passed ? "PASS" : "FAIL") \(item.name): \(item.detail)") }
            exit(results.allSatisfy(\.passed) ? 0 : 1)
        } catch {
            FileHandle.standardError.write(Data("secret delivery fixture failed: \(error)\n".utf8))
            exit(2)
        }
    }
}
