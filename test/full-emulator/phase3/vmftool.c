/* EMULATOR ONLY. vmftool: watch and inject VMF messages (the radio's internal message bus, /opt/vmf) with
 * the radio's own /opt/lib/libvmf_client.so. Used in step 3c to see what carplay_App, the HMI and
 * connect_mgr say to each other, and to play the HMI (or carplay_App) towards the others.
 *
 *   vmftool spy G [G ...]          register the decimal groups and print every message:
 *                                  "vmf: [t] grp=G sub=S len=N data=.." (opt/vmf copies a group to every
 *                                  client that registered it, so the others still get theirs)
 *   vmftool send G S [B ...]       send one basic message, group G, message id S, payload bytes B (decimal)
 *   vmftool key CODE [DEV]         press and release one faceplate key: writes EV_KEY CODE 1, SYN, EV_KEY
 *                                  CODE 0, SYN into the evdev node the HMI reads (default /dev/input/event0). Used
 *                                  because the emulator's VIP control port takes one client and the owner's
 *                                  desktop window may hold it. PQ codes (dmaniaa's VKeyDriver notes): APP 4,
 *                                  SETUP 5, PHONE 3, RADIO 1, MEDIA 2
 *
 * Groups that matter here (5624 notes in dmaniaa/rcd330-fw docs/ipc-and-vgw.md, checked against 5614's
 * carplay_App): 129 HMI -> carplay_App (HMI_CARPLAY_*), 195 carplay_App -> HMI (CARPLAY_HMI_*),
 * 194 carplay_App -> HMI (other), 130/141/200/201 connect_mgr <-> HMI.
 *
 * Packet: 26-byte header, [0] = 2 (basic), [0x14] = group, [0x15] = message id, u16 LE length at 0x18,
 * payload from 0x1a. API (libvmf_client.so exports, arguments as carplay_App and the HMI pass them):
 *   int nw_vmf_connect(const char *name, int, int, short timeout_ms, unsigned short buf_size) -> handle
 *   int nw_vmf_register_msg_group(char h, unsigned short n, const unsigned char *groups)
 *   int nw_vmf_send_basic(char h, const void *pkt)
 *   int nw_vmf_receive(char h, void *pkt, unsigned short buf_size) -> bytes, 0 none, < 0 error
 *   int nw_vmf_disconnect(char h)
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/time.h>

int nw_vmf_connect(const char *name, int a1, int a2, short timeout_ms, unsigned short buf_size);
int nw_vmf_register_msg_group(char h, unsigned short n, const unsigned char *groups);
int nw_vmf_send_basic(char h, const void *pkt);
int nw_vmf_receive(char h, void *pkt, unsigned short buf_size);
int nw_vmf_disconnect(char h);

#define HDR 0x1a
#define BUF 0x1008

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static int connect_as(const char *name)
{
    int h = -1;
    for (int i = 0; i < 50; i++) {
        h = nw_vmf_connect(name, 0, 0, 100, 1024);
        if (h >= 0) return h;
        usleep(200000);
    }
    fprintf(stderr, "vmf: connect %s failed: %d\n", name, h);
    exit(1);
}

int main(int argc, char **argv)
{
    static unsigned char pkt[BUF];
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc >= 3 && !strcmp(argv[1], "spy")) {
        unsigned char groups[64];
        int n = 0;
        for (int i = 2; i < argc && n < 64; i++) groups[n++] = (unsigned char)atoi(argv[i]);
        int h = connect_as("p3spy");
        int r = nw_vmf_register_msg_group((char)h, (unsigned short)n, groups);
        printf("vmf: spy handle %d, %d groups, register -> %d\n", h, n, r);
        double t0 = now();
        for (;;) {
            memset(pkt, 0, sizeof pkt);
            r = nw_vmf_receive((char)h, pkt, sizeof pkt);
            if (r < 0) { printf("vmf: receive -> %d\n", r); sleep(1); continue; }
            if (r == 0) continue;
            unsigned len = pkt[0x18] | pkt[0x19] << 8;
            char hex[3 * 64 + 8];
            unsigned m = len > 64 ? 64 : len;
            hex[0] = 0;
            for (unsigned i = 0; i < m; i++) snprintf(hex + 3 * i, 4, "%02x ", pkt[HDR + i]);
            if (len > m) strcat(hex, "...");
            printf("vmf: [%7.2f] grp=%u sub=%u len=%u type=%u data=%s\n", now() - t0, pkt[0x14], pkt[0x15], len,
                   pkt[0], hex);
        }
    }
    if (argc >= 4 && !strcmp(argv[1], "send")) {
        memset(pkt, 0, sizeof pkt);
        pkt[0] = 2;
        pkt[0x14] = (unsigned char)atoi(argv[2]);
        pkt[0x15] = (unsigned char)atoi(argv[3]);
        unsigned len = 0;
        for (int i = 4; i < argc && len < 0x4b4; i++) pkt[HDR + len++] = (unsigned char)atoi(argv[i]);
        pkt[0x18] = len & 0xff;
        pkt[0x19] = len >> 8;
        int h = connect_as("p3send");
        int r = nw_vmf_send_basic((char)h, pkt);
        printf("vmf: sent grp=%s sub=%s len=%u -> %d\n", argv[2], argv[3], len, r);
        usleep(200000);
        nw_vmf_disconnect((char)h);
        return r < 0;
    }
    if (argc >= 3 && !strcmp(argv[1], "key")) {
        struct { struct timeval t; unsigned short type, code; int value; } ev[2];   /* 32-bit input_event */
        const char *dev = argc >= 4 ? argv[3] : "/dev/input/event0";
        int fd = open(dev, O_WRONLY);
        if (fd < 0) { perror(dev); return 1; }
        for (int v = 1; v >= 0; v--) {
            memset(ev, 0, sizeof ev);
            gettimeofday(&ev[0].t, 0); ev[1].t = ev[0].t;
            ev[0].type = 1; ev[0].code = (unsigned short)atoi(argv[2]); ev[0].value = v;   /* EV_KEY */
            /* ev[1] = EV_SYN SYN_REPORT (all zero) */
            int w = (int)write(fd, ev, sizeof ev);
            printf("vmf: key %s code %s value %d -> %d\n", dev, argv[2], v, w);
            if (w < 0) { perror("vmf: key write"); close(fd); return 1; }
            if (v) usleep(200000);
        }
        close(fd);
        return 0;
    }
    fprintf(stderr, "usage: vmftool spy G [G ...] | vmftool send G S [B ...] | vmftool key CODE [DEV]\n");
    return 2;
}
