/* EMULATOR ONLY. apclient: plays a WIRED iPhone against the radio's own AirPlay server (carplayd,
 * libAirPlay 210.81) on 127.0.0.1:5000, to learn what it accepts. Runs inside the emulated radio,
 * started by phase3.sh pass D while cpclient keeps a CarPlay session started (see
 * docs/design/phase3-airplay-server.md, sections 3-8 and 10).
 *
 * Steps (stops at the first hard failure; -s N stops after step N):
 *   1  GET /info, POST /info {qualifier:[txtAirPlay]}           (optional -a: POST /auth-setup, 33 bytes)
 *   2  SETUP session (bplist, no et/ekey) with timingProtocol NTP + our timing port (NTP responder thread)
 *   3  connect to the radio's eventPort; log its POST /command requests and answer 200
 *   4  SETUP streams: 110 screen (streamConnectionID), 100 main audio, 101 alt audio (one SETUP each)
 *   5  RECORD; POST /command modesChanged (screen owned by the iPhone; -M leaves it out); screen: opcode 1 (avcC)
 *      before every IDR + opcode 0 frames (AES-128-CTR, zero-master-key derivation), one frame a second
 *      cycling through the file's pictures (IDR, P, ...), heartbeats (opcode 2); plain RTP silence to the
 *      audio ports; POST /feedback every 2 s
 *   6  GET_PARAMETER name, SET_PARAMETER volume, optional silence window (-Q), TEARDOWN
 *
 * Options: -s N stop after step N   -T S streaming window (default 30)   -Q S no screen data for S s
 *          before TEARDOWN (dead-sender test, default 0)   -U sessionUUID as string (iOS style; default
 *          16-byte data)   -D deviceID/macAddress as 6-byte data (default "02:AA:..." string)
 *          -a also POST /auth-setup   -n no audio streams   -M no modesChanged after RECORD   -i ID streamConnectionID
 *          -f FILE H.264 Annex B file (default /opt/phase3/frame.h264; missing -> synthetic marker body)
 *          -L LABEL line prefix label   -S crypto self test only
 *          -m S,A   entities in our modesChanged: screen S, main audio A (1 = controller = the iPhone,
 *                   2 = accessory; default 1,2)
 *          -W N     send the N-th opcode-0 frame encrypted with a WRONG key (keystream position kept, so
 *                   later frames decrypt right again)
 *          -E       answer the radio's changeModes like an iPhone would: send modesChanged back (Take/
 *                   Borrow -> entity 2 accessory, Untake/Unborrow -> 1 controller)
 * Every line starts with "apclient<label>: [seconds]".
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include "apcrypto.h"
#include "bplist.h"

/* ------------------------------------------------------------------ logging */
static const char *g_label = "";
static struct timeval g_t0;
static volatile int g_stop;

static void say(const char *fmt, ...)
{
    char b[1024];
    struct timeval t;
    gettimeofday(&t, NULL);
    long ms = (t.tv_sec - g_t0.tv_sec) * 1000 + (t.tv_usec - g_t0.tv_usec) / 1000;
    int n = snprintf(b, sizeof b, "apclient%s: [%3ld.%01ld] ", g_label, ms / 1000, (ms % 1000) / 100);
    va_list ap;
    va_start(ap, fmt);
    n += vsnprintf(b + n, sizeof b - (size_t)n, fmt, ap);
    va_end(ap);
    if (n > (int)sizeof b - 2) n = (int)sizeof b - 2;
    b[n++] = '\n';
    if (write(1, b, (size_t)n) < 0) { /* nothing */ }
}

static void hexline(const char *what, const void *p, size_t len, size_t max)
{
    char b[3 * 64 + 1];
    size_t m = len < max ? len : max;
    if (m > 64) m = 64;
    b[0] = 0;
    for (size_t i = 0; i < m; i++) snprintf(b + 3 * i, 4, "%02x ", ((const uint8_t *)p)[i]);
    say("  %s (%zu bytes%s): %s", what, len, len > m ? ", first part" : "", b);
}

static void hex16(char *out, const uint8_t *p, size_t n)
{
    out[0] = 0;
    for (size_t i = 0; i < n; i++) sprintf(out + 2 * i, "%02x", p[i]);
}

/* ------------------------------------------------------------------ sockets */
static int tcp_connect(const char *host, int port, int tries)
{
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, host, &a.sin_addr);
    for (int i = 0; i < tries; i++) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return -1;
        if (connect(fd, (struct sockaddr *)&a, sizeof a) == 0) {
            int one = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
            return fd;
        }
        close(fd);
        if (i + 1 < tries) sleep(1);
    }
    return -1;
}

static int udp_bind(int *port)
{
    struct sockaddr_in a;
    socklen_t l = sizeof a;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_ANY);
    if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) < 0) return -1;
    getsockname(fd, (struct sockaddr *)&a, &l);
    *port = ntohs(a.sin_port);
    return fd;
}

