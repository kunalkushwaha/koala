// L04B4 (ADR 0006): koala-broker's confinement on Linux. It is started
// confined (spawnConfined) and checks that itself before it serves its
// control socket. It works on its descriptors (the control socket, the audit
// log, its stderr); policies arrive over the control socket. It gets its
// binary, the libraries it links, /proc (Swift needs it), its own credential
// store when configured (L06D3a), TCP only to its policies' ports (L06D3c),
// and with those ports, name resolution and the TLS trust store, read-only
// (L06D3b). macOS confines it with the App Sandbox
// (Configuration/koala-broker.entitlements).
#if os(Linux)
import Foundation
import KoalaSystem

enum BrokerProfile {
    /// Learned 2026-10-21 (L04B4; again in L06D3a, with credentials); regenerate
    /// when the broker changes (scripts/learn-broker-syscalls.sh).
    static let syscalls: [String] = [
        "access",
        "arch_prctl",
        "bind",
        "brk",
        "clock_nanosleep",
        "clone",
        "clone3",
        "close",
        "connect",
        "dup",
        "epoll_create",
        "epoll_create1",
        "epoll_ctl",
        "epoll_wait",
        "eventfd2",
        "exit",
        "exit_group",
        "fchmod",
        "fcntl",
        "fstat",
        "fsync",
        "futex",
        "getdents64",
        "geteuid",
        "getpeername",
        "getpid",
        "getrandom",
        "getsockname",
        "getsockopt",
        "gettid",
        "ioctl",
        "lseek",
        "madvise",
        "mkdirat",
        "mmap",
        "mprotect",
        "munmap",
        "newfstatat",
        "openat",
        "poll",
        "prctl",
        "pread64",
        "prlimit64",
        "read",
        "readlink",
        "readlinkat",
        "recvfrom",
        "recvmsg",
        "renameat",
        "rseq",
        "rt_sigaction",
        "rt_sigprocmask",
        "sched_getaffinity",
        "sendmmsg",
        "sendmsg",
        "sendto",
        "set_robust_list",
        "set_tid_address",
        "setpriority",
        "setsockopt",
        "shutdown",
        "sigaltstack",
        "socket",
        "statfs",
        "timerfd_create",
        "timerfd_settime",
        "unlinkat",
        "write",
        "writev",
    ]

    /// `credentials` (L06D3a): the broker's credential root and key
    /// directory, read-write; nothing above them, nor the manager's store.
    /// `tcpPorts` (L06D3c): the only TCP ports it may connect to, those its
    /// policies' upstreams name (none: no TCP at all).
    static func profile(helper: String, credentials: (root: String, keyDirectory: String)? = nil,
                        tcpPorts: [UInt16] = [], syscalls: [String] = syscalls) -> Confinement {
        let store: [(path: String, access: Confinement.Access)] =
            credentials.map { [($0.root, .readWrite), ($0.keyDirectory, .readWrite)] } ?? []
        let upstream = tcpPorts.isEmpty ? [] : upstreamPaths().map { (path: $0, access: Confinement.Access.read) }
        var confinement = Confinement(paths: [(helper, .readExecute)] + programLoadingPaths() + store + upstream,
                                      tcpConnectPorts: tcpPorts, syscalls: syscalls, procfsRead: true)
        // L10A: its Unix sockets are the ones it is given; it never connects one.
        confinement.denyUnixConnect = true
        return confinement
    }

    /// L06D3b: what an upstream request reads: name resolution (glibc's
    /// files, and where resolv.conf points under systemd-resolved) and the
    /// TLS trust store. Read-only, and only those that exist (Landlock needs
    /// an existing path), each with its symlink target.
    static let upstreamFiles = [
        "/etc/hosts", "/etc/nsswitch.conf", "/etc/resolv.conf", "/etc/host.conf", "/etc/gai.conf",
        "/etc/ssl/certs", "/usr/share/ca-certificates", "/etc/pki/tls/certs",
    ]

    static func upstreamPaths() -> [String] {
        var paths: [String] = []
        for path in upstreamFiles where FileManager.default.fileExists(atPath: path) {
            paths.append(path)
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            if resolved != path, FileManager.default.fileExists(atPath: resolved) { paths.append(resolved) }
        }
        return paths
    }
}

/// L08D6: the broker's production profile for B01A1's host-test mode, where
/// it reads `--policies DIR` and appends to `--audit FILE` itself (the
/// manager passes both over descriptors): the profile with the store, the
/// policies' upstream ports (as the supervisor computes them), the
/// directory read-only and the audit file read-write, and the calls only
/// this mode makes (`hostTestSyscalls`). For `koala-broker-host-test` only.
@_spi(Testing) public func brokerHostTestConfinement(
    helper: String, policies: String, audit: String, credentials: (root: String, keyDirectory: String)
) -> Confinement {
    var confinement = BrokerProfile.profile(helper: helper, credentials: credentials,
                                            tcpPorts: BrokerSupervisor.neededPorts(directory: policies),
                                            syscalls: BrokerProfile.syscalls + hostTestSyscalls)
    confinement.paths += [(policies, .read), (audit, .readWrite)]
    return confinement
}

/// L08D6: what reading `--policies DIR` adds to the production list: the
/// owner check (`BrokerPolicy.load` compares each file's owner with getuid).
let hostTestSyscalls = ["getuid"]
#endif
