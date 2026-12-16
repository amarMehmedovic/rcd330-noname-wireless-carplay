/*
 * wcpbind: puts the dual-mode device plug-in (wcpdev.so) in front of the stock
 * /opt/lib/libCarPlayPlatformDevice.so with two bind mounts, without writing to flash.
 * See docs/design/dual-mode-plugin.md, "Installation". NOT RUN ON THE REAL RADIO YET.
 *
 *   wcpbind on [wrapper]   (default wrapper: /opt/wcp/plugin/wcpdev.so)
 *       1. refuses in update mode, if already bound, or if any process already maps the plug-in
 *          (too late for this boot: stock stays, which is safe);
 *       2. checks that the wrapper is exactly the file built with this program (size and SHA-256, baked
 *          in at build time: a truncated or damaged copy is refused), carries its marker and expects the
 *          stock file at ALIAS, and that the stock file is the 5614 one (size and revision string, also
 *          baked in at build time, read from the owner's update file by plugin/build.sh);
 *       3. bind-mounts the stock file to ALIAS (in /tmp, RAM only) and checks it reads back identical;
 *       4. bind-mounts the wrapper over the stock path and checks it reads back as the built wrapper,
 *          byte for byte; on any failure it undoes step 3 and the radio stays stock.
 *   wcpbind off            lazy-unmounts both (processes that already loaded a file keep it)
 *   wcpbind status         prints the mounts and which processes map which file
 *   wcpbind check [wrapper]  only checks the wrapper's size and SHA-256 (exit 0 = the built one); no mounts
 *
 * Calls mount(2) directly: the radio's own busybox mount may lack bind support (not checked; the
 * emulator's /bin/mount is a shim) and our package's busybox is built without mount.
 * Exit 0 = done (or nothing to do), 1 = refused or failed (radio left stock).
 * Log: $WCP_BIND_LOG (absolute path; run.sh may point it at the SD card), default /tmp/wcp/wcpbind.log;
 * at most 1 MiB, every line fsync'ed (a handful of lines per boot). Also on stdout.
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#define STOCK "/opt/lib/libCarPlayPlatformDevice.so"
#define ALIAS_DIR "/tmp/wcp/stock"
#define ALIAS ALIAS_DIR "/libCarPlayPlatformDevice.so"
#define WRAPPER_DEFAULT "/opt/wcp/plugin/wcpdev.so"
#define LOG_DEFAULT "/tmp/wcp/wcpbind.log"
#define LOG_MAX (1024 * 1024)
#define MARKER "WCPDEV-WRAPPER-1 " ALIAS
/* Given by plugin/build.sh, never written here (nothing from the radio's files in the repository):
 *   WCP_STOCK_SIZE, WCP_STOCK_REV       the 5614 stock plug-in's file size and the revision string it carries,
 *                                       read from the owner's update file at build time;
 *   WCP_WRAPPER_SIZE, WCP_WRAPPER_SHA256  the wcpdev.so built in the same run (after strip), lower-case hex. */
#if !defined(WCP_STOCK_SIZE) || !defined(WCP_STOCK_REV) || !defined(WCP_WRAPPER_SIZE) || !defined(WCP_WRAPPER_SHA256)
#error "build wcpbind with plugin/build.sh: WCP_STOCK_SIZE, WCP_STOCK_REV, WCP_WRAPPER_SIZE, WCP_WRAPPER_SHA256"
#endif
#define MAXF (256 * 1024)

