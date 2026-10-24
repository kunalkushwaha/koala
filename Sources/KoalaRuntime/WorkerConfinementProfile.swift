#if os(Linux)
import Crypto
import Foundation
import KoalaCore
import KoalaSystem
import KoalaWorker

/// L07C: the per-run Landlock and seccomp profile of a Linux worker, the
/// counterpart of the Seatbelt `WorkerSandboxProfile`, made from the same
/// inputs. It names only this run's resources: the worker's executable and
/// the libraries it loads, this run's directory, the plan's disks (writable
/// ones writable), the granted shares as granted, and /proc (L04B2). No TCP,
/// no setuid modes, and a learned syscall allow-list. Its text, a
/// koala-confine profile (L07E3), is written to the run's `sandbox.sb` and
/// its digest goes in the bootstrap, as on macOS.
public struct WorkerConfinementProfile: Sendable {
    public let confinement: Confinement
    public let text: String

    public var sha256: String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Learned from the real worker by scripts/learn-worker-syscalls.sh (less
    /// getcpu, the canary). Re-learn when the worker or the backend changes
    /// what it does.
    static let syscalls: [String] = [
        "accept",
        "accept4",
        "access",
        "arch_prctl",
        "bind",
        "brk",
        "chmod",
        "clock_nanosleep",
        "clone",
        "clone3",
        "close",
        "close_range",
        "connect",
        "dup",
        "dup2",
        "epoll_create",
        "epoll_create1",
        "epoll_ctl",
        "epoll_pwait",
        "epoll_wait",
        "eventfd2",
        "execve",
        "exit",
        "exit_group",
        "fallocate",
        "fchmod",
        "fchmodat",
        "fchownat",
        "fcntl",
        "flock",
        "fstat",
        "fstatfs",
        "fsync",
        "ftruncate",
        "futex",
        "getcwd",
        "getdents64",
        "getegid",
        "geteuid",
        "getpeername",
        "getpid",
        "getrandom",
        "getsockname",
        "getsockopt",
        "gettid",
        "io_destroy",
        "io_getevents",
        "io_setup",
        "io_submit",
        "ioctl",
        "kill",
        "landlock_add_rule",
        "landlock_create_ruleset",
        "landlock_restrict_self",
        "linkat",
        "listen",
        "lseek",
        "madvise",
        "memfd_create",
        "mkdir",
        "mkdirat",
        "mknodat",
        "mmap",
        "mprotect",
        "munmap",
        "nanosleep",
        "newfstatat",
        "open",
        "openat",
        "openat2",
        "pipe2",
        "poll",
        "prctl",
        "pread64",
        "preadv2",
        "prlimit64",
        "pwrite64",
        "pwritev2",
        "read",
        "readlink",
        "readlinkat",
        "recvfrom",
        "recvmsg",
        "rename",
        "renameat2",
        "rmdir",
        "rseq",
        "rt_sigaction",
        "rt_sigprocmask",
        "rt_sigreturn",
        "rt_sigsuspend",
        "sched_getaffinity",
        "sched_yield",
        "seccomp",
        "sendmsg",
        "sendto",
        "set_robust_list",
        "set_tid_address",
        "setpriority",
        "setsid",
        "setsockopt",
        "sigaltstack",
        "signalfd4",
        "socket",
        "socketpair",
        "stat",
        "statfs",
        "statx",
        "symlink",
        "symlinkat",
        "syncfs",
        "tgkill",
        "timerfd_create",
        "timerfd_settime",
        "tkill",
        "umask",
        "unlink",
        "unlinkat",
        "utimensat",
        "wait4",
        "write",
        "writev",
    ]

    /// `syscalls` replaces the learned list in tests only (a learning run
    /// passes every name, so that strace sees what the worker makes).
    /// `namespaces` (L09F2): whether koala-confine starts the worker in its own
    /// namespaces (`Namespaces.available`; tests pass it).
    public static func make(
        executable: URL, plan: WorkerLaunchPlan, runDirectory: URL, shares: [ShareGrantRecord],
        hypervisorDirectory: URL? = nil, syscalls override: [String]? = nil,
        namespaces: Bool = Namespaces.available
    ) throws -> WorkerConfinementProfile {
        let worker = try WorkerSandboxProfile.resolved(executable.path, type: S_IFREG)
        let run = try WorkerSandboxProfile.resolved(runDirectory.path, type: S_IFDIR)
        var paths: [(path: String, access: Confinement.Access)] = programLoadingPaths()
        paths.append((worker, .readExecute))
        paths.append((run, .readWrite))
        paths.append((try WorkerSandboxProfile.resolved(plan.kernelPath, type: S_IFREG), .read))
        for disk in plan.diskAttachments {
            let path = try WorkerSandboxProfile.resolved(disk.path, type: S_IFREG)
            paths.append((path, disk.readOnly ? .read : .readWrite))
        }
        // L07D: the hypervisor programs and KVM, which the worker's Cloud
        // Hypervisor and virtiofsd children use (and inherit this profile).
        if let tools = plan.hypervisorTools {
            guard let hypervisorDirectory else {
                throw WorkerSandboxError.invalidResource("no hypervisor directory")
            }
            paths.append((try WorkerSandboxProfile.resolved(hypervisorDirectory.path, type: S_IFDIR), .readWrite))
            paths.append((try WorkerSandboxProfile.resolved(tools.cloudHypervisorPath, type: S_IFREG), .readExecute))
            paths.append((try WorkerSandboxProfile.resolved(tools.virtiofsdPath, type: S_IFREG), .readExecute))
            paths.append((try WorkerSandboxProfile.resolved(tools.confinePath, type: S_IFREG), .readExecute))
            // L07F2: the network device a networked run starts.
            if let device = tools.networkDevicePath {
                paths.append((try WorkerSandboxProfile.resolved(device, type: S_IFREG), .readExecute))
            }
            paths.append(("/dev/kvm", .device))
            // Foundation's Process gives the hypervisor /dev/null as stdin;
            // randomness and the CPU topology (Cloud Hypervisor's vCPUs).
            paths.append(("/dev/null", .device))
            paths.append(("/dev/urandom", .read))
            paths.append(("/sys/devices/system/cpu", .read))
        }
        for share in shares.sorted(by: { $0.destination < $1.destination }) {
            let source = try WorkerSandboxProfile.resolved(share.sourcePath, type: S_IFDIR)
            guard source == share.sourcePath else {
                throw WorkerSandboxError.invalidResource("share is not canonical: \(share.sourcePath)")
            }
            paths.append((source, share.readOnly ? .read : .readWrite))
        }
        // One rule per path, the widest access asked for it, in a fixed order.
        var widest: [String: Confinement.Access] = [:]
        for (path, access) in paths { widest[path] = wider(widest[path], access) }
        let rules = widest.keys.sorted().map { (path: $0, access: widest[$0]!) }
        let syscalls = override ?? syscalls
        let confinement = Confinement(paths: rules, tcpConnectPorts: [], syscalls: syscalls,
                                      denySetuidModes: true, procfsRead: true)
        // L07E3: the text is koala-confine's profile, which the manager starts
        // the worker under (it stays as the worker's parent and supervises
        // its Unix connects: only into the run's hypervisor directory).
        var lines = ["# koala-worker-confinement v1 (koala-confine profile; TCP: none)"]
        lines += rules.map { "\(koalaConfineKind($0.access)) \($0.path)" }
        // L08F2: no socket but a Unix one (Landlock governs TCP alone).
        lines += ["ro /proc", "deny-setuid-modes", "unix-sockets-only",
                  "deny-probe \(runDirectory.deletingLastPathComponent().path)"]
        if plan.hypervisorTools != nil, let hypervisorDirectory {
            lines.append("unix-connect \(hypervisorDirectory.path)")
            // L09F2: where the host allows them, the worker gets its own user,
            // PID, mount and network namespaces: a private /proc and no network.
            // Its hypervisors, virtiofsd and koala-net device inherit them.
            if namespaces { lines.append("no-network") }
        }
        lines += syscalls.sorted().map { "syscall \($0)" }
        return WorkerConfinementProfile(confinement: confinement, text: lines.joined(separator: "\n") + "\n")
    }

    /// Writes the profile once with mode 0600 and returns its digest.
    public func write(to url: URL) throws -> String {
        try WorkerSandboxProfile(text: text).write(to: url)
    }

    private static func koalaConfineKind(_ access: Confinement.Access) -> String {
        switch access {
        case .read: "ro"
        case .readExecute: "rx"
        case .readWrite: "rw"
        case .device: "dev"
        }
    }

    private static func rank(_ access: Confinement.Access) -> Int {
        switch access {
        case .read: 0
        case .readExecute: 1
        case .device: 2
        case .readWrite: 3
        }
    }

    private static func wider(_ current: Confinement.Access?, _ next: Confinement.Access) -> Confinement.Access {
        guard let current else { return next }
        return rank(next) > rank(current) ? next : current
    }
}
#endif
