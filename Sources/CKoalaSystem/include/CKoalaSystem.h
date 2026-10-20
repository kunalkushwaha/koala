#ifndef CKOALASYSTEM_H
#define CKOALASYSTEM_H

#include <sys/types.h>

/// Credentials of the peer of a connected Unix socket, as they were at
/// connect time. Returns 0, or -1 with errno set.
int koala_peer_credentials(int descriptor, uid_t *uid, gid_t *gid);

/// Atomically exchanges two existing paths. Returns 0, or -1 with errno set.
int koala_rename_exchange(const char *from, const char *to);

#endif
