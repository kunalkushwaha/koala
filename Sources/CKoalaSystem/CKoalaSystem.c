// L01A: the host calls Swift cannot reach directly (a variadic syscall, and
// glibc symbols behind _GNU_SOURCE).
#if defined(__linux__)
#define _GNU_SOURCE
#endif

#include "CKoalaSystem.h"

#include <errno.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>

#if defined(__linux__)
#include <fcntl.h>
#include <linux/fs.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sys/prctl.h>
#include <linux/capability.h>
#include <sched.h>
#include <sys/resource.h>
#include <netinet/in.h>
#include <sys/un.h>
#include <sys/uio.h>
#include <signal.h>
#include <poll.h>
#include <stdlib.h>
#include <dirent.h>
#endif

int koala_peer_credentials(int descriptor, uid_t *uid, gid_t *gid) {
#if defined(__linux__)
    struct ucred credentials;
    socklen_t length = sizeof(credentials);
    if (getsockopt(descriptor, SOL_SOCKET, SO_PEERCRED, &credentials, &length) != 0) {
        return -1;
    }
    if (length != sizeof(credentials)) {
        errno = EPROTO;
        return -1;
    }
    *uid = credentials.uid;
    *gid = credentials.gid;
    return 0;
#else
    return getpeereid(descriptor, uid, gid);
#endif
}

int koala_rename_exchange(const char *from, const char *to) {
#if defined(__linux__)
    return (int)syscall(SYS_renameat2, AT_FDCWD, from, AT_FDCWD, to, RENAME_EXCHANGE);
#else
    return renamex_np(from, to, RENAME_SWAP);
#endif
}

int koala_rename_no_replace(const char *from, const char *to) {
#if defined(__linux__)
    return (int)syscall(SYS_renameat2, AT_FDCWD, from, AT_FDCWD, to, RENAME_NOREPLACE);
#else
    return renamex_np(from, to, RENAME_EXCL);
#endif
}

#if defined(__linux__)
long koala_getrandom(void *buffer, unsigned long count) {
    return (long)getrandom(buffer, count, 0);
}

void koala_secure_zero(void *buffer, size_t count) {
    explicit_bzero(buffer, count);
}

int koala_clone_at(int source, int directory, const char *name) {
    int output = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (output < 0) {
        return -1;
    }
    int failure = 0;
    if (ioctl(output, FICLONE, source) != 0) {
        failure = (errno == EOPNOTSUPP || errno == EXDEV) ? ENOTSUP : errno;
    }
    close(output);
    if (failure != 0) {
        unlinkat(directory, name, 0);
        errno = failure;
        return -1;
    }
    return 0;
}

int koala_punch_hole(int descriptor, long long length) {
    return koala_punch_range(descriptor, 0, length);
}

int koala_punch_range(int descriptor, long long offset, long long length) {
    return fallocate(descriptor, FALLOC_FL_KEEP_SIZE | FALLOC_FL_PUNCH_HOLE, (off_t)offset, (off_t)length);
}

long long koala_seek_data(int descriptor, long long offset) {
    return (long long)lseek(descriptor, (off_t)offset, SEEK_DATA);
}

int koala_sparse_copy(int input, int output) {
    struct stat status;
    if (fstat(input, &status) != 0) {
        return -1;
    }
    off_t end = status.st_size;
    off_t data = 0;
    while (data < end) {
        data = lseek(input, data, SEEK_DATA);
        if (data < 0) {
            if (errno == ENXIO) {
                break;  // only a hole remains
            }
            return -1;
        }
        off_t hole = lseek(input, data, SEEK_HOLE);
        if (hole < 0) {
            return -1;
        }
        off_t in = data, out = data;
        while (in < hole) {
            ssize_t copied = copy_file_range(input, &in, output, &out, (size_t)(hole - in), 0);
            if (copied < 0) {
                if (errno == EINTR) {
                    continue;
                }
                return -1;
            }
            if (copied == 0) {
                errno = EIO;  // the source shrank while being copied
                return -1;
            }
        }
        data = hole;
    }
    return ftruncate(output, end);
}

int koala_birth_time(int descriptor, long long *seconds, long *nanoseconds) {
    struct statx status;
    if (statx(descriptor, "", AT_EMPTY_PATH | AT_STATX_SYNC_AS_STAT, STATX_BTIME, &status) != 0) {
        return -1;
    }
    if ((status.stx_mask & STATX_BTIME) == 0) {
        return 1;
    }
    *seconds = status.stx_btime.tv_sec;
    *nanoseconds = status.stx_btime.tv_nsec;
    return 0;
}

/// Closes every descriptor except those in the sorted `keep` list.
static int close_all_except(const int *keep, int count) {
    unsigned int low = 0;
    for (int index = 0; index < count; index++) {
        unsigned int fd = (unsigned int)keep[index];
        if (fd > low && syscall(SYS_close_range, low, fd - 1, 0) != 0) {
            return -1;
        }
        low = fd + 1;
    }
    return (int)syscall(SYS_close_range, low, ~0U, 0);
}

// L09G: a started program begins as one started from a shell does: no signal
// blocked, and every caught signal back to its default action (ignored ones
// stay ignored, as exec keeps them; SIGPIPE is). A spawn from a Swift thread
// otherwise passes on that thread's mask, which blocks almost every signal
// (SIGTERM, SIGINT and SIGHUP among them). The handlers go first, so a signal
// that arrives before exec never runs the parent's handler in the child.
// Async-signal-safe: for a forked child, or just before an in-place exec.
static void reset_signals_for_exec(void) {
    struct sigaction initial;
    memset(&initial, 0, sizeof initial);
    initial.sa_handler = SIG_DFL;
    for (int number = 1; number < NSIG; number++) {
        struct sigaction current;
        if (number == SIGKILL || number == SIGSTOP || sigaction(number, NULL, &current) != 0) continue;
        if (current.sa_handler != SIG_DFL && current.sa_handler != SIG_IGN) sigaction(number, &initial, NULL);
    }
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);
}

// L04B1: a confinement prepared in the parent and applied in the child.
struct prepared_confinement {
    int ruleset;                       // Landlock ruleset (O_CLOEXEC), kept across close_range
    struct sock_fprog program;         // seccomp allow-list
    int namespaces;                    // L09F3: koala_confinement's
    unsigned long long proc_access;    // L09F3: the private /proc's rule
    unsigned uid, gid;                 // L09F3: this user, mapped to itself
};

static int namespace_clone_flags(int namespaces) {
    return CLONE_NEWUSER | CLONE_NEWNS | CLONE_NEWPID | (namespaces == 2 ? CLONE_NEWNET : 0);
}

// L09F2/L09F3: in a child just cloned into its namespaces: the identity maps,
// private mounts and a new /proc, then (with `proc_access`) a Landlock rule
// for that /proc in `ruleset`, which is not enforced yet. Async-signal-safe.
static int enter_namespaces_with_proc_rule(unsigned uid, unsigned gid, int ruleset, unsigned long long proc_access) {
    int step = 0;
    int failure = koala_enter_namespaces(uid, gid, &step);
    if (failure != 0 || proc_access == 0) return failure;
    int proc = open("/proc", O_PATH | O_CLOEXEC | O_DIRECTORY);
    if (proc < 0) return errno;
    struct { uint64_t allowed_access; int32_t parent_fd; } __attribute__((packed)) rule = {proc_access, proc};
    failure = syscall(SYS_landlock_add_rule, ruleset, 1 /* LANDLOCK_RULE_PATH_BENEATH */, &rule, 0) == 0 ? 0 : errno;
    close(proc);
    return failure;
}

