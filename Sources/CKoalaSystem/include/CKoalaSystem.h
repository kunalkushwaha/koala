#ifndef CKOALASYSTEM_H
#define CKOALASYSTEM_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

/// Credentials of the peer of a connected Unix socket, as they were at
/// connect time. Returns 0, or -1 with errno set.
int koala_peer_credentials(int descriptor, uid_t *uid, gid_t *gid);

/// Atomically exchanges two existing paths. Returns 0, or -1 with errno set.
int koala_rename_exchange(const char *from, const char *to);

/// Renames `from` to `to`, failing with EEXIST if `to` exists.
/// Returns 0, or -1 with errno set.
int koala_rename_no_replace(const char *from, const char *to);

#if defined(__linux__)
/// L01B2: starts `path` with exactly descriptors 1 (`stdout_fd`), 2
/// (`stderr_fd`) and the `count` descriptors in `inherit` (each at least 3,
/// no duplicates, at most KOALA_SPAWN_MAX_MAPPINGS - 2) open. Every other
/// descriptor, 0 included, is closed in the child whatever its flags.
/// Returns 0 with `*pid` set, or an errno value (the child, if any, has been
/// reaped).
int koala_spawn(const char *path, char *const argv[], char *const envp[],
                const int *inherit, int count, int stdout_fd, int stderr_fd, pid_t *pid);

/// L08D2: the most descriptor mappings one spawn takes. An image of
/// `ExtractionLimits.maximumLayers` (96) layers needs 2 x 96 + 5; the
/// child's arrays are on its stack, so there is a bound.
#define KOALA_SPAWN_MAX_MAPPINGS 256

/// L01B4: starts `path` with exactly the `count` descriptors `targets[i]`
/// open, each a copy of `sources[i]` (as posix_spawn's adddup2 with
/// POSIX_SPAWN_CLOEXEC_DEFAULT). Targets are distinct and non-negative, at
/// most KOALA_SPAWN_MAX_MAPPINGS pairs; every other descriptor is closed in
/// the child. Returns 0 with `*pid` set, or an errno value (the child, if
/// any, has been reaped).
int koala_spawn_mapped(const char *path, char *const argv[], char *const envp[],
                       const int *sources, const int *targets, int count, pid_t *pid);

/// L04B1: what a confined spawn applies to the child, after its descriptors
/// are in place and before `execve`: `no_new_privs`, one Landlock domain
/// (every filesystem right of ABI 1-8; abstract-socket and signal scoping
/// always; TCP bind/connect when `handle_tcp`, refused unless a port rule
/// allows the connect) and a seccomp allow-list (anything else fails with
/// EPERM). `path_fds` are O_PATH descriptors the caller opened and closes.
struct koala_confinement {
    const int *path_fds;
    const unsigned long long *path_access;
    int path_count;
    int handle_tcp;
    const unsigned short *connect_ports;
    int connect_port_count;
    const int *syscalls;
    int syscall_count;
    int deny_setuid_modes;
    int minimum_landlock_abi;
    /// L08F2: socket() and socketpair() only for AF_UNIX (EACCES otherwise):
    /// Landlock governs TCP alone, so UDP, ICMP and netlink are left to this.
    int unix_sockets_only;
    /// L09F2/L09F3: 0, none; 1, the program starts in its own user, PID and
    /// mount namespaces with a private /proc; 2, also its own network
    /// namespace (no network). Set only when koala_namespaces_probe passed:
    /// if the namespaces cannot be made, the program does not start.
    int namespaces;
    /// L09F2/L09F3: with namespaces, the Landlock access granted to the private
    /// /proc (0: none). The /proc rule among path_fds names the old /proc,
    /// which the new mount hides; this one is made after the mount.
    unsigned long long proc_access;
    /// L10A: no way to connect a Unix socket: socket(AF_UNIX) fails with
    /// EACCES, and socketpair is allowed only for SOCK_STREAM (a connected
    /// stream pair cannot be connected again; a datagram pair could).
    /// Descriptors the program is given are unaffected.
    int deny_unix_connect;
};

