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
/// no setuid modes, and a learned syscall allow-list. Its canonical text is
/// written to the run's `sandbox-profile` and its digest goes in the
/// bootstrap, as on macOS.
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
        "access",
        "arch_prctl",
        "brk",
        "clock_nanosleep",
        "clone",
        "clone3",
        "close",
        "connect",
        "dup",
        "epoll_create1",
        "epoll_ctl",
        "epoll_wait",
        "eventfd2",
        "fchmod",
        "fcntl",
        "flock",
        "fstat",
        "fsync",
        "futex",
        "geteuid",
        "getrandom",
        "getsockopt",
        "gettid",
        "ioctl",
        "lseek",
        "madvise",
        "mmap",
        "mprotect",
        "munmap",
        "newfstatat",
        "openat",
        "pipe2",
        "prctl",
        "pread64",
        "prlimit64",
        "read",
        "readlink",
        "readlinkat",
        "rseq",
        "rt_sigaction",
        "rt_sigprocmask",
        "rt_sigsuspend",
        "sched_getaffinity",
        "set_robust_list",
        "set_tid_address",
        "setpriority",
        "sigaltstack",
        "signalfd4",
        "socket",
        "timerfd_create",
        "timerfd_settime",
        "write",
    ]

    /// `syscalls` replaces the learned list in tests only (a learning run
    /// passes every name, so that strace sees what the worker makes).
    public static func make(
        executable: URL, plan: WorkerLaunchPlan, runDirectory: URL, shares: [ShareGrantRecord],
        syscalls override: [String]? = nil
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
        var lines = ["koala-worker-confinement v1"]
        lines += rules.map { "\(name($0.access)) \($0.path)" }
        lines += ["procfs read", "tcp none", "deny setuid-modes",
                  "syscalls " + syscalls.sorted().joined(separator: " ")]
        return WorkerConfinementProfile(confinement: confinement, text: lines.joined(separator: "\n") + "\n")
    }

    /// Writes the profile once with mode 0600 and returns its digest.
    public func write(to url: URL) throws -> String {
        try WorkerSandboxProfile(text: text).write(to: url)
    }

    private static func name(_ access: Confinement.Access) -> String {
        switch access {
        case .read: "read"
        case .readExecute: "read-execute"
        case .readWrite: "read-write"
        case .device: "device"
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