static int spawn_mapped(const char *path, char *const argv[], char *const envp[],
                        const int *sources, const int *targets, int count,
                        const struct prepared_confinement *confine, pid_t *pid) {
    if (count < 0 || count > KOALA_SPAWN_MAX_MAPPINGS) {
        return EINVAL;
    }
    int highest = 2;
    for (int index = 0; index < count; index++) {
        if (sources[index] < 0 || targets[index] < 0) {
            return EINVAL;
        }
        for (int other = 0; other < index; other++) {
            if (targets[other] == targets[index]) {
                return EINVAL;
            }
        }
        if (targets[index] > highest) {
            highest = targets[index];
        }
    }
    int report[2];
    if (pipe2(report, O_CLOEXEC) != 0) {
        return errno;
    }
    // The error pipe stays open until exec (it closes there itself), so it
    // must sit above every target, where no dup2 can replace it.
    if (report[1] <= highest) {
        int moved = fcntl(report[1], F_DUPFD_CLOEXEC, highest + 1);
        int failure = errno;
        close(report[1]);
        if (moved < 0) {
            close(report[0]);
            return failure;
        }
        report[1] = moved;
    }
    // The Landlock ruleset (if any) must survive close_range as well, so it
    // too moves above every target.
    int ruleset = -1;
    if (confine != NULL) {
        ruleset = fcntl(confine->ruleset, F_DUPFD_CLOEXEC, highest + 1);
        if (ruleset < 0) {
            int failure = errno;
            close(report[0]);
            close(report[1]);
            return failure;
        }
    }
    // keep: the targets, the error pipe and the ruleset, sorted.
    int keep[KOALA_SPAWN_MAX_MAPPINGS + 2];
    int kept = 0;
    for (int index = 0; index < count; index++) {
        keep[kept++] = targets[index];
    }
    keep[kept++] = report[1];
    if (ruleset >= 0) {
        keep[kept++] = ruleset;
    }
    for (int i = 1; i < kept; i++) {  // insertion sort; kept is small
        int value = keep[i], j = i - 1;
        while (j >= 0 && keep[j] > value) { keep[j + 1] = keep[j]; j--; }
        keep[j + 1] = value;
    }

    // L09F3: with namespaces, a raw clone without CLONE_VM (a fork into them):
    // the child is its PID namespace's first process.
    pid_t child = confine != NULL && confine->namespaces
        ? (pid_t)syscall(SYS_clone, namespace_clone_flags(confine->namespaces) | SIGCHLD, NULL, NULL, NULL, 0)
        : fork();
    if (child < 0) {
        int failure = errno;
        close(report[0]);
        close(report[1]);
        if (ruleset >= 0) {
            close(ruleset);
        }
        return failure;
    }
    if (child == 0) {
        // Async-signal-safe calls only. Every source first moves above every
        // target, so no source is overwritten by an earlier dup2.
        int failure = 0;
        int moved[KOALA_SPAWN_MAX_MAPPINGS];
        for (int index = 0; failure == 0 && index < count; index++) {
            moved[index] = fcntl(sources[index], F_DUPFD, highest + 1);
            if (moved[index] < 0) {
                failure = errno;
            }
        }
        for (int index = 0; failure == 0 && index < count; index++) {
            if (dup2(moved[index], targets[index]) < 0) {  // dup2 clears FD_CLOEXEC
                failure = errno;
            }
        }
        if (failure == 0 && close_all_except(keep, kept) != 0) {
            failure = errno;
        }
        // L09F3: the namespaces' maps, mounts and private /proc come before
        // the Landlock domain, which then grants that /proc (a new mount: new
        // inodes, which a rule made before it could not name).
        if (failure == 0 && confine != NULL && confine->namespaces) {
            failure = enter_namespaces_with_proc_rule(confine->uid, confine->gid, ruleset, confine->proc_access);
        }
        // L04B1: confinement is the last step before execve: no_new_privs,
        // the Landlock domain, then the seccomp filter (which allows execve).
        if (failure == 0 && confine != NULL) {
            if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 ||
                syscall(SYS_landlock_restrict_self, ruleset, 0) != 0) {
                failure = errno;
            } else {
                close(ruleset);
                if (syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, 0, &confine->program) != 0) {
                    failure = errno;
                }
            }
        }
        if (failure == 0) {
            reset_signals_for_exec();
            execve(path, argv, envp);
            failure = errno;
        }
        (void)!write(report[1], &failure, sizeof(failure));
        _exit(127);
    }
    close(report[1]);
    if (ruleset >= 0) {
        close(ruleset);
    }
    int failure = 0;
    ssize_t received;
    do {
        received = read(report[0], &failure, sizeof(failure));
    } while (received < 0 && errno == EINTR);
    close(report[0]);
    if (received == 0) {
        *pid = child;
        return 0;
    }
    if (received != (ssize_t)sizeof(failure) || failure == 0) {
        failure = EIO;
    }
    int status;
    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
    }
    return failure;
}

int koala_spawn_mapped(const char *path, char *const argv[], char *const envp[],
                       const int *sources, const int *targets, int count, pid_t *pid) {
    return spawn_mapped(path, argv, envp, sources, targets, count, NULL, pid);
}

// MARK: L04B1 confinement

#if defined(__x86_64__)
#include "koala_syscalls_x86_64.h"
#define KOALA_AUDIT_ARCH AUDIT_ARCH_X86_64
#endif

const char *koala_syscall_name(int index) {
#if defined(__x86_64__)
    if (index >= 0 && (size_t)index < sizeof koala_syscalls_x86_64 / sizeof koala_syscalls_x86_64[0]) {
        return koala_syscalls_x86_64[index].name;
    }
#else
    (void)index;
#endif
    return NULL;
}

int koala_syscall_number(const char *name) {
#if defined(__x86_64__)
    for (size_t index = 0; index < sizeof koala_syscalls_x86_64 / sizeof koala_syscalls_x86_64[0]; index++) {
        if (strcmp(koala_syscalls_x86_64[index].name, name) == 0) {
            return koala_syscalls_x86_64[index].number;
        }
    }
#else
    (void)name;
#endif
    return -1;
}

int koala_open_path(const char *path) {
    return open(path, O_PATH | O_CLOEXEC);
}

int koala_confinement_canary(void) {
#if defined(__x86_64__)
    unsigned cpu, node;
    long result = syscall(SYS_getcpu, &cpu, &node, NULL);
    return result < 0 && errno == KOALA_SECCOMP_CANARY_ERRNO;
#else
    return 0;
#endif
}

int koala_landlock_abi(void) {
    // The size is a size_t, and must be exactly 0 for the version query (L08C4).
    long abi = syscall(SYS_landlock_create_ruleset, NULL, (size_t)0, 1U /* LANDLOCK_CREATE_RULESET_VERSION */);
    return abi < 0 ? 0 : (int)abi;
}

int koala_confinement_self(int *no_new_privs, int *seccomp_mode) {
    int nnp = prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0);
    int mode = prctl(PR_GET_SECCOMP, 0, 0, 0, 0);
    if (nnp < 0 || mode < 0) {
        return -1;
    }
    *no_new_privs = nnp;
    *seccomp_mode = mode;
    return 0;
}

// Landlock's ABI structures (defined here: the build image's headers predate ABI 6).
struct koala_ruleset_attr { uint64_t handled_access_fs, handled_access_net, scoped; };
struct koala_path_beneath { uint64_t allowed_access; int32_t parent_fd; } __attribute__((packed));
struct koala_net_port { uint64_t allowed_access; uint64_t port; };
#define KOALA_FS_ALL ((1ULL << 16) - 1)
#define KOALA_FS_FILE_RIGHTS (KOALA_LANDLOCK_EXECUTE | KOALA_LANDLOCK_WRITE_FILE | KOALA_LANDLOCK_READ_FILE | \
                              KOALA_LANDLOCK_TRUNCATE | KOALA_LANDLOCK_IOCTL_DEV)

// (syscall, argument index of a mode that must not carry S_ISUID or S_ISGID)
static const struct { const char *name; int argument; } setuid_arguments[] = {
    {"chmod", 1}, {"fchmod", 1}, {"fchmodat", 2}, {"fchmodat2", 2}, {"open", 2}, {"openat", 3},
    {"creat", 1}, {"mknod", 1}, {"mknodat", 2}, {"mkdir", 1}, {"mkdirat", 2},
};

// L10A: the namespace flags clone, unshare and setns take (sched.h's values).
#define KOALA_CLONE_NEW_FLAGS 0x7e020000U  // NEWNS, NEWCGROUP, NEWUTS, NEWIPC, NEWUSER, NEWPID, NEWNET
#define KOALA_CLONE_NEWTIME 0x00000080U    // unshare only (clone's low byte is the exit signal)