/// L04B1: the canary. A Koala filter answers `getcpu` with this errno, which
/// no other sandbox (a container's, systemd's) uses, so a program can tell its
/// own Koala filter from an outer one (koala_confinement_canary).
#define KOALA_SECCOMP_CANARY_ERRNO EOWNERDEAD

/// L10B: the koala-confine profile language this build speaks
/// (`koala-confine --protocol`). The manager starts helpers through the
/// package's koala-confine only when it speaks the same.
#define KOALA_CONFINE_PROTOCOL 2

/// L10A: a Koala filter whose connects go to a supervisor also answers
/// `getcpu(KOALA_SECCOMP_SUPERVISED_ARGUMENT, ...)` with this errno, so a
/// nested koala-confine can tell Koala's listener from a foreign one.
#define KOALA_SECCOMP_SUPERVISED_ERRNO ENOTRECOVERABLE
#define KOALA_SECCOMP_SUPERVISED_ARGUMENT 0x4b4f414cU

/// Landlock access rights (`path_access`), as the kernel defines them.
#define KOALA_LANDLOCK_EXECUTE (1ULL << 0)
#define KOALA_LANDLOCK_WRITE_FILE (1ULL << 1)
#define KOALA_LANDLOCK_READ_FILE (1ULL << 2)
#define KOALA_LANDLOCK_READ_DIR (1ULL << 3)
#define KOALA_LANDLOCK_REMOVE_DIR (1ULL << 4)
#define KOALA_LANDLOCK_REMOVE_FILE (1ULL << 5)
#define KOALA_LANDLOCK_MAKE_DIR (1ULL << 7)
#define KOALA_LANDLOCK_MAKE_REG (1ULL << 8)
#define KOALA_LANDLOCK_MAKE_SOCK (1ULL << 9)
#define KOALA_LANDLOCK_MAKE_FIFO (1ULL << 10)
#define KOALA_LANDLOCK_MAKE_SYM (1ULL << 12)
#define KOALA_LANDLOCK_REFER (1ULL << 13)
#define KOALA_LANDLOCK_TRUNCATE (1ULL << 14)
#define KOALA_LANDLOCK_IOCTL_DEV (1ULL << 15)

/// L04B1: `koala_spawn_mapped` with `confinement` applied in the child. The
/// Landlock ruleset and the seccomp program are built in the parent first;
/// any failure (Landlock ABI below `minimum_landlock_abi`, an invalid rule,
/// an unsupported architecture: ENOSYS) is returned with no child started,
/// and a failure in the child is returned with the child reaped. The
/// allow-list always includes what the spawn path and the kernel's signal
/// handling need: execve, exit, exit_group, write, close, restart_syscall
/// and rt_sigreturn.
int koala_spawn_confined(const char *path, char *const argv[], char *const envp[],
                         const int *sources, const int *targets, int count,
                         const struct koala_confinement *confinement, pid_t *pid);

/// L07E2: confines this process as `confinement` says (no_new_privs, the
/// Landlock domain), checks that `deny_probe` (if any) and a TCP connect (if
/// TCP is handled with no port) are refused, then runs `path` under the
/// seccomp allow-list. With `unix_dir_count` > 0 every connect() of the
/// program goes to this process, which stays as its parent: a Unix path is
/// allowed only inside one of `unix_dirs` (abstract addresses, `.` and `..`
/// forms are refused with EACCES), TCP stays under the Landlock rules, and
/// the connect is made on the program's own socket from the address read
/// once. The program dies with this process (PR_SET_PDEATHSIG), and this
/// process forwards SIGTERM, SIGINT and SIGHUP and exits with the program's
/// status. Inside a program that is already supervised (an ancestor's filter
/// has the listener; the kernel allows one), the program runs under its own
/// domain and filter and its connects stay with that supervisor. Returns an
/// errno value only if the program never ran.
int koala_exec_supervised(const char *path, char *const argv[], char *const envp[],
                          const struct koala_confinement *confinement, const char *deny_probe,
                          const char *const *unix_dirs, int unix_dir_count);

