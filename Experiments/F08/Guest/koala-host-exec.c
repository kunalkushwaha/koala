#define _GNU_SOURCE

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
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
#define MAX_COMMAND (1024U * 1024U)
#define MAX_FIELD (64U * 1024U)
#define MAX_FIELDS 1024U
#define MAX_OUTPUT (2U * 1024U * 1024U)
#define MAX_RUNTIME_MS (300U * 1000U)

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
  if (count < 7 || count > MAX_FIELDS) return 1;
  char **command = calloc((size_t)count + 3, sizeof(char *));
  if (command == NULL) return 1;
  command[0] = "/usr/local/sbin/koala-exec-status";
  command[1] = "run";
  size_t total = 0;
  uint32_t populated = 0;
  int invalid = 0;
  for (; populated < count; populated++) {
    uint32_t encoded_length;
    if (read_exact(client, &encoded_length, sizeof(encoded_length)) != 0) { invalid = 1; break; }
    uint32_t length = ntohl(encoded_length);
    if (length == 0 || length > MAX_FIELD || total > MAX_COMMAND - length) {
      invalid = 1;
      break;
    }
    command[populated + 2] = calloc((size_t)length + 1, 1);
    if (command[populated + 2] == NULL ||
        read_exact(client, command[populated + 2], length) != 0) {
      invalid = 1;
      if (command[populated + 2] != NULL) populated++;
      break;
    }
    total += length;
  }
  int result = invalid ? 1 : execute_and_respond(client, command);
  for (uint32_t i = 0; i < populated; i++) free(command[i + 2]);
  free(command);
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
  return ntohl(first) == PROTOCOL_V2_MAGIC ? handle_v2(client) : handle_legacy(client, first);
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

int main(int argc, char **argv) {
  if (argc == 2 && strcmp(argv[1], "server") == 0) return run_server();
  if (argc == 3 && strcmp(argv[1], "client") == 0) return run_client(argv[2]);
  if (argc >= 9 && strcmp(argv[1], "client-v2") == 0) return run_client_v2(argc, argv);
  fputs("usage: koala-host-exec server | client COMMAND | client-v2 ID UID GID CWD ENV_COUNT ARG_COUNT [ENV...] ARGV...\n", stderr);
  return 64;
}
