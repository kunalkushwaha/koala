// L07D: the Cloud Hypervisor half of ContainerizationBackend, on Linux. The
// VM manager is containerization's CHVirtualMachineManager (the fork with
// L02B1's fixes, L07B), with:
//   - the run's own short runtime root, made by the manager (user-owned,
//     never /run/containerization, L02A), so that Cloud Hypervisor's sockets
//     fit Linux's 108-byte limit (RuntimeLayout.hypervisorDirectory);
//   - the pinned cloud-hypervisor and virtiofsd from the plan, checked again;
//   - the guest's console in a file that is relayed into the serial output
//     (Cloud Hypervisor cannot write a console to a file handle);
//   - a balloon device, and for the full profile a writable root disk and
//     systemd's kernel command line (L02C3's FullBoot), as VZ's extension has.
// virtiofsd runs inside the worker's Landlock and seccomp confinement (L07C),
// so its own namespace sandbox is off; its per-VM profile is L07E. Guest
// networking is L07F.
#if os(Linux)
import CloudHypervisor
import Containerization
import ContainerizationExtras
import Foundation
import Glibc
import KoalaSystem

public struct CHWorkerMachine: WorkerMachine {
    let tools: WorkerHypervisorTools
    let runtimeRoot: URL
    let console: URL
    private let relay: ConsoleRelay

    /// `runDirectory` is the worker's own (RuntimeLayout.directory), and
    /// `hypervisorDirectory` the run's runtime root for Cloud Hypervisor, an
    /// existing private directory.
    public init(tools: WorkerHypervisorTools, runDirectory: URL, hypervisorDirectory: URL) throws {
        self.tools = tools
        runtimeRoot = hypervisorDirectory
        console = runDirectory.appendingPathComponent("console.log")
        relay = ConsoleRelay()
        var status = stat()
        guard lstat(runtimeRoot.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
              status.st_uid == geteuid(), status.st_mode & 0o077 == 0 else {
            throw WorkerError.backend("the hypervisor directory is not a private directory")
        }
        // The worker's confinement replaces virtiofsd's namespace sandbox,
        // which cannot be set up unprivileged under it (L04A).
        setenv("CONTAINERIZATION_NO_VIRTIOFSD_SANDBOX", "1", 1)
    }

    public func validate(plan: WorkerLaunchPlan) throws {
        guard plan.hypervisorTools == tools else { throw WorkerError.invalidPlan("hypervisor tools") }
        try tools.verify()
    }

    public func containerID() -> String {
        "k" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
    }

    public func manager(plan: WorkerLaunchPlan, initialFilesystem: Containerization.Mount) throws
        -> any VirtualMachineManager {
        let platform: SystemPlatform = HostPlatform.guestArchitecture == "amd64" ? .linuxAmd : .linuxArm
        return CHWorkerVMM(
            base: try CHVirtualMachineManager(
                kernel: Kernel(path: URL(fileURLWithPath: plan.kernelPath), platform: platform),
                initialFilesystem: initialFilesystem,
                chBinary: URL(fileURLWithPath: tools.cloudHypervisorPath),
                virtiofsdBinary: URL(fileURLWithPath: tools.virtiofsdPath),
                runtimeRoot: runtimeRoot),
            full: plan.profile == .full)
    }

    public func bootLog(serialOutput: FileHandle) throws -> BootLog {
        relay.start(file: console, output: serialOutput)
        return .file(path: console, append: true)
    }

    public func interface(network: WorkerNetworkAttachment) throws -> any Interface {
        throw WorkerError.backend("guest networking on Linux is not available yet")
    }

    public func reattachNetwork(_ instance: any VirtualMachineInstance, fileHandle: FileHandle) async throws {
        throw WorkerError.backend("network reattach: guest networking on Linux is not available yet")
    }

    public func stopped() async { relay.stop() }

    /// Cloud Hypervisor exits when its guest powers off, so its API socket
    /// (`<runtime root>/<VM id>/api.sock`) stops accepting connections.
    public func guestPoweredOff() async -> Bool {
        let machines = (try? FileManager.default.contentsOfDirectory(atPath: runtimeRoot.path)) ?? []
        return !machines.contains { Self.accepts(runtimeRoot.appendingPathComponent("\($0)/api.sock").path) }
    }

    private static func accepts(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return true }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }
}

/// The plan's VM, with the device and boot changes of `CHWorkerExtension`.
private struct CHWorkerVMM: VirtualMachineManager {
    let base: CHVirtualMachineManager
    let full: Bool

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var configuration = config.configuration
        configuration.extensions.append(CHWorkerExtension(full: full))
        return try await base.create(config: StandardVMConfig(configuration: configuration))
    }
}

/// As VZ's WorkerDeviceExtension: a balloon device, and for the full profile
/// a writable root (containerization's Cloud Hypervisor path attaches it
/// read-only) and systemd's command line.
private struct CHWorkerExtension: CHInstanceExtension {
    let full: Bool

    func configureCH(_ config: inout CloudHypervisor.VmConfig) throws {
        config.balloon = CloudHypervisor.BalloonConfig(size: 0, deflateOnOom: false)
        guard full else { return }
        guard let index = config.disks?.firstIndex(where: { $0.id == "rootfs" }) else {
            throw WorkerError.backend("full profile: no root disk")
        }
        config.disks![index].readonly = false
        var tokens = (config.payload.cmdline ?? "").split(separator: " ").map(String.init)
        tokens.removeAll { $0 == "ro" || $0.hasPrefix("init=") }
        tokens += ["rw", "init=/sbin/init", "systemd.unified_cgroup_hierarchy=1",
                   "systemd.legacy_systemd_cgroup_controller=0"]
        config.payload.cmdline = tokens.joined(separator: " ")
    }
}

/// Copies the console file into the serial output as it grows, until
/// stopped (then once more, to the end).
private final class ConsoleRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var stopping = false
    private var thread: Thread?

    func start(file: URL, output: FileHandle) {
        let thread = Thread { [self] in
            var descriptor: Int32 = -1
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            defer { if descriptor >= 0 { close(descriptor) } }
            while true {
                let finishing = lock.withLock { stopping }
                if descriptor < 0 { descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
                if descriptor >= 0 {
                    while true {
                        let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                        guard count > 0 else { break }
                        try? output.write(contentsOf: Data(buffer[0..<count]))
                    }
                }
                if finishing { return }
                usleep(50_000)
            }
        }
        thread.name = "koala-console-relay"
        lock.withLock { self.thread = thread }
        thread.start()
    }

    func stop() { lock.withLock { stopping = true } }
}
#endif
