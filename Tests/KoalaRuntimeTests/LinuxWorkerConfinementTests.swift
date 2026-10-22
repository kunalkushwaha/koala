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
@_spi(Testing) import KoalaNetwork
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
    let store: StateStore

    init(_ label: String) async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l07c-\(label)-\(UUID().uuidString.prefix(8))")
        runtimeRoot = root.appendingPathComponent("runtime"); disks = root.appendingPathComponent("disks")
        for url in [root, runtimeRoot, disks] { try privateDirectory(url) }
        store = try StateStore(root: root.appendingPathComponent("state"))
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

@Test func aWorkerWithoutItsHypervisorToolsIsNotStarted() async throws {
    let rig = try await Rig("tools"); defer { rig.remove() }
    let missing = rig.root.appendingPathComponent("absent")
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: rig.runtimeRoot, executable: URL(fileURLWithPath: try products("koala-manager")),
            codeIdentifier: "test", cloudHypervisor: missing, virtiofsd: missing),
        resolver: FilePlanResolver(directory: rig.disks), verifier: AcceptingVerifier(), identityReader: FixedIdentity())
    do {
        _ = try await runtime.launch(rig.request)
        Issue.record("a worker started without its hypervisor")
    } catch WorkerLaunchFailure.definitelyNotStarted(let reason) {
        #expect(reason.contains("hypervisor tool"), "\(reason)")
        #expect(!FileManager.default.fileExists(atPath: rig.runtimeRoot.appendingPathComponent("run-1").path))
    }
}

private let l07dDirectory = ProcessInfo.processInfo.environment["KOALA_L07D_DIR"]
/// L07F2: koala-net, for the session; and its copy for the VM's device, so a
/// learning trace tells them apart (scripts/test-l07d.sh).
private let networkHelper = ProcessInfo.processInfo.environment["KOALA_NET_HELPER"]
private let networkDevice = ProcessInfo.processInfo.environment["KOALA_NET_DEVICE"] ?? networkHelper
private let hasKVM: Bool = {
    let fd = open("/dev/kvm", O_RDWR | O_CLOEXEC)
    if fd >= 0 { close(fd) }
    return fd >= 0
}()

/// L07D: a lean plan from the prepared runtime files (scripts/test-l07d.sh),
/// with fresh copies of the root and writable disks.
private struct RuntimePlanResolver: WorkerLaunchPlanResolving {
    let files: URL
    let work: URL
    func resolve(_ request: WorkerLaunchRequest) async throws -> WorkerLaunchPlan {
        func copy(_ name: String) throws -> URL {
            let target = work.appendingPathComponent(name)
            guard sparseCopy(files.appendingPathComponent(name).path, target.path) == 0 else {
                throw POSIXError(.EIO)
            }
            _ = chmod(target.path, 0o600)
            return target
        }
        let root = try copy("alpine.ext4"), writable = try copy("writable.ext4")
        let shares = request.shareGrants.map {
            WorkerShareDirectory(path: $0.sourcePath, device: $0.device, inode: $0.inode,
                                 destination: $0.destination, readOnly: $0.readOnly)
        }
        let kernel = files.appendingPathComponent("kernel"), initial = files.appendingPathComponent("init.ext4")
        let control = files.appendingPathComponent("control.ext4")
        return WorkerLaunchPlan(
            profile: .lean, runtimeDigest: request.spec.runtimeDigest,
            kernelPath: kernel.path, kernelIdentity: try .capture(path: kernel.path),
            initialFilesystemPath: initial.path, initialFilesystemIdentity: try .capture(path: initial.path),
            rootFilesystemPath: root.path, rootFilesystemIdentity: try .capture(path: root.path),
            controlFilesystemPath: control.path, controlFilesystemIdentity: try .capture(path: control.path),
            writableFilesystemPath: writable.path, writableFilesystemIdentity: try .capture(path: writable.path),
            shareDirectories: shares, cpuCount: 2, memoryMiB: 1024)
    }
}