#define KOALA_FILTER_MAX 1600
static int build_filter(const struct koala_confinement *c, int notify_connect, struct sock_filter *filter, int *length) {
#if defined(__x86_64__)
    int n = 0;
#define EMIT(instruction) do { if (n == KOALA_FILTER_MAX) return E2BIG; filter[n++] = (struct sock_filter)instruction; } while (0)
    EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)));
    EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, KOALA_AUDIT_ARCH, 1, 0));
    EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS));
    EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
    EMIT(BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, 0, 1));  // the x32 ABI
    EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM));
    if (c->deny_setuid_modes) {
        for (size_t index = 0; index < sizeof setuid_arguments / sizeof setuid_arguments[0]; index++) {
            int number = koala_syscall_number(setuid_arguments[index].name);
            if (number < 0) continue;
            EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
            EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)number, 0, 3));
            EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS,
                          offsetof(struct seccomp_data, args) + setuid_arguments[index].argument * sizeof(uint64_t)));
            EMIT(BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, S_ISUID | S_ISGID, 0, 1));
            EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM));
        }
        // openat2's mode is in a struct the filter cannot read: refuse it so
        // callers fall back to openat, which is checked above.
        EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)koala_syscall_number("openat2"), 0, 1));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS));
    }
    // L08F2: only Unix sockets. The domain is socket()'s and socketpair()'s
    // first argument (an int: its low 32 bits); any other family is EACCES,
    // before the allow-list below.
    if (c->unix_sockets_only) {
        static const char *socket_calls[] = {"socket", "socketpair"};
        for (size_t index = 0; index < sizeof socket_calls / sizeof socket_calls[0]; index++) {
            int number = koala_syscall_number(socket_calls[index]);
            if (number < 0) continue;
            EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
            EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)number, 0, 3));
            EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args)));
            EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 1, 0));
            EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES));
        }
    }
    // L10A: no Unix socket to connect. socket(AF_UNIX) is refused, and
    // socketpair only makes stream pairs (the type, its flag bits masked).
    if (c->deny_unix_connect) {
        EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)koala_syscall_number("socket"), 0, 3));
        EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args)));
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AF_UNIX, 0, 1));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES));
        EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)koala_syscall_number("socketpair"), 0, 4));
        EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args) + sizeof(uint64_t)));
        EMIT(BPF_STMT(BPF_ALU | BPF_AND | BPF_K, 0xf));
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SOCK_STREAM, 1, 0));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EACCES));
    }
    // L10A: no nested namespaces, in every Koala filter. clone's flags are
    // its first argument (the low byte is the exit signal); clone3's are in a
    // structure the filter cannot read, so it is ENOSYS (glibc then uses clone).
    static const struct { const char *name; uint32_t flags; int error; } namespace_calls[] = {
        {"clone", KOALA_CLONE_NEW_FLAGS, EPERM},
        {"unshare", KOALA_CLONE_NEW_FLAGS | KOALA_CLONE_NEWTIME, EPERM},
        {"setns", 0, EPERM},
        {"clone3", 0, ENOSYS},
    };
    for (size_t index = 0; index < sizeof namespace_calls / sizeof namespace_calls[0]; index++) {
        int number = koala_syscall_number(namespace_calls[index].name);
        if (number < 0) continue;
        EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
        if (namespace_calls[index].flags == 0) {
            EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)number, 0, 1));
        } else {
            EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)number, 0, 3));
            EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args)));
            EMIT(BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, namespace_calls[index].flags, 0, 1));
        }
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | (uint32_t)namespace_calls[index].error));
    }
    // A list learned with clone3 (glibc's first choice) now gets clone, glibc's
    // fallback, in its place; its namespace flags were refused above.
    int clone3_number = koala_syscall_number("clone3"), clone_number = koala_syscall_number("clone");
    for (int index = 0; clone3_number >= 0 && clone_number >= 0 && index < c->syscall_count; index++) {
        if (c->syscalls[index] != clone3_number) continue;
        EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)clone_number, 0, 1));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW));
        break;
    }
    EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
    // The canary: getcpu answers with an errno only a Koala filter uses.
    // L10A: a supervising filter answers getcpu(KOALA_SECCOMP_SUPERVISED_ARGUMENT)
    // with a second one.
    if (notify_connect) {
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)koala_syscall_number("getcpu"), 0, 4));
        EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, args)));
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, KOALA_SECCOMP_SUPERVISED_ARGUMENT, 0, 1));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | KOALA_SECCOMP_SUPERVISED_ERRNO));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | KOALA_SECCOMP_CANARY_ERRNO));
    } else {
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)koala_syscall_number("getcpu"), 0, 1));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | KOALA_SECCOMP_CANARY_ERRNO));
    }
    // L07E2: with supervision, every connect() goes to the supervising parent.
    if (notify_connect) {
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)koala_syscall_number("connect"), 0, 1));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_USER_NOTIF));
    }
    static const char *always[] = {"execve", "exit", "exit_group", "write", "close", "restart_syscall", "rt_sigreturn",
                                   "sendmsg" /* L07E2: the listener's hand-over */};
    for (size_t index = 0; index < sizeof always / sizeof always[0]; index++) {
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)koala_syscall_number(always[index]), 0, 1));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW));
    }
    for (int index = 0; index < c->syscall_count; index++) {
        if (c->syscalls[index] < 0) return EINVAL;
        EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)c->syscalls[index], 0, 1));
        EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW));
    }
    EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM));
#undef EMIT
    *length = n;
    return 0;
#else
    (void)c; (void)filter; (void)length;
    return ENOSYS;  // ADR 0006 D2: x86_64 first
#endif
}

/// The Landlock ruleset for `c` (its descriptor in *out), or an errno value.
static int prepare_ruleset(const struct koala_confinement *c, int *out) {
    if (c == NULL || c->path_count < 0 || c->connect_port_count < 0 || c->syscall_count < 0) {
        return EINVAL;
    }
    int minimum = c->minimum_landlock_abi > 6 ? c->minimum_landlock_abi : 6;  // L04C: ABI 6 at least
    if (koala_landlock_abi() < minimum) {
        return ENOSYS;
    }
    struct koala_ruleset_attr attributes = {KOALA_FS_ALL, c->handle_tcp ? 3ULL : 0ULL, 3ULL /* abstract unix, signal */};
    int ruleset = (int)syscall(SYS_landlock_create_ruleset, &attributes, sizeof attributes, 0);
    if (ruleset < 0) {
        return errno;
    }
    int failure = 0;
    for (int index = 0; failure == 0 && index < c->path_count; index++) {
        struct stat status;
        if (fstat(c->path_fds[index], &status) != 0) {
            failure = errno;
            break;
        }
        uint64_t access = c->path_access[index];
        if (!S_ISDIR(status.st_mode)) {
            access &= KOALA_FS_FILE_RIGHTS;  // rules on files take file rights only
        }
        struct koala_path_beneath rule = {access, c->path_fds[index]};
        if (syscall(SYS_landlock_add_rule, ruleset, 1 /* LANDLOCK_RULE_PATH_BENEATH */, &rule, 0) != 0) {
            failure = errno;
        }
    }
    // L09F2: the /proc this process sees now (inside its namespaces, the
    // private one, which the caller's path_fds could not name).
    if (failure == 0 && c->proc_access != 0) {
        int proc = open("/proc", O_PATH | O_CLOEXEC | O_DIRECTORY);
        if (proc < 0) {
            failure = errno;
        } else {
            struct koala_path_beneath rule = {c->proc_access, proc};
            if (syscall(SYS_landlock_add_rule, ruleset, 1 /* LANDLOCK_RULE_PATH_BENEATH */, &rule, 0) != 0) failure = errno;
            close(proc);
        }
    }
    for (int index = 0; failure == 0 && c->handle_tcp && index < c->connect_port_count; index++) {
        struct koala_net_port rule = {2ULL /* CONNECT_TCP */, c->connect_ports[index]};
        if (syscall(SYS_landlock_add_rule, ruleset, 2 /* LANDLOCK_RULE_NET_PORT */, &rule, 0) != 0) {
            failure = errno;
        }
    }
    if (failure != 0) {
        close(ruleset);
        return failure;
    }
    *out = ruleset;
    return 0;
}

int koala_spawn_confined(const char *path, char *const argv[], char *const envp[],
                         const int *sources, const int *targets, int count,
                         const struct koala_confinement *c, pid_t *pid) {
    static struct sock_filter filter[KOALA_FILTER_MAX];  // one spawn at a time builds it (see below)
    int ruleset = -1;
    int failure = prepare_ruleset(c, &ruleset);
    if (failure != 0) {
        return failure;
    }
    static pthread_mutex_t filter_lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&filter_lock);
    int length = 0;
    failure = build_filter(c, 0, filter, &length);
    if (failure == 0) {
        struct prepared_confinement prepared = {ruleset, {(unsigned short)length, filter},
                                                c->namespaces, c->proc_access, getuid(), getgid()};
        failure = spawn_mapped(path, argv, envp, sources, targets, count, &prepared, pid);
    }
    pthread_mutex_unlock(&filter_lock);
    close(ruleset);
    return failure;
}

// MARK: L07E2: supervised execution (unix connect)

// pidfd_open's PIDFD_THREAD (Linux 6.9; Koala needs 6.12): a pidfd for one
// thread, as a seccomp notification names the calling thread.
#define KOALA_PIDFD_THREAD O_EXCL

static const char *const *supervised_dirs;
static int supervised_dir_count;
// L10A: each supervised directory, opened once before the program runs.
#define KOALA_UNIX_DIRS_MAX 16
static int *supervised_dir_fds;
static pid_t supervised_child;
// L09F2: inside a program's namespaces, where the supervisor sends the
// program's wait status to the koala-confine outside (-1: not inside).
static int namespace_status_fd = -1;

/// The supervised directory a Unix socket path is inside (its index), or -1:
/// absolute, with no `.`, `..` or empty components.
static int supervised_path_directory(const char *path) {
    if (path[0] != '/' || strstr(path, "/../") || strstr(path, "/./") || strstr(path, "//")) return -1;
    size_t n = strlen(path);
    if ((n >= 3 && strcmp(path + n - 3, "/..") == 0) || (n >= 2 && strcmp(path + n - 2, "/.") == 0)) return -1;
    for (int i = 0; i < supervised_dir_count; i++) {
        size_t d = strlen(supervised_dirs[i]);
        if (strncmp(path, supervised_dirs[i], d) == 0 && path[d] == '/' && path[d + 1] != 0) return i;
    }
    return -1;
}

