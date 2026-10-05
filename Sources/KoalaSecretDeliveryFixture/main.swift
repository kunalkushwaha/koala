import ContainerizationEXT4
import CryptoKit
import Darwin
import Foundation
@_spi(Testing) import KoalaCore
import KoalaConfiguration
import KoalaExecution
import KoalaManager
import KoalaNetwork
@_spi(Testing) import KoalaImage
import KoalaResources
import KoalaRuntime
@_spi(Testing) import KoalaSecrets
import KoalaWorker
import SystemPackage

// W06B1: the real signed worker, spawned by ProductionWorkerRuntime under
// sandbox-exec, receives resolved secrets only on its `secret-input` pipe.
//
//   koala-secret-delivery-fixture suite OUTPUT F02 F08 EXEC_STATUS AGENT CANARY_FILE
//   koala-secret-delivery-fixture worker --run-dir PATH
//
// W06B2: the worker installs file secrets on guest tmpfs and gives
// environment secrets to every execution before readiness, on real lean
// and full guests; guest checks compare digests, never values.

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

/// Lean (F02 layout, helpers in the writable layer) or full (F08 root)
/// plans, fresh per run.
private struct PlanResolver: WorkerLaunchPlanResolving {
    let f02: URL
    let f08: URL
    let execStatus: URL
    let agent: URL
    let scratch: URL

    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        let directory = scratch.appendingPathComponent(request.run.id)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let full = request.vm.name.hasPrefix("full-")
        let base = f02.appendingPathComponent("base.ext4")
        let kernel = (full ? f08 : f02).appendingPathComponent("vmlinux.container")
        let initial: URL
        let writable = directory.appendingPathComponent("writable.ext4")
        if full {
            initial = directory.appendingPathComponent("root.ext4")
            for (source, target) in [(f08.appendingPathComponent("root-8192.ext4"), initial),
                                     (f02.appendingPathComponent("writable.ext4"), writable)] {
                guard clonefile(source.path, target.path, 0) == 0, chmod(target.path, 0o600) == 0 else {
                    throw FixtureError.invalid("clone")
                }
            }
        } else {
            initial = f02.appendingPathComponent("init.ext4")
            let formatter = try EXT4.Formatter(
                FilePath(writable.path), minDiskSize: 256 * 1024 * 1024, journal: .default)
            for (path, source) in [("/diff/usr/local/sbin/koala-exec-status", execStatus),
                                   ("/diff/usr/local/sbin/koala-transfer", agent)] {
                let stream = InputStream(data: try Data(contentsOf: source)); stream.open()
                defer { stream.close() }
                try formatter.create(path: FilePath(path), mode: EXT4.Inode.Mode(.S_IFREG, 0o755), buf: stream)
            }
            try formatter.close()
            guard chmod(writable.path, 0o600) == 0 else { throw FixtureError.invalid("chmod") }
        }
        return WorkerLaunchPlan(
            profile: full ? .full : .lean, runtimeDigest: request.spec.runtimeDigest,
            kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
            initialFilesystemPath: initial.path,
            initialFilesystemIdentity: try .capture(path: initial.path),
            rootFilesystemPath: base.path, rootFilesystemIdentity: try .capture(path: base.path),
            writableFilesystemPath: writable.path,
            writableFilesystemIdentity: try .capture(path: writable.path),
            cpuCount: full ? 2 : 1, memoryMiB: full ? 2048 : 512,
            bootTimeoutSeconds: full ? 120 : 30)
    }
}

/// Keeps the handle of each launched worker for executions.
private actor CapturingRuntime: WorkerRuntimeManaging {
    let base: ProductionWorkerRuntime
    private(set) var handles: [String: ManagedWorkerHandle] = [:]

    init(base: ProductionWorkerRuntime) { self.base = base }

    func launch(_ request: WorkerLaunchRequest) async throws -> ManagedWorkerHandle {
        let handle = try await base.launch(request)
        handles[request.run.id] = handle
        return handle
    }
    func locate(_ recovery: RecoveryRunSnapshot) async -> WorkerLookupResult {
        await base.locate(recovery)
    }
    func releaseRunScratch(runID: String) async { await base.releaseRunScratch(runID: runID) }
    func reconcileScratch(keeping runIDs: Set<String>) async {
        await base.reconcileScratch(keeping: runIDs)
    }
}

