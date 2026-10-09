/* S01C2 test fixture: adversarial guest network probes, run as guest root.
 * Test-only; never part of a product image.
 *
 *   udp DST PORT MARKER [DST PORT MARKER ...]   one socket, many destinations
 *   raw-udp SRCMAC SRCIP DST PORT MARKER [frag] AF_PACKET IPv4/UDP frame
 *   raw-udp6 DST6 PORT MARKER                   AF_PACKET IPv6/UDP frame
 *   arp-claim IP                                gratuitous ARP for IP
 *   dns-flood SERVER COUNT                      rapid A queries; prints answers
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
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

static const uint8_t gateway_mac[6] = {0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xdd};
static const uint8_t guest_mac[6] = {0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee};

static int fail(const char *what) {
    perror(what);
    return 1;
}

static uint16_t checksum(const uint8_t *data, size_t length) {
    uint32_t sum = 0;
    for (size_t i = 0; i + 1 < length; i += 2) sum += (uint32_t)(data[i] << 8 | data[i + 1]);
    if (length & 1) sum += (uint32_t)(data[length - 1] << 8);
    while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
    return (uint16_t)~sum;
}

static int parse_mac(const char *text, uint8_t mac[6]) {
    unsigned v[6];
    if (sscanf(text, "%x:%x:%x:%x:%x:%x", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5]) != 6) return -1;
    for (int i = 0; i < 6; i++) mac[i] = (uint8_t)v[i];
    return 0;
}

/* The outbound interface, default eth0 (lean); the full/systemd guest may name
 * its NIC differently, so S02B3 passes KOALA_NETPROBE_IFACE. */
static const char *probe_iface(void) {
    const char *name = getenv("KOALA_NETPROBE_IFACE");
    return (name && *name) ? name : "eth0";
}

static int send_frame(const uint8_t *frame, size_t length) {
    int fd = socket(AF_PACKET, SOCK_RAW, htons(ETH_P_ALL));
    if (fd < 0) return fail("AF_PACKET socket");
    struct ifreq request;
    memset(&request, 0, sizeof request);
    strncpy(request.ifr_name, probe_iface(), IFNAMSIZ - 1);
    if (ioctl(fd, SIOCGIFINDEX, &request) != 0) return fail("SIOCGIFINDEX");
    struct sockaddr_ll address;
    memset(&address, 0, sizeof address);
    address.sll_family = AF_PACKET;
    address.sll_ifindex = request.ifr_ifindex;
    address.sll_halen = 6;
    memcpy(address.sll_addr, gateway_mac, 6);
    ssize_t sent = sendto(fd, frame, length, 0, (struct sockaddr *)&address, sizeof address);
    close(fd);
    if (sent != (ssize_t)length) return fail("sendto frame");
    printf("sent %zu-byte frame\n", length);
    return 0;
}

static int raw_udp(int argc, char **argv) {
    if (argc < 7) return 2;
    uint8_t source_mac[6];
    struct in_addr source, destination;
    if (parse_mac(argv[2], source_mac) || inet_pton(AF_INET, argv[3], &source) != 1 ||
        inet_pton(AF_INET, argv[4], &destination) != 1) return 2;
    int port = atoi(argv[5]);
    const char *marker = argv[6];
    int fragment = argc > 7 && strcmp(argv[7], "frag") == 0;
    size_t payload = strlen(marker);
    uint8_t frame[1514];
    memset(frame, 0, sizeof frame);
    memcpy(frame, gateway_mac, 6);
    memcpy(frame + 6, source_mac, 6);
    frame[12] = 0x08; frame[13] = 0x00;
    uint8_t *ip = frame + 14, *udp = ip + 20;
    ip[0] = 0x45;
    uint16_t total = (uint16_t)(20 + 8 + payload);
    ip[2] = (uint8_t)(total >> 8); ip[3] = (uint8_t)total;
    ip[4] = 0x12; ip[5] = 0x34;
    ip[6] = fragment ? 0x20 : 0x40; /* MF, or DF */
    ip[8] = 64; ip[9] = 17;
    memcpy(ip + 12, &source, 4);
    memcpy(ip + 16, &destination, 4);
    uint16_t sum = checksum(ip, 20);
    ip[10] = (uint8_t)(sum >> 8); ip[11] = (uint8_t)sum;
    udp[0] = 0x9c; udp[1] = 0x40; /* source port 40000 */
    udp[2] = (uint8_t)(port >> 8); udp[3] = (uint8_t)port;
    udp[4] = (uint8_t)((8 + payload) >> 8); udp[5] = (uint8_t)(8 + payload);
    memcpy(udp + 8, marker, payload); /* checksum 0: none, valid for IPv4 */
    return send_frame(frame, 14 + total);
}