// openat2's argument and flags (defined here: the build image's headers may lack them).
struct koala_open_how { uint64_t flags, mode, resolve; };
#define KOALA_RESOLVE_NO_XDEV 0x01
#define KOALA_RESOLVE_NO_MAGICLINKS 0x02
#define KOALA_RESOLVE_NO_SYMLINKS 0x04
#define KOALA_RESOLVE_BENEATH 0x08

/// L10A: connects `fd` to the socket at `relative` beneath supervised
/// directory `directory`, resolved with no symlink anywhere and never leaving
/// it, then reached by its descriptor (/proc/self/fd/N), so the connect lands
/// on the inode that was checked. Returns 0 or -errno: ELOOP for a symlink (or
/// a path leaving the directory), ECONNREFUSED for a file that is not a socket.
static int connect_beneath(int fd, int directory, const char *relative) {
    struct koala_open_how how = {O_PATH | O_CLOEXEC, 0,
                                 KOALA_RESOLVE_BENEATH | KOALA_RESOLVE_NO_SYMLINKS | KOALA_RESOLVE_NO_MAGICLINKS |
                                     KOALA_RESOLVE_NO_XDEV};
    int target = (int)syscall(SYS_openat2, supervised_dir_fds[directory], relative, &how, sizeof how);
    if (target < 0) return errno == EXDEV ? -ELOOP : -errno;
    struct stat status;
    int result;
    if (fstat(target, &status) != 0) {
        result = -errno;
    } else if (!S_ISSOCK(status.st_mode)) {
        result = -ECONNREFUSED;
    } else {
        struct sockaddr_un by_descriptor;
        memset(&by_descriptor, 0, sizeof by_descriptor);
        by_descriptor.sun_family = AF_UNIX;
        snprintf(by_descriptor.sun_path, sizeof by_descriptor.sun_path, "/proc/self/fd/%d", target);
        result = connect(fd, (struct sockaddr *)&by_descriptor, sizeof by_descriptor) == 0 ? 0 : -errno;
    }
    close(target);
    return result;
}

/// `text` for a log line: bytes outside printable ASCII become `?`.
static void printable(char *text) {
    for (; *text; text++) {
        if ((unsigned char)*text < 0x20 || (unsigned char)*text > 0x7e) *text = '?';
    }
}

/// Reads `length` bytes at `remote` in the child: process_vm_readv, or its
/// /proc/PID/mem where a container's seccomp profile refuses that call.
/// Both need ptrace access to the child, which its parent has.
static int read_child(pid_t pid, void *local, uintptr_t remote, size_t length) {
    struct iovec mine = {local, length}, theirs = {(void *)remote, length};
    // L08C4: syscall() is variadic; the counts and flags are unsigned long,
    // so they are passed as such (an int 0 left the flags' upper half to
    // whatever the stack slot held, and the read failed with EINVAL).
    if (syscall(SYS_process_vm_readv, pid, &mine, 1UL, &theirs, 1UL, 0UL) == (ssize_t)length) return 0;
    char path[48];
    snprintf(path, sizeof path, "/proc/%d/mem", (int)pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t count = pread(fd, local, length, (off_t)remote);
    close(fd);
    return count == (ssize_t)length ? 0 : -1;
}

static void forward_signal(int number) {
    if (supervised_child > 0) kill(supervised_child, number);
}

/// Answers the child's connect() calls until it exits, then exits with its
/// status (a signal is re-raised). The address is read once; the decision
/// and the connect use that copy, on the child's own socket.
static void supervise_connects(pid_t child, int listener) {
    supervised_child = child;
    struct sigaction forward;
    memset(&forward, 0, sizeof forward);
    forward.sa_handler = forward_signal;
    sigaction(SIGTERM, &forward, NULL);
    sigaction(SIGINT, &forward, NULL);
    sigaction(SIGHUP, &forward, NULL);
    // L07E3: a launcher started from a Swift thread inherited a mask that
    // blocks almost every signal; these must reach the handler. (Since L09G a
    // spawned launcher starts with none blocked, and so does its program;
    // this stays for one started otherwise.)
    sigset_t forwarded;
    sigemptyset(&forwarded);
    sigaddset(&forwarded, SIGTERM);
    sigaddset(&forwarded, SIGINT);
    sigaddset(&forwarded, SIGHUP);
    sigprocmask(SIG_UNBLOCK, &forwarded, NULL);
    int pidfd = (int)syscall(SYS_pidfd_open, child, 0);
    struct seccomp_notif_sizes sizes;
    if (pidfd < 0 || syscall(SYS_seccomp, SECCOMP_GET_NOTIF_SIZES, 0, &sizes) != 0) {
        kill(child, SIGKILL);
        _exit(70);
    }
    struct seccomp_notif *request = calloc(1, sizes.seccomp_notif > sizeof *request ? sizes.seccomp_notif : sizeof *request);
    struct seccomp_notif_resp *response =
        calloc(1, sizes.seccomp_notif_resp > sizeof *response ? sizes.seccomp_notif_resp : sizeof *response);
    if (request == NULL || response == NULL) {
        kill(child, SIGKILL);
        _exit(70);
    }
    for (;;) {
        struct pollfd fds[2] = {{listener, POLLIN, 0}, {pidfd, POLLIN, 0}};
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (fds[1].revents & POLLIN) break;  // the child exited
        if (!(fds[0].revents & POLLIN)) {
            if (fds[0].revents & (POLLHUP | POLLERR)) break;
            continue;
        }
        memset(request, 0, sizes.seccomp_notif);
        if (ioctl(listener, SECCOMP_IOCTL_NOTIF_RECV, request) != 0) {
            if (errno == EINTR || errno == ENOENT) continue;
            break;
        }
        memset(response, 0, sizes.seccomp_notif_resp);
        response->id = request->id;
        int result = -EINVAL;
        struct sockaddr_storage address;
        memset(&address, 0, sizeof address);
        size_t length = (size_t)request->data.args[2];
        if (length >= sizeof(sa_family_t) && length <= sizeof address) {
            if (read_child((pid_t)request->pid, &address, (uintptr_t)request->data.args[1], length) == 0 &&
                ioctl(listener, SECCOMP_IOCTL_NOTIF_ID_VALID, &request->id) == 0) {
                int allowed = 1, directory = -1;
                char path[sizeof ((struct sockaddr_un *)0)->sun_path + 1];
                memset(path, 0, sizeof path);
                if (address.ss_family == AF_UNIX) {
                    struct sockaddr_un *un = (struct sockaddr_un *)&address;
                    size_t bytes = length - offsetof(struct sockaddr_un, sun_path);
                    memcpy(path, un->sun_path, bytes < sizeof un->sun_path ? bytes : sizeof un->sun_path);
                    if (bytes > 0 && un->sun_path[0] != 0) directory = supervised_path_directory(path);  // abstract: refused
                    allowed = directory >= 0;
                    if (!allowed) {
                        char shown[sizeof path];
                        memcpy(shown, un->sun_path[0] ? path : path + 1, sizeof path - 1);
                        shown[sizeof path - 1] = 0;
                        printable(shown);
                        fprintf(stderr, "koala-confine: refused connect to %s%s\n", un->sun_path[0] ? "" : "@", shown);
                    }
                }
                if (allowed) {
                    // TCP and allowed paths connect from here, under the same
                    // Landlock domain (the parent restricted itself first),
                    // on the socket of the exact task that called: any
                    // descendant of the program may (L07E3: the worker's
                    // children), and request->pid names that thread. The
                    // notification is checked again after the pidfd is open,
                    // so a reused ID cannot name another task.
                    int caller = (int)syscall(SYS_pidfd_open, request->pid, KOALA_PIDFD_THREAD);
                    if (caller < 0) {
                        result = -ESRCH;
                    } else if (ioctl(listener, SECCOMP_IOCTL_NOTIF_ID_VALID, &request->id) != 0) {
                        close(caller);
                        result = -ESRCH;
                    } else {
                        int fd = (int)syscall(SYS_pidfd_getfd, caller, (int)request->data.args[0], 0);
                        close(caller);
                        if (fd < 0) {
                            result = -EBADF;
                        } else {
                            if (directory >= 0) {
                                const char *relative = path + strlen(supervised_dirs[directory]) + 1;
                                result = connect_beneath(fd, directory, relative);
                                if (result == -ELOOP) {
                                    printable(path);
                                    fprintf(stderr, "koala-confine: refused connect to %s: a symlink in the path\n", path);
                                    result = -EACCES;
                                }
                            } else {
                                result = connect(fd, (struct sockaddr *)&address, (socklen_t)length) == 0 ? 0 : -errno;
                            }
                            close(fd);
                        }
                    }
                } else {
                    result = -EACCES;
                }
            } else {
                result = -EFAULT;
            }
        }
        response->error = result;
        response->val = 0;
        if (ioctl(listener, SECCOMP_IOCTL_NOTIF_SEND, response) != 0 && errno != ENOENT) break;
    }
    int status = 0;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) _exit(70);
    }
    // L09F2: as PID 1 of the program's namespaces, the outer koala-confine
    // ends as the program did (a PID 1 cannot re-raise a signal on itself).
    if (namespace_status_fd >= 0) (void)!write(namespace_status_fd, &status, sizeof status);
    if (WIFSIGNALED(status)) {
        signal(WTERMSIG(status), SIG_DFL);
        raise(WTERMSIG(status));
        _exit(128 + WTERMSIG(status));
    }
    _exit(WIFEXITED(status) ? WEXITSTATUS(status) : 70);
}

