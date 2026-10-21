// L04B2 (ADR 0006): koala-image-extractor's confinement on Linux. The
// extractor works only on descriptors it is handed (the plan, the result, the
// layers, their scratch files and the output disk), so it gets nothing else:
// its binary and the libraries it links, read access to /proc (Swift and
// libdispatch need it; Confinement.procfsRead), no TCP, and the
// syscalls it was seen to make (scripts/learn-extractor-syscalls.sh, under
// this same confinement with every syscall allowed). macOS confines it with
// the App Sandbox (Configuration/koala-image-extractor.entitlements).
#if os(Linux)
import Foundation
import KoalaSystem

enum ExtractorConfinement {
    /// Learned 2026-10-21 (L04B2) by scripts/learn-extractor-syscalls.sh, less
    /// getcpu (the canary), socket and connect (syslog only: no sockets at all);
    /// regenerate when the extractor changes.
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
        "fstat",
        "fsync",
        "ftruncate",
        "futex",
        "getppid",
        "getrandom",
        "gettid",
        "ioctl",
        "lseek",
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
        "rseq",
        "rt_sigaction",
        "rt_sigprocmask",
        "rt_sigsuspend",
        "sched_getaffinity",
        "set_robust_list",
        "set_tid_address",
        "setpriority",
        "sigaltstack",
        "timerfd_create",
        "timerfd_settime",
        "write",
    ]

    /// `output`: the output disk's file. The extractor reopens its output
    /// descriptor by path (/dev/fd/N, for the ext4 formatter), which Landlock
    /// checks against the file itself, so that one file is granted.
    static func profile(executable: String, output: String?, syscalls: [String] = syscalls) -> Confinement {
        let loaderCache: [(path: String, access: Confinement.Access)] =
            FileManager.default.fileExists(atPath: "/etc/ld.so.cache") ? [("/etc/ld.so.cache", .read)] : []
        // The libraries this process has mapped, and the standard library
        // directories that exist (a debug build links Swift runtime
        // libraries the client may not have loaded): read and execute only.
        let standard = ["/usr/lib/swift/linux", "/lib/x86_64-linux-gnu", "/usr/lib/x86_64-linux-gnu", "/lib64"]
            .filter { FileManager.default.fileExists(atPath: $0) }
        let libraries = Set(mappedLibraryDirectories() + standard).sorted()
            .map { (path: $0, access: Confinement.Access.readExecute) }
        return Confinement(
            paths: [(executable, .readExecute)] + loaderCache + libraries
                + (output.map { [(path: $0, access: Confinement.Access.readWrite)] } ?? []),
            tcpConnectPorts: [], syscalls: syscalls, procfsRead: true)
    }
}
#endif