/// L10A: for KoalaConfinementProbe's tests only: sets no_new_privs and
/// installs a seccomp filter that allows everything, with a user-notification
/// listener (as LXD's or sysbox's interception has), kept open across exec.
/// Returns 0 or an errno.
int koala_test_install_foreign_listener(void);

/// L10A: for KoalaConfinementProbe's tests only: tries unshare, a raw clone
/// (whose child exits at once) and clone3, each asking for a new user
/// namespace, and setns; each result is 0 or the call's errno.
void koala_test_nested_namespaces(int *unshared, int *cloned, int *joined, int *cloned3);

/// L07E2: whether this process may take another process's descriptor with
/// pidfd_getfd (the supervisor's connect needs it; a container's default
/// seccomp profile refuses it): 1 or 0.
int koala_pidfd_getfd_available(void);

/// L07G1: SIGKILLs every process owned by `uid`, other than this one, whose
/// command line (any argument) contains `needle`, and waits up to
/// `timeout_ms` for each to exit. Each candidate is pinned by a pidfd and
/// checked again before the signal, so a reused PID is never hit. Returns
/// the number killed, or -errno; -ETIMEDOUT if one has not exited.
int koala_reap_matching(const char *needle, uid_t uid, int timeout_ms);

/// L08A: handles `signo` with a handler that writes the signal's number (one
/// byte) to `fd`, a non-blocking pipe, so that any thread that takes the
/// signal hands it on at once (async-signal-safe). Returns 0 or an errno value.
/// With `fd` -1, stops writing (set the disposition back first).
int koala_signal_to_pipe(int signo, int fd);

/// L04B1: an O_PATH | O_CLOEXEC descriptor for `path` (a Landlock rule's
/// parent), or -1 with errno set.
int koala_open_path(const char *path);

/// L04B2: the name of the `index`th syscall in this architecture's table,
/// or NULL past its end (for learning an allow-list under a permissive one).
const char *koala_syscall_name(int index);

/// L04B1: the number of the named syscall on this architecture, or -1.
int koala_syscall_number(const char *name);

/// L04B1: the kernel's Landlock ABI version, or 0 if Landlock is unavailable.
int koala_landlock_abi(void);

/// L04B1: the calling process's own confinement: `no_new_privs` (0/1) and
/// seccomp mode (0, 1 or 2), from prctl. Returns 0, or -1 with errno set.
int koala_confinement_self(int *no_new_privs, int *seccomp_mode);

/// L04B1: 1 if a Koala seccomp filter is installed in the calling process
/// (getcpu fails with KOALA_SECCOMP_CANARY_ERRNO), else 0.
int koala_confinement_canary(void);

/// L01C2: `getrandom(2)` with no flags: bytes from the kernel's CSPRNG.
/// Returns the number of bytes written, or -1 with errno set.
long koala_getrandom(void *buffer, unsigned long count);

/// L01B1: overwrites `count` bytes at `buffer` with zeros in a way the
/// compiler cannot remove (explicit_bzero).
void koala_secure_zero(void *buffer, size_t count);

/// L01B1: creates `name` in `directory` (O_EXCL, mode 0600) as a reflink
/// clone of `source`. A file system that cannot clone fails with ENOTSUP.
/// Any failure removes the destination. Returns 0, or -1 with errno set.
int koala_clone_at(int source, int directory, const char *name);

/// L01B1: copies `input` into the empty `output`, data extents only, so holes
/// stay holes, then sets `output`'s size to `input`'s.
/// Returns 0, or -1 with errno set.
int koala_sparse_copy(int input, int output);

/// L10E: releases the blocks of `descriptor`'s first `length` bytes (a hole
/// punched, the size kept). Returns 0, or -1 with errno set.
int koala_punch_hole(int descriptor, long long length);

/// C15: releases the blocks of `length` bytes of `descriptor` from `offset`
/// (a hole punched, the size kept). Returns 0, or -1 with errno set.
int koala_punch_range(int descriptor, long long offset, long long length);

