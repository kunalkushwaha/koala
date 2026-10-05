/* S01B2B test fixture: a guest UDP responder. The guest busybox `nc` has no
 * UDP mode. Replies "udp-ok:" followed by each datagram it receives on
 * 0.0.0.0:PORT. Test-only; never part of a product image. */
#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: koala-udp-echo PORT\n");
        return 2;
    }
    int port = atoi(argv[1]);
    if (port < 1 || port > 65535) return 2;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) { perror("socket"); return 1; }
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_port = htons((unsigned short)port);
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(fd, (struct sockaddr *)&address, sizeof address) != 0) { perror("bind"); return 1; }
    char in[1024], out[1100];
    for (;;) {
        struct sockaddr_in peer;
        socklen_t length = sizeof peer;
        ssize_t count = recvfrom(fd, in, sizeof in, 0, (struct sockaddr *)&peer, &length);
        if (count < 0) continue;
        memcpy(out, "udp-ok:", 7);
        memcpy(out + 7, in, (size_t)count);
        sendto(fd, out, (size_t)count + 7, 0, (struct sockaddr *)&peer, length);
    }
}