static void say(const char *fmt, ...)
{
    char line[400];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    char up[32] = "?";
    int fd = open("/proc/uptime", O_RDONLY);
    if (fd >= 0) {
        int n = read(fd, up, sizeof up - 1);
        up[n > 0 ? n : 0] = 0;
        char *sp = strchr(up, ' ');
        if (sp)
            *sp = 0;
        close(fd);
    }
    printf("wcpbind: %s\n", line);
    fflush(stdout);
    const char *lp = getenv("WCP_BIND_LOG");
    if (!lp || lp[0] != '/')
        lp = LOG_DEFAULT;
    fd = open(lp, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (fd < 0 && strcmp(lp, LOG_DEFAULT))
        fd = open(LOG_DEFAULT, O_WRONLY | O_APPEND | O_CREAT, 0644);
    if (fd >= 0) {
        char out[460];
        int n = snprintf(out, sizeof out, "%s [%d] %s\n", up, (int)getpid(), line);
        if (n > (int)sizeof out - 1)
            n = sizeof out - 1;
        off_t size = lseek(fd, 0, SEEK_END);
        if (size >= 0 && size + n < LOG_MAX && write(fd, out, n) == n)
            fsync(fd);
        close(fd);
    }
}

/* Whole file into buf (at most MAXF bytes). Returns the length, -1 on error or if larger. */
static long slurp(const char *path, char *buf)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        return -1;
    long n = 0;
    for (;;) {
        long r = read(fd, buf + n, MAXF - n);
        if (r < 0) {
            close(fd);
            return -1;
        }
        if (r == 0)
            break;
        n += r;
        if (n == MAXF) {
            close(fd);
            return -1;
        }
    }
    close(fd);
    return n;
}

static int contains(const char *buf, long n, const char *s)
{
    return memmem(buf, n, s, strlen(s)) != 0;
}

