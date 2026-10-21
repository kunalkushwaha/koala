// L04A (ADR 0006): koala-confine -- confine a program per run, then exec it.
//
//   koala-confine --profile FILE [--deny-probe PATH] [--log FILE] [--require-abi N] -- PROGRAM ARGS...
//
// --require-abi can only raise the minimum Landlock ABI (default 6), never
// lower it; it lets a test show the refusal on a kernel that is too old.
//
// Applies, in order: PR_SET_NO_NEW_PRIVS; one Landlock domain (every
// filesystem right of ABI 8, TCP bind/connect, abstract-unix and signal
// scoping) with the profile's rules; a self-check (NoNewPrivs: 1, the deny
// probe and a TCP connect refused with EACCES); a seccomp allow-list
// (anything else fails with EPERM), checked as seccomp mode 2; then execve.
// The modes are read with prctl (PR_GET_NO_NEW_PRIVS, PR_GET_SECCOMP), the
// kernel's own answer for the calling process, which needs no /proc access.
// Any failure exits 70 without running the program: never half-confined.
// --log appends one line per confined start (opened before confinement, so
// the profile need not grant it): the program, pid, Landlock ABI and the
// verified NoNewPrivs and Seccomp values.
//
// Profile lines: "ro PATH", "rx PATH", "rw PATH", "dev PATH",
// "tcp-connect PORT", "syscall NAME", "deny-setuid-modes",
// "unix-connect DIR", "# comment".
//
// unix-connect: Landlock (through ABI 8) does not mediate connecting to a
// Unix socket by path, and a hypervisor needs connect() (vsock relays). With
// one or more "unix-connect DIR" lines, koala-confine stays as the program's
// parent and supervises connect() through seccomp user notification: it reads
// the address once, refuses abstract addresses and any path outside the
// listed directories (EACCES), and performs the connect itself on the
// program's own socket (pidfd_getfd), so the program cannot change the
// address after the check. TCP connects go through the same path and stay
// under the same Landlock rules (the parent shares the domain). The parent
// forwards SIGTERM, SIGINT and SIGHUP; the program dies with it
// (PR_SET_PDEATHSIG).
// Feasibility code (Experiments/L04); not installed.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <netinet/in.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <poll.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#include "syscalls.h"  // generated: struct { const char *name; int nr; } syscall_table[]

#define REFUSE 70

// Landlock ABI (defined here: the build image's headers predate ABI 5/6).
#define LL_CREATE_RULESET_VERSION (1U << 0)
#define LL_RULE_PATH_BENEATH 1
#define LL_RULE_NET_PORT 2
#define FS_EXECUTE (1ULL << 0)
#define FS_WRITE_FILE (1ULL << 1)
#define FS_READ_FILE (1ULL << 2)
#define FS_READ_DIR (1ULL << 3)
#define FS_REMOVE_DIR (1ULL << 4)
#define FS_REMOVE_FILE (1ULL << 5)
#define FS_MAKE_CHAR (1ULL << 6)
#define FS_MAKE_DIR (1ULL << 7)
#define FS_MAKE_REG (1ULL << 8)
#define FS_MAKE_SOCK (1ULL << 9)
#define FS_MAKE_FIFO (1ULL << 10)
#define FS_MAKE_BLOCK (1ULL << 11)
#define FS_MAKE_SYM (1ULL << 12)
#define FS_REFER (1ULL << 13)
#define FS_TRUNCATE (1ULL << 14)
#define FS_IOCTL_DEV (1ULL << 15)
#define FS_ALL ((1ULL << 16) - 1)
#define FS_FILE_RIGHTS (FS_EXECUTE | FS_WRITE_FILE | FS_READ_FILE | FS_TRUNCATE | FS_IOCTL_DEV)
#define NET_BIND_TCP (1ULL << 0)
#define NET_CONNECT_TCP (1ULL << 1)
#define SCOPE_ABSTRACT_UNIX (1ULL << 0)
#define SCOPE_SIGNAL (1ULL << 1)
#define MIN_ABI 6  // scoping (6), device ioctls (5), TCP (4), truncate (3), refer (2)

