#ifndef KOALA_SANDBOX_SUPPORT_H
#define KOALA_SANDBOX_SUPPORT_H

#include <sys/types.h>

/// Returns 1 when `pid` runs inside a Seatbelt sandbox, 0 when it does not,
/// and -1 when the check failed.
int koala_sandbox_is_sandboxed(pid_t pid);

/// Returns 0 when the sandbox of `pid` allows `operation` on `path`,
/// 1 when it denies it, and -1 when the check failed.
int koala_sandbox_check_path(pid_t pid, const char *operation, const char *path);

/// Returns 0 when the sandbox of `pid` allows a Mach lookup of `name`,
/// 1 when it denies it, and -1 when the check failed.
int koala_sandbox_check_mach(pid_t pid, const char *name);

#endif
