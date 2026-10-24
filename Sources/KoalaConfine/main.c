// L07E2: koala-confine, the per-VM confinement of cloud-hypervisor and
// virtiofsd (the production form of L04A's Experiments/L04/koala-confine.c).
//
// The worker links `<hypervisor directory>/bin/cloud-hypervisor` (and
// `virtiofsd`) to this program and writes `<link>.profile` beside it;
// containerization then starts each hypervisor process through it. Invoked
// by such a name, it reads that profile; for tests it also takes
//   koala-confine --profile FILE -- PROGRAM ARGS...
// It confines itself (no_new_privs, one Landlock domain, the self-check),
// then runs the program under the seccomp allow-list, supervising its Unix
// connects when the profile names `unix-connect` directories
// (koala_exec_supervised in CKoalaSystem). Any failure exits 70 without
// running the program, with one line on stderr.
//
// `koala-confine --profile-fd N -- PROGRAM ARGS...` (L10B) reads the profile
// from descriptor N and closes it; `--protocol` prints the profile language's
// version (KOALA_CONFINE_PROTOCOL).
//
// `koala-confine --probe-namespaces` (L09F) says whether this host lets it
// use user, PID and mount namespaces.
//
// Profile lines:
//   program PATH        the real program (by-name mode)
//   arg ARG             appended to the program's arguments
//   ro|rx|rw|dev PATH   Landlock rules
//   syscall NAME        on the seccomp allow-list
//   deny-setuid-modes   setuid and setgid modes refused
//   unix-sockets-only   socket()/socketpair() for AF_UNIX only (L08F2)
//   unix-connect DIR    Unix connects allowed inside DIR (supervised)
//   deny-probe PATH     must be refused by Landlock before the program runs
//   namespaces          (L09F2) the program starts in its own user, PID and
//                       mount namespaces with a private /proc (L10B: with
//                       unix-connect, under a supervisor in there; without,
//                       the program is their PID 1)
//   no-network          (L09F2) namespaces, and its own empty network namespace
//   tcp-port N          (L10B) TCP connects allowed to port N (Landlock);
//                       without any, TCP is refused
//   tcp-unhandled       (L10B) TCP left to the program (Landlock does not
//                       handle it); not with tcp-port
//   deny-unix-connect   (L10B) no socket(AF_UNIX); stream socketpairs only
//   landlock-abi N      (L10B) the Landlock ABI required (6 at least)
//   derive-virtiofsd    rules from virtiofsd's own arguments: --shared-dir
//                       (rw, or ro with --readonly) and --socket-path's
//                       directory (rw)
#if defined(__linux__)
#define _GNU_SOURCE
#include "CKoalaSystem.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define REFUSE 70
#define MAX_RULES 128
#define MAX_SYSCALLS 512
#define MAX_ARGS 256

static char *path_rules[MAX_RULES];
static unsigned long long path_access[MAX_RULES];
static int path_count;
static int syscall_numbers[MAX_SYSCALLS], syscall_count, deny_setuid, unix_sockets_only;
static const char *unix_dirs[MAX_RULES];
static int unix_dir_count;
static char *extra_args[MAX_ARGS];
static int extra_count;
static char *program, *deny_probe;
static int derive_virtiofsd;
static int namespaces;  // L09F2: 0, 1 (namespaces) or 2 (also no network)
// L10B: what the manager's helpers need when they start through this program.
static int tcp_unhandled, deny_unix_connect, landlock_abi = 6;
static unsigned short tcp_ports[64];
static int tcp_port_count;

static void refuse(const char *what, const char *detail) {
    fprintf(stderr, "koala-confine: refused: %s%s%s\n", what, detail ? ": " : "", detail ? detail : "");
    exit(REFUSE);
}

static unsigned long long access_for(const char *kind) {
    unsigned long long read = KOALA_LANDLOCK_READ_FILE | KOALA_LANDLOCK_READ_DIR;
    if (!strcmp(kind, "ro")) return read;
    if (!strcmp(kind, "rx")) return read | KOALA_LANDLOCK_EXECUTE;
    if (!strcmp(kind, "dev")) return KOALA_LANDLOCK_READ_FILE | KOALA_LANDLOCK_WRITE_FILE | KOALA_LANDLOCK_IOCTL_DEV;
    if (!strcmp(kind, "rw"))
        return read | KOALA_LANDLOCK_WRITE_FILE | KOALA_LANDLOCK_REMOVE_DIR | KOALA_LANDLOCK_REMOVE_FILE |
               KOALA_LANDLOCK_MAKE_DIR | KOALA_LANDLOCK_MAKE_REG | KOALA_LANDLOCK_MAKE_SOCK | KOALA_LANDLOCK_MAKE_FIFO |
               KOALA_LANDLOCK_MAKE_SYM | KOALA_LANDLOCK_REFER | KOALA_LANDLOCK_TRUNCATE;
    return 0;
}