struct ll_ruleset_attr { uint64_t handled_access_fs, handled_access_net, scoped; };
struct ll_path_beneath { uint64_t allowed_access; int32_t parent_fd; } __attribute__((packed));
struct ll_net_port { uint64_t allowed_access; uint64_t port; };

static int landlock_abi, required_abi = MIN_ABI;

static void refuse(const char *what) {
  fprintf(stderr, "koala-confine: refused: %s%s%s\n", what, errno ? ": " : "", errno ? strerror(errno) : "");
  exit(REFUSE);
}

static int syscall_number(const char *name) {
  for (size_t i = 0; i < sizeof syscall_table / sizeof syscall_table[0]; i++)
    if (strcmp(syscall_table[i].name, name) == 0) return syscall_table[i].nr;
  return -1;
}

// MARK: profile

#define MAX_RULES 64
#define MAX_SYSCALLS 400
struct path_rule { char kind[4]; char path[4096]; };
static struct path_rule paths[MAX_RULES];
static int path_count, ports[MAX_RULES], port_count, syscalls[MAX_SYSCALLS], syscall_count, deny_setuid;
static char unix_dirs[MAX_RULES][4096];
static int unix_dir_count;

static void load_profile(const char *file) {
  FILE *f = fopen(file, "r");
  if (!f) refuse("cannot open the profile");
  char line[4200];
  int number = 0;
  while (fgets(line, sizeof line, f)) {
    number++;
    line[strcspn(line, "\n")] = 0;
    if (line[0] == 0 || line[0] == '#') continue;
    char *value = strchr(line, ' ');
    if (strcmp(line, "deny-setuid-modes") == 0) { deny_setuid = 1; continue; }
    if (!value || !value[1]) { errno = 0; fprintf(stderr, "koala-confine: profile line %d: %s\n", number, line); refuse("bad profile"); }
    *value++ = 0;
    if (!strcmp(line, "ro") || !strcmp(line, "rx") || !strcmp(line, "rw") || !strcmp(line, "dev")) {
      if (path_count == MAX_RULES || strlen(value) >= sizeof paths[0].path) { errno = 0; refuse("too many or too long path rules"); }
      strcpy(paths[path_count].kind, line);
      strcpy(paths[path_count++].path, value);
    } else if (!strcmp(line, "tcp-connect")) {
      int port = atoi(value);
      if (port <= 0 || port > 65535 || port_count == MAX_RULES) { errno = 0; refuse("bad tcp-connect port"); }
      ports[port_count++] = port;
    } else if (!strcmp(line, "unix-connect")) {
      size_t length = strlen(value);
      while (length > 1 && value[length - 1] == '/') value[--length] = 0;
      if (value[0] != '/' || length >= sizeof unix_dirs[0] - 1 || unix_dir_count == MAX_RULES) { errno = 0; refuse("bad unix-connect directory"); }
      strcpy(unix_dirs[unix_dir_count++], value);
    } else if (!strcmp(line, "syscall")) {
      int nr = syscall_number(value);
      if (nr < 0 || syscall_count == MAX_SYSCALLS) { errno = 0; fprintf(stderr, "koala-confine: unknown syscall %s\n", value); refuse("bad profile"); }
      syscalls[syscall_count++] = nr;
    } else {
      errno = 0;
      fprintf(stderr, "koala-confine: profile line %d: unknown rule %s\n", number, line);
      refuse("bad profile");
    }
  }
  fclose(f);
}

// MARK: Landlock