static void set_rcvtimeo(int fd, int ms)
{
    struct timeval tv = { ms / 1000, (ms % 1000) * 1000 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
}

static int send_all(int fd, const void *p, size_t n)
{
    const uint8_t *b = p;
    while (n) {
        ssize_t k = send(fd, b, n, MSG_NOSIGNAL);
        if (k <= 0) { if (k < 0 && errno == EINTR) continue; return -1; }
        b += k; n -= (size_t)k;
    }
    return 0;
}

/* Reads one HTTP/RTSP message (start line + headers + Content-Length body).
 * Returns 1 = message, 0 = timeout before any byte, -1 = error/EOF. head is NUL-terminated. */
static int read_msg(int fd, char *head, size_t cap, uint8_t **body, size_t *blen)
{
    size_t n = 0;
    char *end = NULL;
    *body = NULL; *blen = 0;
    while (!end) {
        if (n + 1 >= cap) return -1;
        ssize_t k = recv(fd, head + n, 1, 0);   /* byte by byte: keeps the body in the socket */
        if (k == 0) return -1;
        if (k < 0) {
            if ((errno == EAGAIN || errno == EWOULDBLOCK) && n == 0) return 0;
            if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) continue;
            return -1;
        }
        n++;
        head[n] = 0;
        if (n >= 4 && !memcmp(head + n - 4, "\r\n\r\n", 4)) end = head + n;
    }
    long clen = 0;
    for (char *p = head; (p = strchr(p, '\n')) != NULL; ) {
        p++;
        if (!strncasecmp(p, "Content-Length:", 15)) clen = strtol(p + 15, NULL, 10);
    }
    if (clen > 0) {
        uint8_t *b = malloc((size_t)clen + 1);
        size_t got = 0;
        while (got < (size_t)clen) {
            ssize_t k = recv(fd, b + got, (size_t)clen - got, 0);
            if (k <= 0) {
                if (k < 0 && (errno == EAGAIN || errno == EINTR)) continue;
                free(b);
                return -1;
            }
            got += (size_t)k;
        }
        b[clen] = 0;
        *body = b; *blen = (size_t)clen;
    }
    return 1;
}

static void print_head(const char *tag, const char *head)
{
    char line[512];
    const char *p = head;
    while (*p && !(p[0] == '\r' && p[1] == '\n')) {
        const char *e = strstr(p, "\r\n");
        size_t l = e ? (size_t)(e - p) : strlen(p);
        if (l >= sizeof line) l = sizeof line - 1;
        memcpy(line, p, l); line[l] = 0;
        say("%s %s", tag, line);
        if (!e) break;
        p = e + 2;
    }
}

static void print_body(const char *tag, const uint8_t *b, size_t n)
{
    char pre[64];
    if (!n) { say("%s (no body)", tag); return; }
    bp_node *t = bp_parse(b, n);
    if (t) {
        snprintf(pre, sizeof pre, "%s   ", tag);
        say("%s body: binary plist, %zu bytes", tag, n);
        bp_print(t, pre, say);
        bp_free(t);
        return;
    }
    int text = 1;
    for (size_t i = 0; i < n && i < 400; i++)
        if ((b[i] < 0x20 && b[i] != '\r' && b[i] != '\n' && b[i] != '\t') || b[i] > 0x7e) text = 0;
    if (text) {
        char s[404];
        size_t m = n < 400 ? n : 400;
        memcpy(s, b, m); s[m] = 0;
        for (size_t i = 0; i < m; i++) if (s[i] == '\r' || s[i] == '\n') s[i] = '|';
        say("%s body (text, %zu bytes): %s", tag, n, s);
    } else hexline("body", b, n, 48);
}

/* ------------------------------------------------------------------ RTSP client on the control connection */
static int g_ctl = -1, g_cseq;
static char g_devid_hdr[32];
static pthread_mutex_t g_ctl_lock = PTHREAD_MUTEX_INITIALIZER;

typedef struct { int status; char head[4096]; uint8_t *body; size_t blen; } resp_t;

static int rtsp(const char *method, const char *uri, const char *ctype, const void *body, size_t blen,
                resp_t *r, int quiet)
{
    char req[1024];
    int n, rc;
    pthread_mutex_lock(&g_ctl_lock);
    n = snprintf(req, sizeof req,
                 "%s %s RTSP/1.0\r\nCSeq: %d\r\nUser-Agent: AirPlay/770.8.1\r\nX-Apple-Device-ID: %s\r\n"
                 "X-Apple-Client-Name: apclient\r\n",
                 method, uri, ++g_cseq, g_devid_hdr);
    if (blen) n += snprintf(req + n, sizeof req - (size_t)n, "Content-Type: %s\r\nContent-Length: %zu\r\n", ctype, blen);
    n += snprintf(req + n, sizeof req - (size_t)n, "\r\n");
    if (!quiet) say(">> %s %s RTSP/1.0 (CSeq %d, %zu body bytes%s%s)", method, uri, g_cseq, blen, blen ? ", " : "", blen ? ctype : "");
    memset(r, 0, sizeof *r);
    if (send_all(g_ctl, req, (size_t)n) || (blen && send_all(g_ctl, body, blen))) {
        pthread_mutex_unlock(&g_ctl_lock);
        say("!! send failed: %s", strerror(errno));
        return -1;
    }
    do rc = read_msg(g_ctl, r->head, sizeof r->head, &r->body, &r->blen); while (rc == 0 && !g_stop);
    pthread_mutex_unlock(&g_ctl_lock);
    if (rc < 0) { say("!! no reply to %s %s (connection closed or error: %s)", method, uri, strerror(errno)); return -1; }
    r->status = 0;
    { const char *sp = strchr(r->head, ' '); r->status = sp ? atoi(sp + 1) : 0; }
    if (!quiet || r->status != 200) {
        print_head("<<", r->head);
        print_body("<<", r->body, r->blen);
    }
    return r->status;
}

static void resp_free(resp_t *r) { free(r->body); r->body = NULL; }

/* ------------------------------------------------------------------ NTP responder (the radio is the timing client) */
static int g_ntp_fd = -1, g_ntp_count;

static void ntp_now(uint8_t *p)
{
    struct timeval t;
    gettimeofday(&t, NULL);
    uint32_t s = (uint32_t)t.tv_sec + 2208988800U;
    uint32_t f = (uint32_t)(((uint64_t)t.tv_usec << 32) / 1000000);
    p[0] = s >> 24; p[1] = s >> 16; p[2] = s >> 8; p[3] = s;
    p[4] = f >> 24; p[5] = f >> 16; p[6] = f >> 8; p[7] = f;
}