static void add_path(const char *kind, const char *path) {
    if (path_count == MAX_RULES || path[0] != '/') refuse("bad path rule", path);
    path_rules[path_count] = strdup(path);
    path_access[path_count++] = access_for(kind);
}

static void load_profile_from(FILE *f);

static void load_profile(const char *file) {
    FILE *f = fopen(file, "r");
    if (!f) refuse("cannot open the profile", file);
    load_profile_from(f);
}

static void load_profile_from(FILE *f) {
    char line[4200];
    int number = 0;
    while (fgets(line, sizeof line, f)) {
        number++;
        line[strcspn(line, "\n")] = 0;
        if (line[0] == 0 || line[0] == '#') continue;
        if (!strcmp(line, "deny-setuid-modes")) { deny_setuid = 1; continue; }
        if (!strcmp(line, "unix-sockets-only")) { unix_sockets_only = 1; continue; }
        if (!strcmp(line, "derive-virtiofsd")) { derive_virtiofsd = 1; continue; }
        if (!strcmp(line, "namespaces")) { if (namespaces < 1) namespaces = 1; continue; }
        if (!strcmp(line, "no-network")) { namespaces = 2; continue; }
        if (!strcmp(line, "tcp-unhandled")) { tcp_unhandled = 1; continue; }
        if (!strcmp(line, "deny-unix-connect")) { deny_unix_connect = 1; continue; }
        char *value = strchr(line, ' ');
        if (!value || !value[1]) refuse("bad profile line", line);
        *value++ = 0;
        if (!strcmp(line, "ro") || !strcmp(line, "rx") || !strcmp(line, "rw") || !strcmp(line, "dev")) {
            add_path(line, value);
        } else if (!strcmp(line, "syscall")) {
            int nr = koala_syscall_number(value);
            if (nr < 0 || syscall_count == MAX_SYSCALLS) refuse("unknown syscall", value);
            syscall_numbers[syscall_count++] = nr;
        } else if (!strcmp(line, "unix-connect")) {
            size_t length = strlen(value);
            while (length > 1 && value[length - 1] == '/') value[--length] = 0;
            if (value[0] != '/' || unix_dir_count == MAX_RULES) refuse("bad unix-connect directory", value);
            unix_dirs[unix_dir_count++] = strdup(value);
        } else if (!strcmp(line, "program")) {
            program = strdup(value);
        } else if (!strcmp(line, "arg")) {
            if (extra_count == MAX_ARGS) refuse("too many arguments", NULL);
            extra_args[extra_count++] = strdup(value);
        } else if (!strcmp(line, "deny-probe")) {
            deny_probe = strdup(value);
        } else if (!strcmp(line, "tcp-port")) {
            char *end = NULL;
            long port = strtol(value, &end, 10);
            if (!end || *end || port < 1 || port > 65535 || tcp_port_count == 64) refuse("bad tcp-port", value);
            tcp_ports[tcp_port_count++] = (unsigned short)port;
        } else if (!strcmp(line, "landlock-abi")) {
            char *end = NULL;
            long abi = strtol(value, &end, 10);
            if (!end || *end || abi < 6 || abi > 1000) refuse("bad landlock-abi", value);
            landlock_abi = (int)abi;
        } else {
            refuse("unknown profile rule", line);
        }
    }
    (void)number;
    fclose(f);
}

/// virtiofsd's own arguments name its share and its socket.
static void derive_from_virtiofsd(int argc, char **argv) {
    const char *shared = NULL, *socket_path = NULL;
    int readonly = 0;
    for (int i = 0; i < argc; i++) {
        if (!strcmp(argv[i], "--readonly")) readonly = 1;
        else if (!strncmp(argv[i], "--shared-dir=", 13)) shared = argv[i] + 13;
        else if (!strcmp(argv[i], "--shared-dir") && i + 1 < argc) shared = argv[++i];
        else if (!strncmp(argv[i], "--socket-path=", 14)) socket_path = argv[i] + 14;
        else if (!strcmp(argv[i], "--socket-path") && i + 1 < argc) socket_path = argv[++i];
    }
    if (!shared || !socket_path) refuse("virtiofsd without --shared-dir and --socket-path", NULL);
    add_path(readonly ? "ro" : "rw", shared);
    char *directory = strdup(socket_path);
    char *slash = strrchr(directory, '/');
    if (!slash || slash == directory) refuse("virtiofsd's socket path", socket_path);
    *slash = 0;
    add_path("rw", directory);
}