static void apply_landlock(void) {
  int abi = (int)syscall(SYS_landlock_create_ruleset, NULL, 0, LL_CREATE_RULESET_VERSION);
  landlock_abi = abi;
  if (abi < required_abi) { if (abi >= 0) errno = 0; fprintf(stderr, "koala-confine: Landlock ABI %d, need %d\n", abi, required_abi); refuse("Landlock unavailable or too old"); }
  struct ll_ruleset_attr attr = {FS_ALL, NET_BIND_TCP | NET_CONNECT_TCP, SCOPE_ABSTRACT_UNIX | SCOPE_SIGNAL};
  int ruleset = (int)syscall(SYS_landlock_create_ruleset, &attr, sizeof attr, 0);
  if (ruleset < 0) refuse("landlock_create_ruleset");
  for (int i = 0; i < path_count; i++) {
    int fd = open(paths[i].path, O_PATH | O_CLOEXEC);
    if (fd < 0) { fprintf(stderr, "koala-confine: %s\n", paths[i].path); refuse("cannot open a profile path"); }
    struct stat st;
    if (fstat(fd, &st) < 0) refuse("fstat");
    uint64_t access;
    if (!strcmp(paths[i].kind, "ro")) access = FS_READ_FILE | FS_READ_DIR;
    else if (!strcmp(paths[i].kind, "rx")) access = FS_READ_FILE | FS_READ_DIR | FS_EXECUTE;
    else if (!strcmp(paths[i].kind, "dev")) access = FS_READ_FILE | FS_WRITE_FILE | FS_IOCTL_DEV;
    else access = FS_READ_FILE | FS_READ_DIR | FS_WRITE_FILE | FS_REMOVE_DIR | FS_REMOVE_FILE | FS_MAKE_DIR |
                  FS_MAKE_REG | FS_MAKE_SOCK | FS_MAKE_FIFO | FS_MAKE_SYM | FS_REFER | FS_TRUNCATE;
    if (!S_ISDIR(st.st_mode)) access &= FS_FILE_RIGHTS;  // rules on files take file rights only
    struct ll_path_beneath rule = {access, fd};
    if (syscall(SYS_landlock_add_rule, ruleset, LL_RULE_PATH_BENEATH, &rule, 0) < 0) {
      fprintf(stderr, "koala-confine: %s\n", paths[i].path);
      refuse("landlock_add_rule (path)");
    }
    close(fd);
  }
  for (int i = 0; i < port_count; i++) {
    struct ll_net_port rule = {NET_CONNECT_TCP, (uint64_t)ports[i]};
    if (syscall(SYS_landlock_add_rule, ruleset, LL_RULE_NET_PORT, &rule, 0) < 0) refuse("landlock_add_rule (port)");
  }
  if (syscall(SYS_landlock_restrict_self, ruleset, 0) < 0) refuse("landlock_restrict_self");
  close(ruleset);
}

// MARK: seccomp

#define MAX_FILTER 1400
static struct sock_filter filter[MAX_FILTER];
static int filter_length;
static void emit(struct sock_filter instruction) {
  if (filter_length == MAX_FILTER) { errno = 0; refuse("seccomp filter too long"); }
  filter[filter_length++] = instruction;
}
#define ARG_LOW(i) (offsetof(struct seccomp_data, args) + (i) * sizeof(uint64_t))  // little endian: low 32 bits

// Each (syscall, mode argument) whose mode must not carry S_ISUID or S_ISGID.
static const struct { const char *name; int arg; } setuid_args[] = {
    {"chmod", 1}, {"fchmod", 1}, {"fchmodat", 2}, {"fchmodat2", 2}, {"open", 2}, {"openat", 3},
    {"creat", 1}, {"mknod", 1}, {"mknodat", 2}, {"mkdir", 1}, {"mkdirat", 2},
};

