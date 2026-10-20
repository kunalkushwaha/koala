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
#include <sys/stat.h>
#include <sys/syscall.h>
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
#endif