static void *ntp_thread(void *arg)
{
    (void)arg;
    set_rcvtimeo(g_ntp_fd, 300);
    while (!g_stop) {
        uint8_t q[256], r[32];
        struct sockaddr_in from;
        socklen_t fl = sizeof from;
        ssize_t n = recvfrom(g_ntp_fd, q, sizeof q, 0, (struct sockaddr *)&from, &fl);
        if (n <= 0) continue;
        g_ntp_count++;
        if (g_ntp_count <= 3 || g_ntp_count % 20 == 0) {
            say("NTP request #%d from %s:%d, %zd bytes", g_ntp_count, inet_ntoa(from.sin_addr), ntohs(from.sin_port), n);
            hexline("ntp request", q, (size_t)n, 32);
        }
        if (n < 32) continue;
        memset(r, 0, sizeof r);
        r[0] = 0x80;
        r[1] = 0xd3;                 /* reply to 0xd2 (classic AirPlay timing packet) */
        r[2] = q[2]; r[3] = q[3];
        memcpy(r + 8, q + 24, 8);    /* originate = their transmit time */
        ntp_now(r + 16);             /* receive */
        ntp_now(r + 24);             /* transmit */
        sendto(g_ntp_fd, r, sizeof r, 0, (struct sockaddr *)&from, fl);
        if (g_ntp_count <= 1) hexline("ntp reply", r, 32, 32);
    }
    return NULL;
}

/* ------------------------------------------------------------------ modesChanged (iPhone -> radio) */
static int send_modes(int screen, int audio, const char *why)
{
    resp_t r;
    bpw w; size_t bl; bpw_init(&w);
    int d = bpw_dict(&w), pr = bpw_dict(&w), res = bpw_array(&w), apps = bpw_array(&w);
    int s1 = bpw_dict(&w), s2 = bpw_dict(&w);
    bpw_set(&w, s1, "resourceID", bpw_int(&w, 1)); bpw_set(&w, s1, "entity", bpw_int(&w, screen));
    bpw_set(&w, s2, "resourceID", bpw_int(&w, 2)); bpw_set(&w, s2, "entity", bpw_int(&w, audio));
    bpw_push(&w, res, s1); bpw_push(&w, res, s2);
    bpw_set(&w, pr, "appStates", apps);
    bpw_set(&w, pr, "resources", res);
    bpw_set(&w, d, "type", bpw_str(&w, "modesChanged"));
    bpw_set(&w, d, "params", pr);
    uint8_t *b = bpw_finish(&w, d, &bl);
    say("POST /command modesChanged: screen -> %s, mainAudio -> %s, no app states (%s)",
        screen == 1 ? "controller (iPhone)" : screen == 2 ? "accessory" : "?",
        audio == 1 ? "controller (iPhone)" : audio == 2 ? "accessory" : "?", why);
    int st = rtsp("POST", "/command", "application/x-apple-binary-plist", b, bl, &r, 0);
    resp_free(&r); free(b);
    return st;
}

/* ------------------------------------------------------------------ event channel (the radio is the HTTP client) */
static int g_evt = -1, g_evt_count, g_evt_answer, g_modes_screen = 1, g_modes_audio = 2;

static void *event_thread(void *arg)
{
    (void)arg;
    set_rcvtimeo(g_evt, 300);
    while (!g_stop) {
        char head[4096], rep[256], proto[16] = "RTSP/1.0";
        uint8_t *body;
        size_t blen;
        int rc = read_msg(g_evt, head, sizeof head, &body, &blen);
        if (rc == 0) continue;
        if (rc < 0) { say("EVENT channel closed by the radio (%s)", strerror(errno)); break; }
        g_evt_count++;
        say("EVENT #%d from radio:", g_evt_count);
        print_head("  ev<<", head);
        print_body("  ev<<", body, blen);
        /* changeModes: params.resources[{resourceID, transferType, ...}] (doc section 6) */
        int want_screen = 0, want_audio = 0;
        bp_node *t = blen ? bp_parse(body, blen) : NULL;
        const bp_node *ty = bp_get(t, "type");
        if (ty && ty->type == BP_STR && ty->s && !strcmp(ty->s, "changeModes")) {
            const bp_node *rs = bp_get(bp_get(t, "params"), "resources");
            for (int i = 0; rs && rs->type == BP_ARRAY && i < rs->n; i++) {
                int id = (int)bp_get_int(rs->kids[i], "resourceID", 0), tt = (int)bp_get_int(rs->kids[i], "transferType", 0);
                int ent = tt == 1 || tt == 3 ? 2 : tt == 2 || tt == 4 ? 1 : 0;
                say("  changeModes: resource %d transferType %d (%s)", id, tt,
                    tt == 1 ? "Take" : tt == 2 ? "Untake" : tt == 3 ? "Borrow" : tt == 4 ? "Unborrow" : "?");
                if (id == 1) want_screen = ent;
                if (id == 2) want_audio = ent;
            }
        }
        bp_free(t);
        free(body);
        int cseq = 0;
        const char *c = strstr(head, "CSeq:");
        if (c) cseq = atoi(c + 5);
        if (strstr(head, "HTTP/1.1\r\n")) strcpy(proto, "HTTP/1.1");
        int n = snprintf(rep, sizeof rep, "%s 200 OK\r\nCSeq: %d\r\nContent-Length: 0\r\nServer: apclient\r\n\r\n", proto, cseq);
        if (send_all(g_evt, rep, (size_t)n)) { say("EVENT reply failed"); break; }
        if (g_evt_answer && (want_screen || want_audio)) {
            if (want_screen) g_modes_screen = want_screen;
            if (want_audio) g_modes_audio = want_audio;
            send_modes(g_modes_screen, g_modes_audio, "answer to the radio's changeModes (-E)");
        }
    }
    return NULL;
}

/* ------------------------------------------------------------------ mic / audio receive (radio -> our main-audio dataPort) */
static int g_mic_fd = -1, g_mic_count;
static struct sockaddr_in g_mic_peer;
static int g_mic_peer_set;

