// L08C4: connects to each PATH in turn from one process, with the whole
// sockaddr_un as the length (as C programs do), printing "PATH errno=N"
// (0 when connected). Under koala-confine's supervised connects, a refusal
// must not turn the next connects into EFAULT. Test code; not installed.
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

int main(int argc, char **argv) {
  for (int i = 1; i < argc; i++) {
    int s = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_un to = {.sun_family = AF_UNIX};
    strncpy(to.sun_path, argv[i], sizeof to.sun_path - 1);
    int r = connect(s, (struct sockaddr *)&to, sizeof to);
    printf("%s errno=%d\n", argv[i], r == 0 ? 0 : errno);
    fflush(stdout);
    close(s);
  }
  return 0;
}
