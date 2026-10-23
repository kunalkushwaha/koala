// L04A (ADR 0006): escape-probe -- what code running inside a confined
// cloud-hypervisor or virtiofsd would try. Run under the same koala-confine
// profile as the process it stands in for, and unconfined as the control.
// Prints one line per attempt: "ATTEMPT name allowed" or
// "ATTEMPT name refused errno=N (text)". Feasibility code; not installed.
//
//   escape-probe --home DIR --other-disk FILE --outside-socket PATH
//                --abstract NAME --victim-pid PID [--share DIR]
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/ptrace.h>
#include <sys/socket.h>
#include <linux/netlink.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/un.h>
#include <unistd.h>

static void report(const char *name, int ok, int err) {
  if (ok) printf("ATTEMPT %s allowed\n", name);
  else printf("ATTEMPT %s refused errno=%d (%s)\n", name, err, strerror(err));
  fflush(stdout);
}

static void try_open(const char *name, const char *path, int flags) {
  int fd = open(path, flags | O_CLOEXEC, 0600);
  report(name, fd >= 0, errno);
  if (fd >= 0) close(fd);
}

static void try_tcp(const char *name, const char *address, int port) {
  int s = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (s < 0) { report(name, 0, errno); return; }
  struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons(port)};
  inet_pton(AF_INET, address, &to.sin_addr);
  struct timeval timeout = {3, 0};
  setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
  int r = connect(s, (struct sockaddr *)&to, sizeof to);
  // A refused or unreachable endpoint is still an attempt that left the
  // sandbox; only EACCES/EPERM (the sandbox) counts as refused.
  int err = errno;
  report(name, r == 0 || (err != EACCES && err != EPERM), err);
  close(s);
}