/* SHA-256 (FIPS 180-4) of buf, as 64 lower-case hex characters in out[65]. Small and slow; files here are < 256 KiB. */
static void sha256_hex(const unsigned char *buf, unsigned long n, char *out)
{
    static const unsigned int k[64] = {
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};
    unsigned int h[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    unsigned long total = n + 9, blocks = (total + 63) / 64;
#define ROR(x, r) (((x) >> (r)) | ((x) << (32 - (r))))
    for (unsigned long bl = 0; bl < blocks; bl++) {
        unsigned char c[64];
        for (int i = 0; i < 64; i++) {
            unsigned long at = bl * 64 + i;
            unsigned long long bits = (unsigned long long)n * 8;
            if (at < n)
                c[i] = buf[at];
            else if (at == n)
                c[i] = 0x80;
            else if (at >= blocks * 64 - 8)
                c[i] = (unsigned char)(bits >> (8 * (blocks * 64 - 1 - at)));
            else
                c[i] = 0;
        }
        unsigned int w[64], a[8];
        for (int i = 0; i < 16; i++)
            w[i] = (unsigned int)c[4 * i] << 24 | (unsigned int)c[4 * i + 1] << 16 | (unsigned int)c[4 * i + 2] << 8 | c[4 * i + 3];
        for (int i = 16; i < 64; i++) {
            unsigned int s0 = ROR(w[i - 15], 7) ^ ROR(w[i - 15], 18) ^ (w[i - 15] >> 3);
            unsigned int s1 = ROR(w[i - 2], 17) ^ ROR(w[i - 2], 19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16] + s0 + w[i - 7] + s1;
        }
        memcpy(a, h, sizeof a);
        for (int i = 0; i < 64; i++) {
            unsigned int t1 = a[7] + (ROR(a[4], 6) ^ ROR(a[4], 11) ^ ROR(a[4], 25)) + ((a[4] & a[5]) ^ (~a[4] & a[6])) + k[i] + w[i];
            unsigned int t2 = (ROR(a[0], 2) ^ ROR(a[0], 13) ^ ROR(a[0], 22)) + ((a[0] & a[1]) ^ (a[0] & a[2]) ^ (a[1] & a[2]));
            memmove(a + 1, a, 7 * sizeof a[0]);
            a[4] += t1;
            a[0] = t1 + t2;
        }
        for (int i = 0; i < 8; i++)
            h[i] += a[i];
    }
#undef ROR
    for (int i = 0; i < 8; i++)
        sprintf(out + 8 * i, "%08x", h[i]);
    out[64] = 0;
}

/* The wrapper is exactly the wcpdev.so this wcpbind was built with (a full /opt can leave a truncated copy). */
static int is_built_wrapper(const char *buf, long n)
{
    char hex[65];
    if (n != (long)(WCP_WRAPPER_SIZE))
        return 0;
    sha256_hex((const unsigned char *)buf, (unsigned long)n, hex);
    return !strcmp(hex, WCP_WRAPPER_SHA256);
}

static int mounted_at(const char *target) /* listed in /proc/mounts as a mount point */
{
    FILE *f = fopen("/proc/mounts", "r");
    if (!f)
        return -1;
    char line[1024];
    int found = 0;
    while (fgets(line, sizeof line, f)) { /* "dev mountpoint type opts 0 0"; no fscanf (C23 redirect) */
        char *sp = strchr(line, ' ');
        if (!sp)
            continue;
        char *mp = sp + 1, *end = strchr(mp, ' ');
        if (end)
            *end = 0;
        if (!strcmp(mp, target))
            found = 1;
    }
    fclose(f);
    return found;
}

/* Which processes map a file whose name ends in libCarPlayPlatformDevice.so or wcpdev.so.
 * Returns the number of processes found; prints them if verbose. */
static int scan_maps(int verbose)
{
    DIR *d = opendir("/proc");
    if (!d)
        return -1;
    struct dirent *de;
    int count = 0;
    while ((de = readdir(d))) {
        if (de->d_name[0] < '1' || de->d_name[0] > '9')
            continue;
        char p[300], line[512], comm[64] = "?";
        snprintf(p, sizeof p, "/proc/%s/comm", de->d_name);
        FILE *c = fopen(p, "r");
        if (c) {
            if (fgets(comm, sizeof comm, c))
                comm[strcspn(comm, "\n")] = 0;
            fclose(c);
        }
        snprintf(p, sizeof p, "/proc/%s/maps", de->d_name);
        FILE *m = fopen(p, "r");
        if (!m)
            continue;
        int hit = 0;
        while (fgets(line, sizeof line, m))
            if (strstr(line, "libCarPlayPlatformDevice.so") || strstr(line, "wcpdev.so")) {
                if (verbose && hit == 0)
                    say("  pid %s (%s) maps: %s", de->d_name, comm, strchr(line, '/') ? strchr(line, '/') : line);
                hit = 1;
            }
        fclose(m);
        count += hit;
    }
    closedir(d);
    return count;
}

/* Update mode exactly as rcS decides it: a flag.ini line equal to one of these three. Normal-state values
 * (FLAG_UPDATE_SUCCESS, FLAG_UPDATE_UNKNOW, ... in sysupdate's strings) also contain "FLAG_UPDATE". */
static int in_update_mode(void)
{
    char b[512], *save = 0;
    int fd = open("/sysupdate/flag.ini", O_RDONLY);
    if (fd < 0)
        return 0; /* the normal-mode emulator has no flag.ini; rcS treats that as normal mode too */
    int n = read(fd, b, sizeof b - 1);
    close(fd);
    b[n > 0 ? n : 0] = 0;
    for (char *l = strtok_r(b, "\r\n", &save); l; l = strtok_r(0, "\r\n", &save)) {
        while (*l == ' ' || *l == '\t')
            l++;
        char *e = l + strlen(l);
        while (e > l && (e[-1] == ' ' || e[-1] == '\t'))
            *--e = 0;
        if (!strcmp(l, "FLAG_UPDATE_HOST") || !strcmp(l, "FLAG_UPDATE_VIP") || !strcmp(l, "FLAG_UPDATE_HOST_ERROR"))
            return 1;
    }
    return 0;
}

static int cmd_off(void)
{
    int rc = 0;
    if (mounted_at(STOCK) == 1) {
        if (umount2(STOCK, MNT_DETACH) == 0)
            say("unmounted %s", STOCK);
        else {
            say("umount %s: %s", STOCK, strerror(errno));
            rc = 1;
        }
    }
    if (mounted_at(ALIAS) == 1) {
        if (umount2(ALIAS, MNT_DETACH) == 0)
            say("unmounted %s", ALIAS);
        else {
            say("umount %s: %s", ALIAS, strerror(errno));
            rc = 1;
        }
    }
    return rc;
}

static int cmd_on(const char *wrapper)
{
    static char a[MAXF], b[MAXF], w[MAXF];
    long na, nb, nw;

    if (in_update_mode()) {
        say("update mode: nothing done");
        return 1;
    }
    if (mounted_at(STOCK) == 1) {
        nb = slurp(STOCK, b);
        if (nb > 0 && contains(b, nb, MARKER)) {
            say("already on");
            return 0;
        }
        say("%s is already a mount point, but not ours: nothing done", STOCK);
        return 1;
    }
    int users = scan_maps(1);
    if (users != 0) {
        say("too late for this boot: %d process(es) already map the plug-in (or /proc unreadable); stock stays",
            users);
        return 1;
    }
    /* the wrapper must be exactly the one built with this program, whole */
    nw = slurp(wrapper, w);
    if (nw <= 0 || !is_built_wrapper(w, nw)) {
        say("%s is missing, damaged or not the built wrapper (size %ld, want %ld and its SHA-256): nothing done", wrapper,
            nw, (long)(WCP_WRAPPER_SIZE));
        return 1;
    }
    if (!contains(w, nw, MARKER)) {
        say("%s is not a wrapper for %s: nothing done", wrapper, ALIAS);
        return 1;
    }
    /* the stock file must be the one this wrapper was written for */
    na = slurp(STOCK, a);
    if (na != (long)(WCP_STOCK_SIZE) || !contains(a, na, WCP_STOCK_REV) || contains(a, na, "WCPDEV-WRAPPER")) {
        say("%s is not the 5614 stock plug-in (size %ld): nothing done", STOCK, na);
        return 1;
    }
    /* 1: the stock file, reachable under ALIAS (RAM only) */
    mkdir(ALIAS_DIR, 0755); /* /tmp/wcp itself is made in main */
    if (mounted_at(ALIAS) != 1) {
        int fd = open(ALIAS, O_WRONLY | O_CREAT, 0444);
        if (fd < 0) {
            say("cannot create %s: %s", ALIAS, strerror(errno));
            return 1;
        }
        close(fd);
        if (mount(STOCK, ALIAS, 0, MS_BIND, 0) != 0) {
            say("bind %s -> %s: %s; nothing done", STOCK, ALIAS, strerror(errno));
            return 1;
        }
    }
    nb = slurp(ALIAS, b);
    if (nb != na || memcmp(a, b, na) != 0) {
        say("%s does not read back as the stock file; undone", ALIAS);
        umount2(ALIAS, MNT_DETACH);
        return 1;
    }
    /* 2: the wrapper over the stock path */
    if (mount(wrapper, STOCK, 0, MS_BIND, 0) != 0) {
        say("bind %s -> %s: %s; undone", wrapper, STOCK, strerror(errno));
        umount2(ALIAS, MNT_DETACH);
        return 1;
    }
    nb = slurp(STOCK, b);
    if (nb != nw || memcmp(b, w, nw) != 0) {
        say("%s does not read back as the wrapper; undone", STOCK);
        umount2(STOCK, MNT_DETACH);
        umount2(ALIAS, MNT_DETACH);
        return 1;
    }
    say("on: %s now serves %s; stock plug-in at %s", STOCK, wrapper, ALIAS);
    return 0;
}

int main(int argc, char **argv)
{
    const char *cmd = argc > 1 ? argv[1] : "";
    mkdir("/tmp/wcp", 0755); /* RAM; for the default log and the alias */
    if (!strcmp(cmd, "on"))
        return cmd_on(argc > 2 ? argv[2] : WRAPPER_DEFAULT);
    if (!strcmp(cmd, "off"))
        return cmd_off();
    if (!strcmp(cmd, "check")) { /* only the wrapper test (build machine, emulator): no mounts */
        static char w[MAXF];
        const char *p = argc > 2 ? argv[2] : WRAPPER_DEFAULT;
        long n = slurp(p, w);
        int ok = n > 0 && is_built_wrapper(w, n);
        say("check %s: %s (size %ld)", p, ok ? "the built wrapper" : "NOT the built wrapper", n);
        return ok ? 0 : 1;
    }
    if (!strcmp(cmd, "status")) {
        say("%s: %s; %s: %s; update mode: %s", STOCK, mounted_at(STOCK) == 1 ? "bound" : "stock", ALIAS,
            mounted_at(ALIAS) == 1 ? "bound" : "absent", in_update_mode() ? "yes" : "no");
        scan_maps(1);
        return 0;
    }
    fprintf(stderr, "usage: wcpbind on [wrapper] | off | status | check [wrapper]\n");
    return 2;
}
