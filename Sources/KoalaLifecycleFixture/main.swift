import Darwin
import Foundation
import KoalaCore
import KoalaManager
import KoalaResources
import KoalaRuntime
import KoalaWorker
import Synchronization

private let runtimeDigest = "sha256:de049750721df93730726871ee20b5d0bedb098926be72a86bef0dbe9e33da48"
private let mib: Int64 = 1_048_576

private struct FixtureConfiguration: Codable {
    let schemaVersion: Int
    let root: String
    let f02: String
    let executable: String
    let codeIdentifier: String
    let vmID: String
    let runID: String
    let workerID: String
    let diskID: String
    let filesystemDevice: UInt64
}

private struct StartAuthorization: Codable {
    let schemaVersion: Int
    let runID: String
    let operationID: String
    let workerID: String
    let createdAt: String
}

private struct LeaseReport: Codable {
    let runID: String
    let available: Bool
}

private struct ManagerReport: Codable {
    struct RecoveryValue: Codable {
        let runID: String
        let state: String
        let error: String?
    }

    let managerID: String
    let recovered: [RecoveryValue]
    let started: Bool
    let state: String
}

private struct FixedPlanResolver: WorkerLaunchPlanResolving {
    let configuration: FixtureConfiguration

    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        guard request.run.id == configuration.runID,
              request.run.ownerInstanceID == configuration.workerID,
              request.spec.runtimeDigest == runtimeDigest else {
            throw RuntimeProcessError.invalidConfiguration("fixture plan identity")
        }
        let f02 = URL(fileURLWithPath: configuration.f02, isDirectory: true)
        let persistent = URL(fileURLWithPath: configuration.root, isDirectory: true)
            .appendingPathComponent("persistent/writable.ext4")
        let kernel = f02.appendingPathComponent("vmlinux.container").path
        let initial = f02.appendingPathComponent("init.ext4").path
        let base = f02.appendingPathComponent("base.ext4").path
        return WorkerLaunchPlan(
            profile: .lean, runtimeDigest: runtimeDigest,
            kernelPath: kernel, kernelIdentity: try .capture(path: kernel),
            initialFilesystemPath: initial,
            initialFilesystemIdentity: try .capture(path: initial),
            rootFilesystemPath: base,
            rootFilesystemIdentity: try .capture(path: base),
            writableFilesystemPath: persistent.path,
            writableFilesystemIdentity: try .capture(path: persistent.path),
            cpuCount: 1, memoryMiB: 384, bootTimeoutSeconds: 30)
    }
}

private enum FixtureFiles {
    static func configuration(_ root: URL) -> URL { root.appendingPathComponent("fixture.json") }
    static func authorization(_ root: URL) -> URL { root.appendingPathComponent("start-authorization.json") }
    static func consumed(_ root: URL) -> URL { root.appendingPathComponent("start-authorization.consumed.json") }
    static func report(_ root: URL) -> URL { root.appendingPathComponent("manager-report.json") }

    static func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T {
        try JSONDecoder().decode(type, from: Data(contentsOf: url))
    }

    static func write<T: Encodable>(_ value: T, _ url: URL, replace: Bool = false) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value); data.append(0x0a)
        if replace {
            let temporary = url.deletingLastPathComponent().appendingPathComponent(
                ".\(url.lastPathComponent).\(UUID().uuidString.lowercased()).tmp")
            try writeData(data, temporary)
            guard rename(temporary.path, url.path) == 0 else {
                let saved = errno
                unlink(temporary.path)
                throw RuntimeProcessError.process("fixture publish errno \(saved)")
            }
            return
        }
        try writeData(data, url)
    }

    private static func writeData(_ data: Data, _ url: URL) throws {
        let descriptor = open(
            url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("fixture file errno \(errno)")
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1,
              fchmod(descriptor, 0o600) == 0 else {
            throw RuntimeProcessError.unsafeRuntimePath("fixture permissions")
        }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(
                    descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw RuntimeProcessError.process("fixture write errno \(errno)")
                }
                guard count > 0 else { throw RuntimeProcessError.process("fixture short write") }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else {
            throw RuntimeProcessError.process("fixture sync errno \(errno)")
        }
    }
}

private func option(_ name: String, arguments: [String]) throws -> String {
    guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else {
        throw RuntimeProcessError.invalidConfiguration("missing \(name)")
    }
    return arguments[index + 1]
}

private func timestamp() -> String { ISO8601DateFormatter().string(from: Date()) }

private func writeStandardOutput<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    FileHandle.standardOutput.write(try encoder.encode(value) + Data([0x0a]))
}