int koala_test_install_foreign_listener(void) {
    struct sock_filter allow = BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
    struct sock_fprog program = {1, &allow};
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return errno;
    long listener = syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_NEW_LISTENER, &program);
    if (listener < 0) return errno;
    // The kernel drops a listener when its last descriptor closes; an
    // interceptor keeps it open in its own process. Here it stays open
    // across exec instead, unused.
    return fcntl((int)listener, F_SETFD, 0) == 0 ? 0 : errno;
}

void koala_test_nested_namespaces(int *unshared, int *cloned, int *joined, int *cloned3) {
    *unshared = unshare(CLONE_NEWUSER) == 0 ? 0 : errno;
    long pid = syscall(SYS_clone, (unsigned long)(CLONE_NEWUSER | SIGCHLD), 0UL, 0UL, 0UL, 0UL);
    if (pid == 0) _exit(0);
    *cloned = pid < 0 ? errno : 0;
    if (pid > 0) waitpid((pid_t)pid, NULL, 0);
    *joined = setns(0, 0) == 0 ? 0 : errno;
    uint64_t arguments[11] = {CLONE_NEWUSER};  // struct clone_args: flags first; exit_signal 0
    pid = syscall(SYS_clone3, arguments, sizeof arguments);
    if (pid == 0) _exit(0);
    *cloned3 = pid < 0 ? errno : 0;
    if (pid > 0) waitpid((pid_t)pid, NULL, __WALL);
}

int koala_pidfd_getfd_available(void) {
    int pidfd = (int)syscall(SYS_pidfd_open, getpid(), 0);
    if (pidfd < 0) return 0;
    int fd = (int)syscall(SYS_pidfd_getfd, pidfd, 0, 0);
    close(pidfd);
    if (fd < 0) return 0;
    close(fd);
    return 1;
}

// L07G1: whether /proc/<pid> is owned by uid and its command line has an
// argument containing needle.
static int process_matches(pid_t pid, const char *needle, uid_t uid) {
    char path[64];
    struct stat status;
    snprintf(path, sizeof path, "/proc/%d", (int)pid);
    if (stat(path, &status) != 0 || status.st_uid != uid) return 0;
    snprintf(path, sizeof path, "/proc/%d/cmdline", (int)pid);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    const size_t size = 1 << 16;
    char *buffer = malloc(size);
    if (buffer == NULL) {
        close(fd);
        return 0;
    }
    ssize_t total = 0, count;
    while (total < (ssize_t)size - 1 && (count = read(fd, buffer + total, size - 1 - (size_t)total)) > 0) {
        total += count;
    }
    close(fd);
    buffer[total] = 0;
    int found = 0;
    for (ssize_t offset = 0; offset < total && !found; offset += (ssize_t)strlen(buffer + offset) + 1) {
        found = strstr(buffer + offset, needle) != NULL;
    }
    free(buffer);
    return found;
}

int koala_reap_matching(const char *needle, uid_t uid, int timeout_ms) {
    if (needle == NULL || needle[0] == 0) return -EINVAL;
    DIR *proc = opendir("/proc");
    if (proc == NULL) return -errno;
    int pidfds[256], count = 0, failure = 0;
    pid_t self = getpid();
    struct dirent *entry;
    while ((entry = readdir(proc)) != NULL) {
        char *end;
        long value = strtol(entry->d_name, &end, 10);
        if (*end != 0 || value <= 0 || (pid_t)value == self) continue;
        pid_t pid = (pid_t)value;
        if (!process_matches(pid, needle, uid)) continue;
        int pidfd = (int)syscall(SYS_pidfd_open, pid, 0);
        if (pidfd < 0) continue;  // gone already
        // Pinned now: if the PID was reused since the scan, this sees the new
        // process, which must match too.
        if (!process_matches(pid, needle, uid)) {
            close(pidfd);
            continue;
        }
        if (syscall(SYS_pidfd_send_signal, pidfd, SIGKILL, NULL, 0) != 0 && errno != ESRCH) {
            failure = errno;
            close(pidfd);
            continue;
        }
        if (count == (int)(sizeof pidfds / sizeof pidfds[0])) {
            close(pidfd);
            failure = E2BIG;
            continue;
        }
        pidfds[count++] = pidfd;
    }
    closedir(proc);
    int exited = 1;
    for (int index = 0; index < count; index++) {
        struct pollfd ready = {pidfds[index], POLLIN, 0};
        if (poll(&ready, 1, timeout_ms) != 1) exited = 0;
        close(pidfds[index]);
    }
    if (failure != 0) return -failure;
    return exited ? count : -ETIMEDOUT;
}

// L08A: one pipe per signal number; 0 means none (the stored value is fd + 1).
static volatile sig_atomic_t signal_pipes[65];

static void signal_to_pipe(int signo) {
    int saved = errno;
    if (signo > 0 && signo <= 64 && signal_pipes[signo] > 0) {
        unsigned char number = (unsigned char)signo;
        ssize_t written = write((int)signal_pipes[signo] - 1, &number, 1);
        (void)written;
    }
    errno = saved;
}

int koala_signal_to_pipe(int signo, int fd) {
    if (signo <= 0 || signo > 64) return EINVAL;
    if (fd < 0) {  // stop writing: the caller has set the disposition back
        signal_pipes[signo] = 0;
        return 0;
    }
    signal_pipes[signo] = fd + 1;
    struct sigaction action;
    memset(&action, 0, sizeof action);
    action.sa_handler = signal_to_pipe;
    sigemptyset(&action.sa_mask);
    action.sa_flags = SA_RESTART;
    return sigaction(signo, &action, NULL) == 0 ? 0 : errno;
}

static int send_descriptor(int socket, int fd) {
    char byte = 0, control[CMSG_SPACE(sizeof(int))];
    memset(control, 0, sizeof control);
    struct iovec vec = {&byte, 1};
    struct msghdr message = {.msg_iov = &vec, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control};
    struct cmsghdr *header = CMSG_FIRSTHDR(&message);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header), &fd, sizeof fd);
    return sendmsg(socket, &message, 0) == 1 ? 0 : -1;
}

static int receive_descriptor(int socket) {
    char byte, control[CMSG_SPACE(sizeof(int))];
    struct iovec vec = {&byte, 1};
    struct msghdr message = {.msg_iov = &vec, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control};
    if (recvmsg(socket, &message, 0) != 1) return -1;
    struct cmsghdr *header = CMSG_FIRSTHDR(&message);
    if (header == NULL || header->cmsg_type != SCM_RIGHTS) return -1;
    int fd;
    memcpy(&fd, CMSG_DATA(header), sizeof fd);
    return fd;
}

/// Whether an ancestor's filter already has a user-notification listener
/// (then the kernel refuses another: EBUSY). A throwaway child tries.
/// L10A: 1 only when that listener is a Koala supervisor's (its filter
/// answers the supervised canary); -1 for a listener that is not Koala's.
static int ancestor_supervises_connects(void) {
    pid_t child = fork();
    if (child < 0) return -1;
    if (child == 0) {
        struct sock_filter allow = BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW);
        struct sock_fprog program = {1, &allow};
        long listener = syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_NEW_LISTENER, &program);
        _exit(listener < 0 && errno == EBUSY ? 1 : 0);
    }
    int status = 0;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 1) return 0;
#if defined(__x86_64__)
    long canary = syscall(SYS_getcpu, (unsigned long)KOALA_SECCOMP_SUPERVISED_ARGUMENT, 0UL, 0UL);
    if (canary < 0 && errno == KOALA_SECCOMP_SUPERVISED_ERRNO) return 1;
#endif
    return -1;
}

