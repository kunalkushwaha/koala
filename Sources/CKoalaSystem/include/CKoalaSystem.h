#ifndef CKOALASYSTEM_H
#define CKOALASYSTEM_H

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
/// no duplicates) open. Every other descriptor, 0 included, is closed in the
/// child whatever its flags. Returns 0 with `*pid` set, or an errno value
/// (the child, if any, has been reaped).
int koala_spawn(const char *path, char *const argv[], char *const envp[],
                const int *inherit, int count, int stdout_fd, int stderr_fd, pid_t *pid);

/// L01B4: starts `path` with exactly the `count` descriptors `targets[i]`
/// open, each a copy of `sources[i]` (as posix_spawn's adddup2 with
/// POSIX_SPAWN_CLOEXEC_DEFAULT). Targets are distinct and non-negative, at
/// most 64 pairs; every other descriptor is closed in the child. Returns 0 with `*pid` set, or an errno
/// value (the child, if any, has been reaped).
int koala_spawn_mapped(const char *path, char *const argv[], char *const envp[],
                       const int *sources, const int *targets, int count, pid_t *pid);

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

/// L01B1: the birth time of an open file. Returns 0, 1 when the file system
/// does not report one, or -1 with errno set.
int koala_birth_time(int descriptor, long long *seconds, long *nanoseconds);
#endif

#endif