/// The real worker, confined, boots a lean VM with Cloud Hypervisor (which
/// inherits its confinement), becomes ready, and stops on SIGTERM. L07F2: with
/// a real koala-net session, reached through the VM's vhost-user device, then
/// reattached to a second session.
/// KOALA_L07C_LEARN_SYSCALLS=1 runs it with every syscall allowed
/// (scripts/learn-worker-syscalls.sh).
@Test(.enabled(if: l07dDirectory != nil && hasKVM && networkHelper != nil,
               "needs KVM, KOALA_L07D_DIR and KOALA_NET_HELPER (scripts/test-l07d.sh)"))
func aConfinedWorkerBootsALeanVM() async throws {
    let rig = try await Rig("boot"); defer { rig.remove() }
    let files = URL(fileURLWithPath: try #require(l07dDirectory))
    // The disks' copies beside the prepared files (one file system).
    let work = files.appendingPathComponent("work-\(UUID().uuidString.prefix(8).lowercased())")
    try privateDirectory(work); defer { try? FileManager.default.removeItem(at: work) }
    let learning = ProcessInfo.processInfo.environment["KOALA_L07C_LEARN_SYSCALLS"] == "1"
    let helper = URL(fileURLWithPath: try #require(networkHelper))
    let deviceProgram = URL(fileURLWithPath: try #require(networkDevice))
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: rig.runtimeRoot, executable: URL(fileURLWithPath: try products("koala-manager")),
            codeIdentifier: "test", workerSyscalls: learning ? allSyscallNames() : nil,
            cloudHypervisor: files.appendingPathComponent("tools/cloud-hypervisor"),
            virtiofsd: files.appendingPathComponent("tools/virtiofsd"),
            koalaConfine: URL(fileURLWithPath: try products("koala-confine")), koalaNet: deviceProgram),
        resolver: RuntimePlanResolver(files: files, work: work), verifier: AcceptingVerifier(),
        identityReader: FixedIdentity())
    // L07E1: a read-write share, granted as the manager grants one.
    let shared = work.appendingPathComponent("shared")
    try privateDirectory(shared)
    var shareStatus = stat(); _ = lstat(shared.path, &shareStatus)
    let grant = ShareGrantRecord(
        sourcePath: shared.path, destination: "/mnt/shared", readOnly: false,
        device: UInt64(shareStatus.st_dev), inode: UInt64(shareStatus.st_ino), ownerUID: getuid(),
        mode: 0o700, authorizedAt: "2026-10-22T00:00:00Z")
    // L07F2: a real koala-net session, opened and activated as the manager's
    // provider does, publishing a loopback port to the guest's port 8080.
    let sessions = try DedicatedNetworkSessionProvider(
        helper: helper, diagnosticsRoot: work.appendingPathComponent("network"),
        confinement: NetworkHelperConfinement.verify, confineSpawn: true,
        spawnSyscalls: learning ? allSyscallNames() : nil)
    let first = try await sessions.openSession(networkActivation(run: "run-net-1"))
    let firstActive = try await sessions.activate(first.handle)
    let firstPort = try #require(firstActive.published.first?.hostPort)
    let request = WorkerLaunchRequest(
        vm: rig.request.vm, run: rig.request.run, spec: rig.request.spec, shareGrants: [grant],
        network: RunNetworkAttachment(packet: first.packetEndpoint.fileHandle,
                                      policyDigest: "sha256:" + String(repeating: "3", count: 64), publishedJSON: "[]"))
    let handle = try await runtime.launch(request)
    // A killed worker leaves its hypervisor running (L07G), so cleanup kills
    // every process the test saw, and the supervisor (the worker dies with it).
    var started: Set<Int32> = []
    defer { for pid in started { kill(pid, SIGKILL) }; kill(handle.pid, SIGKILL) }
    // The worker's children, from every one of its threads (Foundation starts
    // Cloud Hypervisor from whichever thread runs the boot).
    func childrenOf(_ pid: Int32) -> [Int32] {
        let tasks = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/task")) ?? []
        return tasks.flatMap { task in
            ((try? String(contentsOfFile: "/proc/\(pid)/task/\(task)/children", encoding: .utf8)) ?? "")
                .split(separator: " ").compactMap { Int32($0) }
        }
    }
    func executable(_ pid: Int32) -> String {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")) ?? ""
    }
    // L07E3: the manager's child (handle.pid) is koala-confine, supervising
    // the worker, its only child.
    #expect(executable(handle.pid) == (try products("koala-confine")), "the supervisor: \(executable(handle.pid))")
    let worker = try #require(childrenOf(handle.pid).first, "the worker under its supervisor")
    #expect(executable(worker) == (try products("koala-manager")))
    func children() -> [Int32] { childrenOf(worker) }
    let workerStatus = try #require(confinementStatus(pid: worker))
    let supervisorStatus = try #require(confinementStatus(pid: handle.pid))
    #expect(workerStatus.noNewPrivs && supervisorStatus.noNewPrivs
            && workerStatus.seccompFilters > supervisorStatus.seccompFilters, "the worker holds its filter")
    func journal() -> String { (try? String(contentsOf: handle.journal, encoding: .utf8)) ?? "" }
    for _ in 0..<900 where !journal().contains("\"ready\"") && !journal().contains("boot-failed") {
        try await Task.sleep(for: .milliseconds(100))
    }
    let standardError = (try? String(contentsOf: rig.runtimeRoot.appendingPathComponent("run-1/worker.stderr"),
                                     encoding: .utf8)) ?? ""
    #expect(journal().contains("\"ready\""), "journal: \(journal().suffix(600)) stderr: \(standardError.suffix(600))")
    // L07E2, L07E3: Cloud Hypervisor runs under its own per-VM profile, the
    // worker's child (koala-confine runs it in place: the worker's supervisor
    // already takes every connect below the worker; the kernel allows one).
    started = Set(children())
    let hypervisor = try #require(started.first {
        executable($0) == files.appendingPathComponent("tools/cloud-hypervisor").path
    }, "children: \(started.map(executable))")
    let hypervisorStatus = try #require(confinementStatus(pid: hypervisor))
    #expect(hypervisorStatus.noNewPrivs && hypervisorStatus.seccompFilters > workerStatus.seccompFilters,
            "the hypervisor holds the worker's filters and its own: \(hypervisorStatus) \(workerStatus)")
    // An execution through the worker, as `koala exec` sends one, writing
    // through the share (virtiofsd, inside the worker's confinement).
    let client = UnixWorkerExecutionClient()
    // Every kind of share operation, so that a learning run sees virtiofsd
    // list, create, link, rename, chmod, read and delete.
    let spec = WorkerExecutionSpec(argv: ["/bin/sh", "-c", """
        cd /mnt/shared && mkdir d && echo x > d/f && ln -s f d/l && ln d/f d/h && ls -la d >/dev/null && \
        cat d/l >/dev/null && chmod 640 d/f && { chown 0:0 d/f 2>/dev/null; true; } && touch -m d/f && mv d/h d/m && cp d/f d/c && mknod d/p p && rm -r d && \
        echo confined > out && uname -m >> out
        """])
    let executionID = UUID().uuidString.lowercased()
    var status = try await client.start(handle, executionID: executionID, kind: .exec, spec: spec)
    for _ in 0..<300 where status.state != .completed && status.state != .failed {
        try await Task.sleep(for: .milliseconds(100))
        status = try await client.query(handle, executionID: executionID, kind: .exec, requestDigest: try spec.digest())
    }
    #expect(status.state == .completed && status.exitCode == 0, "\(status)")
    #expect(try String(contentsOf: shared.appendingPathComponent("out"), encoding: .utf8)
        == "confined\n\(HostPlatform.hostArchitecture)\n")
    // Without unix-connect lines koala-confine execs virtiofsd in place, so
    // it is the worker's own child.
    let virtiofsd = (children() + children().flatMap(childrenOf)).first {
        executable($0) == files.appendingPathComponent("tools/virtiofsd").path
    }
    let virtiofsdStatus = virtiofsd.flatMap { confinementStatus(pid: $0) }
    #expect(virtiofsdStatus?.noNewPrivs == true && (virtiofsdStatus?.seccompFilters ?? 0) > workerStatus.seccompFilters,
            "virtiofsd runs under its own profile too")
    started.formUnion(children()); started.formUnion(children().flatMap(childrenOf))
    // L07F2: the guest's interface, and a connection from the host through
    // the session's published port to a listener in the guest, and back.
    func execute(_ script: String) async throws -> String {
        let id = UUID().uuidString.lowercased()
        _ = try await client.start(handle, executionID: id, kind: .exec, spec: WorkerExecutionSpec(argv: ["/bin/sh", "-c", script]))
        return id
    }
    func finished(_ id: String, _ script: String) async throws -> WorkerExecutionStatus {
        let digest = try WorkerExecutionSpec(argv: ["/bin/sh", "-c", script]).digest()
        var status = try await client.query(handle, executionID: id, kind: .exec, requestDigest: digest)
        for _ in 0..<300 where status.state != .completed && status.state != .failed {
            try await Task.sleep(for: .milliseconds(100))
            status = try await client.query(handle, executionID: id, kind: .exec, requestDigest: digest)
        }
        return status
    }
    func listener(_ reply: String) -> String {
        "ip -4 -o addr show dev eth0 > /mnt/shared/net && cat /sys/class/net/eth0/mtu >> /mnt/shared/net && "
            + "echo \(reply) | timeout 60 nc -l -p 8080 > /mnt/shared/heard"
    }
    let firstID = try await execute(listener("net-one"))
    let firstGreeting = try await greeting(port: firstPort, sending: "from-host-one\n")
    #expect(firstGreeting == "net-one\n", "the guest's reply through the first session")
    let firstStatus = try await finished(firstID, listener("net-one"))
    #expect(firstStatus.state == .completed && firstStatus.exitCode == 0, "\(firstStatus)")
    let net = (try? String(contentsOf: shared.appendingPathComponent("net"), encoding: .utf8)) ?? ""
    #expect(net.contains("inet 192.168.127.2/24") && net.hasSuffix("\n1500\n"), "the guest's eth0: \(net)")
    #expect((try? String(contentsOf: shared.appendingPathComponent("heard"), encoding: .utf8)) == "from-host-one\n")
    // The device: koala-net, the worker's child, under its own filter.
    let device = (children() + children().flatMap(childrenOf)).first { executable($0) == deviceProgram.path }
    let deviceStatus = device.flatMap { confinementStatus(pid: $0) }
    #expect(deviceStatus?.noNewPrivs == true && (deviceStatus?.seccompFilters ?? 0) > workerStatus.seccompFilters,
            "the network device runs under its own profile: \(String(describing: deviceStatus))")
    #expect(device.map { (try? String(contentsOfFile: "/proc/\($0)/cmdline", encoding: .utf8)) ?? "" }?
        .contains("--vhost-user") == true)
    if let device { started.insert(device) }
    // Reattach (C09F1): a second session; the first one ends. The VM and
    // Cloud Hypervisor's connection to the device are untouched.
    let second = try await sessions.openSession(networkActivation(run: "run-net-2"))
    let secondActive = try await sessions.activate(second.handle)
    let secondPort = try #require(secondActive.published.first?.hostPort)
    // A refused reattach throws; the worker journals a completed one.
    _ = try await UnixWorkerControlClient().reattachNetwork(handle, packet: second.packetEndpoint.fileHandle.fileDescriptor)
    try await sessions.closeSession(first.handle)
    let secondID = try await execute(listener("net-two"))
    let secondGreeting = try await greeting(port: secondPort, sending: "from-host-two\n")
    #expect(secondGreeting == "net-two\n", "the guest's reply through the reattached session")
    let secondStatus = try await finished(secondID, listener("net-two"))
    #expect(secondStatus.state == .completed && secondStatus.exitCode == 0, "\(secondStatus)")
    #expect(journal().contains("network-reattached"))
    let profile = try String(contentsOf: rig.runtimeRoot.appendingPathComponent("run-1/sandbox.sb"), encoding: .utf8)
    #expect(profile.contains("rw \(shared.path)\n"), "the share is granted")
    #expect(profile.contains("dev /dev/kvm\n") && profile.contains("rx \(files.path)/tools/cloud-hypervisor\n"))
    // L07E3: the worker's own Unix connects are supervised into the run's
    // hypervisor directory.
    #expect(profile.contains("\nunix-connect \(rig.runtimeRoot.deletingLastPathComponent().path)/c/"), "\(profile.prefix(300))")
    // SIGTERM: a graceful stop, then the worker exits.
    kill(handle.pid, SIGTERM)
    var exited = false
    for _ in 0..<600 {
        if kill(handle.pid, 0) != 0 || ((try? String(contentsOfFile: "/proc/\(handle.pid)/stat", encoding: .utf8))?
            .split(separator: " ").dropFirst(2).first == "Z") { exited = true; break }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(exited && journal().contains("stopped"), "journal: \(journal().suffix(400))")
    try? await sessions.closeSession(second.handle)
}

