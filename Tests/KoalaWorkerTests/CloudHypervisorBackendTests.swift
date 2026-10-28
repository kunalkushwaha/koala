// L07D: ContainerizationBackend with the Cloud Hypervisor machine, booting
// real VMs from a Linux runtime build on this host's KVM: the lean profile
// (exec, the guest-file read, and the transfer agent's output drained intact
// through 64 MiB, repeatedly: L02B F1), and the full profile (systemd, an
// exec through koala-host-exec, a graceful poweroff). Runs only when
// KOALA_L07D_DIR names the prepared files (scripts/test-l07d.sh) and
// /dev/kvm is usable; otherwise skipped.
#if os(Linux)
import Crypto
import Foundation
import Glibc
import KoalaSystem
@_spi(Testing) @testable import KoalaWorker
import Testing

private let l07dDirectory = ProcessInfo.processInfo.environment["KOALA_L07D_DIR"]
private let hasKVM: Bool = {
    let fd = open("/dev/kvm", O_RDWR | O_CLOEXEC)
    if fd >= 0 { close(fd) }
    return fd >= 0
}()

private struct L07DFiles {
    let root: URL
    init() throws { root = URL(fileURLWithPath: try #require(l07dDirectory)) }
    func url(_ name: String) -> URL { root.appendingPathComponent(name) }
    var tools: WorkerHypervisorTools {
        get throws {
            try .capture(cloudHypervisor: url("tools/cloud-hypervisor"), virtiofsd: url("tools/virtiofsd"),
                         confine: URL(fileURLWithPath: try products("koala-confine")))
        }
    }

    /// A fresh private copy (holes kept) for one boot.
    func copy(_ name: String, to directory: URL) throws -> URL {
        let target = directory.appendingPathComponent(name)
        guard sparseCopy(url(name).path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = chmod(target.path, 0o600)
        return target
    }
}

private func identity(_ url: URL) throws -> WorkerFileIdentity { try .capture(path: url.path) }

private func products(_ name: String) throws -> String {
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    for _ in 0..<4 {
        let candidate = directory.appendingPathComponent(name).path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        directory.deleteLastPathComponent()
    }
    throw POSIXError(.ENOENT)
}

/// Beside the prepared files: the sparse copies stay on one file system.
private func scratch() throws -> URL {
    let url = URL(fileURLWithPath: try #require(l07dDirectory)).appendingPathComponent("work-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return url
}

/// A short private runtime root for Cloud Hypervisor (its sockets must fit 108 bytes).
private func hypervisorDirectory() throws -> URL {
    let url = URL(fileURLWithPath: "/tmp/kc-\(UUID().uuidString.prefix(8).lowercased())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return url
}

private func waitForExit(_ backend: ContainerizationBackend, _ id: String) async throws -> GuestExecutionObservation {
    for _ in 0..<600 {
        let observation = try await backend.query(executionID: id)
        switch observation {
        case .exited, .signaled, .startFailed: return observation
        default: try await Task.sleep(for: .milliseconds(100))
        }
    }
    return .unknown
}

/// As the worker's execution engine: the stream registered, then started.
private func run(_ backend: ContainerizationBackend, _ hub: ExecutionStreamHub, _ script: String) async throws
    -> GuestExecutionObservation {
    let id = UUID().uuidString.lowercased()
    try await hub.register(executionID: id, mode: .pipes)
    _ = try await backend.start(executionID: id, kind: .exec, spec: WorkerExecutionSpec(argv: ["/bin/sh", "-c", script]))
    return try await waitForExit(backend, id)
}

/// The transfer agent's `send` stream: (data bytes, in contiguous offsets;
/// the manifest's byte count; the stream's SHA-256; whether it ended with
/// the manifest and exit 0; anything unexpected).
private func send(_ backend: ContainerizationBackend, _ path: String) async throws -> (Int, Int, String, Bool, String) {
    let agent = try await backend.startTransferAgent(arguments: [
        "send", path, UUID().uuidString.lowercased(), "1", "1000000000", "1000000000"])
    // The sender reads stdin between frames for a cancel; its end means the
    // host has gone, so it stays open until the stream has ended.
    var stream = Data(), hash = SHA256()
    while let chunk = try await agent.read() { stream.append(chunk); hash.update(data: chunk) }
    await agent.closeInput()
    let status = await agent.wait()
    var offset = 0, content = 0, manifestBytes = -1, lastType: UInt8 = 0, other = ""
    while offset + 5 <= stream.count {
        let length = Int(stream[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        let type = stream[offset + 4]
        let payload = stream[(offset + 5)..<min(stream.count, offset + 4 + length)]
        if type == 2, payload.count >= 16 {
            // A content frame: the running count, the file offset, then data.
            let at = payload[payload.startIndex + 8..<payload.startIndex + 16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if Int(at) != content { other += "gap at \(at) " }
            content += payload.count - 16
        }
        if type != 1, type != 2, type != 3 { other += "type \(type): \(String(decoding: payload, as: UTF8.self)) " }
        if type == 3, payload.count == 48 {
            manifestBytes = Int(payload[payload.startIndex + 40..<payload.startIndex + 48].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
        }
        lastType = type
        offset += 4 + length
    }
    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    return (content, manifestBytes, digest, status == 0 && lastType == 3 && offset == stream.count,
            "status \(status.map(String.init) ?? "unknown"), \(stream.count) bytes, \(other)")
}

/// L12C: everything written to a pipe's read end, read on its own thread
/// (the console relay's writes block on a full pipe).
private final class SerialCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    init(_ handle: FileHandle) {
        let descriptor = handle.fileDescriptor
        Thread { [self] in
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = read(descriptor, &buffer, buffer.count)
                if count <= 0 { return }
                lock.withLock { bytes.append(contentsOf: buffer[0..<count]) }
            }
        }.start()
    }
    var text: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }
    /// The text once it holds every marker, or after 10 s.
    func waitFor(_ markers: [String]) async -> String {
        for _ in 0..<100 {
            let now = text
            if markers.allSatisfy(now.contains) { return now }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return text
    }
}

@Test(.enabled(if: l07dDirectory != nil && hasKVM, "needs KVM and KOALA_L07D_DIR (scripts/test-l07d.sh)"))
func aLeanVMBootsExecsAndDrainsOnCloudHypervisor() async throws {
    let files = try L07DFiles(), work = try scratch()
    defer { try? FileManager.default.removeItem(at: work) }
    let root = try files.copy("alpine.ext4", to: work), writable = try files.copy("writable.ext4", to: work)
    // L07E1: a read-write and a read-only share (virtiofsd).
    let shared = work.appendingPathComponent("shared"), reference = work.appendingPathComponent("reference")
    for directory in [shared, reference] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    try Data("from the host\n".utf8).write(to: reference.appendingPathComponent("in"))
    try Data("delete me\n".utf8).write(to: shared.appendingPathComponent("doomed"))
    func share(_ url: URL, _ destination: String, readOnly: Bool) throws -> WorkerShareDirectory {
        var status = stat(); guard lstat(url.path, &status) == 0 else { throw POSIXError(.ENOENT) }
        return WorkerShareDirectory(path: url.path, device: UInt64(status.st_dev), inode: UInt64(status.st_ino),
                                    destination: destination, readOnly: readOnly)
    }
    let plan = WorkerLaunchPlan(
        profile: .lean, runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        kernelPath: files.url("kernel").path, kernelIdentity: try identity(files.url("kernel")),
        initialFilesystemPath: files.url("init.ext4").path, initialFilesystemIdentity: try identity(files.url("init.ext4")),
        rootFilesystemPath: root.path, rootFilesystemIdentity: try identity(root),
        controlFilesystemPath: files.url("control.ext4").path, controlFilesystemIdentity: try identity(files.url("control.ext4")),
        writableFilesystemPath: writable.path, writableFilesystemIdentity: try identity(writable),
        shareDirectories: [try share(reference, "/mnt/reference", readOnly: true), try share(shared, "/mnt/shared", readOnly: false)],
        cpuCount: 2, memoryMiB: 1024).withHypervisorTools(try files.tools)
    let runDirectory = work.appendingPathComponent("run"); try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: false)
    let machineRoot = try hypervisorDirectory()
    defer { try? FileManager.default.removeItem(at: machineRoot) }
    let backend = ContainerizationBackend(machine: try CHWorkerMachine(tools: try files.tools, runDirectory: runDirectory,
                                                                        hypervisorDirectory: machineRoot))
    let hub = try ExecutionStreamHub(runID: "l07d-lean", controller: backend)
    try await backend.bind(streamHub: hub)
    let serial = Pipe()
    // L12C: what the console relay delivers. Since L10E the relay releases the
    // console file's copied blocks, so the file no longer holds the early lines.
    let delivered = SerialCapture(serial.fileHandleForReading)
    defer { try? serial.fileHandleForWriting.close() }
    try await backend.boot(plan: plan, serialOutput: serial.fileHandleForWriting, network: nil)
    try await backend.verifyReadiness(profile: .lean, timeoutSeconds: 60)
    #expect(try await backend.observedState() == "running")

    // An execution, and its result read back from the guest.
    let exec = try await run(backend, hub, "uname -m > /tmp/arch && head -c 67108864 /dev/urandom > /tmp/big")
    #expect(exec.exitCode == 0, "\(exec)")
    #expect(String(decoding: try await backend.readGuestFile("/tmp/arch"), as: UTF8.self) == HostPlatform.hostArchitecture + "\n")

    // L07E1: shares. The read-only one reads exactly and refuses writes; the
    // read-write one carries writes and deletes to the host; a file the host
    // writes after boot is seen in the guest. The balloon device is present.
    try Data("written after boot\n".utf8).write(to: shared.appendingPathComponent("later"))
    let shares = try await run(backend, hub, """
        cat /mnt/reference/in > /tmp/shares && cp /mnt/reference/in /mnt/shared/copy && \
        echo guest > /mnt/shared/made && rm /mnt/shared/doomed; \
        cat /mnt/shared/later >> /tmp/shares; \
        if echo x > /mnt/reference/no 2>/dev/null; then echo writable >> /tmp/shares; else echo refused >> /tmp/shares; fi; \
        ls /sys/bus/virtio/drivers/virtio_balloon/ | grep -c virtio >> /tmp/shares
        """)
    #expect(shares.exitCode == 0, "\(shares)")
    #expect(String(decoding: try await backend.readGuestFile("/tmp/shares"), as: UTF8.self)
        == "from the host\nwritten after boot\nrefused\n1\n")
    #expect(try Data(contentsOf: shared.appendingPathComponent("copy")) == Data("from the host\n".utf8))
    #expect(try Data(contentsOf: shared.appendingPathComponent("made")) == Data("guest\n".utf8))
    #expect(!FileManager.default.fileExists(atPath: reference.appendingPathComponent("no").path))
    #expect(!FileManager.default.fileExists(atPath: shared.appendingPathComponent("doomed").path), "a guest delete reaches the host")

    // L02B F1: the agent's output is never cut short at its exit.
    var digests = Set<String>()
    for round in 1...5 {
        let (content, manifest, digest, complete, detail) = try await send(backend, "/tmp/big")
        #expect(content == 67_108_864 && manifest == 67_108_864 && complete && !detail.contains("gap"),
                "round \(round): \(content) \(manifest) \(detail)")
        digests.insert(digest)
    }
    #expect(digests.count == 1, "the same stream every time")

    try await backend.gracefulStop(profile: .lean, timeoutSeconds: 30)
    #expect(try await backend.observedState() == "stopped")
    #expect(FileManager.default.fileExists(atPath: runDirectory.appendingPathComponent("console.log").path),
            "the console reached the run directory")
    let console = await delivered.waitFor(["vminitd", "virtio_blk"])
    #expect(console.contains("vminitd") && console.contains("virtio_blk"),
            "the console reached the serial output, from its first lines: \(console.suffix(300))")
    let leftover = try FileManager.default.contentsOfDirectory(atPath: machineRoot.path)
    #expect(leftover.isEmpty, "the hypervisor's runtime root is empty after stop: \(leftover)")
}

/// L07G4: Cloud Hypervisor killed under a ready VM. containerization's
/// instance follows its exit (the fork's b007652): the state is stopped within
/// 5 s, read straight from the instance (not L07G3's socket probe), and its
/// teardown ran (its directory under the runtime root is gone).
@Test(.enabled(if: l07dDirectory != nil && hasKVM, "needs KVM and KOALA_L07D_DIR (scripts/test-l07d.sh)"))
func aKilledHypervisorStopsTheVM() async throws {
    let files = try L07DFiles(), work = try scratch()
    defer { try? FileManager.default.removeItem(at: work) }
    let root = try files.copy("alpine.ext4", to: work), writable = try files.copy("writable.ext4", to: work)
    let plan = WorkerLaunchPlan(
        profile: .lean, runtimeDigest: "sha256:" + String(repeating: "1", count: 64),
        kernelPath: files.url("kernel").path, kernelIdentity: try identity(files.url("kernel")),
        initialFilesystemPath: files.url("init.ext4").path, initialFilesystemIdentity: try identity(files.url("init.ext4")),
        rootFilesystemPath: root.path, rootFilesystemIdentity: try identity(root),
        controlFilesystemPath: files.url("control.ext4").path, controlFilesystemIdentity: try identity(files.url("control.ext4")),
        writableFilesystemPath: writable.path, writableFilesystemIdentity: try identity(writable),
        cpuCount: 1, memoryMiB: 512).withHypervisorTools(try files.tools)
    let runDirectory = work.appendingPathComponent("run"); try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: false)
    let machineRoot = try hypervisorDirectory()
    defer { try? FileManager.default.removeItem(at: machineRoot) }
    let backend = ContainerizationBackend(machine: try CHWorkerMachine(tools: try files.tools, runDirectory: runDirectory,
                                                                        hypervisorDirectory: machineRoot))
    let hub = try ExecutionStreamHub(runID: "l07g4", controller: backend)
    try await backend.bind(streamHub: hub)
    try await backend.boot(plan: plan, serialOutput: Pipe().fileHandleForWriting, network: nil)
    try await backend.verifyReadiness(profile: .lean, timeoutSeconds: 60)
    #expect(try await backend.observedState() == "running")
    let hypervisor = try #require(((try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []).compactMap(Int32.init).first { pid in
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")) == files.url("tools/cloud-hypervisor").path
            && ((try? String(contentsOfFile: "/proc/\(pid)/cmdline", encoding: .utf8)) ?? "").contains(machineRoot.path)
    }, "the VM's cloud-hypervisor")
    kill(hypervisor, SIGKILL)
    var state = try await backend.observedState()
    for _ in 0..<50 where state != "stopped" {
        try await Task.sleep(for: .milliseconds(100))
        state = try await backend.observedState()
    }
    #expect(state == "stopped", "containerization's state follows the hypervisor's exit")
    let machines = ((try? FileManager.default.contentsOfDirectory(atPath: machineRoot.path)) ?? []).filter { $0 != "bin" }
    #expect(machines.isEmpty, "the instance's teardown removed its directory: \(machines)")
    try? await backend.forceStop()
}

