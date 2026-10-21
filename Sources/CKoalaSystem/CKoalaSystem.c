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

// L04B1: a confinement prepared in the parent and applied in the child.
struct prepared_confinement {
    int ruleset;                       // Landlock ruleset (O_CLOEXEC), kept across close_range
    struct sock_fprog program;         // seccomp allow-list
    int own_process_info;              // the child adds a read rule for its own /proc/self
};

// Landlock's path rule (defined here: the build image's headers predate ABI 6).
struct koala_path_beneath { uint64_t allowed_access; int32_t parent_fd; } __attribute__((packed));

static int spawn_mapped(const char *path, char *const argv[], char *const envp[],
                        const int *sources, const int *targets, int count,
                        const struct prepared_confinement *confine, pid_t *pid) {
    if (count < 0 || count > 64) {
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
    int keep[66];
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

    pid_t child = fork();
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
        int moved[64];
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
        // L04B1: confinement is the last step before execve: no_new_privs,
        // the Landlock domain, then the seccomp filter (which allows execve).
        if (failure == 0 && confine != NULL && confine->own_process_info) {
            // /proc/self is this child's only here, not in the parent.
            int self = open("/proc/self", O_PATH | O_CLOEXEC);
            struct koala_path_beneath rule = {KOALA_LANDLOCK_READ_FILE | KOALA_LANDLOCK_READ_DIR, self};
            if (self < 0 || syscall(SYS_landlock_add_rule, ruleset, 1, &rule, 0) != 0) {
                failure = errno;
            }
            if (self >= 0) {
                close(self);
            }
        }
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
    long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, 1U /* LANDLOCK_CREATE_RULESET_VERSION */);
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
struct koala_net_port { uint64_t allowed_access; uint64_t port; };
#define KOALA_FS_ALL ((1ULL << 16) - 1)
#define KOALA_FS_FILE_RIGHTS (KOALA_LANDLOCK_EXECUTE | KOALA_LANDLOCK_WRITE_FILE | KOALA_LANDLOCK_READ_FILE | \
                              KOALA_LANDLOCK_TRUNCATE | KOALA_LANDLOCK_IOCTL_DEV)

// (syscall, argument index of a mode that must not carry S_ISUID or S_ISGID)
static const struct { const char *name; int argument; } setuid_arguments[] = {
    {"chmod", 1}, {"fchmod", 1}, {"fchmodat", 2}, {"fchmodat2", 2}, {"open", 2}, {"openat", 3},
    {"creat", 1}, {"mknod", 1}, {"mknodat", 2}, {"mkdir", 1}, {"mkdirat", 2},
};

#define KOALA_FILTER_MAX 1600
static int build_filter(const struct koala_confinement *c, struct sock_filter *filter, int *length) {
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
    EMIT(BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
    // The canary: getcpu answers with an errno only a Koala filter uses.
    EMIT(BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)koala_syscall_number("getcpu"), 0, 1));
    EMIT(BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | KOALA_SECCOMP_CANARY_ERRNO));
    static const char *always[] = {"execve", "exit", "exit_group", "write", "close", "restart_syscall", "rt_sigreturn"};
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

int koala_spawn_confined(const char *path, char *const argv[], char *const envp[],
                         const int *sources, const int *targets, int count,
                         const struct koala_confinement *c, pid_t *pid) {
    if (c == NULL || c->path_count < 0 || c->connect_port_count < 0 || c->syscall_count < 0) {
        return EINVAL;
    }
    int minimum = c->minimum_landlock_abi > 6 ? c->minimum_landlock_abi : 6;  // L04C: ABI 6 at least
    if (koala_landlock_abi() < minimum) {
        return ENOSYS;
    }
    static struct sock_filter filter[KOALA_FILTER_MAX];  // one spawn at a time builds it (see below)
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
    for (int index = 0; failure == 0 && c->handle_tcp && index < c->connect_port_count; index++) {
        struct koala_net_port rule = {2ULL /* CONNECT_TCP */, c->connect_ports[index]};
        if (syscall(SYS_landlock_add_rule, ruleset, 2 /* LANDLOCK_RULE_NET_PORT */, &rule, 0) != 0) {
            failure = errno;
        }
    }
    static pthread_mutex_t filter_lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&filter_lock);
    int length = 0;
    if (failure == 0) {
        failure = build_filter(c, filter, &length);
    }
    if (failure == 0) {
        struct prepared_confinement prepared = {ruleset, {(unsigned short)length, filter}, c->own_process_info};
        failure = spawn_mapped(path, argv, envp, sources, targets, count, &prepared, pid);
    }
    pthread_mutex_unlock(&filter_lock);
    close(ruleset);
    return failure;
}

int koala_spawn(const char *path, char *const argv[], char *const envp[],
                const int *inherit, int count, int stdout_fd, int stderr_fd, pid_t *pid) {
    if (count < 0 || count > 62) {
        return EINVAL;
    }
    int sources[64], targets[64];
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
#endif