// L07E3: the manager's check of a supervised worker counts only a child of
// the supervisor that runs the worker's executable, confined. koala-confine
// (supervising, so it forks) runs the probe; an unconfined shell runs it too.
@Test(.enabled(if: landlockABI() >= 6, "needs Landlock ABI 6"))
func theSupervisedWorkerCheckCountsOnlyTheConfinedWorker() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("koala-l07e3-\(UUID().uuidString.prefix(8))")
    try privateDirectory(root); defer { try? FileManager.default.removeItem(at: root) }
    let probe = URL(fileURLWithPath: try products("KoalaConfinementProbe"))
    let profile = programLoadingPaths().map { "\($0.access == .read ? "ro" : "rx") \($0.path)" }
        + ["rx \(probe.path)", "ro /proc", "unix-connect \(root.path)"]
        + allSyscallNames().filter { $0 != "getcpu" }.map { "syscall \($0)" }
    let file = root.appendingPathComponent("probe.profile")
    try (profile.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    func start(_ values: [String]) throws -> pid_t {
        var argv = values.map { strdup($0) }; argv.append(nil)
        defer { argv.forEach { free($0) } }
        let envp: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        let started = spawnMapped(values[0], argv, envp, map: [(source: 2, target: 2)], pid: &pid)
        guard started == 0 else { throw POSIXError(POSIXErrorCode(rawValue: started) ?? .EINVAL) }
        return pid
    }
    // Its children first: the shell's background probe would outlive it,
    // holding the test's stderr open.
    func stop(_ pid: pid_t) {
        let children = ((try? String(contentsOfFile: "/proc/\(pid)/task/\(pid)/children", encoding: .utf8)) ?? "")
            .split(separator: " ").compactMap { pid_t($0) }
        for child in children { kill(child, SIGKILL) }
        kill(pid, SIGKILL); var status: Int32 = 0; waitpid(pid, &status, 0)
    }

    let supervised = try start([try products("koala-confine"), "--profile", file.path, "--", probe.path, "wait-term"])
    defer { stop(supervised) }
    #expect(ProductionWorkerRuntime.supervisedWorkerIsConfined(supervisor: supervised, executable: probe))
    #expect(!ProductionWorkerRuntime.supervisedWorkerIsConfined(
        supervisor: supervised, executable: URL(fileURLWithPath: "/usr/bin/sleep")), "another executable")
    let unconfined = try start(["/bin/sh", "-c", "\(probe.path) wait-term & wait"])
    defer { stop(unconfined) }
    #expect(!ProductionWorkerRuntime.supervisedWorkerIsConfined(supervisor: unconfined, executable: probe),
            "an unconfined child")
}

