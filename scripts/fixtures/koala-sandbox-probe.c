// C06A: signed exactly like koala-net (identifier and entitlements), this
// probe reports what the App Sandbox lets that identity do with each path:
//   PATH     open it read-only and read a byte
//   w:DIR    create DIR/c06a-probe-write
// One JSON line per argument: {"arg":...,"ok":true|false,"errno":N}.
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static void report(const char *arg, int ok, int error) {
    printf("{\"arg\":\"");
    for (const char *c = arg; *c; c++) {
        if (*c == '"' || *c == '\\') putchar('\\');
        putchar(*c);
    }
    printf("\",\"ok\":%s,\"errno\":%d}\n", ok ? "true" : "false", ok ? 0 : error);
}

int main(int argc, char **argv) {
    for (int i = 1; i < argc; i++) {
        const char *arg = argv[i];
        if (strncmp(arg, "w:", 2) == 0) {
            char path[4096];
            snprintf(path, sizeof path, "%s/c06a-probe-write", arg + 2);
            int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
            int error = errno;
            if (fd >= 0) { close(fd); unlink(path); }
            report(arg, fd >= 0, error);
        } else {
            int fd = open(arg, O_RDONLY | O_CLOEXEC);
            int error = errno;
            char byte;
            int ok = fd >= 0 && read(fd, &byte, 1) >= 0;
            if (fd >= 0 && !ok) error = errno;
            if (fd >= 0) close(fd);
            report(arg, ok, error);
        }
    }
    return 0;
}
