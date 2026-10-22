#if os(Linux)
/// L07F2: the seccomp allow-list of `koala-net --vhost-user`, the VM's network
/// device, under its own per-VM profile (koala-confine), learned by
/// scripts/learn-worker-syscalls.sh with a networked workload. It applies on
/// top of the worker's own list, which it must stay within.
enum KoalaNetDeviceSyscallList {
    static let syscalls: [String] = [
        "accept4",
        "arch_prctl",
        "clone",
        "close",
        "epoll_create1",
        "epoll_ctl",
        "epoll_pwait",
        "eventfd2",
        "exit_group",
        "fcntl",
        "ftruncate",
        "futex",
        "getpeername",
        "getpid",
        "getrandom",
        "getsockname",
        "getsockopt",
        "gettid",
        "madvise",
        "memfd_create",
        "mmap",
        "munmap",
        "nanosleep",
        "openat",
        "prctl",
        "pread64",
        "prlimit64",
        "read",
        "recvmsg",
        "rt_sigaction",
        "rt_sigprocmask",
        "rt_sigreturn",
        "sched_getaffinity",
        "sched_yield",
        "sendmsg",
        "setsockopt",
        "sigaltstack",
        "socketpair",
        "tgkill",
        "write",
    ]
}
#endif