static void *mic_thread(void *arg)
{
    (void)arg;
    set_rcvtimeo(g_mic_fd, 300);
    while (!g_stop) {
        uint8_t b[2048];
        struct sockaddr_in from;
        socklen_t fl = sizeof from;
        ssize_t n = recvfrom(g_mic_fd, b, sizeof b, 0, (struct sockaddr *)&from, &fl);
        if (n <= 0) continue;
        g_mic_count++;
        if (g_mic_count <= 2 || g_mic_count % 200 == 0) {
            say("MIC/RTP from radio #%d from %s:%d, %zd bytes", g_mic_count, inet_ntoa(from.sin_addr), ntohs(from.sin_port), n);
            hexline("rtp", b, (size_t)n, 24);
        }
        g_mic_peer = from; g_mic_peer_set = 1;
    }
    return NULL;
}

/* ------------------------------------------------------------------ H.264 input */
static uint8_t *g_avcc, *g_frame;
static size_t g_avcc_len, g_frame_len;
static int g_frame_real;
#define MAXPIC 16
static uint8_t *g_pic[MAXPIC];      /* one AVCC picture each (x264 writes one slice per picture) */
static size_t g_pic_len[MAXPIC];
static int g_pic_idr[MAXPIC], g_npic;

static void load_h264(const char *path)
{
    FILE *f = fopen(path, "rb");
    uint8_t *b = NULL, *sps = NULL, *pps = NULL;
    size_t n = 0, sps_n = 0, pps_n = 0;
    if (f) {
        b = malloc(4 << 20);
        n = fread(b, 1, 4 << 20, f);
        fclose(f);
    }
    if (b && n > 8) {
        size_t i = 0, start = (size_t)-1;
        g_frame = malloc(n + 64);
        g_frame_len = 0;
        for (;;) {
            size_t sc = (size_t)-1, scl = 0;
            for (size_t k = i; k + 3 <= n; k++)
                if (b[k] == 0 && b[k + 1] == 0 && b[k + 2] == 1) { sc = k; scl = 3; if (k > 0 && b[k - 1] == 0) { sc = k - 1; scl = 4; } break; }
            if (start != (size_t)-1) {
                size_t e = sc == (size_t)-1 ? n : sc;
                const uint8_t *nal = b + start;
                size_t nl = e - start;
                int t = nal[0] & 0x1f;
                say("h264: NAL type %d, %zu bytes", t, nl);
                if (t == 7 && !sps) { sps = (uint8_t *)nal; sps_n = nl; }
                else if (t == 8 && !pps) { pps = (uint8_t *)nal; pps_n = nl; }
                else if ((t == 1 || t == 5) && g_npic < MAXPIC) {
                    uint8_t *q = g_frame + g_frame_len;
                    q[0] = (uint8_t)(nl >> 24); q[1] = (uint8_t)(nl >> 16); q[2] = (uint8_t)(nl >> 8); q[3] = (uint8_t)nl;
                    memcpy(q + 4, nal, nl);
                    g_pic[g_npic] = q; g_pic_len[g_npic] = nl + 4; g_pic_idr[g_npic] = t == 5; g_npic++;
                    g_frame_len += nl + 4;
                }
            }
            if (sc == (size_t)-1) break;
            start = sc + scl;
            i = start;
        }
    }
    if (sps && pps && g_frame_len) {
        g_avcc = malloc(16 + sps_n + pps_n);
        size_t k = 0;
        g_avcc[k++] = 1; g_avcc[k++] = sps[1]; g_avcc[k++] = sps[2]; g_avcc[k++] = sps[3];
        g_avcc[k++] = 0xff; g_avcc[k++] = 0xe1;
        g_avcc[k++] = (uint8_t)(sps_n >> 8); g_avcc[k++] = (uint8_t)sps_n; memcpy(g_avcc + k, sps, sps_n); k += sps_n;
        g_avcc[k++] = 1; g_avcc[k++] = (uint8_t)(pps_n >> 8); g_avcc[k++] = (uint8_t)pps_n; memcpy(g_avcc + k, pps, pps_n); k += pps_n;
        g_avcc_len = k;
        g_frame_real = 1;
        say("h264: %s -> avcC %zu bytes (profile %d level %d), %d pictures, %zu bytes (AVCC, 4-byte lengths)",
            path, g_avcc_len, sps[1], sps[3], g_npic, g_frame_len);
        for (int k = 0; k < g_npic; k++) say("h264: picture %d: %s, %zu bytes", k, g_pic_idr[k] ? "IDR" : "P (non-IDR)", g_pic_len[k]);
    } else {
        /* no usable file: a recognisable body; enough to check the decrypt, not a picture */
        static const char mark[] = "APCLIENT-PLAINTEXT-MARKER-0123456789abcdef";
        say("h264: %s missing or unusable -> synthetic marker frame (no picture expected)", path);
        g_frame_len = 4 + 1 + 1000;
        g_frame = calloc(1, g_frame_len);
        g_frame[3] = 0xe9; g_frame[2] = 0x03;                 /* length 1001 */
        g_frame[4] = 0x65;
        for (size_t k = 5; k < g_frame_len; k++) g_frame[k] = (uint8_t)mark[(k - 5) % (sizeof mark - 1)];
        static uint8_t fake[] = { 1, 66, 0xc0, 31, 0xff, 0xe1, 0, 4, 0x67, 66, 0xc0, 31, 1, 0, 2, 0x68, 0xce };
        g_avcc = fake; g_avcc_len = sizeof fake;
        g_pic[0] = g_frame; g_pic_len[0] = g_frame_len; g_pic_idr[0] = 1; g_npic = 1;
    }
    free(g_frame_real ? NULL : b);   /* keep b when sps/pps point into it */
}

/* ------------------------------------------------------------------ screen stream */
static aes_ctr_ctx g_scr_ctr;
static int g_scr = -1, g_frames_sent, g_wrong_frame, g_body_frames;

