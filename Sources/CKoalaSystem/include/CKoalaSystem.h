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