// Self-check, before anything runs: the deny probe and a TCP connect are
// refused by Landlock (EACCES), when the profile handles them. Returns 0, or
// EPERM (or the socket error). Async-signal-safe.
static int confinement_self_check(const struct koala_confinement *c, const char *deny_probe) {
    if (deny_probe != NULL) {
        int fd = open(deny_probe, O_RDONLY | O_CLOEXEC);
        int error = errno;
        if (fd >= 0) close(fd);
        if (fd >= 0 || error != EACCES) return EPERM;
    }
    if (c->handle_tcp && c->connect_port_count == 0) {
        int s = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
        // L08F2: under an outer unix-sockets-only filter (a hypervisor started
        // by the worker inherits the worker's) there is no TCP socket at all,
        // which is a stronger refusal than Landlock's.
        if (s < 0) {
            if (errno != EACCES && errno != EPERM) return errno;
        } else {
            struct sockaddr_in to;
            memset(&to, 0, sizeof to);
            to.sin_family = AF_INET;
            to.sin_port = htons(9);
            to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            int connected = connect(s, (struct sockaddr *)&to, sizeof to);
            int error = errno;
            close(s);
            if (connected == 0 || error != EACCES) return EPERM;
        }
    }
    return 0;
}

// L09F2: koala_exec_supervised for a program in its own namespaces (the
// worker). Landlock lets a confined process read another's memory only when
// that process's domain is its own or nested in it, and forbids a confined
// process to mount. So the supervisor cannot confine itself first (the child
// could not mount its private /proc) nor after (the child's domain would not
// be nested in its own). Instead this process clones a child into the
// namespaces, which mounts its /proc and then runs the plain supervised path
// in there: it confines itself (its ruleset made after the mount, so it names
// the new /proc), forks the program under its seccomp listener and supervises
// it, as PID 1 of the namespace. This process, outside, confines itself in a
// domain of its own (no files, no network, signals not scoped), forwards
// SIGTERM, SIGINT and SIGHUP to the child, and
// ends as the program did: the child sends the program's wait status (a PID 1
// cannot re-raise a signal on itself).
/// L10B: drops every capability (bounding, ambient, effective, permitted,
/// inheritable). Returns 0 or an errno value.
static int drop_capabilities(void) {
    for (int capability = 0; capability < 64; capability++) {
        if (prctl(PR_CAPBSET_DROP, capability, 0, 0, 0) != 0 && errno != EINVAL) return errno;
    }
    if (prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0) != 0 && errno != EINVAL) return errno;
    struct __user_cap_header_struct header = {_LINUX_CAPABILITY_VERSION_3, 0};
    struct __user_cap_data_struct data[2];
    memset(data, 0, sizeof data);
    return syscall(SYS_capset, &header, data) == 0 ? 0 : errno;
}

static void namespace_forward_signal(int number) {
    if (supervised_child > 0) kill(supervised_child, number);
}

static int exec_supervised_in_namespaces(const char *path, char *const argv[], char *const envp[],
                                         const struct koala_confinement *c, const char *deny_probe,
                                         const char *const *unix_dirs, int unix_dir_count, int ruleset) {
    int status_pipe[2];
    if (pipe2(status_pipe, O_CLOEXEC) != 0) {
        int failure = errno;
        close(ruleset);
        return failure;
    }
    unsigned uid = getuid(), gid = getgid();
    pid_t child = (pid_t)syscall(SYS_clone, namespace_clone_flags(c->namespaces) | SIGCHLD, NULL, NULL, NULL, 0);
    if (child < 0) {
        int failure = errno;
        close(status_pipe[0]);
        close(status_pipe[1]);
        close(ruleset);
        return failure;
    }
    if (child == 0) {
        close(status_pipe[0]);
        close(ruleset);
        if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0) _exit(70);
        int step = 0;
        int failure = koala_enter_namespaces(uid, gid, &step);
        // L10B: the capabilities this process holds in its new user namespace
        // made the mounts; nothing after needs them, so none is kept.
        if (failure == 0) failure = drop_capabilities();
        if (failure == 0) {
            namespace_status_fd = status_pipe[1];
            struct koala_confinement inside = *c;
            inside.namespaces = 0;  // the plain path, from here: its ruleset names this /proc
            failure = koala_exec_supervised(path, argv, envp, &inside, deny_probe, unix_dirs, unix_dir_count);
        }
        static const char message[] = "koala-confine: refused: the program's namespaces or confinement failed\n";
        (void)!write(2, message, sizeof message - 1);
        _exit(70);
    }
    close(status_pipe[1]);
    supervised_child = child;
    struct sigaction forward;
    memset(&forward, 0, sizeof forward);
    forward.sa_handler = namespace_forward_signal;
    sigaction(SIGTERM, &forward, NULL);
    sigaction(SIGINT, &forward, NULL);
    sigaction(SIGHUP, &forward, NULL);
    sigset_t forwarded;
    sigemptyset(&forwarded);
    sigaddset(&forwarded, SIGTERM);
    sigaddset(&forwarded, SIGINT);
    sigaddset(&forwarded, SIGHUP);
    sigprocmask(SIG_UNBLOCK, &forwarded, NULL);
    // This process needs no file and no network from here, so its own domain
    // allows neither. It does not scope signals: the child is in a domain
    // that is not nested in this one, and a signal-scoped domain may not
    // signal it. That would refuse both the forwarded signals and the child's
    // parent-death SIGKILL (sent as this process when it dies), and the
    // program would outlive a killed koala-confine.
    close(ruleset);
    struct koala_ruleset_attr outside = {KOALA_FS_ALL, 3ULL, 1ULL /* abstract unix */};
    int own = (int)syscall(SYS_landlock_create_ruleset, &outside, sizeof outside, 0);
    if (own < 0 || prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 || syscall(SYS_landlock_restrict_self, own, 0) != 0) {
        kill(child, SIGKILL);
        waitpid(child, NULL, 0);
        _exit(70);
    }
    close(own);
    int program_status = 0;
    ssize_t received;
    do { received = read(status_pipe[0], &program_status, sizeof program_status); } while (received < 0 && errno == EINTR);
    close(status_pipe[0]);
    int status = 0;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) _exit(70);
    }
    if (received == (ssize_t)sizeof program_status) status = program_status;  // the program's own
    if (WIFSIGNALED(status)) {
        signal(WTERMSIG(status), SIG_DFL);
        raise(WTERMSIG(status));
        _exit(128 + WTERMSIG(status));
    }
    _exit(WIFEXITED(status) ? WEXITSTATUS(status) : 70);
}

int koala_exec_supervised(const char *path, char *const argv[], char *const envp[],
                          const struct koala_confinement *c, const char *deny_probe,
                          const char *const *unix_dirs, int unix_dir_count) {
    static struct sock_filter filter[KOALA_FILTER_MAX];
    int ruleset = -1;
    int failure = prepare_ruleset(c, &ruleset);
    if (failure != 0) return failure;
    int length = 0;
    failure = build_filter(c, unix_dir_count > 0, filter, &length);
    if (failure != 0) {
        close(ruleset);
        return failure;
    }
    struct sock_fprog program = {(unsigned short)length, filter};
    // L09F2: a program in its own namespaces, under a supervisor in there
    // (the worker); L10B: or, with no unix-connect directories, as their PID 1
    // (the manager's helpers, started through the package's koala-confine).
    if (c->namespaces) {
        return exec_supervised_in_namespaces(path, argv, envp, c, deny_probe, unix_dirs, unix_dir_count, ruleset);
    }
    // L10A: each supervised directory, opened before the program runs (and
    // before this process's own Landlock domain); connects resolve beneath them.
    static int dir_fds[KOALA_UNIX_DIRS_MAX];
    if (unix_dir_count > KOALA_UNIX_DIRS_MAX) {
        close(ruleset);
        return E2BIG;
    }
    for (int index = 0; index < unix_dir_count; index++) {
        dir_fds[index] = open(unix_dirs[index], O_PATH | O_DIRECTORY | O_CLOEXEC);
        if (dir_fds[index] < 0) {
            failure = errno;
            while (index-- > 0) close(dir_fds[index]);
            close(ruleset);
            return failure;
        }
    }
    supervised_dir_fds = dir_fds;
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 || syscall(SYS_landlock_restrict_self, ruleset, 0) != 0) {
        failure = errno;
        close(ruleset);
        return failure;
    }
    close(ruleset);
    failure = confinement_self_check(c, deny_probe);
    if (failure != 0) return failure;
    // L07E3: inside a supervised program (a hypervisor started by the
    // supervised worker), every connect already goes to that supervisor: an
    // inner ALLOW never overrides an outer USER_NOTIF, and the kernel allows
    // one listener per filter chain. The program runs under its own domain
    // and filter, without a second supervisor; the outer one's directories
    // apply (for Koala's hypervisors, the same run directory).
    int ancestor = unix_dir_count > 0 ? ancestor_supervises_connects() : 0;
    if (ancestor < 0) {
        static const char message[] = "koala-confine: refused: an outer seccomp listener that is not Koala's\n";
        (void)!write(2, message, sizeof message - 1);
        return EPERM;
    }
    if (ancestor > 0) {
        length = 0;
        failure = build_filter(c, 0, filter, &length);
        if (failure != 0) return failure;
        program.len = (unsigned short)length;
        unix_dir_count = 0;
    }
    if (unix_dir_count == 0) {
        if (syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, 0, &program) != 0) return errno;
        sigset_t none, previous;  // L09G (exec resets the handlers itself)
        sigemptyset(&none);
        sigprocmask(SIG_SETMASK, &none, &previous);
        execve(path, argv, envp);
        int failure = errno;
        sigprocmask(SIG_SETMASK, &previous, NULL);
        return failure;
    }
    supervised_dirs = unix_dirs;
    supervised_dir_count = unix_dir_count;
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair) != 0) return errno;
    pid_t parent = getpid();
    pid_t child = fork();
    if (child < 0) {
        failure = errno;
        close(pair[0]);
        close(pair[1]);
        return failure;
    }
    if (child > 0) {
        close(pair[1]);
        int listener = receive_descriptor(pair[0]);
        close(pair[0]);
        if (listener < 0) {
            kill(child, SIGKILL);
            waitpid(child, NULL, 0);
            return EPROTO;
        }
        supervise_connects(child, listener);  // exits with the child's status
    }
    close(pair[0]);
    if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0 || getppid() != parent) _exit(70);
    int listener = (int)syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_NEW_LISTENER, &program);
    if (listener < 0 || send_descriptor(pair[1], listener) != 0) _exit(70);
    close(listener);
    close(pair[1]);
    reset_signals_for_exec();  // L09G
    execve(path, argv, envp);
    _exit(127);
}