/// C43: the offset of the first byte at or after `offset` that isn't in a
/// hole (`lseek(SEEK_DATA)`, behind _GNU_SOURCE). Returns it, or -1 with errno
/// set (ENXIO: only a hole, or nothing, follows).
long long koala_seek_data(int descriptor, long long offset);

/// L01B1: the birth time of an open file. Returns 0, 1 when the file system
/// does not report one, or -1 with errno set.
int koala_birth_time(int descriptor, long long *seconds, long *nanoseconds);

/// L06E: one IPv4 route from the kernel (rtnetlink), destination in host
/// byte order.
struct koala_route {
    uint32_t destination;
    uint8_t prefix_length;
    uint8_t type;      // RTN_UNICAST is 1
    uint32_t table;    // RT_TABLE_LOCAL is 255
    int output_interface;
};

/// L06E: every IPv4 route (one RTM_GETROUTE dump). Fills at most `capacity`
/// entries and returns how many there are (more than `capacity`: call again
/// with room), or -1 with errno set. Never a partial table.
int koala_route_dump(struct koala_route *routes, int capacity);

/// L06E: a NETLINK_ROUTE socket that receives IPv4 route, IPv4 address and
/// link changes. Returns the descriptor, or -1 with errno set.
int koala_route_monitor_open(void);

/// L06E: logind's PrepareForSleep, from the system bus (libsystemd's sd-bus,
/// loaded at run time). Only the bus name org.freedesktop.login1 is heard.
/// Returns a handle, or NULL with a reason in `reason`.
void *koala_sleep_monitor_open(char *reason, size_t reason_size);

/// Waits up to `timeout_ms`: 1 the host is about to sleep, 0 it woke, 2
/// nothing yet, -1 the bus failed.
int koala_sleep_monitor_next(void *monitor, int timeout_ms);

void koala_sleep_monitor_close(void *monitor);

/// L06F1: whether the session bus has `name`, running or activatable
/// (libsystemd's sd-bus, loaded at run time). 1 yes, 0 no, -1 no session bus
/// (or no libsystemd).
int koala_session_bus_has_name(const char *name);

/// L09D: no core dump keeps this process's memory. `steps` names which to
/// take: 1, RLIMIT_CORE 0; 2, coredump_filter 0 (no memory mapping is
/// written); both inherited by every child. 4, PR_SET_DUMPABLE 0: the kernel
/// writes no core at all (a crash-handler pipe, as systemd-coredump, ignores
/// RLIMIT_CORE); exec resets it. Returns 0, or -errno of the first step that
/// failed.
int koala_core_dumps_off(int steps);
/// L09D: whether this process may be dumped (PR_GET_DUMPABLE), 1 or 0, or
/// -errno.
int koala_dumpable(void);

/// L09F: the steps of entering Koala's namespaces, for messages.
enum koala_namespace_step {
    KOALA_NS_CLONE = 0, KOALA_NS_SETGROUPS, KOALA_NS_UID_MAP, KOALA_NS_GID_MAP, KOALA_NS_PRIVATE_MOUNTS,
    KOALA_NS_PROC,
};
/// L09F: in a process just cloned into new user, mount and PID namespaces:
/// maps `uid` and `gid` to themselves (the only mapping an unprivileged
/// process may write; setgroups denied first), makes every mount private,
/// and mounts a new /proc (this PID namespace's only). Async-signal-safe.
/// Returns 0, or an errno value with `*step` naming the step that failed.
int koala_enter_namespaces(unsigned uid, unsigned gid, int *step);
/// L09F: whether this process may start a child in its own user, mount and
/// PID namespaces with a private /proc (Ubuntu's AppArmor refuses user
/// namespaces to programs without a profile allowing them). Tries it in a
/// child that then exits. Returns 0, or an errno value with `*step` set.
int koala_namespaces_probe(int *step);
/// L09F: a step's name ("uid_map", "/proc"...).
const char *koala_namespace_step_name(int step);
#endif

#endif