private actor Resolver: GuestSecretResolving {
    private(set) var lookups: [String] = []
    private(set) var values: [String: String]
    /// A real store lookup (W06C1: the Keychain-backed NamedSecretService).
    private let load: (@Sendable (String) async throws -> Data)?

    init(values: [String: String]) { self.values = values; load = nil }

    init(load: @escaping @Sendable (String) async throws -> Data) {
        values = [:]; self.load = load
    }

    func set(_ name: String, _ value: String?) { values[name] = value }

    func resolve(_ references: [GuestSecretReference]) async throws -> GuestSecretMaterial {
        lookups += references.map(\.name)
        if let load { return try await NamedGuestSecretResolver(load: load).resolve(references) }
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

private func sha256Hex(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// One VM's manager-side environment; starts reuse the same state.
private final class Environment: @unchecked Sendable {
    let name: String
    let root: URL
    let store: StateStore
    let runtime: CapturingRuntime
    let resolver: Resolver
    let admission: ResourceAdmissionController
    let device: UInt64
    /// W06C2: real network sessions (nil: the VM boots without a NIC).
    let network: (any RunNetworkSessions)?
    var lifecycle: LifecycleManager
    var starts = 0

    init(name: String, root: URL, store: StateStore, runtime: CapturingRuntime, resolver: Resolver,
         admission: ResourceAdmissionController, device: UInt64, network: (any RunNetworkSessions)? = nil) {
        self.name = name; self.root = root; self.store = store; self.runtime = runtime
        self.resolver = resolver; self.admission = admission; self.device = device
        self.network = network
        lifecycle = Environment.manager(store: store, admission: admission, runtime: runtime,
                                        resolver: resolver, network: network)
    }

    static func manager(store: StateStore, admission: ResourceAdmissionController,
                        runtime: CapturingRuntime, resolver: Resolver,
                        network: (any RunNetworkSessions)? = nil) -> LifecycleManager {
        LifecycleManager(
            store: store, admission: admission, runtime: runtime,
            configuration: ManagerConfiguration(
                readinessAttempts: 3_000, readinessPollNanoseconds: 50_000_000),
            secrets: resolver, network: network)
    }

    /// A replacement manager on the same state (a manager restart).
    func restartManager() {
        lifecycle = Environment.manager(store: store, admission: admission, runtime: runtime,
                                        resolver: resolver, network: network)
    }
}

private struct Suite {
    let output: URL
    let f02: URL
    let f08: URL
    let execStatus: URL
    let agent: URL
    let canaries: [String: String]
    let executable: URL
    let runtimeRoot: URL

    /// A validated, normalized environment spec (ExecutionService parses it).
    func vmSpec(_ name: String, secrets: [[String: String]], network: [String: Any]? = nil) throws -> Data {
        var object: [String: Any] = [
            "name": name, "mode": "environment", "profile": "lean",
            "image": ["kind": "oci", "reference": "fixture/secrets", "platform": "linux/arm64"],
        ]
        if !secrets.isEmpty { object["secrets"] = secrets }
        if let network { object["network"] = network }
        return try ConfigurationParser.validateVMSpec(JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])).canonicalData
    }

    static let standardSecrets: [[String: String]] = [
        ["name": "db-token", "mode": "file", "destination": "/run/secrets/db"],
        ["name": "api-key", "mode": "environment", "variable": "API_KEY"],
    ]

    func environment(_ name: String, secrets: [[String: String]], values: [String: String],
                     delay: Duration = .zero, resolver: Resolver? = nil,
                     network: (any RunNetworkSessions)? = nil, networkSpec: [String: Any]? = nil
    ) async throws -> Environment {
        let root = output.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let store = try StateStore(root: root.appendingPathComponent("state"), managerID: "secrets-\(name)")
        _ = try await store.createVM(VMCreation(
            id: name, name: name, mode: .environment, cleanupPolicy: .retain,
            normalizedSpec: try vmSpec(name, secrets: secrets, network: networkSpec),
            imageDigest: "sha256:" + String(repeating: "1", count: 64),
            runtimeDigest: "sha256:" + String(repeating: "e", count: 64),
            profileID: name.hasPrefix("full-") ? "full-v1" : "lean-v1",
            operationID: "create-\(name)", createdAt: fixedTime))
        _ = try await store.completeCreation(vmID: name, operationID: "create-\(name)",
                                             completedAt: fixedTime)
        let runtime = CapturingRuntime(base: try ProductionWorkerRuntime(
            configuration: ProductionWorkerRuntimeConfiguration(
                runtimeRoot: runtimeRoot, executable: executable,
                codeIdentifier: "dev.koala.secret-delivery-fixture",
                secretDeliveryDelay: delay),
            resolver: PlanResolver(f02: f02, f08: f08, execStatus: execStatus, agent: agent,
                                   scratch: root.appendingPathComponent("scratch"))))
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
        return Environment(name: name, root: root, store: store, runtime: runtime,
                           resolver: resolver ?? Resolver(values: values), admission: admission,
                           device: UInt64(info.st_dev), network: network)
    }

    struct Started {
        let error: String?
        let vm: VMSnapshot?
        let runID: String
        let runDirectory: URL
        let observations: [String: String]
    }

    /// Starts the environment's VM once more, through LifecycleManager and the
    /// real runtime; `whileWaiting` sees the spawned worker's pid.
    func start(_ environment: Environment,
               whileWaiting: ((Int32, URL) async -> [String: String])? = nil) async -> Started {
        environment.starts += 1
        let name = environment.name
        let runID = "run-\(name)-\(environment.starts)"
        let runDirectory = runtimeRoot.appendingPathComponent(runID)
        let memory: Int64 = name.hasPrefix("full-") ? 2048 * mib : 512 * mib
        let request = ManagerStartRequest(run: RunCreation(
            id: runID, vmID: name, operationID: "start-\(runID)",
            ownerInstanceID: "worker-\(runID)", createdAt: fixedTime, leases: [],
            reservations: [
                RunReservation(id: "m-\(runID)", kind: .guestMemory, bytes: memory),
                RunReservation(id: "o-\(runID)", kind: .hostOverhead, bytes: 64 * mib),
                RunReservation(id: "g-\(runID)", kind: .diskGrowth, bytes: 64 * mib),
            ]), expectedFilesystemDevice: environment.device)
        let lifecycle = environment.lifecycle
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
        return Started(error: error, vm: vm, runID: runID, runDirectory: runDirectory,
                       observations: observations)
    }

    func stop(_ environment: Environment, _ started: Started) async -> Bool {
        let vm = try? await environment.lifecycle.stop(ManagerStopRequest(
            vmID: environment.name, runID: started.runID, operationID: "stop-\(started.runID)"))
        return vm?.observedState == .stopped
    }

    /// Runs a guest shell script through the manager's ExecutionService;
    /// returns its exit code. Scripts never carry secret values: they compare
    /// digests or read patterns from files.
    func guest(_ environment: Environment, _ started: Started, _ script: String,
               user: String? = nil) async -> Int32? {
        let service = ExecutionService(
            store: environment.store, lifecycle: environment.lifecycle,
            metadata: FixedImageProcessMetadataProvider(
                ImageProcessMetadata(process: OCIProcessConfiguration())))
        do {
            let receipt = try await service.create(
                vmID: environment.name, input: AdditionalExecutionInput(
                    runID: started.runID, arguments: ["/bin/sh", "-c", script], user: user,
                    timeoutSeconds: 120),
                idempotencyKey: nil)
            var view = try await service.get(id: receipt.executionId)
            for _ in 0..<2_400 where !["completed", "failed"].contains(view.state) {
                _ = try await environment.lifecycle.withReadyWorker(
                    vmID: environment.name, runID: started.runID) { [store = environment.store] _, _, handle in
                    try await ExecutionReconciler(store: store).reconcile(handle)
                }
                view = try await service.get(id: receipt.executionId)
                if !["completed", "failed"].contains(view.state) {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            return view.state == "completed" ? view.exitCode : nil
        } catch {
            FileHandle.standardError.write(Data("[w06b] guest execution: \(error)\n".utf8))
            return nil
        }
    }

    func descriptors(_ pid: Int32) -> String {
        run("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(pid)", "-d", "0-64"])
    }

    func kinds(_ runDirectory: URL) -> [String] {
        guard let text = try? String(contentsOf: runDirectory.appendingPathComponent("events.jsonl"),
                                     encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
                .flatMap { $0["kind"] as? String ?? $0["type"] as? String }
        }
    }

    func payloads(_ runDirectory: URL) -> String {
        (try? String(contentsOf: runDirectory.appendingPathComponent("events.jsonl"),
                     encoding: .utf8)) ?? ""
    }
}

/// Guest checks for delivered secrets: digests of the file and variable,
/// mode/owner/tmpfs, no secret bytes in any process argv, no marker leak.
private func deliveredScript(fileDigest: String, variableDigest: String) -> String {
    """
    set -e
    [ "$(sha256sum < /run/secrets/db | cut -d' ' -f1)" = \(fileDigest) ]
    [ "$(stat -c %a /run/secrets/db)" = 400 ] && [ "$(stat -c %u /run/secrets/db)" = 0 ]
    [ "$(stat -c %a /run/secrets)" = 700 ]
    [ "$(stat -f -c %T /run/secrets)" = tmpfs ]
    [ "$(printf %s "$API_KEY" | sha256sum | cut -d' ' -f1)" = \(variableDigest) ]
    [ -z "${KOALA_SECRET_VARIABLES+x}" ]
    umask 077; printf %s "$API_KEY" > /tmp/.koala-check
    for p in /proc/[0-9]*; do
      [ -r "$p/cmdline" ] || continue
      if tr '\\0' '\\n' < "$p/cmdline" 2>/dev/null | grep -qF -f /run/secrets/db; then rm -f /tmp/.koala-check; exit 11; fi
      if tr '\\0' '\\n' < "$p/cmdline" 2>/dev/null | grep -qF -f /tmp/.koala-check; then rm -f /tmp/.koala-check; exit 12; fi
    done
    rm -f /tmp/.koala-check
    """
}

/// As an unprivileged guest user: the file and its directory are closed,
/// and no other process's environment reveals the secret marker.
private let unprivilegedScript = """
    if cat /run/secrets/db >/dev/null 2>&1; then exit 21; fi
    if ls /run/secrets >/dev/null 2>&1; then exit 22; fi
    for p in /proc/[0-9]*; do
      [ "$p" = "/proc/$$" ] && continue
      if tr '\\0' '\\n' < "$p/environ" 2>/dev/null | grep -q '^KOALA_SECRET_VARIABLES='; then exit 23; fi
    done
    exit 0
    """

private func runSuite(output: URL, f02: URL, f08: URL, execStatus: URL, agent: URL,
                      canaryFile: URL) async throws -> [CaseResult] {
    let canaries = try JSONSerialization.jsonObject(with: Data(contentsOf: canaryFile)) as? [String: String] ?? [:]
    guard let executable = Bundle.main.executableURL else { throw FixtureError.invalid("executable") }
    let runtimeRoot = URL(fileURLWithPath: "/tmp/koala-w06b-\(UUID().uuidString.prefix(8).lowercased())")
    let suite = Suite(output: output, f02: f02, f08: f08, execStatus: execStatus, agent: agent,
                      canaries: canaries, executable: executable, runtimeRoot: runtimeRoot)
    try Data(runtimeRoot.path.utf8).write(to: output.appendingPathComponent("runtime-root.txt"))
    var results: [CaseResult] = []
    func record(_ name: String, _ passed: Bool, _ detail: String, _ observations: [String: String] = [:]) {
        FileHandle.standardError.write(Data("[w06b] \(passed ? "PASS" : "FAIL") \(name): \(detail)\n".utf8))
        results.append(CaseResult(name: name, passed: passed, detail: detail, observations: observations))
    }
    let dbDigest = sha256Hex(canaries["db-token"] ?? "")
    let apiDigest = sha256Hex(canaries["api-key"] ?? "")

    // W06B1 AC2: the bundle arrives on descriptor 11 only (live descriptor
    // table and argv/environment captured while the worker waits).
    do {
        let environment = try await suite.environment(
            "valid", secrets: Suite.standardSecrets, values: canaries, delay: .seconds(3))
        let result = await suite.start(environment) { pid, _ in
            [
                "lsof": suite.descriptors(pid),
                "ps": run("/bin/ps", ["-ww", "-E", "-o", "command=", "-p", "\(pid)"]),
            ]
        }
        let fifo = externalPipes(result.observations["lsof"] ?? "").contains("11")
        let kinds = suite.kinds(result.runDirectory)
        let bootstrap = (try? String(contentsOf: result.runDirectory.appendingPathComponent("bootstrap.json"),
                                     encoding: .utf8)) ?? ""
        let lookups = await environment.resolver.lookups
        let ready = result.vm?.observedState == .running
        let stopped = ready ? await suite.stop(environment, result) : false
        record("valid-bundle-on-descriptor-11",
               fifo && ready && stopped && bootstrap.contains("\"secret-input\":11")
                   && kinds.contains("secrets-received") && kinds.contains("secrets-delivered")
                   && lookups == ["db-token", "api-key"],
               "fifo=\(fifo) ready=\(ready) stopped=\(stopped) lookups=\(lookups) kinds=\(kinds)",
               result.observations)
    }

    // W06B1 AC2: a bundle arriving after the worker's deadline stops it before boot.
    do {
        let environment = try await suite.environment(
            "late", secrets: Suite.standardSecrets, values: canaries, delay: .seconds(13))
        let result = await suite.start(environment)
        let journal = suite.payloads(result.runDirectory)
        record("late-bundle-refused",
               journal.contains("SECRET_INPUT_INVALID") && !suite.kinds(result.runDirectory).contains("ready")
                   && result.vm?.observedState == .failed,
               "state=\(result.vm?.observedState.rawValue ?? result.error ?? "-") kinds=\(suite.kinds(result.runDirectory))")
    }

    // W06B1 AC1: a missing value fails before admission: no run, no worker.
    do {
        var partial = canaries; partial.removeValue(forKey: "api-key")
        let environment = try await suite.environment(
            "missing", secrets: Suite.standardSecrets, values: partial)
        let result = await suite.start(environment)
        let run = try? await environment.store.run(id: result.runID)
        let spawned = FileManager.default.fileExists(atPath: result.runDirectory.path)
        record("missing-grant-before-admission",
               result.error?.contains("GRANT_REQUIRED") == true && run == nil && !spawned,
               "error=\(result.error ?? "-") run=\(run != nil) spawned=\(spawned)")
    }

    // W06B1 AC3: a secret-free start looks nothing up, has no external pipe and boots.
    do {
        let environment = try await suite.environment("secret-free", secrets: [], values: canaries)
        let result = await suite.start(environment) { pid, _ in ["lsof": suite.descriptors(pid)] }
        let noExternal = externalPipes(result.observations["lsof"] ?? "").isEmpty
        let bootstrap = (try? String(contentsOf: result.runDirectory.appendingPathComponent("bootstrap.json"),
                                     encoding: .utf8)) ?? ""
        let ready = result.vm?.observedState == .running
        let absent = ready ? await suite.guest(environment, result, "[ ! -e /run/secrets/db ] && [ -z \"${API_KEY+x}\" ]") : nil
        let stopped = ready ? await suite.stop(environment, result) : false
        let lookups = await environment.resolver.lookups
        record("secret-free-start",
               lookups.isEmpty && noExternal && !bootstrap.contains("secret-input") && ready && stopped
                   && absent == 0 && !suite.kinds(result.runDirectory).contains("secrets-received"),
               "lookups=\(lookups.count) no-external-pipe=\(noExternal) ready=\(ready) absent=\(absent ?? -1) " +
               "stopped=\(stopped) error=\(result.error ?? "-")", result.observations)
    }

    // W06B2: delivery, rotation, revocation and manager restart on both profiles.
    for profile in ["lean", "full"] {
        let environment = try await suite.environment(
            "\(profile)-guest", secrets: Suite.standardSecrets, values: canaries)
        let first = await suite.start(environment)
        let ready = first.vm?.observedState == .running
        let delivered = ready ? await suite.guest(
            environment, first, deliveredScript(fileDigest: dbDigest, variableDigest: apiDigest)) : nil
        let closed = ready ? await suite.guest(environment, first, unprivilegedScript, user: "65534:65534") : nil
        let kinds = suite.kinds(first.runDirectory)
        record("\(profile)-delivered-before-ready",
               ready && delivered == 0 && closed == 0
                   && kinds.firstIndex(of: "secrets-delivered").map { delivered in
                       kinds.firstIndex(of: "ready").map { delivered < $0 } ?? false } ?? false,
               "ready=\(ready) guest=\(delivered ?? -1) unprivileged=\(closed ?? -1) kinds=\(kinds) " +
               "error=\(first.error ?? "-")")

        // A manager restart neither looks secrets up again nor redelivers.
        let lookupsBefore = await environment.resolver.lookups.count
        environment.restartManager()
        _ = await environment.lifecycle.recover()
        let afterRestart = await suite.guest(
            environment, first, deliveredScript(fileDigest: dbDigest, variableDigest: apiDigest))
        let deliveries = suite.kinds(first.runDirectory).filter { $0 == "secrets-delivered" }.count
        let lookupsAfter = await environment.resolver.lookups.count
        record("\(profile)-manager-restart-no-redelivery",
               afterRestart == 0 && deliveries == 1 && lookupsAfter == lookupsBefore,
               "guest=\(afterRestart ?? -1) deliveries=\(deliveries) lookups=\(lookupsBefore)->\(lookupsAfter)")

        // Stop and start again resolves the current value; the old one is gone.
        let stopped = await suite.stop(environment, first)
        let rotated = "rotated-\(canaries["db-token"] ?? "")"
        await environment.resolver.set("db-token", rotated)
        let second = await suite.start(environment)
        let secondReady = second.vm?.observedState == .running
        let current = secondReady ? await suite.guest(
            environment, second, deliveredScript(fileDigest: sha256Hex(rotated), variableDigest: apiDigest)) : nil
        let stoppedAgain = secondReady ? await suite.stop(environment, second) : false
        record("\(profile)-restart-resolves-current-value",
               stopped && secondReady && current == 0 && stoppedAgain,
               "stopped=\(stopped) ready=\(secondReady) guest=\(current ?? -1) error=\(second.error ?? "-")")

        // A revoked secret fails the next start before admission.
        await environment.resolver.set("api-key", nil)
        let revoked = await suite.start(environment)
        let revokedRun = try? await environment.store.run(id: revoked.runID)
        record("\(profile)-revoked-before-admission",
               revoked.error?.contains("GRANT_REQUIRED") == true && revokedRun == nil,
               "error=\(revoked.error ?? "-") run=\(revokedRun != nil)")
    }

    // W06B2: a destination that is not on tmpfs fails delivery before readiness.
    do {
        let environment = try await suite.environment(
            "lean-not-tmpfs",
            secrets: [["name": "db-token", "mode": "file", "destination": "/srv-secret"]],
            values: canaries)
        let result = await suite.start(environment)
        let journal = suite.payloads(result.runDirectory)
        let kinds = suite.kinds(result.runDirectory)
        record("not-tmpfs-fails-before-ready",
               result.vm?.observedState == .failed && journal.contains("SECRET_DELIVERY_FAILED")
                   && !kinds.contains("ready") && !kinds.contains("secrets-delivered"),
               "state=\(result.vm?.observedState.rawValue ?? result.error ?? "-") kinds=\(kinds)")
    }
    return results
}


// MARK: W06C1 isolation suite

/// A salted digest check: the host sends a salt and sha256(salt || value),
/// never the value or its plain digest.
private struct SaltedDigest {
    let salt: String
    let digest: String

    init(_ value: String) {
        salt = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        digest = SHA256.hash(data: Data((salt + value).utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

private func grantedScript(file: SaltedDigest, variable: SaltedDigest) -> String {
    """
    set -e
    [ "$({ printf %s \(file.salt); cat /run/secrets/db; } | sha256sum | cut -d' ' -f1)" = \(file.digest) ]
    [ "$({ printf %s \(variable.salt); printf %s "$API_KEY"; } | sha256sum | cut -d' ' -f1)" = \(variable.digest) ]
    [ "$(stat -c %a /run/secrets/db)" = 400 ] && [ "$(stat -c %u /run/secrets/db)" = 0 ]
    [ "$(stat -f -c %T /run/secrets)" = tmpfs ]
    """
}

/// Guest root writes every environment, argv and secret file it can see to
/// its persistent disk; the host scans the disk image after stop.
private let dumpScript = """
    mkdir -p /var/koala-dump
    for p in /proc/[0-9]*; do
      cat "$p/environ" 2>/dev/null; printf '\\n'; cat "$p/cmdline" 2>/dev/null; printf '\\n'
    done > /var/koala-dump/proc.bin
    env > /var/koala-dump/env.txt
    for f in /run/secrets/*; do [ -f "$f" ] && cat "$f"; done > /var/koala-dump/secrets.bin 2>/dev/null || true
    sync
    """

/// Guest-root abuse that must not reach the host or cause redelivery.
private let abuseScript = """
    A=$(command -v koala-transfer || echo /usr/local/sbin/koala-transfer)
    printf x | "$A" install-secret /etc/passwd && exit 31
    printf x | "$A" install-secret /run/koala-control/x && exit 32
    ln -s /etc /run/secrets/via-link
    printf x | "$A" install-secret /run/secrets/via-link/hostname && exit 33
    [ "$(cat /etc/hostname 2>/dev/null)" != x ] || exit 34
    rm -f /run/secrets/via-link
    "$A" secrets-dir >/dev/null 2>&1 || true
    cat /run/secrets/db
    exit 0
    """

/// W06C2: production network sessions for the in-process lifecycle, exactly
/// as the daemon wires them (S01B2A/S01C1), over the real signed helper.
private actor FixtureNetworkSessions: RunNetworkSessions {
    private let table: NetworkSessionTable

    init(helper: URL, diagnostics: URL) throws {
        let provider = try DedicatedNetworkSessionProvider(
            helper: helper, diagnosticsRoot: diagnostics,
            limits: NetworkProviderLimits(
                maxSessions: 4, maxAggregateFlows: 1_024, maxAggregatePendingDials: 128,
                maxAggregateSocketBytes: 64 << 20, maxAggregateDescriptors: 20))
        table = NetworkSessionTable(
            provider: provider, routes: HostRouteRevisions(initial: try HostRouteScanner.classify()).current)
    }

    func open(vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot) async throws
        -> RunNetworkAttachment? {
        let network = try ConfigurationParser.validateVMSpec(Data(spec.normalizedJSON.utf8)).spec.network
        let attachment = try await table.open(
            vmID: vm.id, runID: run.id, specGeneration: UInt64(spec.generation), network: network)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return RunNetworkAttachment(
            packet: attachment.packet, policyDigest: attachment.policyDigest,
            publishedJSON: String(decoding: try encoder.encode(attachment.published), as: UTF8.self))
    }
    func close(runID: String) async { await table.close(runID: runID) }
    func failedRuns() async -> [String] { await table.failedRuns() }
    func hasSession(runID: String) async -> Bool { await table.hasSession(runID: runID) }
}

/// Fetches over HTTP with whatever the guest profile has (busybox on lean;
/// curl or wget on full), with a short timeout.
private let guestFetch = """
    fetch() {
      if [ -x /bin/busybox ]; then /bin/busybox wget -q -O- -T 5 "$1"
      elif command -v curl >/dev/null 2>&1; then curl -s -m 5 "$1"
      else wget -q -O- -T 5 "$1"; fi
    }

    """

/// W06C2 AC4: a secret-free agent VM reaches only its granted broker, with no
/// Keychain lookup, no delivery descriptor and no guest secret artifact.
private func runBroker(output: URL, f02: URL, f08: URL, execStatus: URL, agent: URL,
                       helper: URL) async throws -> [CaseResult] {
    let environmentValues = ProcessInfo.processInfo.environment
    guard let executable = Bundle.main.executableURL,
          let brokerPort = environmentValues["KOALA_W06C2_BROKER_PORT"].flatMap({ Int($0) }),
          let otherPort = environmentValues["KOALA_W06C2_OTHER_PORT"].flatMap({ Int($0) })
    else { throw FixtureError.invalid("broker ports") }
    let runtimeRoot = URL(fileURLWithPath: "/tmp/koala-w06b-\(UUID().uuidString.prefix(8).lowercased())")
    let suite = Suite(output: output, f02: f02, f08: f08, execStatus: execStatus, agent: agent,
                      canaries: [:], executable: executable, runtimeRoot: runtimeRoot)
    try Data(runtimeRoot.path.utf8).write(to: output.appendingPathComponent("runtime-root.txt"))
    let network = try FixtureNetworkSessions(
        helper: helper, diagnostics: output.appendingPathComponent("network-diagnostics"))
    var results: [CaseResult] = []
    func record(_ name: String, _ passed: Bool, _ detail: String, _ observations: [String: String] = [:]) {
        FileHandle.standardError.write(Data("[w06c2] \(passed ? "PASS" : "FAIL") \(name): \(detail)\n".utf8))
        results.append(CaseResult(name: name, passed: passed, detail: detail, observations: observations))
    }
    let grant: [String: Any] = [
        "internet": false,
        "allow": [["kind": "host-service", "address": "127.0.0.1", "protocol": "tcp", "ports": [brokerPort]]],
    ]
    for profile in ["lean", "full"] {
        let marker = "w06c2-\(profile)-\(UUID().uuidString.lowercased())"
        let environment = try await suite.environment(
            "\(profile)-broker", secrets: [], values: ["db-token": "never-read"],
            network: network, networkSpec: grant)
        let started = await suite.start(environment) { pid, directory in
            ["lsof": suite.descriptors(pid),
             "bootstrap": (try? String(contentsOf: directory.appendingPathComponent("bootstrap.json"),
                                       encoding: .utf8)) ?? ""]
        }
        let ready = started.vm?.observedState == .running
        let reached = ready ? await suite.guest(environment, started, guestFetch + """
            fetch "http://198.19.0.1:\(brokerPort)/token?m=\(marker)" | grep -qx broker-ok
            """) : nil
        let refused = ready ? await suite.guest(environment, started, guestFetch + """
            fetch "http://198.19.0.1:\(otherPort)/?m=\(marker)-ungranted" >/dev/null 2>&1 && exit 11
            fetch "http://192.168.127.1:\(brokerPort)/?m=\(marker)-gateway" >/dev/null 2>&1 && exit 12
            fetch "http://example.com/?m=\(marker)-internet" >/dev/null 2>&1 && exit 13
            exit 0
            """) : nil
        let clean = ready ? await suite.guest(environment, started, """
            [ -z "${KOALA_SECRET_VARIABLES+x}" ] || exit 21
            if [ -d /run/secrets ]; then [ -z "$(ls -A /run/secrets 2>/dev/null)" ] || exit 22; fi
            for p in /proc/[0-9]*; do
              if tr '\\0' '\\n' < "$p/environ" 2>/dev/null | grep -q '^KOALA_SECRET_VARIABLES='; then exit 23; fi
            done
            exit 0
            """) : nil
        let stopped = ready ? await suite.stop(environment, started) : false
        let lookups = await environment.resolver.lookups
        let bootstrap = started.observations["bootstrap"] ?? ""
        let noExternal = externalPipes(started.observations["lsof"] ?? "").isEmpty
        let kinds = suite.kinds(started.runDirectory)
        record("\(profile)-broker-path",
               ready && reached == 0 && refused == 0 && clean == 0 && stopped && lookups.isEmpty
                   && !bootstrap.contains("secret-input") && bootstrap.contains("\"network-packet\":12")
                   && noExternal && !kinds.contains("secrets-received") && !kinds.contains("secrets-delivered"),
               "ready=\(ready) reached=\(reached ?? -1) refused=\(refused ?? -1) clean=\(clean ?? -1) "
                   + "stopped=\(stopped) lookups=\(lookups.count) no-external-pipe=\(noExternal) "
                   + "kinds=\(kinds) error=\(started.error ?? "-")",
               started.observations.merging(["marker": marker]) { $1 })
    }
    return results
}

private func runIsolation(output: URL, f02: URL, f08: URL, execStatus: URL, agent: URL,
                          canaryFile: URL) async throws -> [CaseResult] {
    let canaries = try JSONSerialization.jsonObject(with: Data(contentsOf: canaryFile)) as? [String: String] ?? [:]
    guard let executable = Bundle.main.executableURL,
          let db = canaries["db-token"], let api = canaries["api-key"],
          let registrySecret = canaries["registry"], let replaced = canaries["db-token-replaced"]
    else { throw FixtureError.invalid("canaries") }
    let runtimeRoot = URL(fileURLWithPath: "/tmp/koala-w06b-\(UUID().uuidString.prefix(8).lowercased())")
    let suite = Suite(output: output, f02: f02, f08: f08, execStatus: execStatus, agent: agent,
                      canaries: canaries, executable: executable, runtimeRoot: runtimeRoot)
    try Data(runtimeRoot.path.utf8).write(to: output.appendingPathComponent("runtime-root.txt"))

    // Real Keychain storage: named secrets (W06A) and a registry credential (C03).
    let keychainURL = output.appendingPathComponent("isolation.keychain-db")
    try Data(keychainURL.path.utf8).write(to: output.appendingPathComponent("keychain-path.txt"))
    let keychain = try TemporaryKeychain(url: keychainURL, password: UUID().uuidString)
    let named = NamedSecretService(store: KeychainNamedSecretStore(keychain: keychain.reference))
    _ = try await named.replace(name: "db-token", value: Data(db.utf8))
    _ = try await named.replace(name: "api-key", value: Data(api.utf8))
    try KeychainCredentialStore(keychain: keychain.reference).store(RegistryCredential(
        id: "registry-1", registry: "registry.example", username: "builder",
        secret: Data(registrySecret.utf8)))

    var results: [CaseResult] = []
    func record(_ name: String, _ passed: Bool, _ detail: String, _ observations: [String: String] = [:]) {
        FileHandle.standardError.write(Data("[w06c1] \(passed ? "PASS" : "FAIL") \(name): \(detail)\n".utf8))
        results.append(CaseResult(name: name, passed: passed, detail: detail, observations: observations))
    }
    func images(_ environment: Environment, _ runID: String) -> [String] {
        let directory = environment.root.appendingPathComponent("scratch/\(runID)")
        return ["writable.ext4", "root.ext4"].map { directory.appendingPathComponent($0).path }
            .filter { FileManager.default.fileExists(atPath: $0) }
    }

    for profile in ["lean", "full"] {
        // AC1: no grants: nothing named or registry-held reaches the guest.
        do {
            let environment = try await suite.environment(
                "\(profile)-none", secrets: [], values: [:],
                resolver: Resolver { try await named.load(name: $0).value })
            let started = await suite.start(environment) { pid, _ in ["lsof": suite.descriptors(pid)] }
            let ready = started.vm?.observedState == .running
            let dumped = ready ? await suite.guest(environment, started, dumpScript) : nil
            let stopped = ready ? await suite.stop(environment, started) : false
            let lookups = await environment.resolver.lookups
            record("\(profile)-no-grants",
                   ready && dumped == 0 && stopped && lookups.isEmpty
                       && externalPipes(started.observations["lsof"] ?? "").isEmpty
                       && !suite.kinds(started.runDirectory).contains("secrets-received"),
                   "ready=\(ready) dumped=\(dumped ?? -1) stopped=\(stopped) lookups=\(lookups.count)",
                   ["images": images(environment, started.runID).joined(separator: "\n")])
        }

        // AC1/AC3: grants from the Keychain; abuse, replace and delete.
        let environment = try await suite.environment(
            "\(profile)-granted", secrets: Suite.standardSecrets, values: [:],
            resolver: Resolver { try await named.load(name: $0).value })
        let first = await suite.start(environment)
        let ready = first.vm?.observedState == .running
        let exact = ready ? await suite.guest(environment, first,
            grantedScript(file: SaltedDigest(db), variable: SaltedDigest(api))) : nil
        record("\(profile)-keychain-delivery-exact",
               ready && exact == 0, "ready=\(ready) guest=\(exact ?? -1) error=\(first.error ?? "-")")

        let lookupsBefore = await environment.resolver.lookups.count
        let abused = ready ? await suite.guest(environment, first, abuseScript) : nil
        environment.restartManager()
        _ = await environment.lifecycle.recover()
        let deliveries = suite.kinds(first.runDirectory).filter { $0 == "secrets-delivered" }.count
        let lookupsAfter = await environment.resolver.lookups.count
        record("\(profile)-guest-root-abuse-and-recovery",
               abused == 0 && deliveries == 1 && lookupsAfter == lookupsBefore,
               "abuse=\(abused ?? -1) deliveries=\(deliveries) lookups=\(lookupsBefore)->\(lookupsAfter)")

        // Replace while running: the running guest keeps its copy.
        _ = try await named.replace(name: "db-token", value: Data(replaced.utf8))
        let kept = await suite.guest(environment, first,
            grantedScript(file: SaltedDigest(db), variable: SaltedDigest(api)))
        let dumped = await suite.guest(environment, first, dumpScript)
        let stopped = await suite.stop(environment, first)
        let second = await suite.start(environment)
        let secondReady = second.vm?.observedState == .running
        let current = secondReady ? await suite.guest(environment, second,
            grantedScript(file: SaltedDigest(replaced), variable: SaltedDigest(api))) : nil
        let stoppedAgain = secondReady ? await suite.stop(environment, second) : false
        record("\(profile)-replace-affects-future-starts-only",
               kept == 0 && dumped == 0 && stopped && secondReady && current == 0 && stoppedAgain,
               "kept=\(kept ?? -1) dumped=\(dumped ?? -1) stopped=\(stopped) next=\(current ?? -1)",
               ["images": images(environment, first.runID).joined(separator: "\n")])

        // Delete: the next start fails before admission.
        _ = try await named.delete(name: "api-key")
        let revoked = await suite.start(environment)
        let revokedRun = try? await environment.store.run(id: revoked.runID)
        record("\(profile)-delete-before-admission",
               revoked.error?.contains("GRANT_REQUIRED") == true && revokedRun == nil,
               "error=\(revoked.error ?? "-") run=\(revokedRun != nil)")
        // Restore for the next profile, and the original db-token value.
        _ = try await named.replace(name: "api-key", value: Data(api.utf8))
        _ = try await named.replace(name: "db-token", value: Data(db.utf8))
    }
    _ = keychain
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
            guard arguments.count == 8, ["suite", "isolation", "broker"].contains(arguments[1]) else {
                throw FixtureError.invalid("usage")
            }
            let output = URL(fileURLWithPath: arguments[2], isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let run = switch arguments[1] {
            case "suite": runSuite
            case "isolation": runIsolation
            default: runBroker  // the last argument is the signed koala-net
            }
            let results = try await run(
                output, URL(fileURLWithPath: arguments[3], isDirectory: true),
                URL(fileURLWithPath: arguments[4], isDirectory: true),
                URL(fileURLWithPath: arguments[5]), URL(fileURLWithPath: arguments[6]),
                URL(fileURLWithPath: arguments[7]))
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
