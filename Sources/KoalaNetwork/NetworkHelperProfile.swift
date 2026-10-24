// L04B3 (ADR 0006): koala-net's confinement on Linux. koala-net parses guest
// frames, so it is started confined (spawnConfined) and checks that itself
// before it reads them (NetworkHelper/internal/confine). It gets its binary and
// the libraries it links, the resolver's files (its DNS and the policy's host
// lookups), and the syscalls it was seen to make (scripts/learn-network-
// helper-syscalls.sh). TCP is not handled by Landlock: internet egress to any
// port and published listeners are koala-net's job, governed by its own
// policy engine. Abstract Unix sockets and signals outside its domain are
// refused, as for every confined program. macOS confines it with the App
// Sandbox (Configuration/koala-net.entitlements).
#if os(Linux)
import Foundation
import KoalaSystem

enum NetworkHelperProfile {
    /// Learned 2026-10-21 (L04B3); regenerate when koala-net or Go changes.
    static let syscalls: [String] = [
        "accept4",
        "arch_prctl",
        "bind",
        "clone",
        "close",
        "connect",
        "epoll_create1",
        "epoll_ctl",
        "epoll_pwait",
        "eventfd2",
        "exit_group",
        "fcntl",
        "fstat",
        "futex",
        "getdents64",
        "getpeername",
        "getpid",
        "getrandom",
        "getsockname",
        "getsockopt",
        "gettid",
        "ioctl",
        "listen",
        "madvise",
        "mmap",
        "nanosleep",
        "openat",
        "prctl",
        "pread64",
        "prlimit64",
        "read",
        "recvfrom",
        "recvmsg",
        "rt_sigaction",
        "rt_sigprocmask",
        "rt_sigreturn",
        "sched_getaffinity",
        "sched_yield",
        "sendmsg",
        "sendto",
        "setsockopt",
        "shutdown",
        "sigaltstack",
        "socket",
        "socketpair",
        "tgkill",
        "uname",
        "write",
    ]

    static let resolverFiles = ["/etc/resolv.conf", "/etc/hosts", "/etc/nsswitch.conf", "/etc/services",
                                "/etc/protocols", "/etc/gai.conf"]

    static func profile(helper: String, syscalls: [String] = syscalls) -> Confinement {
        let resolver = resolverFiles.filter { FileManager.default.fileExists(atPath: $0) }
            .map { (path: $0, access: Confinement.Access.read) }
        var confinement = Confinement(paths: [(helper, .readExecute)] + programLoadingPaths() + resolver,
                                      tcpConnectPorts: nil, syscalls: syscalls)
        // L10A: its only Unix sockets are given to it, or a stream socketpair
        // (the broker channel); it never connects one.
        confinement.denyUnixConnect = true
        return confinement
    }
}
#endif
