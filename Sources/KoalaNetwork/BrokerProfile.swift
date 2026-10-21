// L04B4 (ADR 0006): koala-broker's confinement on Linux. It is started
// confined (spawnConfined) and checks that itself before it serves its
// control socket. It works on its descriptors (the control socket, the audit
// log, its stderr); policies arrive over the control socket. On Linux it makes
// no upstream requests yet (501 unsupported_host until L06D3b), so it gets no
// TCP and no files beyond its binary, the libraries it links, /proc (Swift
// needs it) and, when configured, its own credential store (L06D3a). L06D3b
// adds TCP and the TLS trust store with the upstream path. macOS confines it with the App Sandbox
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
        "brk",
        "clock_nanosleep",
        "clone",
        "clone3",
        "close",
        "dup",
        "epoll_create1",
        "epoll_ctl",
        "epoll_wait",
        "eventfd2",
        "exit_group",
        "fchmod",
        "fcntl",
        "fstat",
        "fsync",
        "futex",
        "getdents64",
        "geteuid",
        "getrandom",
        "gettid",
        "ioctl",
        "madvise",
        "mkdirat",
        "mmap",
        "mprotect",
        "munmap",
        "newfstatat",
        "openat",
        "prctl",
        "pread64",
        "prlimit64",
        "read",
        "readlink",
        "readlinkat",
        "recvmsg",
        "renameat",
        "rseq",
        "rt_sigaction",
        "rt_sigprocmask",
        "sched_getaffinity",
        "sendto",
        "set_robust_list",
        "set_tid_address",
        "sigaltstack",
        "timerfd_create",
        "timerfd_settime",
        "unlinkat",
        "write",
    ]

    /// `credentials` (L06D3a): the broker's credential root and key
    /// directory, read-write; nothing above them, nor the manager's store.
    /// `tcpPorts` (L06D3c): the only TCP ports it may connect to, those its
    /// policies' upstreams name (none: no TCP at all).
    static func profile(helper: String, credentials: (root: String, keyDirectory: String)? = nil,
                        tcpPorts: [UInt16] = [], syscalls: [String] = syscalls) -> Confinement {
        let store: [(path: String, access: Confinement.Access)] =
            credentials.map { [($0.root, .readWrite), ($0.keyDirectory, .readWrite)] } ?? []
        return Confinement(paths: [(helper, .readExecute)] + programLoadingPaths() + store,
                           tcpConnectPorts: tcpPorts, syscalls: syscalls, procfsRead: true)
    }
}
#endif