static int screen_packet(int opcode, const uint8_t *body, size_t len)
{
    uint8_t hdr[128];
    memset(hdr, 0, sizeof hdr);
    hdr[0] = (uint8_t)len; hdr[1] = (uint8_t)(len >> 8); hdr[2] = (uint8_t)(len >> 16); hdr[3] = (uint8_t)(len >> 24);
    hdr[4] = (uint8_t)opcode;
    if (opcode == 1) {               /* header +16/+20: read as floats (converted to double) by the radio */
        float w = 800.0f, h = 480.0f;
        memcpy(hdr + 16, &w, 4);
        memcpy(hdr + 20, &h, 4);
    }
    if (opcode == 0) ntp_now(hdr + 8);   /* ignored unless header byte 6 bit 1 was set in opcode 1 */
    uint8_t *p = NULL;
    if (len) {
        p = malloc(len);
        memcpy(p, body, len);
        if (opcode == 0 && ++g_body_frames == g_wrong_frame) {
            /* wrong key for this body only; the right keystream still advances by len */
            static const uint8_t wk[16] = { 0xde, 0xad, 0xbe, 0xef, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
            aes_ctr_ctx bad;
            uint8_t *scratch = calloc(1, len);
            aes_ctr_init(&bad, wk, wk);
            aes_ctr_xor(&bad, p, len);
            aes_ctr_xor(&g_scr_ctr, scratch, len);
            free(scratch);
            say("screen: frame body #%d sent with a WRONG key (-W); the radio should decrypt garbage", g_body_frames);
        } else if (opcode == 0) aes_ctr_xor(&g_scr_ctr, p, len);
    }
    int rc = send_all(g_scr, hdr, sizeof hdr) || (len && send_all(g_scr, p, len)) ? -1 : 0;
    free(p);
    return rc;
}

/* next picture of the cycle; an IDR gets the avcC (opcode 1) in front of it, as decoders that join late need it */
static int g_pic_next;
static int send_picture(void)
{
    int k = g_pic_next++ % (g_npic ? g_npic : 1);
    if (g_pic_idr[k] && screen_packet(1, g_avcc, g_avcc_len)) return -1;
    if (screen_packet(0, g_pic[k], g_pic_len[k])) return -1;
    g_frames_sent++;
    return 0;
}

/* ------------------------------------------------------------------ audio RTP */
static int pcm_bit_info(int bit, int *rate, int *ch, int *bits)
{
    static const int rates[] = { 8000, 8000, 16000, 16000, 24000, 24000, 32000, 32000, 44100, 44100, 44100, 44100, 48000, 48000 };
    if (bit < 2 || bit > 15) return -1;
    *rate = rates[bit - 2];
    *ch = (bit & 1) ? 2 : 1;
    *bits = (bit == 12 || bit == 13) ? 24 : 16;
    return 0;
}

typedef struct { int fd; struct sockaddr_in to; uint16_t seq; uint32_t ts; int bytes, samples, sent; const char *name; } rtp_t;

static void rtp_send(rtp_t *r, int count)
{
    uint8_t b[12 + 4096];
    if (r->fd < 0 || r->bytes <= 0) return;
    for (int i = 0; i < count; i++) {
        memset(b, 0, 12 + (size_t)r->bytes);
        b[0] = 0x80; b[1] = (uint8_t)(0x60 | (r->sent == 0 ? 0x80 : 0));
        b[2] = (uint8_t)(r->seq >> 8); b[3] = (uint8_t)r->seq;
        b[4] = (uint8_t)(r->ts >> 24); b[5] = (uint8_t)(r->ts >> 16); b[6] = (uint8_t)(r->ts >> 8); b[7] = (uint8_t)r->ts;
        b[8] = 0x41; b[9] = 0x50; b[10] = 0x43; b[11] = 0x4c;   /* SSRC "APCL" */
        sendto(r->fd, b, 12 + (size_t)r->bytes, 0, (struct sockaddr *)&r->to, sizeof r->to);
        r->seq++; r->ts += (uint32_t)r->samples; r->sent++;
    }
}

/* ------------------------------------------------------------------ main */
static void on_alarm(int s) { (void)s; say("GLOBAL TIMEOUT, exiting"); _exit(9); }

int main(int argc, char **argv)
{
    int stop_after = 6, window = 30, quiet_s = 0, uuid_str = 0, devid_data = 0, auth = 0, no_audio = 0, modes = 1;
    long long conn_id = 0x1234567890ABLL;
    const char *frame_file = "/opt/phase3/frame.h264", *host = "127.0.0.1";
    int port = 5000;
    pthread_t th_ntp, th_evt, th_mic;
    int have_evt = 0, have_mic = 0, ok_session = 0, hard_fail = 0;
    resp_t r;

    gettimeofday(&g_t0, NULL);
    setvbuf(stdout, NULL, _IONBF, 0);
    signal(SIGPIPE, SIG_IGN);
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "-S")) return apcrypto_selftest(say);
        else if (!strcmp(a, "-U")) uuid_str = 1;
        else if (!strcmp(a, "-D")) devid_data = 1;
        else if (!strcmp(a, "-a")) auth = 1;
        else if (!strcmp(a, "-n")) no_audio = 1;
        else if (!strcmp(a, "-M")) modes = 0;
        else if (!strcmp(a, "-s") && i + 1 < argc) stop_after = atoi(argv[++i]);
        else if (!strcmp(a, "-T") && i + 1 < argc) window = atoi(argv[++i]);
        else if (!strcmp(a, "-Q") && i + 1 < argc) quiet_s = atoi(argv[++i]);
        else if (!strcmp(a, "-i") && i + 1 < argc) conn_id = strtoll(argv[++i], NULL, 0);
        else if (!strcmp(a, "-f") && i + 1 < argc) frame_file = argv[++i];
        else if (!strcmp(a, "-L") && i + 1 < argc) g_label = argv[++i];
        else if (!strcmp(a, "-p") && i + 1 < argc) port = atoi(argv[++i]);
        else if (!strcmp(a, "-W") && i + 1 < argc) g_wrong_frame = atoi(argv[++i]);
        else if (!strcmp(a, "-E")) g_evt_answer = 1;
        else if (!strcmp(a, "-m") && i + 1 < argc) {
            const char *v = argv[++i], *c = strchr(v, ',');
            g_modes_screen = atoi(v); if (c) g_modes_audio = atoi(c + 1);
        }
        else { say("unknown option %s (see source header)", a); return 2; }
    }
    signal(SIGALRM, on_alarm);
    alarm((unsigned)(window + quiet_s + 120));
    if (apcrypto_selftest(say)) return 3;
    say("options: stop-after=%d window=%ds silence=%ds sessionUUID=%s deviceID=%s auth-setup=%d audio=%d streamConnectionID=%lld",
        stop_after, window, quiet_s, uuid_str ? "string" : "data16", devid_data ? "data6" : "string", auth, !no_audio, conn_id);
    say("options: modesChanged=%s (screen %d, mainAudio %d) wrong-key frame=%d answer changeModes=%d",
        modes ? "yes" : "no", g_modes_screen, g_modes_audio, g_wrong_frame, g_evt_answer);

    static const uint8_t mac[6] = { 0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0xee };
    static const char mac_str[] = "02:AA:BB:CC:DD:EE";
    snprintf(g_devid_hdr, sizeof g_devid_hdr, "0x%02x%02x%02x%02x%02x%02x", mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);

    g_ctl = tcp_connect(host, port, 30);
    if (g_ctl < 0) { say("FAIL: cannot connect to %s:%d", host, port); return 1; }
    set_rcvtimeo(g_ctl, 15000);
    say("connected to %s:%d (control connection)", host, port);

    /* ---------------- step 1: /info ---------------- */
    say("===== step 1: GET /info, POST /info");
    bp_node *info = NULL;
    if (rtsp("GET", "/info", NULL, NULL, 0, &r, 0) == 200) info = bp_parse(r.body, r.blen);
    else { say("FAIL step 1: GET /info"); hard_fail = 1; }
    resp_free(&r);
    {
        bpw w; size_t bl; bpw_init(&w);
        int d = bpw_dict(&w), q = bpw_array(&w);
        bpw_push(&w, q, bpw_str(&w, "txtAirPlay"));
        bpw_set(&w, d, "qualifier", q);
        uint8_t *b = bpw_finish(&w, d, &bl);
        rtsp("POST", "/info", "application/x-apple-binary-plist", b, bl, &r, 0);
        resp_free(&r); free(b);
    }
    if (auth) {
        uint8_t body[33];
        int fd = open("/dev/urandom", O_RDONLY);
        body[0] = 1;
        if (fd < 0 || read(fd, body + 1, 32) != 32) memset(body + 1, 0x42, 32);
        if (fd >= 0) close(fd);
        body[1] &= 248; body[32] = (body[32] & 127) | 64;   /* any 32 bytes are a valid X25519 public value */
        say("auth-setup: client public key is random bytes (no ECDH done; only the reply layout is checked)");
        int st = rtsp("POST", "/auth-setup", "application/octet-stream", body, sizeof body, &r, 0);
        if (st == 200 && r.blen >= 40) {
            uint32_t cl = (uint32_t)r.body[32] << 24 | r.body[33] << 16 | r.body[34] << 8 | r.body[35];
            if (36 + cl + 4 <= r.blen) {
                const uint8_t *s = r.body + 36 + cl;
                uint32_t sl = (uint32_t)s[0] << 24 | s[1] << 16 | s[2] << 8 | s[3];
                say("auth-setup reply: serverPub 32 + certLen %u + cert + sigLen %u + sig; total %zu (%s)",
                    cl, sl, r.blen, 36 + cl + 4 + sl == r.blen ? "layout matches the doc" : "LAYOUT DIFFERS");
            }
        }
        resp_free(&r);
    }
    if (hard_fail || stop_after <= 1) goto done;

    /* ---------------- step 2: SETUP session ---------------- */
    say("===== step 2: SETUP session (no et/ekey)");
    int ntp_port = 0;
    g_ntp_fd = udp_bind(&ntp_port);
    pthread_create(&th_ntp, NULL, ntp_thread, NULL);
    say("NTP responder on UDP %d", ntp_port);
    int event_port = 0, timing_port = 0;
    {
        static uint8_t uuid[16] = { 0xa1, 0xb2, 0xc3, 0xd4, 0x11, 0x22, 0x43, 0x44, 0x95, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc };
        static const char uuid_s[] = "A1B2C3D4-1122-4344-9566-778899AABBCC";
        bpw w; size_t bl; bpw_init(&w);
        int d = bpw_dict(&w);
        bpw_set(&w, d, "deviceID", devid_data ? bpw_data(&w, mac, 6) : bpw_str(&w, mac_str));
        bpw_set(&w, d, "macAddress", devid_data ? bpw_data(&w, mac, 6) : bpw_str(&w, mac_str));
        bpw_set(&w, d, "name", bpw_str(&w, "apclient iPhone"));
        bpw_set(&w, d, "model", bpw_str(&w, "iPhone14,5"));
        bpw_set(&w, d, "sessionUUID", uuid_str ? bpw_str(&w, uuid_s) : bpw_data(&w, uuid, 16));
        bpw_set(&w, d, "sourceVersion", bpw_str(&w, "770.8.1"));
        bpw_set(&w, d, "osBuildVersion", bpw_str(&w, "22A3354"));
        bpw_set(&w, d, "osName", bpw_str(&w, "iPhone OS"));
        bpw_set(&w, d, "osVersion", bpw_str(&w, "18.0"));
        bpw_set(&w, d, "timingProtocol", bpw_str(&w, "NTP"));
        bpw_set(&w, d, "timingPort", bpw_int(&w, ntp_port));
        uint8_t *b = bpw_finish(&w, d, &bl);
        int st = rtsp("SETUP", "rtsp://127.0.0.1/1234567890", "application/x-apple-binary-plist", b, bl, &r, 0);
        free(b);
        bp_node *t = st == 200 ? bp_parse(r.body, r.blen) : NULL;
        event_port = (int)bp_get_int(t, "eventPort", 0);
        timing_port = (int)bp_get_int(t, "timingPort", 0);
        bp_free(t);
        resp_free(&r);
        if (st != 200) { say("FAIL step 2: SETUP session -> %d", st); hard_fail = 1; goto done; }
        ok_session = 1;
        say("session: radio eventPort=%d timingPort=%d", event_port, timing_port);
    }
    if (stop_after <= 2) goto done;

    /* ---------------- step 3: event channel ---------------- */
    say("===== step 3: connect to eventPort %d", event_port);
    if (event_port > 0 && (g_evt = tcp_connect(host, event_port, 3)) >= 0) {
        pthread_create(&th_evt, NULL, event_thread, NULL);
        have_evt = 1;
        say("event channel connected");
    } else say("WARN step 3: no event channel (port %d)", event_port);
    if (stop_after <= 3) { sleep(3); goto done; }

    /* ---------------- step 4: SETUP streams ---------------- */
    say("===== step 4: SETUP streams 110, 100, 101");
    int screen_port = 0, main_port = 0, alt_port = 0, mic_port = 0;
    int fmt_main = 0x10, fmt_alt = 0x8000;   /* defaults: PCM 16k mono / PCM 48k stereo (bit meanings [P]) */
    {
        const bp_node *af = bp_get(info, "audioFormats");
        for (int i = 0; af && af->type == BP_ARRAY && i < af->n; i++) {
            const bp_node *e = af->kids[i];
            int64_t ty = bp_get_int(e, "type", 0), in = bp_get_int(e, "audioInputFormats", 0), out = bp_get_int(e, "audioOutputFormats", 0);
            int64_t m = ty == 100 ? (in & out ? in & out : out) : out;
            if (!m) continue;
            int bit = 0;
            while (!((m >> bit) & 1)) bit++;
            if (ty == 100) fmt_main = 1 << bit;
            if (ty == 101) fmt_alt = 1 << bit;
        }
        say("audio formats chosen from /info: main(100)=0x%x alt(101)=0x%x", fmt_main, fmt_alt);
    }
    for (int s = 0; s < 3; s++) {
        int type = s == 0 ? 110 : s == 1 ? 100 : 101;
        if (type != 110 && no_audio) continue;
        bpw w; size_t bl; bpw_init(&w);
        int d = bpw_dict(&w), arr = bpw_array(&w), st = bpw_dict(&w);
        bpw_set(&w, st, "type", bpw_int(&w, type));
        if (type == 110) bpw_set(&w, st, "streamConnectionID", bpw_int(&w, conn_id));
        if (type == 100) {
            g_mic_fd = udp_bind(&mic_port);
            bpw_set(&w, st, "audioFormat", bpw_int(&w, fmt_main));
            bpw_set(&w, st, "audioLatencyMs", bpw_int(&w, 50));
            bpw_set(&w, st, "audioType", bpw_str(&w, "default"));
            bpw_set(&w, st, "dataPort", bpw_int(&w, mic_port));
        }
        if (type == 101) {
            bpw_set(&w, st, "audioFormat", bpw_int(&w, fmt_alt));
            bpw_set(&w, st, "audioLatencyMs", bpw_int(&w, 50));
        }
        bpw_push(&w, arr, st);
        bpw_set(&w, d, "streams", arr);
        uint8_t *b = bpw_finish(&w, d, &bl);
        int rc = rtsp("SETUP", "rtsp://127.0.0.1/1234567890", "application/x-apple-binary-plist", b, bl, &r, 0);
        free(b);
        bp_node *t = rc == 200 ? bp_parse(r.body, r.blen) : NULL;
        const bp_node *sa = bp_get(t, "streams");
        int dp = 0;
        for (int i = 0; sa && sa->type == BP_ARRAY && i < sa->n; i++)
            if (bp_get_int(sa->kids[i], "type", 0) == type) dp = (int)bp_get_int(sa->kids[i], "dataPort", 0);
        bp_free(t);
        resp_free(&r);
        say("stream %d: status %d, radio dataPort %d", type, rc, dp);
        if (type == 110) screen_port = dp;
        if (type == 100) main_port = dp;
        if (type == 101) alt_port = dp;
        if (rc != 200) { say("FAIL step 4: SETUP stream %d -> %d", type, rc); hard_fail = 1; goto done; }
    }
    if (g_mic_fd >= 0) { pthread_create(&th_mic, NULL, mic_thread, NULL); have_mic = 1; }
    {   /* the key the radio should have derived (doc section 5: zero master key without ekey) */
        uint8_t master[16] = { 0 }, h[64], key[16], iv[16];
        char lab[64], hk[40], hi[40];
        sha512_ctx c;
        snprintf(lab, sizeof lab, "AirPlayStreamKey%llu", (unsigned long long)conn_id);
        sha512_init(&c); sha512_update(&c, lab, strlen(lab)); sha512_update(&c, master, 16); sha512_final(&c, h);
        memcpy(key, h, 16);
        snprintf(lab, sizeof lab, "AirPlayStreamIV%llu", (unsigned long long)conn_id);
        sha512_init(&c); sha512_update(&c, lab, strlen(lab)); sha512_update(&c, master, 16); sha512_final(&c, h);
        memcpy(iv, h, 16);
        aes_ctr_init(&g_scr_ctr, key, iv);
        hex16(hk, key, 16); hex16(hi, iv, 16);
        say("screen key (our derivation, master = 16 zero bytes, id %llu): key=%s iv=%s", (unsigned long long)conn_id, hk, hi);
    }
    if (stop_after <= 4) goto done;

    /* ---------------- step 5: RECORD + data ---------------- */
    say("===== step 5: RECORD, screen data, audio RTP");
    if (rtsp("RECORD", "rtsp://127.0.0.1/1234567890", NULL, NULL, 0, &r, 0) != 200) {
        resp_free(&r); say("FAIL step 5: RECORD"); hard_fail = 1; goto done;
    }
    resp_free(&r);
    if (modes) {   /* what a wired iPhone sends after RECORD: it owns the screen (entity 1 = controller) */
        send_modes(g_modes_screen, g_modes_audio, "after RECORD");
        usleep(300000);
    }
    load_h264(frame_file);
    rtp_t rm, ra;
    memset(&rm, 0, sizeof rm); memset(&ra, 0, sizeof ra); rm.fd = ra.fd = -1;
    if (!no_audio) {
        int rate, ch, bits;
        rm.fd = g_mic_fd; ra.fd = socket(AF_INET, SOCK_DGRAM, 0);
        rm.to.sin_family = ra.to.sin_family = AF_INET;
        inet_pton(AF_INET, host, &rm.to.sin_addr); inet_pton(AF_INET, host, &ra.to.sin_addr);
        rm.to.sin_port = htons((uint16_t)main_port); ra.to.sin_port = htons((uint16_t)alt_port);
        rm.name = "main"; ra.name = "alt";
        for (int k = 0; k < 2; k++) {
            rtp_t *x = k ? &ra : &rm;
            int fmt = k ? fmt_alt : fmt_main, bit = 0;
            while (fmt && !((fmt >> bit) & 1)) bit++;
            if (pcm_bit_info(bit, &rate, &ch, &bits) == 0) {
                x->samples = rate / 100;
                x->bytes = x->samples * ch * bits / 8;
                say("audio %s: format bit %d -> PCM %d/%d/%d, %d bytes per 10 ms packet to UDP %d", x->name, bit, rate, bits, ch, x->bytes, ntohs(x->to.sin_port));
            } else say("audio %s: format 0x%x is not PCM here, no RTP sent", x->name, fmt);
        }
    }
    if (screen_port > 0 && (g_scr = tcp_connect(host, screen_port, 3)) >= 0) {
        int sndbuf = 1 << 20;
        setsockopt(g_scr, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof sndbuf);
        say("screen data connection to %d open", screen_port);
        hexline("avcC (opcode 1, plain, sent before every IDR)", g_avcc, g_avcc_len, 32);
        for (int k = 0; k < g_npic; k++) {
            char w[48];
            snprintf(w, sizeof w, "picture %d plaintext start (%s)", k, g_pic_idr[k] ? "IDR" : "P");
            hexline(w, g_pic[k], g_pic_len[k], 24);
        }
        if (send_picture()) say("screen send failed (first picture)");
        say("SCREENSHOT-POINT frames-sent: %d pictures (%s); then one picture a second", g_frames_sent, g_frame_real ? "x264" : "synthetic");
    } else say("WARN: no screen data connection (port %d)", screen_port);

    for (int tick = 0; tick < window * 10 && !g_stop; tick++) {
        usleep(100000);
        if (tick % 10 == 4 && g_scr >= 0 && screen_packet(2, NULL, 0)) { say("screen heartbeat failed: radio closed the screen connection"); close(g_scr); g_scr = -1; }
        if (tick % 10 == 9 && g_scr >= 0 && send_picture()) { say("screen picture send failed"); close(g_scr); g_scr = -1; }
        if (tick % 20 == 19) {
            int st = rtsp("POST", "/feedback", NULL, NULL, 0, &r, tick > 20);
            if (st != 200) say("feedback -> %d", st);
            resp_free(&r);
            if (st < 0) { hard_fail = 1; break; }
        }
        if (tick < 10) { rtp_send(&rm, 10); rtp_send(&ra, 10); }
        if (tick == window * 5) say("SCREENSHOT-POINT mid-window: frames %d, NTP requests %d, events %d, mic packets %d", g_frames_sent, g_ntp_count, g_evt_count, g_mic_count);
    }
    say("window over: frames sent %d, audio RTP sent main %d alt %d, NTP requests %d, events %d, mic packets %d",
        g_frames_sent, rm.sent, ra.sent, g_ntp_count, g_evt_count, g_mic_count);
    if (hard_fail || stop_after <= 5) goto done;

    /* ---------------- step 6 ---------------- */
    say("===== step 6: GET_PARAMETER, SET_PARAMETER, silence %ds, TEARDOWN", quiet_s);
    rtsp("GET_PARAMETER", "rtsp://127.0.0.1/1234567890", "text/parameters", "name\r\n", 6, &r, 0); resp_free(&r);
    rtsp("SET_PARAMETER", "rtsp://127.0.0.1/1234567890", "text/parameters", "volume: -15.000000\r\n", 20, &r, 0); resp_free(&r);
    for (int s = 0; s < quiet_s && !g_stop; s++) {
        sleep(1);
        if (s % 2 == 1) {
            int st = rtsp("POST", "/feedback", NULL, NULL, 0, &r, 1);
            resp_free(&r);
            if (st != 200) { say("silence t+%ds: feedback -> %d", s + 1, st); if (st < 0) break; }
        }
        if (g_scr >= 0 && s % 5 == 4) say("silence t+%ds: screen connection still open (NTP %d, events %d)", s + 1, g_ntp_count, g_evt_count);
    }

done:
    if (ok_session) {
        say("===== TEARDOWN");
        rtsp("TEARDOWN", "rtsp://127.0.0.1/1234567890", NULL, NULL, 0, &r, 0);
        resp_free(&r);
    }
    sleep(1);
    g_stop = 1;
    if (have_evt) pthread_join(th_evt, NULL);
    if (g_ntp_fd >= 0) pthread_join(th_ntp, NULL);
    if (have_mic) pthread_join(th_mic, NULL);
    say("summary: %s; NTP requests %d, events %d, mic packets %d, frames %d",
        hard_fail ? "STOPPED AT A HARD FAILURE" : "all requested steps ran", g_ntp_count, g_evt_count, g_mic_count, g_frames_sent);
    bp_free(info);
    if (g_scr >= 0) close(g_scr);
    if (g_evt >= 0) close(g_evt);
    close(g_ctl);
    return hard_fail;
}