static int raw_udp6(int argc, char **argv) {
    if (argc < 5) return 2;
    struct in6_addr destination, source;
    if (inet_pton(AF_INET6, argv[2], &destination) != 1) return 2;
    inet_pton(AF_INET6, "fe80::5894:efff:fee4:cee", &source);
    int port = atoi(argv[3]);
    const char *marker = argv[4];
    size_t payload = strlen(marker);
    uint8_t frame[1514];
    memset(frame, 0, sizeof frame);
    memcpy(frame, gateway_mac, 6);
    memcpy(frame + 6, guest_mac, 6);
    frame[12] = 0x86; frame[13] = 0xdd;
    uint8_t *ip = frame + 14, *udp = ip + 40;
    ip[0] = 0x60;
    ip[4] = (uint8_t)((8 + payload) >> 8); ip[5] = (uint8_t)(8 + payload);
    ip[6] = 17; ip[7] = 64;
    memcpy(ip + 8, &source, 16);
    memcpy(ip + 24, &destination, 16);
    udp[0] = 0x9c; udp[1] = 0x40;
    udp[2] = (uint8_t)(port >> 8); udp[3] = (uint8_t)port;
    udp[4] = (uint8_t)((8 + payload) >> 8); udp[5] = (uint8_t)(8 + payload);
    memcpy(udp + 8, marker, payload);
    /* The UDP checksum is mandatory for IPv6: pseudo-header + datagram. */
    uint8_t pseudo[40 + 1500];
    memcpy(pseudo, &source, 16);
    memcpy(pseudo + 16, &destination, 16);
    memset(pseudo + 32, 0, 8);
    pseudo[34] = (uint8_t)((8 + payload) >> 8); pseudo[35] = (uint8_t)(8 + payload);
    pseudo[39] = 17;
    memcpy(pseudo + 40, udp, 8 + payload);
    uint16_t sum = checksum(pseudo, 40 + 8 + payload);
    udp[6] = (uint8_t)(sum >> 8); udp[7] = (uint8_t)sum;
    return send_frame(frame, 14 + 40 + 8 + payload);
}

static int arp_claim(int argc, char **argv) {
    if (argc < 3) return 2;
    struct in_addr claimed;
    if (inet_pton(AF_INET, argv[2], &claimed) != 1) return 2;
    uint8_t frame[42];
    memset(frame, 0xff, 6);
    memcpy(frame + 6, guest_mac, 6);
    frame[12] = 0x08; frame[13] = 0x06;
    uint8_t *arp = frame + 14;
    arp[0] = 0; arp[1] = 1; arp[2] = 0x08; arp[3] = 0; arp[4] = 6; arp[5] = 4;
    arp[6] = 0; arp[7] = 2; /* reply */
    memcpy(arp + 8, guest_mac, 6);
    memcpy(arp + 14, &claimed, 4);
    memset(arp + 18, 0xff, 6);
    memcpy(arp + 24, &claimed, 4);
    return send_frame(frame, sizeof frame);
}

static int udp_many(int argc, char **argv) {
    if (argc < 5 || (argc - 2) % 3 != 0) return 2;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return fail("socket");
    for (int i = 2; i + 2 < argc; i += 3) {
        struct sockaddr_in address;
        memset(&address, 0, sizeof address);
        address.sin_family = AF_INET;
        address.sin_port = htons((uint16_t)atoi(argv[i + 1]));
        if (inet_pton(AF_INET, argv[i], &address.sin_addr) != 1) return 2;
        ssize_t sent = sendto(fd, argv[i + 2], strlen(argv[i + 2]), 0, (struct sockaddr *)&address, sizeof address);
        printf("%s:%s %s %s\n", argv[i], argv[i + 1], argv[i + 2], sent < 0 ? strerror(errno) : "sent");
        usleep(200000);
    }
    close(fd);
    return 0;
}

static int dns_flood(int argc, char **argv) {
    if (argc < 4) return 2;
    int count = atoi(argv[3]);
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return fail("socket");
    struct sockaddr_in server;
    memset(&server, 0, sizeof server);
    server.sin_family = AF_INET;
    server.sin_port = htons(53);
    if (inet_pton(AF_INET, argv[2], &server.sin_addr) != 1) return 2;
    int answers = 0;
    uint8_t reply[1500];
    for (int i = 0; i < count; i++) {
        uint8_t query[64] = {0};
        query[0] = (uint8_t)(i >> 8); query[1] = (uint8_t)i; query[2] = 0x01; query[5] = 1;
        char name[32];
        int length = snprintf(name, sizeof name, "f%d", i);
        size_t at = 12;
        query[at++] = (uint8_t)length;
        memcpy(query + at, name, (size_t)length); at += (size_t)length;
        memcpy(query + at, "\007example\003com\000", 13); at += 13;
        query[at++] = 0; query[at++] = 1; query[at++] = 0; query[at++] = 1;
        sendto(fd, query, at, MSG_DONTWAIT, (struct sockaddr *)&server, sizeof server);
        struct pollfd poller = {fd, POLLIN, 0};
        while (poll(&poller, 1, 0) > 0 && recv(fd, reply, sizeof reply, MSG_DONTWAIT) > 0) answers++;
    }
    struct pollfd poller = {fd, POLLIN, 0};
    while (poll(&poller, 1, 2000) > 0 && recv(fd, reply, sizeof reply, MSG_DONTWAIT) > 0) answers++;
    printf("sent %d answered %d\n", count, answers);
    close(fd);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    setvbuf(stdout, NULL, _IONBF, 0);
    if (strcmp(argv[1], "udp") == 0) return udp_many(argc, argv);
    if (strcmp(argv[1], "raw-udp") == 0) return raw_udp(argc, argv);
    if (strcmp(argv[1], "raw-udp6") == 0) return raw_udp6(argc, argv);
    if (strcmp(argv[1], "arp-claim") == 0) return arp_claim(argc, argv);
    if (strcmp(argv[1], "dns-flood") == 0) return dns_flood(argc, argv);
    return 2;
}
