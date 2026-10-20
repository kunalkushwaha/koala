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

int koala_spawn_mapped(const char *path, char *const argv[], char *const envp[],
                       const int *sources, const int *targets, int count, pid_t *pid) {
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
    // keep: the targets and the error pipe, sorted.
    int keep[65];
    int kept = 0;
    for (int index = 0; index < count; index++) {
        keep[kept++] = targets[index];
    }
    keep[kept++] = report[1];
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
        if (failure == 0) {
            execve(path, argv, envp);
            failure = errno;
        }
        (void)!write(report[1], &failure, sizeof(failure));
        _exit(127);
    }
    close(report[1]);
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
