#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <linux/can.h>
#include <linux/can/raw.h>
#include <net/if.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

/*
 * Lightweight Tesla CAN / ETH_CAN Gateway simulator for QEMU.
 *
 * Matches Tesla's stock vehiclelink.ko wire format:
 *   - Broadcast UDP to 192.168.90.255:1234
 *   - Concatenated 10-byte records: [2-byte BE CAN ID (& 0x7ff)][8-byte payload]
 *   - vehiclelink.ko receives these datagrams in kernel space and injects them
 *     directly into vcan0 via can_send().
 *
 * Also supports direct SocketCAN injection (--vcan) and custom single frames.
 */

static volatile sig_atomic_t g_stop = 0;

static void handle_sig(int sig) {
    (void)sig;
    g_stop = 1;
}

typedef struct {
    uint16_t id;
    uint8_t data[8];
} sim_frame_t;

static void pack_eth_can(uint8_t *dst, const sim_frame_t *frames, size_t count) {
    for (size_t i = 0; i < count; i++) {
        uint16_t id = frames[i].id & 0x7ff;
        dst[i * 10 + 0] = (uint8_t)((id >> 8) & 0xff);
        dst[i * 10 + 1] = (uint8_t)(id & 0xff);
        memcpy(dst + i * 10 + 2, frames[i].data, 8);
    }
}

static int open_udp_bcast(struct sockaddr_in *dst, const char *ip, int port) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        perror("socket(AF_INET)");
        return -1;
    }
    int one = 1;
    if (setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, sizeof(one)) < 0) {
        perror("setsockopt(SO_BROADCAST)");
        close(fd);
        return -1;
    }
    memset(dst, 0, sizeof(*dst));
    dst->sin_family = AF_INET;
    dst->sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, ip, &dst->sin_addr) != 1) {
        fprintf(stderr, "Invalid IP address: %s\n", ip);
        close(fd);
        return -1;
    }
    return fd;
}

static int open_vcan(const char *ifname) {
    int fd = socket(PF_CAN, SOCK_RAW, CAN_RAW);
    if (fd < 0) {
        perror("socket(PF_CAN)");
        return -1;
    }
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    strncpy(ifr.ifr_name, ifname, IFNAMSIZ - 1);
    if (ioctl(fd, SIOCGIFINDEX, &ifr) < 0) {
        perror("ioctl(SIOCGIFINDEX)");
        close(fd);
        return -1;
    }
    struct sockaddr_can addr;
    memset(&addr, 0, sizeof(addr));
    addr.can_family = AF_CAN;
    addr.can_ifindex = ifr.ifr_ifindex;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        perror("bind(AF_CAN)");
        close(fd);
        return -1;
    }
    return fd;
}

static int send_frames_udp(int fd, const struct sockaddr_in *dst, const sim_frame_t *frames, size_t count) {
    uint8_t buf[1500];
    if (count * 10 > sizeof(buf)) count = sizeof(buf) / 10;
    pack_eth_can(buf, frames, count);
    ssize_t n = sendto(fd, buf, count * 10, 0, (const struct sockaddr *)dst, sizeof(*dst));
    return (n == (ssize_t)(count * 10)) ? 0 : -1;
}

static int send_frames_vcan(int fd, const sim_frame_t *frames, size_t count) {
    for (size_t i = 0; i < count; i++) {
        struct can_frame cf;
        memset(&cf, 0, sizeof(cf));
        cf.can_id = frames[i].id & 0x7ff;
        cf.can_dlc = 8;
        memcpy(cf.data, frames[i].data, 8);
        if (write(fd, &cf, sizeof(cf)) != (ssize_t)sizeof(cf)) {
            return -1;
        }
    }
    return 0;
}

static int parse_hex_bytes(const char *hex, uint8_t out[8]) {
    memset(out, 0, 8);
    size_t len = strlen(hex);
    if (len > 16 || (len % 2) != 0) return -1;
    for (size_t i = 0; i < len / 2; i++) {
        unsigned int v = 0;
        if (sscanf(hex + i * 2, "%2x", &v) != 1) return -1;
        out[i] = (uint8_t)v;
    }
    return 0;
}

static void build_telemetry_batch(sim_frame_t batch[5], uint32_t tick, uint16_t speed_kph) {
    uint8_t ctr = (uint8_t)(tick & 0x0f);
    memset(batch, 0, sizeof(sim_frame_t) * 5);

    /* 0x118: Drive system status (Park=1 / Drive=4, rolling counter) */
    batch[0].id = 0x118;
    batch[0].data[0] = (uint8_t)(0x10 | ctr);
    batch[0].data[2] = (speed_kph > 0) ? 0x40 : 0x20;
    batch[0].data[3] = (uint8_t)(speed_kph & 0xff);
    batch[0].data[4] = (uint8_t)((speed_kph >> 8) & 0xff);

    /* 0x102: Closures / doors (all closed, driver present) */
    batch[1].id = 0x102;
    batch[1].data[0] = (uint8_t)(0x01 | (ctr << 4));
    batch[1].data[1] = 0x00;

    /* 0x132: HV battery pack (~360V, 80% SoC telemetry stub) */
    batch[2].id = 0x132;
    batch[2].data[0] = 0xa0;
    batch[2].data[1] = 0x8c;
    batch[2].data[6] = 0x50;
    batch[2].data[7] = ctr;

    /* 0x129: Steering angle (centered 0 deg) */
    batch[3].id = 0x129;
    batch[3].data[0] = ctr;
    batch[3].data[2] = 0x00;
    batch[3].data[3] = 0x20;

    /* 0x3b6: Odometer / gateway heartbeat */
    batch[4].id = 0x3b6;
    batch[4].data[0] = (uint8_t)(tick & 0xff);
    batch[4].data[1] = (uint8_t)((tick >> 8) & 0xff);
    batch[4].data[2] = 0x12;
    batch[4].data[3] = 0x00;
}