static int apply_seccomp(void) {
  emit((struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, arch)));
  emit((struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, AUDIT_ARCH_X86_64, 1, 0));
  emit((struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS));
  emit((struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
  emit((struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, 0, 1));  // x32 ABI: refuse
  emit((struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM));
  if (deny_setuid) {
    for (size_t i = 0; i < sizeof setuid_args / sizeof setuid_args[0]; i++) {
      int nr = syscall_number(setuid_args[i].name);
      if (nr < 0) continue;
      emit((struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
      emit((struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)nr, 0, 3));
      emit((struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, ARG_LOW(setuid_args[i].arg)));
      emit((struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, S_ISUID | S_ISGID, 0, 1));
      emit((struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM));
    }
    // openat2 passes its mode in a struct the filter cannot read: refuse it,
    // so callers fall back to openat (checked above).
    int nr = syscall_number("openat2");
    emit((struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
    emit((struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)nr, 0, 1));
    emit((struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS));
  }
  emit((struct sock_filter)BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)));
  if (unix_dir_count) {  // every connect() goes to the supervising parent
    emit((struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)syscall_number("connect"), 0, 1));
    emit((struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_USER_NOTIF));
  }
  // What koala-confine itself needs between here and the program's start,
  // and what the kernel's signal machinery needs in every process: an
  // interrupted sleep resumes through restart_syscall (a learning run that
  // never sees an interrupted sleep would leave it out; L04A).
  const char *own[] = {"execve", "exit_group", "exit", "write", "close", "prctl",
                       "restart_syscall", "rt_sigreturn", "sendmsg"};
  for (size_t i = 0; i < sizeof own / sizeof own[0]; i++) syscalls[syscall_count++] = syscall_number(own[i]);
  for (int i = 0; i < syscall_count; i++) {
    emit((struct sock_filter)BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (uint32_t)syscalls[i], 0, 1));
    emit((struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW));
  }
  emit((struct sock_filter)BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM));
  struct sock_fprog program = {(unsigned short)filter_length, filter};
  int listener = (int)syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER,
                              unix_dir_count ? SECCOMP_FILTER_FLAG_NEW_LISTENER : 0, &program);
  if (listener < 0) refuse("seccomp");
  return unix_dir_count ? listener : -1;
}

// MARK: connect supervision (unix-connect)

static int path_allowed(const char *path) {
  if (path[0] != '/' || strstr(path, "/../") || strstr(path, "/./") || strstr(path, "//")) return 0;
  size_t n = strlen(path);
  if ((n >= 3 && !strcmp(path + n - 3, "/..")) || (n >= 2 && !strcmp(path + n - 2, "/."))) return 0;
  for (int i = 0; i < unix_dir_count; i++) {
    size_t d = strlen(unix_dirs[i]);
    if (!strncmp(path, unix_dirs[i], d) && path[d] == '/') return 1;
  }
  return 0;
}

static pid_t supervised_child;
static void forward_signal(int signal) { if (supervised_child > 0) kill(supervised_child, signal); }

