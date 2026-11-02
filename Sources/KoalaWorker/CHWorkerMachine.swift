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
// L07E2: each hypervisor process runs under its own per-VM profile, inside
// the worker's: containerization starts `<runtime root>/bin/cloud-hypervisor`
// and `.../virtiofsd`, links to koala-confine, which reads the profile beside
// the link, confines itself and runs the real program under it, supervising
// its Unix connects (only into the runtime root). virtiofsd's namespace
// sandbox stays off (it cannot be set up unprivileged under this).
// L07F2: guest networking is `koala-net --vhost-user`, the worker's child under
// its own profile: Cloud Hypervisor connects to `<runtime root>/bin/net.sock`,
// and the device moves frames to and from the run's packet socket. Reattach
// replaces only that socket.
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
    private let device = NetworkDeviceProcess()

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
        let (hypervisor, files) = try writeConfinedLaunchers(plan: plan)
        return CHWorkerVMM(
            base: try CHVirtualMachineManager(
                kernel: Kernel(path: URL(fileURLWithPath: plan.kernelPath), platform: platform),
                initialFilesystem: initialFilesystem,
                chBinary: hypervisor, virtiofsdBinary: files, runtimeRoot: runtimeRoot,
                // L08C5: each stdio port is bound only while its stream waits
                // for the guest, so the guest cannot connect to an idle one
                // (upstream's pool keeps 64 bound for the VM's life).
                stdioListeners: .perStream),
            full: plan.profile == .full,
            // R05B2: the runtime's guest protocol says whether it has koala-init.
            koalaInit: plan.guestProtocolMaximum.major == 1
                && plan.guestProtocolMaximum.minor >= WorkerBackendChecks.koalaInitProtocolMinor)
    }

    /// L07E2: `bin/cloud-hypervisor` and `bin/virtiofsd` in the runtime root,
    /// links to koala-confine, with the profile each runs under.
    private func writeConfinedLaunchers(plan: WorkerLaunchPlan) throws -> (URL, URL) {
        let bin = try binDirectory()
        // The console exists before Cloud Hypervisor opens it: its profile
        // grants the file, not the run directory.
        let made = open(console.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard made >= 0 else { throw WorkerError.backend("console file: errno \(errno)") }
        close(made)
        let runDirectory = console.deletingLastPathComponent().path
        let learningSyscalls = allSyscallNames().filter { !$0.hasPrefix("io_uring") }
        var hypervisor = [
            "program \(tools.cloudHypervisorPath)", "rx \(tools.cloudHypervisorPath)",
            "ro \(plan.kernelPath)",
        ]
        hypervisor += plan.diskAttachments.map { "\($0.readOnly ? "ro" : "rw") \($0.path)" }
        hypervisor += [
            "rw \(runtimeRoot.path)", "rw \(console.path)",
            "dev /dev/kvm", "ro /dev/urandom", "ro /sys/devices/system/cpu",
            "unix-connect \(runtimeRoot.path)", "deny-probe \(runDirectory)",
            "unix-sockets-only",  // L08F2: no UDP, ICMP or netlink (Landlock governs TCP alone)
        ]
        hypervisor += (tools.learning ? learningSyscalls : CloudHypervisorSyscallList.syscalls).map { "syscall \($0)" }
        let libraries = ["/lib64", "/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/lib/aarch64-linux-gnu",
                         "/usr/lib/aarch64-linux-gnu"].filter { FileManager.default.fileExists(atPath: $0) }
        var files = [
            "program \(tools.virtiofsdPath)", "rx \(tools.virtiofsdPath)",
            // L04A: file handles would reopen the share's mount point.
            "arg --inode-file-handles=never", "derive-virtiofsd", "deny-setuid-modes",
            "ro /proc/sys/fs/nr_open", "ro /proc/sys/kernel/cap_last_cap", "ro /etc/ld.so.cache",
            "deny-probe \(runDirectory)", "unix-sockets-only",  // L08F2
        ]
        files += libraries.map { "rx \($0)" }
        files += (tools.learning ? learningSyscalls : VirtiofsdSyscallList.syscalls).map { "syscall \($0)" }
        return (try writeLauncher("cloud-hypervisor", profile: hypervisor, in: bin),
                try writeLauncher("virtiofsd", profile: files, in: bin))
    }

    /// `<runtime root>/bin`, private, for the launchers and the device socket.
    private func binDirectory() throws -> URL {
        let bin = runtimeRoot.appendingPathComponent("bin", isDirectory: true)
        guard mkdir(bin.path, 0o700) == 0 || errno == EEXIST else {
            throw WorkerError.backend("hypervisor launchers: errno \(errno)")
        }
        return bin
    }

    /// `bin/<name>`, a link to koala-confine, with the profile beside it.
    private func writeLauncher(_ name: String, profile: [String], in bin: URL) throws -> URL {
        let link = bin.appendingPathComponent(name)
        unlink(link.path)
        guard symlink(tools.confinePath, link.path) == 0 else {
            throw WorkerError.backend("hypervisor launcher \(name): errno \(errno)")
        }
        let text = Data((profile.joined(separator: "\n") + "\n").utf8)
        let profileURL = bin.appendingPathComponent(name + ".profile")
        unlink(profileURL.path)
        guard FileManager.default.createFile(atPath: profileURL.path, contents: text,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw WorkerError.backend("hypervisor profile \(name)")
        }
        return link
    }

    public func bootLog(serialOutput: FileHandle) throws -> BootLog {
        relay.start(file: console, output: serialOutput)
        return .file(path: console, append: true)
    }

    /// L07F2: starts the run's network device, `koala-net --vhost-user` under
    /// its own profile, listening at `bin/net.sock` for Cloud Hypervisor, with
    /// the run's packet socket as its frames socket.
    public func interface(network: WorkerNetworkAttachment) throws -> any Interface {
        guard let program = tools.networkDevicePath else {
            throw WorkerError.backend("network: the plan names no network device")
        }
        let bin = try binDirectory()
        var profile = [
            "program \(program)", "arg --vhost-user", "rx \(program)",
            // Its own check reads /proc/self/status; the run is refused.
            "ro /proc", "deny-probe \(console.deletingLastPathComponent().path)",
        ]
        profile += (tools.learning ? allSyscallNames().filter { !$0.hasPrefix("io_uring") }
                                   : KoalaNetDeviceSyscallList.syscalls).map { "syscall \($0)" }
        let launcher = try writeLauncher("koala-net", profile: profile, in: bin)
        let socketPath = bin.appendingPathComponent("net.sock").path
        try device.start(launcher: launcher.path, socket: socketPath, packet: network.fileHandle.fileDescriptor)
        return try VhostUserInterface(socket: socketPath)
    }

    /// L07F2: the device's frames socket becomes the new session's packet
    /// socket; Cloud Hypervisor's connection and the guest are untouched.
    public func reattachNetwork(_ instance: any VirtualMachineInstance, fileHandle: FileHandle) async throws {
        try device.replace(packet: fileHandle.fileDescriptor)
    }

    public func stopped() async {
        relay.stop()
        device.stop()
        let bin = runtimeRoot.appendingPathComponent("bin")
        for name in ["cloud-hypervisor", "cloud-hypervisor.profile", "virtiofsd", "virtiofsd.profile",
                     "koala-net", "koala-net.profile", "net.sock"] {
            unlink(bin.appendingPathComponent(name).path)
        }
        rmdir(bin.path)
    }

    /// Cloud Hypervisor exits when its guest powers off, so its API socket
    /// (`<runtime root>/<VM id>/api.sock`) stops accepting connections.
    public func guestPoweredOff() async -> Bool {
        let machines = ((try? FileManager.default.contentsOfDirectory(atPath: runtimeRoot.path)) ?? []).filter { $0 != "bin" }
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

/// L07F2: a vhost-user-net interface. Cloud Hypervisor connects to the
/// device's socket (client mode); vminitd configures the guest from the
/// `Interface` fields, which are VZ's WorkerInterface's. The device offers no
/// MTU feature, so the guest's MTU is this 1500.
private struct VhostUserInterface: CHInterface, Interface, Sendable {
    let socket: String
    let ipv4Address: CIDRv4
    let ipv4Gateway: IPv4Address?
    let macAddress: MACAddress?
    let mtu: UInt32 = 1500

    init(socket: String) throws {
        self.socket = socket
        ipv4Address = try CIDRv4("192.168.127.2/24")
        ipv4Gateway = try IPv4Address("192.168.127.1")
        macAddress = try MACAddress("5a:94:ef:e4:0c:ee")
    }

    func chNetConfig() throws -> CloudHypervisor.NetConfig {
        CloudHypervisor.NetConfig(mac: macAddress?.description, vhostUser: true, vhostSocket: socket, vhostMode: .client)
    }
}

/// L07F2: the run's `koala-net --vhost-user`: its control socket (FD 5 in
/// the device), and a thread that reaps it.
private final class NetworkDeviceProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var control: Int32 = -1

    /// Binds `socket`, then starts `launcher` with the listener as FD 3,
    /// `packet` as FD 4 and its end of a SOCK_SEQPACKET pair as FD 5; stdin
    /// is /dev/null and stdout and stderr the worker's stderr (Go's runtime
    /// will not start with them closed), and nothing else is inherited.
    func start(launcher: String, socket path: String, packet: Int32) throws {
        let listener = try Self.listen(path)
        defer { close(listener) }
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, Int32(SOCK_SEQPACKET.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0, &pair) == 0 else {
            throw WorkerError.backend("network device control: errno \(errno)")
        }
        defer { close(pair[1]) }
        let null = open("/dev/null", O_RDONLY | O_CLOEXEC)
        guard null >= 0 else {
            close(pair[0])
            throw WorkerError.backend("network device: /dev/null errno \(errno)")
        }
        defer { close(null) }
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(launcher), nil]
        defer { argv.forEach { free($0) } }
        let envp: [UnsafeMutablePointer<CChar>?] = [nil]
        var pid: pid_t = 0
        let status = spawnMapped(launcher, argv, envp,
                                 map: [(null, 0), (2, 1), (2, 2), (listener, 3), (packet, 4), (pair[1], 5)], pid: &pid)
        guard status == 0 else {
            close(pair[0])
            throw WorkerError.backend("network device: spawn errno \(status)")
        }
        lock.withLock { control = pair[0] }
        let child = pid
        let reaper = Thread {
            var exit: Int32 = 0
            while waitpid(child, &exit, 0) < 0 && errno == EINTR {}
        }
        reaper.name = "koala-network-device-reaper"
        reaper.start()
    }

    /// Sends `R` with `packet` and waits up to 5 s for `A`.
    func replace(packet: Int32) throws {
        try lock.withLock {
            guard control >= 0 else { throw WorkerError.backend("network reattach: no network device") }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(control, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            guard Self.send(byte: UInt8(ascii: "R"), passing: packet, on: control) else {
                throw WorkerError.backend("network reattach: send errno \(errno)")
            }
            var answer: UInt8 = 0
            guard recv(control, &answer, 1, 0) == 1, answer == UInt8(ascii: "A") else {
                throw WorkerError.backend("network reattach: the device refused the new socket")
            }
        }
    }

    /// Closes the control socket: a device still running ends.
    func stop() {
        lock.withLock {
            if control >= 0 { close(control); control = -1 }
        }
    }

    private static func listen(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else { throw WorkerError.backend("network device socket: errno \(errno)") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw WorkerError.backend("network device socket path too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        }
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Glibc.listen(fd, 1) == 0 else {
            let failure = errno
            close(fd)
            throw WorkerError.backend("network device socket: errno \(failure)")
        }
        return fd
    }

    private static func send(byte: UInt8, passing descriptor: Int32, on socket: Int32) -> Bool {
        var payload = byte
        let space = MemoryLayout<cmsghdr>.stride + MemoryLayout<Int32>.stride * 2
        let control = UnsafeMutableRawPointer.allocate(byteCount: space, alignment: 8)
        defer { control.deallocate() }
        memset(control, 0, space)
        let header = control.assumingMemoryBound(to: cmsghdr.self)
        header.pointee.cmsg_len = MemoryLayout<cmsghdr>.stride + MemoryLayout<Int32>.size
        header.pointee.cmsg_level = SOL_SOCKET
        header.pointee.cmsg_type = Int32(SCM_RIGHTS)
        control.advanced(by: MemoryLayout<cmsghdr>.stride).storeBytes(of: descriptor, as: Int32.self)
        return withUnsafeMutablePointer(to: &payload) { byte in
            var vector = iovec(iov_base: byte, iov_len: 1)
            return withUnsafeMutablePointer(to: &vector) { vector in
                var message = msghdr()
                message.msg_iov = vector
                message.msg_iovlen = 1
                message.msg_control = control
                message.msg_controllen = MemoryLayout<cmsghdr>.stride + MemoryLayout<Int32>.stride * 2
                return sendmsg(socket, &message, Int32(MSG_NOSIGNAL)) == 1
            }
        }
    }
}

/// The plan's VM, with the device and boot changes of `CHWorkerExtension`.
private struct CHWorkerVMM: VirtualMachineManager {
    let base: CHVirtualMachineManager
    let full: Bool
    let koalaInit: Bool

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        var configuration = config.configuration
        configuration.extensions.append(CHWorkerExtension(full: full, koalaInit: koalaInit))
        return try await base.create(config: StandardVMConfig(configuration: configuration))
    }
}

/// As VZ's WorkerDeviceExtension: a balloon device, and for the full profile
/// a writable root (containerization's Cloud Hypervisor path attaches it
/// read-only) and systemd's command line; with a runtime that has it,
/// koala-init first (R05B2).
private struct CHWorkerExtension: CHInstanceExtension {
    let full: Bool
    let koalaInit: Bool

    func configureCH(_ config: inout CloudHypervisor.VmConfig) throws {
        config.balloon = CloudHypervisor.BalloonConfig(size: 0, deflateOnOom: false)
        if full {
            guard let index = config.disks?.firstIndex(where: { $0.id == "rootfs" }) else {
                throw WorkerError.backend("full profile: no root disk")
            }
            config.disks![index].readonly = false
        }
        config.payload.cmdline = WorkerBackendChecks.kernelCommandLine(
            config.payload.cmdline, full: full, koalaInit: koalaInit)
    }
}

/// Copies the console file into the serial output as it grows, until
/// stopped (then once more, to the end).
/// L10E: the guest writes that file, so it must not grow the host's disk without
/// bound: what has been copied is released (a hole punched up to the copied
/// offset), and a backlog beyond `backlogLimit` bytes, such as a guest
/// writing faster than the output takes it, is skipped.
final class ConsoleRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var stopping = false
    private var thread: Thread?
    private let backlogLimit: off_t

    init(backlogLimit: off_t = 16 << 20) { self.backlogLimit = backlogLimit }

    func start(file: URL, output: FileHandle) {
        let backlogLimit = backlogLimit
        let thread = Thread { [self] in
            var descriptor: Int32 = -1
            var offset: off_t = 0, released: off_t = 0
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            defer { if descriptor >= 0 { close(descriptor) } }
            while true {
                let finishing = lock.withLock { stopping }
                // Read-write: punching a hole needs a writable descriptor.
                if descriptor < 0 { descriptor = open(file.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) }
                if descriptor >= 0 {
                    while true {
                        let count = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, offset) }
                        guard count > 0 else { break }
                        offset += off_t(count)
                        try? output.write(contentsOf: Data(buffer[0..<count]))
                        var info = stat()
                        if fstat(descriptor, &info) == 0, info.st_size - offset > backlogLimit { offset = info.st_size }
                    }
                    let release = offset & ~off_t(4095)
                    if release > released,
                       punchHole(descriptor, length: Int64(release)) == 0 {
                        released = release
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
