// L07C: the worker on Linux runs under its per-run Landlock and seccomp
// profile. The real worker (`koala-manager worker`) is launched by
// ProductionWorkerRuntime, checks itself and gets as far as boot, where it
// fails for want of a backend (L07D). KOALA_L07C_LEARN_SYSCALLS=1 runs the
// launch with every syscall allowed (scripts/learn-worker-syscalls.sh).
#if os(Linux)
import Crypto
import Foundation
import KoalaManager
import KoalaSystem
@testable import KoalaRuntime
import KoalaWorker
import Testing
@_spi(Testing) import KoalaCore

private func products(_ name: String) throws -> String {
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<4 {
        let candidate = directory.appendingPathComponent(name).path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        directory.deleteLastPathComponent()
    }
    throw POSIXError(.ENOENT)
}

private func privateDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
}

/// A plan of small private files (the backend never reads them: there is none).
private struct FilePlanResolver: WorkerLaunchPlanResolving {
    let directory: URL
    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        func file(_ name: String) throws -> (String, WorkerFileIdentity) {
            let url = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: Data(name.utf8),
                                               attributes: [.posixPermissions: 0o600])
            }
            return (url.path, try WorkerFileIdentity.capture(path: url.path))
        }
        let kernel = try file("kernel"), initial = try file("init.ext4")
        let root = try file("root.ext4"), writable = try file("writable.ext4")
        return WorkerLaunchPlan(
            profile: .lean, runtimeDigest: request.spec.runtimeDigest,
            kernelPath: kernel.0, kernelIdentity: kernel.1,
            initialFilesystemPath: initial.0, initialFilesystemIdentity: initial.1,
            rootFilesystemPath: root.0, rootFilesystemIdentity: root.1,
            writableFilesystemPath: writable.0, writableFilesystemIdentity: writable.1)
    }
}

private struct AcceptingVerifier: WorkerExecutableVerifying {
    func verify(executable: URL, identifier: String) throws {}
}

private struct FixedIdentity: WorkerProcessIdentityReading {
    func identity(pid: Int32) throws -> String? { "1:1" }
}

private struct Rig {
    let root: URL
    let runtimeRoot: URL
    let disks: URL
    let request: WorkerLaunchRequest