@Test(.enabled(if: l07dDirectory != nil && hasKVM, "needs KVM and KOALA_L07D_DIR (scripts/test-l07d.sh)"))
func aFullVMBootsSystemdAndPowersOffOnCloudHypervisor() async throws {
    let files = try L07DFiles(), work = try scratch()
    defer { try? FileManager.default.removeItem(at: work) }
    let full = try files.copy("full-root.ext4", to: work), control = try files.copy("alpine.ext4", to: work)
    let writable = try files.copy("writable.ext4", to: work)
    let plan = WorkerLaunchPlan(
        profile: .full, runtimeDigest: "sha256:" + String(repeating: "2", count: 64),
        kernelPath: files.url("kernel").path, kernelIdentity: try identity(files.url("kernel")),
        initialFilesystemPath: full.path, initialFilesystemIdentity: try identity(full),
        rootFilesystemPath: control.path, rootFilesystemIdentity: try identity(control),
        writableFilesystemPath: writable.path, writableFilesystemIdentity: try identity(writable),
        cpuCount: 2, memoryMiB: 2048).withHypervisorTools(try files.tools)
    let runDirectory = work.appendingPathComponent("run"); try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: false)
    let machineRoot = try hypervisorDirectory()
    defer { try? FileManager.default.removeItem(at: machineRoot) }
    let backend = ContainerizationBackend(machine: try CHWorkerMachine(tools: try files.tools, runDirectory: runDirectory,
                                                                        hypervisorDirectory: machineRoot))
    let hub = try ExecutionStreamHub(runID: "l07d-full", controller: backend)
    try await backend.bind(streamHub: hub)
    try await backend.boot(plan: plan, serialOutput: Pipe().fileHandleForWriting, network: nil)
    try await backend.verifyReadiness(profile: .full, timeoutSeconds: 120)
    let exec = try await run(backend, hub, "systemctl is-system-running > /tmp/state; uname -m >> /tmp/state; docker version --format '{{.Server.Os}}' >> /tmp/state")
    #expect(exec.exitCode == 0, "\(exec)")
    let state = String(decoding: try await backend.readGuestFile("/tmp/state"), as: UTF8.self)
    #expect(state.contains("\(HostPlatform.hostArchitecture)\n") && state.contains("linux\n"), "\(state)")
    try await backend.gracefulStop(profile: .full, timeoutSeconds: 60)
    #expect(try await backend.observedState() == "stopped")
}