// Answers the child's connect() calls until it exits; exits with its status.
static void supervise(pid_t child, int listener) {
  supervised_child = child;
  struct sigaction forward = {.sa_handler = forward_signal};
  sigaction(SIGTERM, &forward, NULL);
  sigaction(SIGINT, &forward, NULL);
  sigaction(SIGHUP, &forward, NULL);
  int pidfd = (int)syscall(SYS_pidfd_open, child, 0);
  if (pidfd < 0) { kill(child, SIGKILL); refuse("pidfd_open"); }
  struct seccomp_notif_sizes sizes;
  if (syscall(SYS_seccomp, SECCOMP_GET_NOTIF_SIZES, 0, &sizes) < 0) { kill(child, SIGKILL); refuse("notification sizes"); }
  struct seccomp_notif *request = calloc(1, sizes.seccomp_notif > sizeof *request ? sizes.seccomp_notif : sizeof *request);
  struct seccomp_notif_resp *response = calloc(1, sizes.seccomp_notif_resp > sizeof *response ? sizes.seccomp_notif_resp : sizeof *response);
  for (;;) {
    struct pollfd fds[2] = {{listener, POLLIN, 0}, {pidfd, POLLIN, 0}};
    if (poll(fds, 2, -1) < 0) { if (errno == EINTR) continue; break; }
    if (fds[1].revents & POLLIN) break;  // the child exited
    if (!(fds[0].revents & POLLIN)) { if (fds[0].revents & (POLLHUP | POLLERR)) break; continue; }
    memset(request, 0, sizes.seccomp_notif);
    if (ioctl(listener, SECCOMP_IOCTL_NOTIF_RECV, request) < 0) { if (errno == EINTR || errno == ENOENT) continue; break; }
    memset(response, 0, sizes.seccomp_notif_resp);
    response->id = request->id;
    int result = -EACCES;
    struct sockaddr_storage address;
    memset(&address, 0, sizeof address);
    size_t length = (size_t)request->data.args[2];
    if (length >= sizeof(sa_family_t) && length <= sizeof address) {
      struct iovec local = {&address, length}, remote = {(void *)(uintptr_t)request->data.args[1], length};
      // Read the address once; the decision and the connect use this copy.
      if (syscall(SYS_process_vm_readv, request->pid, &local, 1, &remote, 1, 0) == (ssize_t)length &&
          ioctl(listener, SECCOMP_IOCTL_NOTIF_ID_VALID, &request->id) == 0) {
        int allowed = 1;
        if (address.ss_family == AF_UNIX) {
          struct sockaddr_un *un = (struct sockaddr_un *)&address;
          size_t path_bytes = length - offsetof(struct sockaddr_un, sun_path);
          char path[sizeof un->sun_path + 1] = {0};
          memcpy(path, un->sun_path, path_bytes < sizeof un->sun_path ? path_bytes : sizeof un->sun_path);
          allowed = path_bytes > 0 && un->sun_path[0] != 0 && path_allowed(path);  // abstract: refused
          if (!allowed) fprintf(stderr, "koala-confine: refused connect to %s%s\n", un->sun_path[0] ? "" : "@", un->sun_path[0] ? path : path + 1);
        }
        if (allowed) {
          int fd = (int)syscall(SYS_pidfd_getfd, pidfd, (int)request->data.args[0], 0);
          if (fd < 0) result = -EBADF;
          else {
            result = connect(fd, (struct sockaddr *)&address, (socklen_t)length) == 0 ? 0 : -errno;
            close(fd);
          }
        }
      } else result = -EFAULT;
    } else result = -EINVAL;
    response->error = result;
    response->val = 0;
    if (ioctl(listener, SECCOMP_IOCTL_NOTIF_SEND, response) < 0 && errno != ENOENT) break;
  }
  int status = 0;
  if (waitpid(child, &status, 0) < 0) exit(REFUSE);
  if (WIFSIGNALED(status)) { signal(WTERMSIG(status), SIG_DFL); raise(WTERMSIG(status)); exit(128 + WTERMSIG(status)); }
  exit(WIFEXITED(status) ? WEXITSTATUS(status) : REFUSE);
}

// Sends the listener descriptor over a socket (SCM_RIGHTS).
static void send_fd(int socket, int fd) {
  char byte = 0, control[CMSG_SPACE(sizeof(int))] = {0};
  struct iovec vec = {&byte, 1};
  struct msghdr message = {.msg_iov = &vec, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control};
  struct cmsghdr *header = CMSG_FIRSTHDR(&message);
  header->cmsg_level = SOL_SOCKET;
  header->cmsg_type = SCM_RIGHTS;
  header->cmsg_len = CMSG_LEN(sizeof(int));
  memcpy(CMSG_DATA(header), &fd, sizeof fd);
  if (sendmsg(socket, &message, 0) != 1) refuse("send the notification listener");
}

static int receive_fd(int socket) {
  char byte, control[CMSG_SPACE(sizeof(int))];
  struct iovec vec = {&byte, 1};
  struct msghdr message = {.msg_iov = &vec, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control};
  if (recvmsg(socket, &message, 0) != 1) return -1;
  struct cmsghdr *header = CMSG_FIRSTHDR(&message);
  if (!header || header->cmsg_type != SCM_RIGHTS) return -1;
  int fd;
  memcpy(&fd, CMSG_DATA(header), sizeof fd);
  return fd;
}

// MARK: self-check