int koala_spawn(const char *path, char *const argv[], char *const envp[],
                const int *inherit, int count, int stdout_fd, int stderr_fd, pid_t *pid) {
    if (count < 0 || count > KOALA_SPAWN_MAX_MAPPINGS - 2) {
        return EINVAL;
    }
    int sources[KOALA_SPAWN_MAX_MAPPINGS], targets[KOALA_SPAWN_MAX_MAPPINGS];
    sources[0] = stdout_fd; targets[0] = 1;
    sources[1] = stderr_fd; targets[1] = 2;
    for (int index = 0; index < count; index++) {
        if (inherit[index] < 3) {
            return EINVAL;  // it would collide with the diagnostics
        }
        sources[index + 2] = inherit[index];
        targets[index + 2] = inherit[index];  // inherited in place
    }
    return koala_spawn_mapped(path, argv, envp, sources, targets, count + 2, pid);
}

// MARK: L06E: routes over rtnetlink

#include <arpa/inet.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>

int koala_route_dump(struct koala_route *routes, int capacity) {
    int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0) return -1;
    struct { struct nlmsghdr header; struct rtmsg message; } request;
    memset(&request, 0, sizeof request);
    request.header.nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg));
    request.header.nlmsg_type = RTM_GETROUTE;
    request.header.nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP;
    request.header.nlmsg_seq = 1;
    request.message.rtm_family = AF_INET;
    struct sockaddr_nl kernel = {.nl_family = AF_NETLINK};
    if (sendto(fd, &request, request.header.nlmsg_len, 0, (struct sockaddr *)&kernel, sizeof kernel) < 0) {
        int saved = errno; close(fd); errno = saved; return -1;
    }
    static __thread char buffer[1 << 16];
    int count = 0;
    for (;;) {
        ssize_t received = recv(fd, buffer, sizeof buffer, 0);
        if (received < 0) {
            if (errno == EINTR) continue;
            int saved = errno; close(fd); errno = saved; return -1;
        }
        if (received == 0) { close(fd); errno = EPROTO; return -1; }  // cut short
        int length = (int)received;
        for (struct nlmsghdr *header = (struct nlmsghdr *)buffer; NLMSG_OK(header, (unsigned)length);
             header = NLMSG_NEXT(header, length)) {
            if (header->nlmsg_seq != 1) continue;
            if (header->nlmsg_type == NLMSG_DONE) { close(fd); return count; }
            if (header->nlmsg_type == NLMSG_ERROR) {
                struct nlmsgerr *error = NLMSG_DATA(header);
                close(fd); errno = error->error ? -error->error : EPROTO; return -1;
            }
            if (header->nlmsg_type != RTM_NEWROUTE) continue;
            struct rtmsg *message = NLMSG_DATA(header);
            if (message->rtm_family != AF_INET) continue;
            struct koala_route route = {0, message->rtm_dst_len, message->rtm_type, message->rtm_table, 0};
            int attributes = RTM_PAYLOAD(header);
            for (struct rtattr *attribute = RTM_RTA(message); RTA_OK(attribute, attributes);
                 attribute = RTA_NEXT(attribute, attributes)) {
                if (attribute->rta_type == RTA_DST && RTA_PAYLOAD(attribute) == 4) {
                    uint32_t network; memcpy(&network, RTA_DATA(attribute), 4); route.destination = ntohl(network);
                } else if (attribute->rta_type == RTA_OIF && RTA_PAYLOAD(attribute) == 4) {
                    memcpy(&route.output_interface, RTA_DATA(attribute), 4);
                } else if (attribute->rta_type == RTA_TABLE && RTA_PAYLOAD(attribute) == 4) {
                    memcpy(&route.table, RTA_DATA(attribute), 4);
                }
            }
            if (count < capacity) routes[count] = route;
            count++;
        }
    }
}

int koala_route_monitor_open(void) {
    int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0) return -1;
    struct sockaddr_nl local = {.nl_family = AF_NETLINK,
                                .nl_groups = RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV4_ROUTE};
    if (bind(fd, (struct sockaddr *)&local, sizeof local) < 0) { int saved = errno; close(fd); errno = saved; return -1; }
    return fd;
}

// MARK: L06E: logind's PrepareForSleep through sd-bus (dlopen)

typedef struct sd_bus sd_bus;
typedef struct sd_bus_message sd_bus_message;
typedef struct sd_bus_slot sd_bus_slot;
typedef struct sd_bus_error sd_bus_error;
typedef int (*sd_bus_message_handler_t)(sd_bus_message *, void *, sd_bus_error *);

struct sleep_monitor {
    void *library;
    sd_bus *bus;
    sd_bus_slot *slot;
    int pending[8];
    int pending_count;
    int (*process)(sd_bus *, sd_bus_message **);
    int (*wait)(sd_bus *, uint64_t);
    int (*message_read)(sd_bus_message *, const char *, ...);
    sd_bus *(*flush_close_unref)(sd_bus *);
    sd_bus_slot *(*slot_unref)(sd_bus_slot *);
};

static int on_prepare_for_sleep(sd_bus_message *message, void *userdata, sd_bus_error *error) {
    (void)error;
    struct sleep_monitor *monitor = userdata;
    int sleeping = 0;
    if (monitor->message_read(message, "b", &sleeping) < 0) return 0;
    if (monitor->pending_count < 8) monitor->pending[monitor->pending_count++] = sleeping ? 1 : 0;
    return 0;
}

static void reason_text(char *reason, size_t size, const char *text) {
    if (reason && size) { snprintf(reason, size, "%s", text); }
}