private func prepare(arguments: [String]) async throws {
    let root = URL(fileURLWithPath: try option("--root", arguments: arguments), isDirectory: true)
        .standardizedFileURL
    let f02 = URL(fileURLWithPath: try option("--f02", arguments: arguments), isDirectory: true)
        .standardizedFileURL
    let executable = URL(fileURLWithPath: try option("--executable", arguments: arguments))
        .standardizedFileURL
    let identifier = try option("--code-identifier", arguments: arguments)
    guard mkdir(root.path, 0o700) == 0 || errno == EEXIST else {
        throw RuntimeProcessError.unsafeRuntimePath("fixture root errno \(errno)")
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    let stateRoot = root.appendingPathComponent("state", isDirectory: true)
    let persistent = root.appendingPathComponent("persistent", isDirectory: true)
    let runtimeRoot = root.appendingPathComponent("runtime", isDirectory: true)
    for directory in [persistent, runtimeRoot] {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
    }
    let writable = persistent.appendingPathComponent("writable.ext4")
    guard copyfile(
        f02.appendingPathComponent("writable.ext4").path, writable.path,
        nil, copyfile_flags_t(COPYFILE_CLONE)) == 0 else {
        throw RuntimeProcessError.process("clone persistent disk errno \(errno)")
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: writable.path)
    let vmID = "vm-c09c"
    let runID = "r-\(UUID().uuidString.prefix(12).lowercased())"
    let workerID = "w-\(UUID().uuidString.prefix(12).lowercased())"
    let diskID = "disk-c09c"
    let sampler = DarwinResourceSampler()
    let sample = try sampler.sample(root: root, pressure: .normal)
    let configuration = FixtureConfiguration(
        schemaVersion: 1, root: root.path, f02: f02.path,
        executable: executable.path, codeIdentifier: identifier,
        vmID: vmID, runID: runID, workerID: workerID, diskID: diskID,
        filesystemDevice: sample.filesystemDevice)
    do {
        let store = try StateStore(root: stateRoot)
        let createdAt = timestamp()
        _ = try await store.createVM(VMCreation(
            id: vmID, name: "c09c-lifecycle", mode: .service,
            cleanupPolicy: .retain,
            normalizedSpec: Data("{\"profile\":\"lean\",\"runtime\":\"c09c\"}".utf8),
            imageDigest: "sha256:" + String(repeating: "a", count: 64),
            runtimeDigest: runtimeDigest, profileID: "lean-v1",
            operationID: "create-c09c", createdAt: createdAt))
        let size = (try FileManager.default.attributesOfItem(
            atPath: writable.path)[.size] as? NSNumber)?.int64Value ?? 0
        try await store.createDisk(DiskCreation(
            id: diskID, kind: .writable, vmID: vmID,
            relativePath: "persistent/writable.ext4", capacityBytes: size))
        _ = try await store.completeCreation(
            vmID: vmID, operationID: "create-c09c", completedAt: timestamp())
    }
    try FixtureFiles.write(configuration, FixtureFiles.configuration(root))
    try FixtureFiles.write(StartAuthorization(
        schemaVersion: 1, runID: runID, operationID: "start-c09c",
        workerID: workerID, createdAt: timestamp()), FixtureFiles.authorization(root))
    try writeStandardOutput(configuration)
}

private struct LifecycleFixturePrimary: PrimaryExecutionLaunching {
    func startPrimary(
        vm: VMSnapshot, run: RunSnapshot, spec: VMCurrentSpecSnapshot,
        handle: ManagedWorkerHandle
    ) async throws -> PrimaryExecutionOutcome {
        .running
    }

    func queryPrimary(
        vm: VMSnapshot, run: RunSnapshot, handle: ManagedWorkerHandle
    ) async throws -> PrimaryExecutionOutcome {
        .running
    }
}

private func runManager(root: URL) async throws {
    let configuration = try FixtureFiles.read(
        FixtureConfiguration.self, FixtureFiles.configuration(root))
    guard configuration.schemaVersion == 1,
          configuration.root == root.standardizedFileURL.path else {
        throw RuntimeProcessError.invalidConfiguration("fixture configuration identity")
    }
    try SecurityWorkerExecutableVerifier().verify(
        executable: URL(fileURLWithPath: configuration.executable),
        identifier: configuration.codeIdentifier)
    let stateRoot = root.appendingPathComponent("state")
    let store = try StateStore(root: stateRoot)
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: root.appendingPathComponent("runtime"),
            executable: URL(fileURLWithPath: configuration.executable),
            codeIdentifier: configuration.codeIdentifier),
        resolver: FixedPlanResolver(configuration: configuration))
    let responder = LifecyclePressureResponder()
    let admission = try ResourceAdmissionController(
        store: store, root: stateRoot,
        sampler: DarwinResourceSampler(), responder: responder)
    let manager = LifecycleManager(
        store: store, admission: admission, runtime: runtime,
        primary: LifecycleFixturePrimary())
    responder.install(manager)
    let recovered = await manager.recover()
    var started = false
    let authorizationURL = FixtureFiles.authorization(root)
    if FileManager.default.fileExists(atPath: authorizationURL.path) {
        guard rename(authorizationURL.path, FixtureFiles.consumed(root).path) == 0 else {
            throw RuntimeProcessError.process("consume start authorization errno \(errno)")
        }
        let authorization = try FixtureFiles.read(
            StartAuthorization.self, FixtureFiles.consumed(root))
        guard authorization.schemaVersion == 1,
              authorization.runID == configuration.runID,
              authorization.workerID == configuration.workerID else {
            throw RuntimeProcessError.invalidConfiguration("start authorization identity")
        }
        _ = try await manager.start(ManagerStartRequest(
            run: RunCreation(
                id: authorization.runID, vmID: configuration.vmID,
                operationID: authorization.operationID,
                ownerInstanceID: authorization.workerID,
                createdAt: authorization.createdAt,
                leases: [RunLease(id: "lease-c09c", diskID: configuration.diskID)],
                reservations: [
                    RunReservation(id: "guest-c09c", kind: .guestMemory, bytes: 384 * mib),
                    RunReservation(id: "overhead-c09c", kind: .hostOverhead, bytes: 192 * mib),
                    RunReservation(id: "growth-c09c", kind: .diskGrowth, bytes: 256 * mib),
                ]), expectedFilesystemDevice: configuration.filesystemDevice))
        started = true
    }
    let state = try await store.vm(id: configuration.vmID).observedState.rawValue
    try FixtureFiles.write(ManagerReport(
        managerID: await store.managerID,
        recovered: recovered.map {
            ManagerReport.RecoveryValue(
                runID: $0.runID, state: $0.state.rawValue, error: $0.error)
        }, started: started, state: state), FixtureFiles.report(root), replace: true)
    await waitForTerminationSignal()
    let inventory = try await store.recoveryInventory()
    for item in inventory {
        _ = try? await manager.stop(ManagerStopRequest(
            vmID: item.vm.id, runID: item.run.id,
            operationID: "session-stop-\(UUID().uuidString.lowercased())"))
    }
}

