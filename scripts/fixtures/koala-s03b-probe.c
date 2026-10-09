/* S03B test fixture, run inside a lean guest. Test-only; never part of a
 * product image. It holds no secret: the broker credential never enters the
 * guest, which is what the task proves.
 *
 *   send IP PORT REQUEST_FILE      raw request bytes; prints "status=N" then
 *                                  the body, or "connect=ERRNO" / "io=..."
 *   capture IFACE PCAP STOP_FILE   every frame on IFACE (AF_PACKET) into a
 *                                  pcap file until STOP_FILE exists
 */
#include <arpa/inet.h>
#include <errno.h>
#include <linux/if_packet.h>
#include <net/ethernet.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define MAX_RESPONSE (256 * 1024)

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec / 1e9;
}

static int send_request(const char *ip, const char *port, const char *path) {
    static char request[128 * 1024];
    FILE *file = fopen(path, "rb");
    if (!file) { perror("request file"); return 2; }
    size_t length = fread(request, 1, sizeof request, file);
    fclose(file);

    double started = now();
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in address;
    memset(&address, 0, sizeof address);
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)atoi(port));
    if (inet_pton(AF_INET, ip, &address.sin_addr) != 1) { fprintf(stderr, "bad ip\n"); return 2; }
    struct timeval timeout = {20, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
    if (connect(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        printf("connect=%s ms=%d\n", strerror(errno), (int)((now() - started) * 1000));
        return 0;
    }
    size_t sent = 0;
    while (sent < length) {
        ssize_t n = write(fd, request + sent, length - sent);
        if (n <= 0) break;
        sent += (size_t)n;
    }
    static char response[MAX_RESPONSE + 1];
    size_t got = 0;
    int error = 0;
    while (got < MAX_RESPONSE) {
        ssize_t n = read(fd, response + got, MAX_RESPONSE - got);
        if (n < 0) { error = errno; break; }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(fd);
    response[got] = 0;
    int ms = (int)((now() - started) * 1000);
    int status = 0;
    if (got > 12 && strncmp(response, "HTTP/1.1 ", 9) == 0) status = atoi(response + 9);
    if (status == 0) {
        printf("io=%s bytes=%zu ms=%d\n", error ? strerror(error) : "closed", got, ms);
        return 0;
    }
    char *body = strstr(response, "\r\n\r\n");
    printf("status=%d ms=%d\n%s\n", status, ms, body ? body + 4 : "");
    return 0;
}

struct pcap_header { uint32_t magic; uint16_t major, minor; int32_t zone; uint32_t sigfigs, snaplen, network; };
struct pcap_record { uint32_t sec, usec, captured, original; };

static int capture(const char *iface, const char *path, const char *stop) {
    int fd = socket(AF_PACKET, SOCK_RAW, htons(ETH_P_ALL));
    if (fd < 0) { perror("AF_PACKET"); return 1; }
    struct sockaddr_ll link;
    memset(&link, 0, sizeof link);
    link.sll_family = AF_PACKET;
    link.sll_protocol = htons(ETH_P_ALL);
    link.sll_ifindex = (int)if_nametoindex(iface);
    if (link.sll_ifindex == 0 || bind(fd, (struct sockaddr *)&link, sizeof link) != 0) { perror("bind"); return 1; }
    FILE *out = fopen(path, "wb");
    if (!out) { perror("pcap"); return 1; }
    struct pcap_header header = {0xa1b2c3d4, 2, 4, 0, 0, 65535, 1};
    fwrite(&header, sizeof header, 1, out);
    fflush(out);
    printf("capturing %s\n", iface);
    fflush(stdout);
    static unsigned char frame[65536];
    unsigned long frames = 0;
    struct stat info;
    while (stat(stop, &info) != 0) {
        struct pollfd entry = {fd, POLLIN, 0};
        if (poll(&entry, 1, 200) <= 0) continue;
        ssize_t n = recv(fd, frame, sizeof frame, 0);
        if (n <= 0) continue;
        struct timeval t;
        gettimeofday(&t, NULL);
        struct pcap_record record = {(uint32_t)t.tv_sec, (uint32_t)t.tv_usec, (uint32_t)n, (uint32_t)n};
        fwrite(&record, sizeof record, 1, out);
        fwrite(frame, 1, (size_t)n, out);
        fflush(out);
        frames++;
    }
    fclose(out);
    printf("frames=%lu\n", frames);
    return 0;
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOFBF, 1 << 16);
    if (argc == 5 && strcmp(argv[1], "send") == 0) return send_request(argv[2], argv[3], argv[4]);
    if (argc == 5 && strcmp(argv[1], "capture") == 0) return capture(argv[2], argv[3], argv[4]);
    fprintf(stderr, "usage: send IP PORT REQUEST_FILE | capture IFACE PCAP STOP_FILE\n");
    return 2;
}
