// L04B4 (ADR 0006): koala-broker's confinement on Linux. It is started
// confined (spawnConfined) and checks that itself before it serves its
// control socket. It works on its descriptors (the control socket, the audit
// log, its stderr); policies arrive over the control socket. On Linux it makes
// no upstream requests yet (501 unsupported_host until L06) and has no
// credential store (L06), so it gets no TCP and no files beyond its binary,
// the libraries it links and /proc (Swift needs it): L06 adds TCP and the TLS
// trust store with the upstream path. macOS confines it with the App Sandbox
// (Configuration/koala-broker.entitlements).
#if os(Linux)
import Foundation
import KoalaSystem

enum BrokerProfile {
    /// Learned 2026-10-21 (L04B4); regenerate when the broker changes.
    static let syscalls: [String] = [
        "access",
        "arch_prctl",
        "brk",
        "clock_nanosleep",
        "clone",
        "clone3",
        "close",
        "epoll_create1",
        "epoll_ctl",
        "epoll_wait",
        "eventfd2",
        "exit_group",
        "fcntl",
        "fstat",
        "futex",
        "getrandom",
        "gettid",
        "ioctl",
        "madvise",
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
        "write",
    ]

    static func profile(helper: String, syscalls: [String] = syscalls) -> Confinement {
        Confinement(paths: [(helper, .readExecute)] + programLoadingPaths(),
                    tcpConnectPorts: [], syscalls: syscalls, procfsRead: true)
    }
}
#endif