void *koala_sleep_monitor_open(char *reason, size_t reason_size) {
    struct sleep_monitor *monitor = calloc(1, sizeof *monitor);
    if (!monitor) return NULL;
    monitor->library = dlopen("libsystemd.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!monitor->library) { reason_text(reason, reason_size, "cannot load libsystemd.so.0"); free(monitor); return NULL; }
    int (*open_system)(sd_bus **) = (int (*)(sd_bus **))dlsym(monitor->library, "sd_bus_open_system");
    int (*match)(sd_bus *, sd_bus_slot **, const char *, const char *, const char *, const char *,
                 sd_bus_message_handler_t, void *) =
        (int (*)(sd_bus *, sd_bus_slot **, const char *, const char *, const char *, const char *,
                 sd_bus_message_handler_t, void *))dlsym(monitor->library, "sd_bus_match_signal");
    *(void **)&monitor->process = dlsym(monitor->library, "sd_bus_process");
    *(void **)&monitor->wait = dlsym(monitor->library, "sd_bus_wait");
    *(void **)&monitor->message_read = dlsym(monitor->library, "sd_bus_message_read");
    *(void **)&monitor->flush_close_unref = dlsym(monitor->library, "sd_bus_flush_close_unref");
    *(void **)&monitor->slot_unref = dlsym(monitor->library, "sd_bus_slot_unref");
    if (!open_system || !match || !monitor->process || !monitor->wait || !monitor->message_read
        || !monitor->flush_close_unref || !monitor->slot_unref) {
        reason_text(reason, reason_size, "libsystemd.so.0 lacks sd-bus");
        dlclose(monitor->library); free(monitor); return NULL;
    }
    int result = open_system(&monitor->bus);
    if (result < 0) {
        char text[128];
        snprintf(text, sizeof text, "no system bus (%s)", strerror(-result));
        reason_text(reason, reason_size, text);
        dlclose(monitor->library); free(monitor); return NULL;
    }
    // The sender is the well-known name, which the bus maps to logind
    // itself: a signal from any other peer does not match.
    result = match(monitor->bus, &monitor->slot, "org.freedesktop.login1", "/org/freedesktop/login1",
                   "org.freedesktop.login1.Manager", "PrepareForSleep", on_prepare_for_sleep, monitor);
    if (result < 0) {
        char text[128];
        snprintf(text, sizeof text, "cannot watch logind (%s)", strerror(-result));
        reason_text(reason, reason_size, text);
        monitor->flush_close_unref(monitor->bus); dlclose(monitor->library); free(monitor); return NULL;
    }
    return monitor;
}

int koala_sleep_monitor_next(void *handle, int timeout_ms) {
    struct sleep_monitor *monitor = handle;
    for (;;) {
        if (monitor->pending_count > 0) {
            int event = monitor->pending[0];
            memmove(monitor->pending, monitor->pending + 1, sizeof(int) * (size_t)(--monitor->pending_count));
            return event;
        }
        int processed = monitor->process(monitor->bus, NULL);
        if (processed < 0) return -1;
        if (processed > 0) continue;
        int waited = monitor->wait(monitor->bus, (uint64_t)timeout_ms * 1000);
        if (waited < 0 && waited != -EINTR) return -1;
        if (waited == 0) return 2;
    }
}

void koala_sleep_monitor_close(void *handle) {
    struct sleep_monitor *monitor = handle;
    if (!monitor) return;
    if (monitor->slot) monitor->slot_unref(monitor->slot);
    monitor->flush_close_unref(monitor->bus);
    dlclose(monitor->library);
    free(monitor);
}

// MARK: L06F1: a name on the session bus

typedef struct { const char *name; const char *message; int need_free; } koala_sd_bus_error;

int koala_session_bus_has_name(const char *name) {
    void *library = dlopen("libsystemd.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!library) return -1;
    int (*open_user)(sd_bus **) = (int (*)(sd_bus **))dlsym(library, "sd_bus_open_user");
    int (*call)(sd_bus *, const char *, const char *, const char *, const char *, koala_sd_bus_error *,
                sd_bus_message **, const char *, ...) =
        (int (*)(sd_bus *, const char *, const char *, const char *, const char *, koala_sd_bus_error *,
                 sd_bus_message **, const char *, ...))dlsym(library, "sd_bus_call_method");
    int (*read)(sd_bus_message *, const char *, ...) = (int (*)(sd_bus_message *, const char *, ...))dlsym(library, "sd_bus_message_read");
    int (*read_strv)(sd_bus_message *, char ***) = (int (*)(sd_bus_message *, char ***))dlsym(library, "sd_bus_message_read_strv");
    sd_bus_message *(*message_unref)(sd_bus_message *) = (sd_bus_message *(*)(sd_bus_message *))dlsym(library, "sd_bus_message_unref");
    void (*error_free)(koala_sd_bus_error *) = (void (*)(koala_sd_bus_error *))dlsym(library, "sd_bus_error_free");
    sd_bus *(*close_unref)(sd_bus *) = (sd_bus *(*)(sd_bus *))dlsym(library, "sd_bus_flush_close_unref");
    if (!open_user || !call || !read || !read_strv || !message_unref || !error_free || !close_unref) { dlclose(library); return -1; }
    sd_bus *bus = NULL;
    if (open_user(&bus) < 0) { dlclose(library); return -1; }
    int found = 0, failed = 0;
    koala_sd_bus_error error = {NULL, NULL, 0};
    sd_bus_message *reply = NULL;
    if (call(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner",
             &error, &reply, "s", name) >= 0) {
        int has = 0;
        if (read(reply, "b", &has) >= 0 && has) found = 1;
    } else {
        failed = 1;
    }
    error_free(&error);
    if (reply) { message_unref(reply); reply = NULL; }
    if (!found && !failed) {
        koala_sd_bus_error listing = {NULL, NULL, 0};
        if (call(bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ListActivatableNames",
                 &listing, &reply, "") >= 0) {
            char **names = NULL;
            if (read_strv(reply, &names) >= 0 && names) {
                for (char **cursor = names; *cursor; cursor++) {
                    if (strcmp(*cursor, name) == 0) found = 1;
                    free(*cursor);
                }
                free(names);
            }
        }
        error_free(&listing);
        if (reply) message_unref(reply);
    }
    close_unref(bus);
    dlclose(library);
    return failed ? -1 : found;
}

int koala_core_dumps_off(int steps) {
    if (steps & 1) {
        struct rlimit none = {0, 0};
        if (setrlimit(RLIMIT_CORE, &none) != 0) return -errno;
    }
    if (steps & 2) {
        int fd = open("/proc/self/coredump_filter", O_WRONLY | O_CLOEXEC);
        if (fd < 0) return -errno;
        ssize_t written = write(fd, "0", 1);
        int failure = written == 1 ? 0 : (written < 0 ? errno : EIO);
        close(fd);
        if (failure != 0) return -failure;
    }
    if ((steps & 4) && prctl(PR_SET_DUMPABLE, 0, 0, 0, 0) != 0) return -errno;
    return 0;
}

int koala_dumpable(void) {
    int value = prctl(PR_GET_DUMPABLE, 0, 0, 0, 0);
    return value < 0 ? -errno : value;
}

// MARK: L09F: namespaces

#include <sys/mount.h>

static int write_whole(const char *path, const char *text, size_t length) {
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) return errno;
    ssize_t written = write(fd, text, length);
    int failure = written == (ssize_t)length ? 0 : (written < 0 ? errno : EIO);
    close(fd);
    return failure;
}

// "ID ID 1\n" (a map of one ID to itself), without stdio (async-signal-safe).
static size_t identity_map(char *buffer, unsigned id) {
    char digits[16];
    int count = 0;
    do { digits[count++] = (char)('0' + id % 10); id /= 10; } while (id != 0);
    size_t length = 0;
    for (int copy = 0; copy < 2; copy++) {
        for (int index = count - 1; index >= 0; index--) buffer[length++] = digits[index];
        buffer[length++] = ' ';
    }
    buffer[length++] = '1';
    buffer[length++] = '\n';
    return length;
}

int koala_enter_namespaces(unsigned uid, unsigned gid, int *step) {
    char map[64];
    int failure;
    // A child of a non-dumpable process (the manager, L09D) is non-dumpable
    // too, and then its /proc/self files belong to root, so it could not write
    // its own maps (EACCES). It is dumpable until it execs the helper, which
    // sets its own (and exec resets it anyway).
    *step = KOALA_NS_SETGROUPS;
    if (prctl(PR_SET_DUMPABLE, 1, 0, 0, 0) != 0) return errno;
    if ((failure = write_whole("/proc/self/setgroups", "deny", 4)) != 0) return failure;
    *step = KOALA_NS_UID_MAP;
    if ((failure = write_whole("/proc/self/uid_map", map, identity_map(map, uid))) != 0) return failure;
    *step = KOALA_NS_GID_MAP;
    if ((failure = write_whole("/proc/self/gid_map", map, identity_map(map, gid))) != 0) return failure;
    *step = KOALA_NS_PRIVATE_MOUNTS;
    if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0) return errno;
    *step = KOALA_NS_PROC;
    if (mount("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL) != 0) return errno;
    return 0;
}

int koala_namespaces_probe(int *step) {
    int report[2];
    *step = KOALA_NS_CLONE;
    if (pipe2(report, O_CLOEXEC) != 0) return errno;
    unsigned uid = getuid(), gid = getgid();
    // A raw clone without CLONE_VM is a fork into the new namespaces; the
    // child makes only async-signal-safe calls.
    pid_t child = (pid_t)syscall(SYS_clone, CLONE_NEWUSER | CLONE_NEWNS | CLONE_NEWPID | SIGCHLD, NULL, NULL, NULL, 0);
    if (child < 0) {
        int failure = errno;
        close(report[0]);
        close(report[1]);
        return failure;
    }
    if (child == 0) {
        int result[2] = {KOALA_NS_CLONE, 0};
        result[1] = koala_enter_namespaces(uid, gid, &result[0]);
        (void)!write(report[1], result, sizeof result);
        _exit(0);
    }
    close(report[1]);
    int result[2] = {KOALA_NS_CLONE, EIO};
    ssize_t received;
    do { received = read(report[0], result, sizeof result); } while (received < 0 && errno == EINTR);
    close(report[0]);
    while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
    if (received != (ssize_t)sizeof result) return EIO;
    *step = result[0];
    return result[1];
}

const char *koala_namespace_step_name(int step) {
    switch (step) {
    case KOALA_NS_CLONE: return "clone";
    case KOALA_NS_SETGROUPS: return "setgroups";
    case KOALA_NS_UID_MAP: return "uid_map";
    case KOALA_NS_GID_MAP: return "gid_map";
    case KOALA_NS_PRIVATE_MOUNTS: return "private mounts";
    case KOALA_NS_PROC: return "/proc";
    default: return "unknown step";
    }
}
#endif
