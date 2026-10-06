/* S01C3: a task-owned utun ("VPN") for the route monitor's evidence.
 *
 * Run as root by scripts/s01c3-session.sh only. Creates one utun, gives it a
 * point-to-point address and a split route for ROUTE_HOST, prints the
 * interface name, holds it for HOLD seconds, then exits. Closing the control
 * socket destroys the utun, and the kernel removes its routes with it.
 *
 * usage: s01c3-utun ROUTE_HOST HOLD_SECONDS
 */
#include <net/if_utun.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/socket.h>
#include <sys/sys_domain.h>
#include <sys/wait.h>
#include <unistd.h>

static int run(char *const argv[]) {
  pid_t pid = fork();
  if (pid == 0) {
    execv(argv[0], argv);
    _exit(127);
  }
  int status = 0;
  if (pid < 0 || waitpid(pid, &status, 0) != pid) return -1;
  return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

int main(int argc, char **argv) {
  if (argc != 3 || geteuid() != 0) {
    fprintf(stderr, "usage (as root): s01c3-utun ROUTE_HOST HOLD_SECONDS\n");
    return 64;
  }
  int hold = atoi(argv[2]);
  if (hold < 1 || hold > 120) return 64;

  int fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
  if (fd < 0) { perror("socket"); return 70; }
  struct ctl_info info;
  memset(&info, 0, sizeof(info));
  strlcpy(info.ctl_name, UTUN_CONTROL_NAME, sizeof(info.ctl_name));
  if (ioctl(fd, CTLIOCGINFO, &info) < 0) { perror("CTLIOCGINFO"); return 70; }
  struct sockaddr_ctl address;
  memset(&address, 0, sizeof(address));
  address.sc_len = sizeof(address);
  address.sc_family = AF_SYSTEM;
  address.ss_sysaddr = AF_SYS_CONTROL;
  address.sc_id = info.ctl_id;
  address.sc_unit = 0; /* the kernel picks the next free utun */
  if (connect(fd, (struct sockaddr *)&address, sizeof(address)) < 0) { perror("connect"); return 70; }
  char name[IFNAMSIZ];
  socklen_t length = sizeof(name);
  if (getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, name, &length) < 0) {
    perror("UTUN_OPT_IFNAME");
    return 70;
  }

  char *ifconfig[] = {"/sbin/ifconfig", name, "inet", "10.254.254.1", "10.254.254.2", "up", NULL};
  char *route[] = {"/sbin/route", "-q", "-n", "add", "-host", argv[1], "-interface", name, NULL};
  if (run(ifconfig) != 0 || run(route) != 0) {
    fprintf(stderr, "s01c3-utun: configuring %s failed\n", name);
    return 70;
  }
  printf("%s\n", name);
  fflush(stdout);
  sleep((unsigned)hold);
  close(fd);
  return 0;
}