static void usage(const char *prog) {
    fprintf(stderr,
        "Usage: %s [options]\n"
        "  --once                  Send one telemetry batch and exit (default: loop)\n"
        "  --daemon                Send periodic telemetry batches until SIGTERM\n"
        "  --interval-ms <ms>      Interval between batches (default: 200)\n"
        "  --speed <kph>           Simulated vehicle speed in kph (default: 0)\n"
        "  --vcan [ifname]         Inject directly via SocketCAN instead of UDP vehiclelink\n"
        "  --udp <ip:port>         Target ETH_CAN UDP address (default: 192.168.90.255:1234)\n"
        "  --id <hex> --data <hex> Send a single custom 8-byte CAN frame (e.g. --id 0x118 --data 0102030405060708)\n"
        "  --dump [ifname] [count] Capture and print frames from vcan0 (default count: 5)\n",
        prog);
}

static int dump_vcan(const char *ifname, int max_frames, int timeout_sec) {
    int fd = open_vcan(ifname);
    if (fd < 0) return 1;

    struct timeval tv = { .tv_sec = timeout_sec, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    int got = 0;
    while (!g_stop && (max_frames <= 0 || got < max_frames)) {
        struct can_frame cf;
        ssize_t n = read(fd, &cf, sizeof(cf));
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            perror("read(vcan)");
            break;
        }
        if (n == (ssize_t)sizeof(cf)) {
            printf("can %s id=0x%03x dlc=%u data=", ifname, cf.can_id & CAN_EFF_MASK, cf.can_dlc);
            for (int i = 0; i < cf.can_dlc && i < 8; i++) printf("%02x", cf.data[i]);
            printf("\n");
            fflush(stdout);
            got++;
        }
    }
    close(fd);
    return (got > 0) ? 0 : 1;
}

int main(int argc, char **argv) {
    int once = 0;
    int use_vcan = 0;
    int do_dump = 0;
    int dump_count = 5;
    int interval_ms = 200;
    uint16_t speed_kph = 0;
    const char *vcan_if = "vcan0";
    char udp_ip[64] = "192.168.90.255";
    int udp_port = 1234;
    int has_custom = 0;
    sim_frame_t custom = {0};

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--once") == 0) {
            once = 1;
        } else if (strcmp(argv[i], "--daemon") == 0) {
            once = 0;
        } else if (strcmp(argv[i], "--interval-ms") == 0 && i + 1 < argc) {
            interval_ms = atoi(argv[++i]);
            if (interval_ms < 10) interval_ms = 10;
        } else if (strcmp(argv[i], "--speed") == 0 && i + 1 < argc) {
            speed_kph = (uint16_t)atoi(argv[++i]);
        } else if (strcmp(argv[i], "--vcan") == 0) {
            use_vcan = 1;
            if (i + 1 < argc && argv[i + 1][0] != '-') vcan_if = argv[++i];
        } else if (strcmp(argv[i], "--udp") == 0 && i + 1 < argc) {
            const char *arg = argv[++i];
            const char *colon = strchr(arg, ':');
            if (!colon || (size_t)(colon - arg) >= sizeof(udp_ip)) {
                fprintf(stderr, "Invalid --udp format (expected ip:port)\n");
                return 1;
            }
            memcpy(udp_ip, arg, (size_t)(colon - arg));
            udp_ip[colon - arg] = '\0';
            udp_port = atoi(colon + 1);
        } else if (strcmp(argv[i], "--id") == 0 && i + 1 < argc) {
            custom.id = (uint16_t)strtoul(argv[++i], NULL, 0);
            has_custom = 1;
            once = 1;
        } else if (strcmp(argv[i], "--data") == 0 && i + 1 < argc) {
            if (parse_hex_bytes(argv[++i], custom.data) < 0) {
                fprintf(stderr, "Invalid --data hex string (max 16 hex chars, even length)\n");
                return 1;
            }
            has_custom = 1;
            once = 1;
        } else if (strcmp(argv[i], "--dump") == 0) {
            do_dump = 1;
            if (i + 1 < argc && argv[i + 1][0] != '-') vcan_if = argv[++i];
            if (i + 1 < argc && argv[i + 1][0] != '-') dump_count = atoi(argv[++i]);
        } else {
            usage(argv[0]);
            return 1;
        }
    }

    signal(SIGINT, handle_sig);
    signal(SIGTERM, handle_sig);

    if (do_dump) {
        return dump_vcan(vcan_if, dump_count, 5);
    }

    int fd = -1;
    struct sockaddr_in dst;
    if (use_vcan) {
        fd = open_vcan(vcan_if);
    } else {
        fd = open_udp_bcast(&dst, udp_ip, udp_port);
    }
    if (fd < 0) return 1;

    uint32_t tick = 0;
    while (!g_stop) {
        int rc;
        if (has_custom) {
            rc = use_vcan ? send_frames_vcan(fd, &custom, 1) : send_frames_udp(fd, &dst, &custom, 1);
        } else {
            sim_frame_t batch[5];
            build_telemetry_batch(batch, tick++, speed_kph);
            rc = use_vcan ? send_frames_vcan(fd, batch, 5) : send_frames_udp(fd, &dst, batch, 5);
        }
        if (rc < 0) {
            fprintf(stderr, "can-gw-sim: send failed (%s)\n", strerror(errno));
            if (once) {
                close(fd);
                return 1;
            }
        }
        if (once) break;
        usleep((useconds_t)interval_ms * 1000);
    }

    close(fd);
    return 0;
}
