#include "KoalaSandboxSupport.h"

#include <errno.h>

// libsystem_sandbox exports this variadic function; the filter type selects
// the meaning of the trailing argument. It must be called with a variadic
// prototype, which Swift cannot express on Apple arm64.
enum { KOALA_FILTER_NONE = 0, KOALA_FILTER_PATH = 1, KOALA_FILTER_GLOBAL_NAME = 2 };
extern int sandbox_check(pid_t pid, const char *operation, int type, ...);

static int normalized(int result) {
    if (result == 0) return 0;
    if (result > 0) return 1;
    return -1;
}

int koala_sandbox_is_sandboxed(pid_t pid) {
    errno = 0;
    return normalized(sandbox_check(pid, NULL, KOALA_FILTER_NONE));
}

int koala_sandbox_check_path(pid_t pid, const char *operation, const char *path) {
    errno = 0;
    return normalized(sandbox_check(pid, operation, KOALA_FILTER_PATH, path));
}

int koala_sandbox_check_mach(pid_t pid, const char *name) {
    errno = 0;
    return normalized(sandbox_check(pid, "mach-lookup", KOALA_FILTER_GLOBAL_NAME, name));
}
