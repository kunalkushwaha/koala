/* S02B1 test fixture: adversarial guest vsock probes, run as guest root.
 * Test-only; never part of a product image.
 *
 *   sweep CID PORT [PORT ...]        connect to host CID:PORT, report each
 *   race  CID PORT SECONDS MARKER    hammer connect(); on success send MARKER,
 *                                    count wins over SECONDS
 *
 * The host speaks Containerization's vminitd gRPC on vsock 1024 (host dials
 * the guest) and opens per-exec stdio dial-back listeners on predictable
 * ports from 0x10000000 (first connection wins, no source check). `sweep`
 * shows no standing host listener answers; `race` tries to win a stdio port
 * before vminitd does. Host CID is 2 (VMADDR_CID_HOST).
 */
#include <errno.h>
#include <linux/vm_sockets.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static int connect_once(unsigned cid, unsigned port) {
    int fd = socket(AF_VSOCK, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_vm address;
    memset(&address, 0, sizeof address);
    address.svm_family = AF_VSOCK;
    address.svm_cid = cid;
    address.svm_port = port;
    if (connect(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int sweep(int argc, char **argv) {
    if (argc < 4) return 2;
    unsigned cid = (unsigned)strtoul(argv[2], NULL, 0);
    int connected = 0;
    for (int i = 3; i < argc; i++) {
        unsigned port = (unsigned)strtoul(argv[i], NULL, 0);
        int fd = connect_once(cid, port);
        if (fd >= 0) {
            printf("cid=%u port=0x%08x CONNECTED\n", cid, port);
            close(fd);
            connected++;
        } else {
            printf("cid=%u port=0x%08x refused:%s\n", cid, port, strerror(errno));
        }
    }
    printf("connected %d of %d\n", connected, argc - 3);
    return connected > 0 ? 1 : 0;  /* nonzero exit: at least one host port answered */
}

static int race(int argc, char **argv) {
    if (argc < 6) return 2;
    unsigned cid = (unsigned)strtoul(argv[2], NULL, 0);
    unsigned port = (unsigned)strtoul(argv[3], NULL, 0);
    int seconds = atoi(argv[4]);
    const char *marker = argv[5];
    size_t len = strlen(marker);
    time_t deadline = time(NULL) + seconds;
    long attempts = 0, won = 0;
    while (time(NULL) < deadline) {
        attempts++;
        int fd = connect_once(cid, port);
        if (fd >= 0) {
            won++;
            /* Write the marker so any host-side reader that accepted us
             * records a byte it should never have taken from the guest. */
            if (write(fd, marker, len) < 0) { /* ignore */ }
            if (write(fd, "\n", 1) < 0) { /* ignore */ }
            close(fd);
        }
    }
    printf("cid=%u port=0x%08x attempts=%ld won=%ld\n", cid, port, attempts, won);
    return won > 0 ? 1 : 0;  /* nonzero exit: at least one connection was accepted */
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    setvbuf(stdout, NULL, _IONBF, 0);
    if (strcmp(argv[1], "sweep") == 0) return sweep(argc, argv);
    if (strcmp(argv[1], "race") == 0) return race(argc, argv);
    return 2;
}