private func waitForTerminationSignal() async {
    signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
    await withCheckedContinuation { continuation in
        let resumed = Mutex(false)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let resolve: @Sendable () -> Void = {
            let shouldResume = resumed.withLock { state in
                guard !state else { return false }
                state = true
                return true
            }
            guard shouldResume else { return }
            term.cancel(); interrupt.cancel()
            continuation.resume()
        }
        term.setEventHandler(handler: resolve)
        interrupt.setEventHandler(handler: resolve)
        term.activate(); interrupt.activate()
    }
}

@main struct KoalaLifecycleFixture {
    static func main() async {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            guard let command = arguments.first else {
                throw RuntimeProcessError.invalidConfiguration("missing command")
            }
            switch command {
            case "prepare":
                try await prepare(arguments: arguments)
            case "manager":
                let root = URL(fileURLWithPath: try option("--root", arguments: arguments), isDirectory: true)
                try await runManager(root: root.standardizedFileURL)
            case "worker":
                let directory = URL(fileURLWithPath: try option("--run-dir", arguments: arguments), isDirectory: true)
                try await ProductionWorkerProcess.run(runDirectory: directory.standardizedFileURL)
            case "status":
                let root = URL(fileURLWithPath: try option("--root", arguments: arguments), isDirectory: true)
                let configuration = try FixtureFiles.read(
                    FixtureConfiguration.self, FixtureFiles.configuration(root))
                try await writeStandardOutput(ProductionRuntimeInspector(
                    runtimeRoot: root.appendingPathComponent("runtime"))
                    .status(runID: configuration.runID))
            case "lease-check":
                let root = URL(fileURLWithPath: try option("--root", arguments: arguments), isDirectory: true)
                let configuration = try FixtureFiles.read(
                    FixtureConfiguration.self, FixtureFiles.configuration(root))
                try writeStandardOutput(LeaseReport(
                    runID: configuration.runID,
                    available: try ProductionRuntimeInspector(
                        runtimeRoot: root.appendingPathComponent("runtime"))
                        .leaseAvailable(runID: configuration.runID)))
            case "verify-executable":
                let executable = URL(fileURLWithPath: try option(
                    "--executable", arguments: arguments)).standardizedFileURL
                try SecurityWorkerExecutableVerifier().verify(
                    executable: executable,
                    identifier: try option("--code-identifier", arguments: arguments))
                try writeStandardOutput(["verified": true])
            default:
                throw RuntimeProcessError.invalidConfiguration("unknown command \(command)")
            }
        } catch {
            FileHandle.standardError.write(Data("koala-lifecycle-fixture: \(error)\n".utf8))
            exit(1)
        }
    }
}