static void self_check(const char *deny_probe) {
  if (prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0) != 1) { errno = 0; refuse("self-check: NoNewPrivs is not 1"); }
  if (deny_probe) {
    int fd = open(deny_probe, O_RDONLY | O_CLOEXEC);
    if (fd >= 0 || errno != EACCES) {
      fprintf(stderr, "koala-confine: self-check: opening %s %s\n", deny_probe, fd >= 0 ? "succeeded" : strerror(errno));
      errno = 0;
      refuse("self-check: the deny probe was not refused by Landlock");
    }
  }
  int s = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (s < 0) refuse("self-check: socket");
  struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons(9), .sin_addr = {htonl(INADDR_LOOPBACK)}};
  int connected = connect(s, (struct sockaddr *)&to, sizeof to);
  int saved = errno;
  close(s);
  if (connected == 0 || saved != EACCES) {
    fprintf(stderr, "koala-confine: self-check: TCP connect gave %s\n", connected == 0 ? "success" : strerror(saved));
    errno = 0;
    refuse("self-check: TCP connect was not refused by Landlock");
  }
}

int main(int argc, char **argv) {
  const char *profile = NULL, *deny_probe = NULL, *log_path = NULL;
  int i = 1;
  for (; i < argc; i++) {
    if (!strcmp(argv[i], "--")) { i++; break; }
    if (!strcmp(argv[i], "--profile") && i + 1 < argc) profile = argv[++i];
    else if (!strcmp(argv[i], "--deny-probe") && i + 1 < argc) deny_probe = argv[++i];
    else if (!strcmp(argv[i], "--log") && i + 1 < argc) log_path = argv[++i];
    else if (!strcmp(argv[i], "--require-abi") && i + 1 < argc) {
      int wanted = atoi(argv[++i]);
      if (wanted > required_abi) required_abi = wanted;  // only ever raised
    }
    else { errno = 0; refuse("usage: koala-confine --profile FILE [--deny-probe PATH] -- PROGRAM ARGS..."); }
  }
  if (!profile || i >= argc) { errno = 0; refuse("usage: koala-confine --profile FILE [--deny-probe PATH] -- PROGRAM ARGS..."); }
  int log_fd = log_path ? open(log_path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0600) : -1;
  if (log_path && log_fd < 0) refuse("open the log");
  load_profile(profile);
  if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) < 0) refuse("PR_SET_NO_NEW_PRIVS");
  apply_landlock();
  self_check(deny_probe);
  if (unix_dir_count) {
    // The parent supervises connect(); the child is confined and runs the program.
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair) < 0) refuse("socketpair");
    pid_t parent = getpid();
    pid_t child = fork();
    if (child < 0) refuse("fork");
    if (child > 0) {
      close(pair[1]);
      int listener = receive_fd(pair[0]);
      close(pair[0]);
      if (listener < 0) { kill(child, SIGKILL); waitpid(child, NULL, 0); errno = 0; refuse("no notification listener from the child"); }
      if (log_fd >= 0) close(log_fd);
      supervise(child, listener);
    }
    close(pair[0]);
    if (prctl(PR_SET_PDEATHSIG, SIGKILL) < 0 || getppid() != parent) refuse("PR_SET_PDEATHSIG");
    int listener = apply_seccomp();
    send_fd(pair[1], listener);
    close(listener);
    close(pair[1]);
  } else {
    apply_seccomp();
  }
  int seccomp_mode = prctl(PR_GET_SECCOMP, 0, 0, 0, 0), nnp = prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0);
  if (seccomp_mode != 2) { errno = 0; refuse("self-check: Seccomp is not 2"); }
  if (log_fd >= 0) {
    dprintf(log_fd, "confined pid=%d program=%s landlock-abi=%d NoNewPrivs=%d Seccomp=%d syscalls=%d deny-setuid-modes=%d unix-connect-dirs=%d\n",
            getpid(), argv[i], landlock_abi, nnp, seccomp_mode, syscall_count, deny_setuid, unix_dir_count);
    close(log_fd);
  }
  execv(argv[i], &argv[i]);
  refuse("execv");
}