    init(_ label: String) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l07c-\(label)-\(UUID().uuidString.prefix(8))")
        runtimeRoot = root.appendingPathComponent("runtime"); disks = root.appendingPathComponent("disks")
        for url in [root, runtimeRoot, disks] { try privateDirectory(url) }
        let store = try StateStore(root: root.appendingPathComponent("state"))
        let created = "2026-10-22T04:00:00Z"
        _ = try await store.createVM(VMCreation(
            id: "vm-1", name: "vm-1", mode: .service, cleanupPolicy: .retain,
            normalizedSpec: Data("{\"profile\":\"lean\"}".utf8), imageDigest: "sha256:image",
            runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
            profileID: "lean-v1", operationID: "create-1", createdAt: created))
        _ = try await store.completeCreation(vmID: "vm-1", operationID: "create-1", completedAt: created)
        _ = try await store.beginRun(RunCreation(
            id: "run-1", vmID: "vm-1", operationID: "start-1", ownerInstanceID: "worker-1",
            ownerPID: nil, ownerStartIdentity: nil, createdAt: created, leases: [], reservations: []))
        request = WorkerLaunchRequest(vm: try await store.vm(id: "vm-1"), run: try await store.run(id: "run-1"),
                                      spec: try await store.currentSpec(vmID: "vm-1"))
    }

    func runtime(syscalls: [String]? = nil) throws -> ProductionWorkerRuntime {
        try ProductionWorkerRuntime(
            configuration: ProductionWorkerRuntimeConfiguration(
                runtimeRoot: runtimeRoot, executable: URL(fileURLWithPath: try products("koala-manager")),
                codeIdentifier: "test", workerSyscalls: syscalls),
            resolver: FilePlanResolver(directory: disks), verifier: AcceptingVerifier(), identityReader: FixedIdentity())
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test func aConfinedWorkerVerifiesItselfAndReachesBoot() async throws {
    let rig = try await Rig("worker"); defer { rig.remove() }
    let learning = ProcessInfo.processInfo.environment["KOALA_L07C_LEARN_SYSCALLS"] == "1"
    let handle = try await rig.runtime(syscalls: learning ? allSyscallNames() : nil).launch(rig.request)
    defer { kill(handle.pid, SIGKILL) }
    let status = try #require(confinementStatus(pid: handle.pid))
    #expect(status.noNewPrivs && isConfinedChild(pid: handle.pid), "the manager's check holds after launch")
    // The worker checks itself, then fails at boot for want of a backend
    // (L07D), and says so in its journal.
    var journal = ""
    for _ in 0..<200 {
        journal = (try? String(contentsOf: handle.journal, encoding: .utf8)) ?? ""
        if journal.contains("boot-failed") { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    let standardError = (try? String(contentsOf: rig.runtimeRoot.appendingPathComponent("run-1/worker.stderr"),
                                     encoding: .utf8)) ?? ""
    #expect(journal.contains("boot-failed") && journal.contains("no virtual machine backend on this host yet"),
            "journal: \(journal.suffix(400)) stderr: \(standardError.suffix(400))")
    #expect(!journal.contains("sandbox") && !standardError.contains("not sandboxed"))
    let profile = try String(contentsOf: rig.runtimeRoot.appendingPathComponent("run-1/sandbox.sb"), encoding: .utf8)
    #expect(profile.hasPrefix("koala-worker-confinement v1\n") && profile.contains("\ntcp none\n"))
    #expect(profile.contains("read-write \(rig.runtimeRoot.path)/run-1\n"))
    #expect(!profile.contains("read-write \(rig.runtimeRoot.path)\n"), "never the whole runtime root")
}

@Test func theWorkerProfileGrantsOnlyItsRun() async throws {
    let rig = try await Rig("probe"); defer { rig.remove() }
    let probe = try products("KoalaConfinementProbe")
    let run = rig.runtimeRoot.appendingPathComponent("run-1"), other = rig.runtimeRoot.appendingPathComponent("run-2")
    try privateDirectory(run); try privateDirectory(other)
    let plan = try await FilePlanResolver(directory: rig.disks).resolve(rig.request)
    let profile = try WorkerConfinementProfile.make(
        executable: URL(fileURLWithPath: probe), plan: plan, runDirectory: run, shares: [])
    #expect(profile.confinement.tcpConnectPorts == [] && profile.confinement.denySetuidModes)
    // The probe exits 0 when opening its path is refused by Landlock.
    func confined(probing path: String) throws -> Bool {
        let values: [String] = [probe, path]
        var argv = values.map { strdup($0) }; argv.append(nil)
        let envp: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let started = spawnConfined(probe, argv, envp, map: [], confinement: profile.confinement, pid: &pid)
        guard started == 0 else { throw POSIXError(POSIXErrorCode(rawValue: started) ?? .EINVAL) }
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return status == 0
    }
    #expect(try confined(probing: other.path), "another run's directory is refused")
    #expect(try confined(probing: rig.runtimeRoot.path), "the runtime root is refused")
    #expect(try confined(probing: rig.root.appendingPathComponent("state").path), "the state database is refused")
    #expect(try confined(probing: NSHomeDirectory()), "the home directory is refused")
    #expect(try confined(probing: run.path) == false, "its own run directory is not refused")
}

@Test func theWorkerRefusesAProfileItWasNotGiven() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l07c-digest-\(UUID().uuidString.prefix(8))")
    try privateDirectory(root); defer { try? FileManager.default.removeItem(at: root) }
    let layout = try RuntimeLayout(root: root, runID: "run-1")
    try privateDirectory(layout.directory)
    FileManager.default.createFile(atPath: layout.sandboxProfile.path,
                                   contents: Data("koala-worker-confinement v1\nsyscalls read\n".utf8),
                                   attributes: [.posixPermissions: 0o600])
    let other = WorkerBootstrap(
        vmId: "vm-1", runId: "run-1", workerInstanceId: "worker-1", specGeneration: 1,
        runtimeDigest: "sha256:" + String(repeating: "1", count: 64), descriptors: ["bootstrap-manifest": 3],
        sandboxProfileSHA256: String(repeating: "0", count: 64))
    #expect(throws: RuntimeProcessError.invalidConfiguration("sandbox profile digest")) {
        try ProductionWorkerProcess.verifySandbox(bootstrap: other, layout: layout)
    }
    // The right profile, but this test process is not confined.
    let digest = SHA256.hash(data: try Data(contentsOf: layout.sandboxProfile)).map { String(format: "%02x", $0) }.joined()
    let right = WorkerBootstrap(
        vmId: "vm-1", runId: "run-1", workerInstanceId: "worker-1", specGeneration: 1,
        runtimeDigest: "sha256:" + String(repeating: "1", count: 64), descriptors: ["bootstrap-manifest": 3],
        sandboxProfileSHA256: digest)
    do {
        try ProductionWorkerProcess.verifySandbox(bootstrap: right, layout: layout)
        Issue.record("an unconfined process passed the worker's check")
    } catch RuntimeProcessError.invalidConfiguration(let reason) {
        #expect(reason.hasPrefix("worker is not sandboxed: "), "\(reason)")
    }
}
#endif