private extension GuestExecutionObservation {
    var exitCode: Int32? { if case .exited(let code, _) = self { code } else { nil } }
}
// L07F2: the network device is part of the plan's tools. A networked VM whose
// plan names no device is refused before anything starts, and a device
// program replaced after the plan was captured fails the tools' check.
@Test func aNetworkWithoutItsDeviceIsRefusedAndAReplacedDeviceIsCaught() throws {
    let root = URL(fileURLWithPath: "/tmp/kch-\(UUID().uuidString.prefix(8).lowercased())")
    let hypervisor = root.appendingPathComponent("c")
    for url in [root, hypervisor] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    defer { try? FileManager.default.removeItem(at: root) }
    let program = URL(fileURLWithPath: "/bin/true")
    let plain = try WorkerHypervisorTools.capture(cloudHypervisor: program, virtiofsd: program, confine: program)
    let machine = try CHWorkerMachine(tools: plain, runDirectory: root, hypervisorDirectory: hypervisor)
    var pair: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, Int32(SOCK_DGRAM.rawValue), 0, &pair) == 0)
    defer { close(pair[1]) }
    let network = WorkerNetworkAttachment(fileHandle: FileHandle(fileDescriptor: pair[0], closeOnDealloc: true), activated: true)
    #expect(throws: WorkerError.backend("network: the plan names no network device")) {
        _ = try machine.interface(network: network)
    }
    #expect(!FileManager.default.fileExists(atPath: hypervisor.appendingPathComponent("bin/net.sock").path))

    let device = root.appendingPathComponent("koala-net")
    try FileManager.default.copyItem(at: program, to: device)
    let tools = try WorkerHypervisorTools.capture(cloudHypervisor: program, virtiofsd: program, confine: program,
                                                  networkDevice: device)
    try tools.verify()
    try FileManager.default.removeItem(at: device)
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/false"), to: device)
    #expect(throws: WorkerError.self) { try tools.verify() }
}
#endif