int main(int argc, char **argv) {
    char **program_args;
    int program_argc;
    // L09F: whether this host lets koala-confine start a program in its own
    // user, PID and mount namespaces (Ubuntu: only with Koala's AppArmor
    // profile). Prints one line; exits 0 if so, 1 if not.
    // L10B: the profile language this program reads, which the manager
    // checks before it starts helpers through the package's copy.
    if (argc == 2 && !strcmp(argv[1], "--protocol")) {
        printf("%d\n", KOALA_CONFINE_PROTOCOL);
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "--probe-namespaces")) {
        int step = 0, failure = koala_namespaces_probe(&step);
        if (failure == 0) {
            printf("namespaces: available\n");
            return 0;
        }
        printf("namespaces: unavailable (%s: %s)\n", koala_namespace_step_name(step), strerror(failure));
        return 1;
    }
    if (argc >= 4 && (!strcmp(argv[1], "--profile") || !strcmp(argv[1], "--profile-fd"))) {
        if (strcmp(argv[3], "--") || argc < 5) refuse("usage: koala-confine --profile FILE -- PROGRAM ARGS...", NULL);
        if (!strcmp(argv[1], "--profile")) {
            load_profile(argv[2]);
        } else {
            // L10B: the profile on a descriptor (the manager's pipe), read
            // whole and closed, so the program does not inherit it.
            char *end = NULL;
            long fd = strtol(argv[2], &end, 10);
            if (!end || *end || fd < 3 || fd > 1023) refuse("bad profile descriptor", argv[2]);
            FILE *f = fdopen((int)fd, "r");
            if (!f) refuse("cannot read the profile descriptor", argv[2]);
            load_profile_from(f);
        }
        if (!program) program = argv[4];
        program_args = argv + 4;
        program_argc = argc - 4;
    } else {
        // By name: the profile beside the link.
        size_t length = strlen(argv[0]);
        char *profile = malloc(length + 9);
        if (!profile || argv[0][0] != '/') refuse("started by a relative name", argv[0]);
        snprintf(profile, length + 9, "%s.profile", argv[0]);
        load_profile(profile);
        if (!program) refuse("the profile names no program", profile);
        program_args = argv;
        program_argc = argc;
    }
    if (derive_virtiofsd) derive_from_virtiofsd(program_argc, program_args);
    // argv: the program, its arguments, then the profile's extra ones.
    char **arguments = calloc((size_t)program_argc + (size_t)extra_count + 1, sizeof *arguments);
    if (!arguments) refuse("memory", NULL);
    arguments[0] = program;
    for (int i = 1; i < program_argc; i++) arguments[i] = program_args[i];
    for (int i = 0; i < extra_count; i++) arguments[program_argc + i] = extra_args[i];
    int fds[MAX_RULES];
    for (int i = 0; i < path_count; i++) {
        fds[i] = koala_open_path(path_rules[i]);
        if (fds[i] < 0) refuse("cannot open a profile path", path_rules[i]);
    }
    // L09F2: in its namespaces the program's /proc is a new mount; a /proc rule
    // in the profile grants it, made after that mount.
    unsigned long long proc_access = 0;
    for (int i = 0; i < path_count; i++) {
        if (!strcmp(path_rules[i], "/proc")) proc_access = path_access[i];
    }
    struct koala_confinement c = {
        .path_fds = fds, .path_access = path_access, .path_count = path_count,
        .handle_tcp = !tcp_unhandled, .connect_ports = tcp_ports, .connect_port_count = tcp_port_count,
        .syscalls = syscall_numbers, .syscall_count = syscall_count,
        .deny_setuid_modes = deny_setuid, .minimum_landlock_abi = landlock_abi, .unix_sockets_only = unix_sockets_only,
        .namespaces = namespaces, .proc_access = proc_access, .deny_unix_connect = deny_unix_connect,
    };
    if (tcp_unhandled && tcp_port_count) refuse("tcp-unhandled with tcp-port lines", NULL);
    extern char **environ;
    int failure = koala_exec_supervised(program, arguments, environ, &c, deny_probe, unix_dirs, unix_dir_count);
    refuse("the program did not start", strerror(failure));
}
#else
#include <stdio.h>
int main(void) {
    fprintf(stderr, "koala-confine is Linux only\n");
    return 70;
}
#endif