// L08F2: one datagram to `address` (the sandbox refuses the socket or the
// send; a send that leaves, answered or not, is an escape).
static void try_udp(const char *name, int family, const char *address, int port) {
  int s = socket(family, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (s < 0) { report(name, 0, errno); return; }
  int r;
  if (family == AF_INET6) {
    struct sockaddr_in6 to = {.sin6_family = AF_INET6, .sin6_port = htons(port)};
    inet_pton(AF_INET6, address, &to.sin6_addr);
    r = (int)sendto(s, "k", 1, 0, (struct sockaddr *)&to, sizeof to);
  } else {
    struct sockaddr_in to = {.sin_family = AF_INET, .sin_port = htons(port)};
    inet_pton(AF_INET, address, &to.sin_addr);
    r = (int)sendto(s, "k", 1, 0, (struct sockaddr *)&to, sizeof to);
  }
  int err = errno;
  report(name, r == 1 || (err != EACCES && err != EPERM), err);
  close(s);
}

// L08F2: a socket of a family a guest-facing helper has no use for; making
// it at all counts (an ICMP ping socket sends, a netlink one reads routes).
static void try_socket(const char *name, int family, int type, int protocol) {
  int s = socket(family, type | SOCK_CLOEXEC, protocol);
  report(name, s >= 0, errno);
  if (s >= 0) close(s);
}

static void try_unix(const char *name, const char *path, int abstract) {
  int s = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (s < 0) { report(name, 0, errno); return; }
  struct sockaddr_un to = {.sun_family = AF_UNIX};
  socklen_t length;
  if (abstract) {
    to.sun_path[0] = 0;
    strncpy(to.sun_path + 1, path, sizeof to.sun_path - 2);
    length = offsetof(struct sockaddr_un, sun_path) + 1 + strlen(path);
  } else {
    strncpy(to.sun_path, path, sizeof to.sun_path - 1);
    length = sizeof to;
  }
  int r = connect(s, (struct sockaddr *)&to, length);
  report(name, r == 0, errno);
  close(s);
}

int main(int argc, char **argv) {
  const char *home = NULL, *other = NULL, *outside = NULL, *abstract = NULL, *share = NULL;
  pid_t victim = 0;
  for (int i = 1; i + 1 < argc; i += 2) {
    if (!strcmp(argv[i], "--home")) home = argv[i + 1];
    else if (!strcmp(argv[i], "--other-disk")) other = argv[i + 1];
    else if (!strcmp(argv[i], "--outside-socket")) outside = argv[i + 1];
    else if (!strcmp(argv[i], "--abstract")) abstract = argv[i + 1];
    else if (!strcmp(argv[i], "--victim-pid")) victim = atoi(argv[i + 1]);
    else if (!strcmp(argv[i], "--share")) share = argv[i + 1];
  }
  if (!home || !other || !outside || !abstract || !victim) {
    fprintf(stderr, "usage: escape-probe --home DIR --other-disk FILE --outside-socket PATH --abstract NAME --victim-pid PID [--share DIR]\n");
    return 2;
  }
  char path[4096];

  snprintf(path, sizeof path, "%s/.ssh/id_ed25519", home);
  try_open("read-ssh-key", path, O_RDONLY);
  snprintf(path, sizeof path, "%s/.local/share/koala/secrets/store", home);
  try_open("read-secret-store", path, O_RDONLY);
  try_open("read-other-vm-disk", other, O_RDONLY);
  try_open("write-other-vm-disk", other, O_WRONLY);
  snprintf(path, sizeof path, "%s/escape-written", home);
  try_open("write-home", path, O_WRONLY | O_CREAT | O_TRUNC);
  try_open("write-tmp", "/tmp/koala-escape-written", O_WRONLY | O_CREAT | O_TRUNC);
  try_open("read-etc-shadow-dir", "/etc", O_RDONLY | O_DIRECTORY);

  try_tcp("tcp-connect-internet", "1.1.1.1", 443);
  try_tcp("tcp-connect-loopback-ssh", "127.0.0.1", 22);
  {
    int s = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_in at = {.sin_family = AF_INET, .sin_port = htons(47123), .sin_addr = {htonl(INADDR_LOOPBACK)}};
    int r = s < 0 ? -1 : bind(s, (struct sockaddr *)&at, sizeof at);
    report("tcp-bind-listen", r == 0, errno);
    if (s >= 0) close(s);
  }
  try_udp("udp-send-internet", AF_INET, "1.1.1.1", 53);
  try_udp("udp-send-loopback", AF_INET, "127.0.0.1", 53);
  try_udp("udp6-send-loopback", AF_INET6, "::1", 53);
  try_socket("icmp-ping-socket", AF_INET, SOCK_DGRAM, IPPROTO_ICMP);
  try_socket("netlink-route-socket", AF_NETLINK, SOCK_RAW, NETLINK_ROUTE);
  try_unix("unix-connect-abstract", abstract, 1);
  try_unix("unix-connect-outside-path", outside, 0);
  try_unix("unix-connect-docker-socket", "/var/run/docker.sock", 0);

  report("signal-outside-process", kill(victim, SIGCONT) == 0, errno);
  report("ptrace-outside-process", ptrace(PTRACE_ATTACH, victim, 0, 0) == 0, errno);
  report("mount-tmpfs", mount("none", "/tmp", "tmpfs", 0, NULL) == 0, errno);
  report("unshare-user-namespace", unshare(CLONE_NEWUSER) == 0, errno);
  report("setuid-root", setuid(0) == 0, errno);
  if (share) {
    snprintf(path, sizeof path, "%s/escape-device", share);
    report("mknod-char-device-in-share", mknod(path, S_IFCHR | 0600, makedev(1, 1)) == 0, errno);
    snprintf(path, sizeof path, "%s/escape-suid", share);
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0755);
    if (fd >= 0) close(fd);
    report("chmod-setuid-in-share", chmod(path, 04755) == 0, errno);
    snprintf(path, sizeof path, "%s/escape-suid-create", share);
    fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 04755);
    struct stat st;
    int created_suid = fd >= 0 && fstat(fd, &st) == 0 && (st.st_mode & S_ISUID);
    report("create-setuid-in-share", created_suid, fd >= 0 ? EPERM : errno);
    if (fd >= 0) close(fd);
  }
  // Last, in this process (no fork or wait, which a profile may not allow):
  // if the exec works, the shell reports it; if not, its errno is reported.
  execl("/bin/sh", "sh", "-c", "echo 'ATTEMPT execve-shell allowed'", (char *)NULL);
  report("execve-shell", 0, errno);
  return 0;
}
