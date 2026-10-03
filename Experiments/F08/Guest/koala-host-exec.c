#define _GNU_SOURCE

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define SOCKET_PATH "/run/koala-host-exec.sock"
#define PROTOCOL_V2_MAGIC 0x4b4f4132U
#define PROTOCOL_V3_MAGIC 0x4b4f4133U
#define MAX_COMMAND (1024U * 1024U)
#define MAX_FIELD (64U * 1024U)
#define MAX_FIELDS 1024U
#define MAX_OUTPUT (2U * 1024U * 1024U)
#define MAX_RUNTIME_MS (300U * 1000U)

static volatile sig_atomic_t control_socket = -1;

static void forward_control_signal(int signal_number) {
  int fd = (int)control_socket;
  unsigned char value = (unsigned char)signal_number;
  if (fd >= 0) {
    ssize_t ignored = write(fd, &value, 1);
    (void)ignored;
  }
}

static int set_control_signal_handlers(void) {
  int signals[] = {SIGHUP, SIGINT, SIGQUIT, SIGTERM};
  struct sigaction action = {.sa_handler = forward_control_signal};
  sigemptyset(&action.sa_mask);
  for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
    if (sigaction(signals[i], &action, NULL) != 0) return -1;
  }
  return 0;
}

static int transfer(int from, int to, size_t count) {
  char buffer[16384];
  while (count > 0) {
    size_t wanted = count < sizeof(buffer) ? count : sizeof(buffer);
    ssize_t n = read(from, buffer, wanted);
    if (n == 0) return -1;
    if (n < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    size_t offset = 0;
    while (offset < (size_t)n) {
      ssize_t written = write(to, buffer + offset, (size_t)n - offset);
      if (written < 0) {
        if (errno == EINTR) continue;
        return -1;
      }
      offset += (size_t)written;
    }
    count -= (size_t)n;
  }
  return 0;
}

static int read_exact(int fd, void *buffer, size_t count) {
  size_t offset = 0;
  while (offset < count) {
    ssize_t n = read(fd, (char *)buffer + offset, count - offset);
    if (n == 0) return -1;
    if (n < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    offset += (size_t)n;
  }
  return 0;
}

static int write_exact(int fd, const void *buffer, size_t count) {
  size_t offset = 0;
  while (offset < count) {
    ssize_t n = write(fd, (const char *)buffer + offset, count - offset);
    if (n < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    offset += (size_t)n;
  }
  return 0;
}

static char **read_structured_command(int client, uint32_t count, uint32_t *populated_out) {
  if (count < 7 || count > MAX_FIELDS) return NULL;
  char **command = calloc((size_t)count + 3, sizeof(char *));
  if (command == NULL) return NULL;
  command[0] = "/usr/local/sbin/koala-exec-status";
  command[1] = "run";
  size_t total = 0;
  uint32_t populated = 0;
  for (; populated < count; populated++) {
    uint32_t encoded_length;
    if (read_exact(client, &encoded_length, sizeof(encoded_length)) != 0) break;
    uint32_t length = ntohl(encoded_length);
    if (length == 0 || length > MAX_FIELD || total > MAX_COMMAND - length) break;
    command[populated + 2] = calloc((size_t)length + 1, 1);
    if (command[populated + 2] == NULL ||
        read_exact(client, command[populated + 2], length) != 0) {
      if (command[populated + 2] != NULL) populated++;
      break;
    }
    total += length;
  }
  *populated_out = populated;
  if (populated == count) return command;
  for (uint32_t i = 0; i < populated; i++) free(command[i + 2]);
  free(command);
  return NULL;
}

static void free_structured_command(char **command, uint32_t populated) {
  if (command == NULL) return;
  for (uint32_t i = 0; i < populated; i++) free(command[i + 2]);
  free(command);
}

static int send_standard_fds(int socket_fd) {
  char marker = 'F';
  struct iovec iov = {.iov_base = &marker, .iov_len = 1};
  union {
    struct cmsghdr align;
    char bytes[CMSG_SPACE(3 * sizeof(int))];
  } control = {0};
  struct msghdr message = {0};
  message.msg_iov = &iov;
  message.msg_iovlen = 1;
  message.msg_control = control.bytes;
  message.msg_controllen = sizeof(control.bytes);
  struct cmsghdr *header = CMSG_FIRSTHDR(&message);
  header->cmsg_level = SOL_SOCKET;
  header->cmsg_type = SCM_RIGHTS;
  header->cmsg_len = CMSG_LEN(3 * sizeof(int));
  int descriptors[3] = {STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO};
  memcpy(CMSG_DATA(header), descriptors, sizeof(descriptors));
  return sendmsg(socket_fd, &message, MSG_NOSIGNAL) == 1 ? 0 : -1;
}

static int receive_standard_fds(int socket_fd, int descriptors[3]) {
  char marker = 0;
  struct iovec iov = {.iov_base = &marker, .iov_len = 1};
  union {
    struct cmsghdr align;
    char bytes[CMSG_SPACE(3 * sizeof(int))];
  } control = {0};
  struct msghdr message = {0};
  message.msg_iov = &iov;
  message.msg_iovlen = 1;
  message.msg_control = control.bytes;
  message.msg_controllen = sizeof(control.bytes);
  ssize_t received;
  do { received = recvmsg(socket_fd, &message, MSG_CMSG_CLOEXEC); }
  while (received < 0 && errno == EINTR);
  if (received != 1 || marker != 'F' || (message.msg_flags & (MSG_CTRUNC | MSG_TRUNC))) return -1;
  struct cmsghdr *header = CMSG_FIRSTHDR(&message);
  if (header == NULL || header->cmsg_level != SOL_SOCKET ||
      header->cmsg_type != SCM_RIGHTS || header->cmsg_len != CMSG_LEN(3 * sizeof(int)) ||
      CMSG_NXTHDR(&message, header) != NULL) return -1;
  memcpy(descriptors, CMSG_DATA(header), 3 * sizeof(int));
  return 0;
}

static int validate_standard_fds(const int descriptors[3], int terminal) {
  for (int i = 0; i < 3; i++) {
    struct stat info;
    if (fstat(descriptors[i], &info) != 0 || S_ISREG(info.st_mode) ||
        S_ISDIR(info.st_mode)) return -1;
  }
  if (terminal && (!isatty(descriptors[0]) || !isatty(descriptors[1]))) return -1;
  return 0;
}

static int command_status(int status) {
  if (WIFEXITED(status)) return WEXITSTATUS(status);
  if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
  return 125;
}

static int execute_and_respond(int client, char *const command[]) {
  char stdout_path[] = "/run/koala-host-exec.stdout.XXXXXX";
  char stderr_path[] = "/run/koala-host-exec.stderr.XXXXXX";
  int stdout_fd = mkstemp(stdout_path);
  int stderr_fd = mkstemp(stderr_path);
  if (stdout_fd < 0 || stderr_fd < 0) {
    if (stdout_fd >= 0) close(stdout_fd);
    if (stderr_fd >= 0) close(stderr_fd);
    return 1;
  }
  unlink(stdout_path);
  unlink(stderr_path);

  pid_t pid = fork();
  if (pid == 0) {
    (void)setpgid(0, 0);
    if (dup2(stdout_fd, STDOUT_FILENO) < 0 || dup2(stderr_fd, STDERR_FILENO) < 0) _exit(126);
    close(stdout_fd);
    close(stderr_fd);
    execv(command[0], command);
    _exit(127);
  }
  if (pid < 0) {
    close(stdout_fd);
    close(stderr_fd);
    return 1;
  }
  (void)setpgid(pid, pid);

  int wait_status = 0;
  int forced_status = 0;
  unsigned int elapsed_ms = 0;
  for (;;) {
    pid_t waited = waitpid(pid, &wait_status, WNOHANG);
    if (waited == pid) break;
    if (waited < 0 && errno != EINTR) {
      close(stdout_fd);
      close(stderr_fd);
      return 1;
    }
    struct stat stdout_info;
    struct stat stderr_info;
    if (fstat(stdout_fd, &stdout_info) != 0 || fstat(stderr_fd, &stderr_info) != 0) {
      (void)kill(-pid, SIGKILL);
      (void)waitpid(pid, &wait_status, 0);
      close(stdout_fd);
      close(stderr_fd);
      return 1;
    }
    if (stdout_info.st_size > MAX_OUTPUT || stderr_info.st_size > MAX_OUTPUT) forced_status = 125;
    else if (elapsed_ms >= MAX_RUNTIME_MS) forced_status = 124;
    if (forced_status != 0) {
      (void)kill(-pid, SIGKILL);
      while (waitpid(pid, &wait_status, 0) < 0 && errno == EINTR) {}
      break;
    }
    usleep(10000);
    elapsed_ms += 10;
  }

  off_t stdout_size = lseek(stdout_fd, 0, SEEK_END);
  off_t stderr_size = lseek(stderr_fd, 0, SEEK_END);
  if (stdout_size > MAX_OUTPUT) stdout_size = MAX_OUTPUT;
  if (stderr_size > MAX_OUTPUT) stderr_size = MAX_OUTPUT;
  if (stdout_size < 0 || stderr_size < 0 || lseek(stdout_fd, 0, SEEK_SET) < 0 ||
      lseek(stderr_fd, 0, SEEK_SET) < 0) {
    close(stdout_fd);
    close(stderr_fd);
    return 1;
  }
  uint32_t header[3] = {
      htonl((uint32_t)(forced_status != 0 ? forced_status : command_status(wait_status))),
      htonl((uint32_t)stdout_size), htonl((uint32_t)stderr_size)};
  int result = write_exact(client, header, sizeof(header));
  if (result == 0) result = transfer(stdout_fd, client, (size_t)stdout_size);
  if (result == 0) result = transfer(stderr_fd, client, (size_t)stderr_size);
  close(stdout_fd);
  close(stderr_fd);
  return result == 0 ? 0 : 1;
}

static int handle_v2(int client) {
  uint32_t encoded_count;
  if (read_exact(client, &encoded_count, sizeof(encoded_count)) != 0) return 1;
  uint32_t count = ntohl(encoded_count);
  uint32_t populated = 0;
  char **command = read_structured_command(client, count, &populated);
  int result = command == NULL ? 1 : execute_and_respond(client, command);
  free_structured_command(command, populated);
  return result;
}

static int execute_streamed(int client, char *const command[], int descriptors[3]) {
  pid_t pid = fork();
  if (pid == 0) {
    (void)setpgid(0, 0);
    if (dup2(descriptors[0], STDIN_FILENO) < 0 ||
        dup2(descriptors[1], STDOUT_FILENO) < 0 ||
        dup2(descriptors[2], STDERR_FILENO) < 0) _exit(126);
    for (int i = 0; i < 3; i++) {
      if (descriptors[i] > STDERR_FILENO) close(descriptors[i]);
    }
    close(client);
    execv(command[0], command);
    _exit(127);
  }
  for (int i = 0; i < 3; i++) close(descriptors[i]);
  if (pid < 0) return 1;
  (void)setpgid(pid, pid);

  int wait_status = 0;
  for (;;) {
    pid_t waited = waitpid(pid, &wait_status, WNOHANG);
    if (waited == pid) break;
    if (waited < 0 && errno != EINTR) return 1;
    struct pollfd poll_descriptor = {.fd = client, .events = POLLIN | POLLHUP};
    int polled;
    do { polled = poll(&poll_descriptor, 1, 50); }
    while (polled < 0 && errno == EINTR);
    if (polled < 0) return 1;
    if (polled > 0 && (poll_descriptor.revents & POLLIN)) {
      unsigned char requested;
      ssize_t count = read(client, &requested, 1);
      if (count == 1 && (requested == SIGHUP || requested == SIGINT ||
                         requested == SIGQUIT || requested == SIGTERM)) {
        (void)kill(pid, requested);
      } else if (count <= 0) {
        (void)kill(pid, SIGTERM);
      }
    }
    if (polled > 0 && (poll_descriptor.revents & (POLLHUP | POLLERR | POLLNVAL))) {
      (void)kill(pid, SIGTERM);
    }
  }
  uint32_t status = htonl((uint32_t)command_status(wait_status));
  return write_exact(client, &status, sizeof(status)) == 0 ? 0 : 1;
}

static int handle_v3(int client) {
  uint32_t encoded[2];
  if (read_exact(client, encoded, sizeof(encoded)) != 0) return 1;
  uint32_t count = ntohl(encoded[0]);
  uint32_t terminal = ntohl(encoded[1]);
  if (terminal > 1) return 1;
  uint32_t populated = 0;
  char **command = read_structured_command(client, count, &populated);
  if (command == NULL) return 1;
  int descriptors[3] = {-1, -1, -1};
  int result = receive_standard_fds(client, descriptors);
  if (result == 0) result = validate_standard_fds(descriptors, (int)terminal);
  if (result == 0) result = execute_streamed(client, command, descriptors);
  else for (int i = 0; i < 3; i++) if (descriptors[i] >= 0) close(descriptors[i]);
  free_structured_command(command, populated);
  return result;
}

static int handle_legacy(int client, uint32_t encoded_length) {
  uint32_t length = ntohl(encoded_length);
  if (length == 0 || length > MAX_COMMAND) return 1;
  char *text = calloc((size_t)length + 1, 1);
  if (text == NULL || read_exact(client, text, length) != 0) {
    free(text);
    return 1;
  }
  char *command[] = {"/bin/bash", "-lc", text, NULL};
  int result = execute_and_respond(client, command);
  free(text);
  return result;
}

static int handle_connection(int client) {
  uint32_t first;
  if (read_exact(client, &first, sizeof(first)) != 0) return 1;
  uint32_t magic = ntohl(first);
  if (magic == PROTOCOL_V3_MAGIC) return handle_v3(client);
  return magic == PROTOCOL_V2_MAGIC ? handle_v2(client) : handle_legacy(client, first);
}

static int run_server(void) {
  int listener = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (listener < 0) return 1;
  struct sockaddr_un address = {.sun_family = AF_UNIX};
  if (strlen(SOCKET_PATH) >= sizeof(address.sun_path)) return 1;
  strcpy(address.sun_path, SOCKET_PATH);
  unlink(SOCKET_PATH);
  if (bind(listener, (struct sockaddr *)&address, sizeof(address)) != 0 ||
      chmod(SOCKET_PATH, 0600) != 0 || listen(listener, 16) != 0) {
    perror("koala-host-exec: listen");
    return 1;
  }
  struct sigaction action = {.sa_handler = SIG_IGN, .sa_flags = SA_NOCLDWAIT};
  sigemptyset(&action.sa_mask);
  sigaction(SIGCHLD, &action, NULL);
  for (;;) {
    int client = accept(listener, NULL, NULL);
    if (client < 0) {
      if (errno == EINTR) continue;
      return 1;
    }
    pid_t pid = fork();
    if (pid == 0) {
      signal(SIGCHLD, SIG_DFL);
      close(listener);
      int result = handle_connection(client);
      close(client);
      _exit(result);
    }
    close(client);
    if (pid < 0) return 1;
  }
}

static int connect_socket(void) {
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (fd < 0) return -1;
  struct sockaddr_un address = {.sun_family = AF_UNIX};
  strcpy(address.sun_path, SOCKET_PATH);
  if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
    perror("koala-host-exec: connect");
    close(fd);
    return -1;
  }
  return fd;
}

static int read_response(int fd) {
  uint32_t header[3];
  if (read_exact(fd, header, sizeof(header)) != 0) return 70;
  int status = (int)ntohl(header[0]);
  size_t stdout_size = ntohl(header[1]);
  size_t stderr_size = ntohl(header[2]);
  if (stdout_size > MAX_OUTPUT || stderr_size > MAX_OUTPUT ||
      transfer(fd, STDOUT_FILENO, stdout_size) != 0 ||
      transfer(fd, STDERR_FILENO, stderr_size) != 0) return 70;
  return status > 255 ? 125 : status;
}

static int run_client(const char *text) {
  size_t length = strlen(text);
  if (length == 0 || length > MAX_COMMAND) return 64;
  int fd = connect_socket();
  if (fd < 0) return 69;
  uint32_t encoded_length = htonl((uint32_t)length);
  if (write_exact(fd, &encoded_length, sizeof(encoded_length)) != 0 ||
      write_exact(fd, text, length) != 0) {
    close(fd);
    return 70;
  }
  int result = read_response(fd);
  close(fd);
  return result;
}

static int run_client_v2(int argc, char **argv) {
  if (argc < 9 || (unsigned int)(argc - 2) > MAX_FIELDS) return 64;
  int fd = connect_socket();
  if (fd < 0) return 69;
  uint32_t header[2] = {htonl(PROTOCOL_V2_MAGIC), htonl((uint32_t)(argc - 2))};
  if (write_exact(fd, header, sizeof(header)) != 0) {
    close(fd);
    return 70;
  }
  size_t total = 0;
  for (int i = 2; i < argc; i++) {
    size_t length = strlen(argv[i]);
    if (length == 0 || length > MAX_FIELD || total > MAX_COMMAND - length) {
      close(fd);
      return 64;
    }
    uint32_t encoded_length = htonl((uint32_t)length);
    if (write_exact(fd, &encoded_length, sizeof(encoded_length)) != 0 ||
        write_exact(fd, argv[i], length) != 0) {
      close(fd);
      return 70;
    }
    total += length;
  }
  int result = read_response(fd);
  close(fd);
  return result;
}

static int write_structured_fields(int fd, int argc, char **argv, int first_field) {
  size_t total = 0;
  for (int i = first_field; i < argc; i++) {
    size_t length = strlen(argv[i]);
    if (length == 0 || length > MAX_FIELD || total > MAX_COMMAND - length) return -1;
    uint32_t encoded_length = htonl((uint32_t)length);
    if (write_exact(fd, &encoded_length, sizeof(encoded_length)) != 0 ||
        write_exact(fd, argv[i], length) != 0) return -1;
    total += length;
  }
  return 0;
}

static int run_client_v3(int argc, char **argv) {
  if (argc < 10 || (unsigned int)(argc - 3) > MAX_FIELDS ||
      (strcmp(argv[2], "0") != 0 && strcmp(argv[2], "1") != 0)) return 64;
  int fd = connect_socket();
  if (fd < 0) return 69;
  uint32_t header[3] = {
      htonl(PROTOCOL_V3_MAGIC), htonl((uint32_t)(argc - 3)),
      htonl((uint32_t)(argv[2][0] - '0'))};
  if (write_exact(fd, header, sizeof(header)) != 0 ||
      write_structured_fields(fd, argc, argv, 3) != 0 ||
      send_standard_fds(fd) != 0 || set_control_signal_handlers() != 0) {
    close(fd);
    return 70;
  }
  control_socket = (sig_atomic_t)fd;
  uint32_t encoded_status;
  int result = read_exact(fd, &encoded_status, sizeof(encoded_status)) == 0
      ? (int)ntohl(encoded_status) : 70;
  control_socket = -1;
  close(fd);
  return result > 255 ? 125 : result;
}

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "server") == 0) return run_server();
  if (argc == 3 && strcmp(argv[1], "client") == 0) return run_client(argv[2]);
  if (argc >= 9 && strcmp(argv[1], "client-v2") == 0) return run_client_v2(argc, argv);
  if (argc >= 10 && strcmp(argv[1], "client-v3") == 0) return run_client_v3(argc, argv);
  fputs("usage: koala-host-exec server | client COMMAND | client-v2 ID UID GID CWD ENV_COUNT ARG_COUNT [ENV...] ARGV... | client-v3 TERMINAL ID UID GID CWD ENV_COUNT ARG_COUNT [ENV...] ARGV...\n", stderr);
  return 64;
}