/// L07G1: a SIGKILLed supervisor takes the worker with it, but Cloud
/// Hypervisor (the worker's child, started from a pool thread, so no death
/// signal can tie it) keeps running. The runtime confirms the worker absent
/// only after it has reaped every process of the run.
@Test(.enabled(if: l07dDirectory != nil && hasKVM, "needs KVM and KOALA_L07D_DIR (scripts/test-l07d.sh)"))
func aKilledWorkerLeavesNoHypervisorBehind() async throws {
    let rig = try await Rig("reap"); defer { rig.remove() }
    let files = URL(fileURLWithPath: try #require(l07dDirectory))
    let work = files.appendingPathComponent("work-\(UUID().uuidString.prefix(8).lowercased())")
    try privateDirectory(work); defer { try? FileManager.default.removeItem(at: work) }
    let runtime = try ProductionWorkerRuntime(
        configuration: ProductionWorkerRuntimeConfiguration(
            runtimeRoot: rig.runtimeRoot, executable: URL(fileURLWithPath: try products("koala-manager")),
            codeIdentifier: "test",
            cloudHypervisor: files.appendingPathComponent("tools/cloud-hypervisor"),
            virtiofsd: files.appendingPathComponent("tools/virtiofsd"),
            koalaConfine: URL(fileURLWithPath: try products("koala-confine"))),
        resolver: RuntimePlanResolver(files: files, work: work), verifier: AcceptingVerifier(),
        identityReader: LinuxWorkerProcessIdentityReader())
    let handle = try await runtime.launch(rig.request)
    let hypervisorDirectory = try RuntimeLayout(root: rig.runtimeRoot, runID: "run-1").hypervisorDirectory.path + "/"
    func namingTheRun() -> [Int32] {
        ((try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []).compactMap(Int32.init).filter { pid in
            let line = (try? String(contentsOfFile: "/proc/\(pid)/cmdline", encoding: .utf8)) ?? ""
            let state = (try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8))?
                .split(separator: ")").last?.split(separator: " ").first
            return line.contains(hypervisorDirectory) && state != "Z"
        }
    }
    defer { for pid in namingTheRun() { kill(pid, SIGKILL) }; kill(handle.pid, SIGKILL) }
    func journal() -> String { (try? String(contentsOf: handle.journal, encoding: .utf8)) ?? "" }
    for _ in 0..<900 where !journal().contains("\"ready\"") && !journal().contains("boot-failed") {
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(journal().contains("\"ready\""), "journal: \(journal().suffix(400))")
    let hypervisor = namingTheRun().first {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\($0)/exe"))
            == files.appendingPathComponent("tools/cloud-hypervisor").path
    }
    #expect(hypervisor != nil, "Cloud Hypervisor runs for the run")

    kill(handle.pid, SIGKILL)  // the supervisor; the worker dies with it
    let identities = LinuxWorkerProcessIdentityReader()
    for _ in 0..<100 where (try? identities.identity(pid: handle.pid)) != .some(nil) {
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect((try? identities.identity(pid: handle.pid)) == .some(nil), "the supervisor is gone")
    #expect(hypervisor.map { kill($0, 0) == 0 } == true, "the hypervisor outlived its worker (reaped below)")

    let snapshot = try #require(try await rig.store.recoveryInventory().first { $0.run.id == "run-1" })
    var result = await runtime.locate(snapshot)
    for _ in 0..<50 {
        if case .confirmedAbsent = result { break }
        try await Task.sleep(for: .milliseconds(100))
        result = await runtime.locate(snapshot)
    }
    guard case .confirmedAbsent = result else {
        Issue.record("locate: \(result)"); return
    }
    #expect(namingTheRun().isEmpty, "processes still name the run: \(namingTheRun())")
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
/// L07F2: the session's activation: the Koala guest and gateway, no internet,
/// and a loopback port published to the guest's port 8080.
private func networkActivation(run: String) -> NetworkActivation {
    NetworkActivation(
        vmId: "vm-1", runId: run, specGeneration: 1, routeRevision: 1,
        policyDigest: "sha256:" + String(repeating: "3", count: 64), internet: false,
        guest: NetworkEndpoint(ipv4: "192.168.127.2", mac: "5a:94:ef:e4:0c:ee"),
        gateway: NetworkEndpoint(ipv4: "192.168.127.1", mac: "5a:94:ef:e4:0c:dd"),
        prohibitedPrefixes: [], grants: [], aliases: [], quotas: NetworkQuotas(maxFlows: 8, maxPendingDials: 2),
        publish: [NetworkPublishedPort(protocolName: .tcp, scope: .loopback, hostAddress: "127.0.0.1",
                                       hostPort: freeLoopbackPort(), guestPort: 8080)])
}

private func freeLoopbackPort() -> UInt16 {
    let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = bind(fd, $0, length)
            return getsockname(fd, $0, &length)
        }
    }
    return UInt16(bigEndian: address.sin_port)
}

/// Connects to the published port until the guest's listener answers (the
/// session accepts before the guest listens, then closes), sends `message`
/// and returns what the guest sent, within 60 s.
private func greeting(port: UInt16, sending message: String) async throws -> String {
    for _ in 0..<120 {
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if connected == 0 {
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var buffer = [UInt8](repeating: 0, count: 64)
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0 {
                _ = message.withCString { send(fd, $0, strlen($0), Int32(MSG_NOSIGNAL)) }
                shutdown(fd, Int32(SHUT_WR))
                usleep(200_000)
                close(fd)
                return String(decoding: buffer[0..<count], as: UTF8.self)
            }
        }
        close(fd)
        try await Task.sleep(for: .milliseconds(500))
    }
    return ""
}
#endif
