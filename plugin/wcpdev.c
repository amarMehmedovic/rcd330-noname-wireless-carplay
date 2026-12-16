/*
 * Dual-mode CarPlay device plug-in for the RCD 330 "Noname" 187B, software 5614 (CarPlay 210.81).
 * See docs/design/dual-mode-plugin.md. NOT RUN ON THE REAL RADIO YET.
 *
 * It is installed in place of /opt/lib/libCarPlayPlatformDevice.so with a bind mount (plugin/wcpbind.c);
 * the stock file stays untouched on flash and is reachable under ORIG_PATH (a second bind mount).
 *
 * Rule 1, always: every call goes to the stock plug-in with the same arguments, and its return value
 * comes back unchanged. The caller gets the stock plug-in's own handle. Nothing is filtered, delayed or
 * reordered. Events from the stock plug-in reach carplayd unchanged: with events=1 (default, for the
 * owner's car logs) they pass through a logging relay that calls carplayd's callback with the same
 * event, value and context in the same thread before returning; with events=0 the stock plug-in gets
 * carplayd's callback and context directly.
 *
 * Rule 2, wireless only: after a forwarded CarPlayDeviceActivateNetwork(h, x, 1) that returned 0 and was
 * not the first such call for this handle (the first is made inside CarPlayDeviceCreate), the wrapper
 * ADDS one callback, "network ready" (event 0x1004), as the emulator stand-in devshim does. Only when
 * all of these hold at that moment (wireless_ok below):
 *   - WCP_TMP/wireless-session exists, was written in the last FLAG_MAX_AGE seconds (by /proc/uptime),
 *     and names a live process (the translator) and a network interface that exists (the Wi-Fi dongle);
 *   - usb0 (wired CarPlay's network) is not in use: absent, or its operstate is unknown, down, lowerlayerdown
 *     or notpresent (the car, 16 Dec 2026: usb0 exists from boot with operstate "unknown" and no cable, and is
 *     "up" during a cable session; unreadable or any other state counts as in use);
 *   - no Apple USB device (vendor 05ac) is present (and USB is readable).
 * Any doubt or error: no event, i.e. exactly the stock behaviour. A second 0x1004 (if the stock code also
 * sent one) is dropped by libCarPlayDevice's state machine (SM3 state 1 has no entry for it).
 *
 * Not done on purpose: no constructor (carplay_App also loads this file, as a DT_NEEDED it never calls),
 * no threads, no handle wrapping, no other events, no exported symbols beyond the 11 that
 * libCarPlayPlatform.so looks up (the stock plug-in resolves its own Device* and gb* symbols through the
 * global scope first; we must not shadow them). The Bonjour swap in libCarPlayPlatform.so is left alone.
 *
 * Log and settings (carplayd's environment is not ours): WCP_ETC/plugin.conf (installed, read at boot), then
 * WCP_TMP/plugin.conf (written by run.sh later) overriding it, lines
 *   log=<absolute file>   default WCP_TMP/devplugin.log (RAM); e.g. the SD card's wcp-plugin.txt
 *   events=0|1            default 1: log every callback event through the relay (chosen at Init, i.e. at boot)
 * re-read at every Init and ActivateNetwork. The log stops at LOG_MAX; important lines are fsync'ed.
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define EXPORT __attribute__((visibility("default")))

#ifndef ORIG_PATH
#define ORIG_PATH "/tmp/wcp/stock/libCarPlayPlatformDevice.so"
#endif
#ifndef WCP_TMP /* overridden only by the build-machine test (plugin/test) */
#define WCP_TMP "/tmp/wcp"
#endif
#ifndef WCP_SYS
#define WCP_SYS "/sys"
#endif
#define FLAG_PATH WCP_TMP "/wireless-session"
#ifndef WCP_ETC
#define WCP_ETC "/opt/wcp/plugin"
#endif
#define CONF_BASE WCP_ETC "/plugin.conf" /* installed with the package: the boot-time setting */
#define CONF_PATH WCP_TMP "/plugin.conf" /* written by run.sh later; overrides the base file */
#define LOG_DEFAULT WCP_TMP "/devplugin.log"
#define LOG_MAX (1024 * 1024)
#define FLAG_MAX_AGE 60 /* seconds between the translator writing the flag and CarPlayStart */
#define EV_NETWORK_READY 0x1004
#define MAX_HANDLES 8

/* wcpbind looks for this marker (in the file bytes) to tell the wrapper from the stock file. Not exported. */
static const char wcpdev_marker[] __attribute__((used)) = "WCPDEV-WRAPPER-1 " ORIG_PATH;

typedef uint32_t u32;
typedef void (*cb_t)(void *ctx, u32 event, u32 value);
typedef int (*init_t)(void **out, const void *cfg, const char *ifname, cb_t cb, void *ctx);
/* libCarPlayPlatform.so calls every other slot with r0..r3 only (push {r3,lr}; blx), so forwarding the
 * four argument registers unchanged is exact whatever the real argument count (0..4). A register is a
 * uintptr_t (32 bits on the radio; 64 in the build-machine test, where pointers are 64 bits). */
typedef uintptr_t w;
typedef int (*fn4_t)(w, w, w, w);

enum { F_DEINIT, F_GETINFO, F_GETUSBMODE, F_SETUSBMODE, F_ACTNET, F_STARTBJ, F_STOPBJ, F_OPENIAP2,
       F_CLOSEIAP2, F_ROLESWITCH, F_N };
static const char *const fn_names[F_N] = {
    "CarPlayPlatformDeviceDeInit", "CarPlayDeviceGetInfo", "CarPlayDeviceGetUSBMode",
    "CarPlayDeviceSetUSBMode", "CarPlayDeviceActivateNetwork", "CarPlayDeviceStartBonjour",
    "CarPlayDeviceStopBonjour", "CarPlayDeviceOpenIAP2", "CarPlayDeviceCloseIAP2",
    "CarPlayDeviceSendRoleSwitchCmd",
};

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;    /* stock symbols and the handle table */
static pthread_mutex_t loglock = PTHREAD_MUTEX_INITIALIZER; /* log path and writes */
static init_t r_init;
static fn4_t r_fn[F_N];
static char log_path[200] = LOG_DEFAULT;
static int events_on = 1;

/* One entry per device object. Entries are static and never freed: the relay context handed to the
 * stock plug-in stays valid for the life of the process. cb/ctx are set before the stock Init and
 * not changed while the entry is in use. */
static struct ent {
    int used;
    void *h;  /* the stock handle (0 until Init returned) */
    cb_t cb;  /* carplayd's callback and context */
    void *ctx;
    int on_calls;
} tab[MAX_HANDLES];

/* ---------- small helpers (no stdio streams kept open, nothing allocated) ---------- */

static int read_small(const char *path, char *buf, int size)
{
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;
    int n = read(fd, buf, size - 1);
    close(fd);
    if (n < 0)
        return -1;
    buf[n] = 0;
    return n;
}

/* Decimal digits at *pp (no sign); advances *pp. Own parser: Ubuntu's headers turn strtol into
 * __isoc23_strtol, which the radio's glibc 2.13 lacks. */
static long parse_ul(const char **pp)
{
    long v = 0;
    const char *p = *pp;
    while (*p >= '0' && *p <= '9' && v < 100000000L)
        v = v * 10 + (*p++ - '0');
    *pp = p;
    return v;
}

static long uptime_cs(void) /* /proc/uptime in 1/100 s, -1 on error */
{
    char b[64];
    if (read_small("/proc/uptime", b, sizeof b) <= 0)
        return -1;
    long s = 0, f = 0;
    char *p = b;
    while (*p >= '0' && *p <= '9')
        s = s * 10 + (*p++ - '0');
    if (*p == '.') {
        p++;
        for (int i = 0; i < 2; i++)
            f = f * 10 + ((*p >= '0' && *p <= '9') ? (*p++ - '0') : 0);
    }
    return s * 100 + f;
}

/* imp = 1: fsync after the line (mode decisions, events, errors). Never called with `lock` held. */
static void vlog(int imp, const char *fmt, va_list ap)
{
    char line[400];
    long t = uptime_cs();
    int n = snprintf(line, sizeof line, "%ld.%02ld %d:%lx ", t / 100, t % 100, (int)getpid(),
                     (unsigned long)pthread_self() & 0xffff);
    n += vsnprintf(line + n, sizeof line - n - 1, fmt, ap);
    if (n > (int)sizeof line - 2)
        n = sizeof line - 2;
    line[n++] = '\n';
    pthread_mutex_lock(&loglock);
    int fd = open(log_path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0 && strcmp(log_path, LOG_DEFAULT)) /* SD card gone? fall back to RAM */
        fd = open(LOG_DEFAULT, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    if (fd >= 0) {
        off_t size = lseek(fd, 0, SEEK_END);
        if (size >= 0 && size < LOG_MAX) {
            if (size + n >= LOG_MAX) {
                static const char full[] = "(log full)\n";
                memcpy(line, full, sizeof full - 1);
                n = sizeof full - 1;
            }
            if (write(fd, line, n) == n && imp)
                fsync(fd);
        }
        close(fd);
    }
    pthread_mutex_unlock(&loglock);
}
static void say(const char *fmt, ...) { va_list ap; va_start(ap, fmt); vlog(0, fmt, ap); va_end(ap); }
static void note(const char *fmt, ...) { va_list ap; va_start(ap, fmt); vlog(1, fmt, ap); va_end(ap); }

static void conf_file(const char *path, char *logp, int logsize, int *ev)
{
    char b[512], *save = 0;
    if (read_small(path, b, sizeof b) <= 0)
        return;
    for (char *l = strtok_r(b, "\r\n", &save); l; l = strtok_r(0, "\r\n", &save)) {
        if (!strncmp(l, "log=", 4) && l[4] == '/' && (int)strlen(l + 4) < logsize)
            snprintf(logp, logsize, "%s", l + 4);
        else if (!strncmp(l, "events=", 7))
            *ev = l[7] != '0';
    }
}

static void load_conf(void)
{
    char newlog[200] = LOG_DEFAULT;
    int ev = 1;
    conf_file(CONF_BASE, newlog, sizeof newlog, &ev);
    conf_file(CONF_PATH, newlog, sizeof newlog, &ev);
    pthread_mutex_lock(&loglock);
    int changed = strcmp(newlog, log_path) != 0;
    memcpy(log_path, newlog, sizeof log_path);
    events_on = ev;
    pthread_mutex_unlock(&loglock);
    if (changed)
        note("log now at %s (events=%d); stock plug-in %s", newlog, ev, ORIG_PATH);
}

/* ---------- the stock plug-in ---------- */

/* Our own address, to refuse loading ourselves (e.g. if ORIG_PATH pointed at the bound path). A hidden
 * alias, because &CarPlayPlatformDeviceInit could resolve to libCarPlayPlatform.so's same-named export. */
EXPORT int CarPlayPlatformDeviceInit(void **, const void *, const char *, cb_t, void *);
extern int self_init(void **, const void *, const char *, cb_t, void *)
    __attribute__((alias("CarPlayPlatformDeviceInit"), visibility("hidden")));

static int resolve(void) /* 1 = ready */
{
    char err[240] = "";
    pthread_mutex_lock(&lock);
    if (!r_init) {
        /* same flags as libCarPlayPlatform.so's own dlopen (1 = RTLD_LAZY, local scope) */
        void *h = dlopen(ORIG_PATH, RTLD_LAZY);
        if (!h) {
            const char *e = dlerror();
            snprintf(err, sizeof err, "cannot load the stock plug-in %s: %s", ORIG_PATH, e ? e : "?");
        } else {
            init_t i = (init_t)dlsym(h, "CarPlayPlatformDeviceInit");
            fn4_t f[F_N];
            for (int k = 0; k < F_N; k++)
                if (!(f[k] = (fn4_t)dlsym(h, fn_names[k])) && !err[0])
                    snprintf(err, sizeof err, "stock plug-in lacks %s", fn_names[k]);
            if (!i || (void *)i == (void *)self_init)
                snprintf(err, sizeof err, "%s is not the stock plug-in (Init %s)", ORIG_PATH, i ? "is our own" : "missing");
            if (!err[0]) {
                memcpy(r_fn, f, sizeof r_fn);
                __sync_synchronize();
                r_init = i;
            } else {
                dlclose(h); /* retried at the next Init */
            }
        }
    }
    int ok = r_init != 0;
    pthread_mutex_unlock(&lock);
    if (err[0])
        note("ERROR: %s", err);
    return ok;
}

/* ---------- per-handle side table ---------- */

static struct ent *ent_new(cb_t cb, void *ctx)
{
    struct ent *e = 0;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_HANDLES && !e; i++)
        if (!tab[i].used) {
            e = &tab[i];
            e->used = 1;
            e->h = 0;
            e->cb = cb;
            e->ctx = ctx;
            e->on_calls = 0;
        }
    pthread_mutex_unlock(&lock);
    return e;
}

static void ent_free(struct ent *e)
{
    pthread_mutex_lock(&lock);
    e->used = 0;
    e->h = 0; /* cb/ctx kept: a late relay call still reaches carplayd */
    pthread_mutex_unlock(&lock);
}

static void ent_drop_handle(void *h)
{
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_HANDLES; i++)
        if (tab[i].used && tab[i].h == h) {
            tab[i].used = 0;
            tab[i].h = 0;
        }
    pthread_mutex_unlock(&lock);
}

/* Counts an on-call; copies cb/ctx out. Returns the count, 0 if the handle is unknown. */
static int ent_count_on(void *h, cb_t *cb, void **ctx)
{
    int n = 0;
    pthread_mutex_lock(&lock);
    for (int i = 0; i < MAX_HANDLES; i++)
        if (tab[i].used && tab[i].h == h) {
            n = ++tab[i].on_calls;
            *cb = tab[i].cb;
            *ctx = tab[i].ctx;
            break;
        }
    pthread_mutex_unlock(&lock);
    return n;
}

static const char *ev_name(u32 e)
{
    switch (e) {
    case 0x1001: return "detached/role-switch-sent";
    case 0x1002: return "role-switch-done";
    case 0x1003: return "role-switch-failed";
    case 0x1004: return "network-ready";
    case 0x1005: return "network-error";
    case 0x1008: return "iap2-auth-ok";
    case 0x1009: return "iap2-auth-failed";
    case 0x100a: return "iap2-identified";
    case 0x100b: return "iap2-ident-failed";
    default: return "?";
    }
}

/* events=1: the stock plug-in calls this instead of carplayd's callback; same thread, same arguments. */
static void relay(void *ectx, u32 event, u32 value)
{
    struct ent *e = ectx;
    note("event 0x%x %s value %u from the stock plug-in (handle %p)", event, ev_name(event), value, e->h);
    e->cb(e->ctx, event, value);
}

/* ---------- is a wireless session wanted right now? ---------- */

static int apple_usb_present(void)
{
    DIR *d = opendir(WCP_SYS "/bus/usb/devices");
    if (!d)
        return 1; /* cannot tell: assume yes (stay stock) */
    struct dirent *de;
    int found = 0;
    while (!found && (de = readdir(d))) {
        if (de->d_name[0] == '.' || strlen(de->d_name) > 64)
            continue;
        char p[320], v[16];
        snprintf(p, sizeof p, WCP_SYS "/bus/usb/devices/%s/idVendor", de->d_name);
        if (read_small(p, v, sizeof v) >= 4 && !strncmp(v, "05ac", 4))
            found = 1;
    }
    closedir(d);
    return found;
}

static int ifname_ok(const char *s)
{
    int n = 0;
    for (; s[n]; n++)
        if (!((s[n] >= 'a' && s[n] <= 'z') || (s[n] >= 'A' && s[n] <= 'Z') || (s[n] >= '0' && s[n] <= '9') ||
              s[n] == '_' || s[n] == '-' || s[n] == '.'))
            return 0;
    return n > 0 && n < 16 && strcmp(s, ".") && strcmp(s, "..");
}

/* usb0 is wired CarPlay's network. It counts as in use unless it is absent or its operstate says no link:
 * unknown (the car: from boot, no cable), down, lowerlayerdown, notpresent. A cable session shows "up" (car,
 * 16 Dec 2026). Unreadable, or any other state: in use (the safe side). */
static int usb0_in_use(void)
{
    char st[24] = "";
    if (access(WCP_SYS "/class/net/usb0", F_OK) != 0)
        return 0;
    if (read_small(WCP_SYS "/class/net/usb0/operstate", st, sizeof st) <= 0)
        return 1;
    st[strcspn(st, "\n")] = 0;
    return !(strcmp(st, "unknown") == 0 || strcmp(st, "down") == 0 || strcmp(st, "lowerlayerdown") == 0 ||
             strcmp(st, "notpresent") == 0);
}

/* Flag file, written by the translator side (plugin/wcp-radio-hook.sh), one key=value per line:
 *   pid=<translator pid>   if=<Wi-Fi interface>   up=<seconds from /proc/uptime when written>
 * Returns 0 if a wireless session is wanted, else the reason why not (logged). */
static const char *wireless_ok(char *detail, int dsize)
{
    char b[256], ifn[32] = "", p[160], *save = 0;
    long pid = 0, up = -1;
    detail[0] = 0;
    if (read_small(FLAG_PATH, b, sizeof b) <= 0)
        return "no wireless flag";
    for (char *l = strtok_r(b, "\r\n", &save); l; l = strtok_r(0, "\r\n", &save)) {
        const char *q = l;
        if (!strncmp(l, "pid=", 4)) {
            q += 4;
            pid = parse_ul(&q);
        } else if (!strncmp(l, "if=", 3))
            snprintf(ifn, sizeof ifn, "%s", l + 3);
        else if (!strncmp(l, "up=", 3)) {
            q += 3;
            long sec = parse_ul(&q), f = 0;
            if (*q == '.') { /* the hook writes 2 decimals, as /proc/uptime */
                q++;
                for (int i = 0; i < 2; i++)
                    f = f * 10 + ((*q >= '0' && *q <= '9') ? (*q++ - '0') : 0);
            }
            up = sec * 100 + f;
        }
    }
    long now = uptime_cs();
    snprintf(detail, dsize, "flag pid=%ld if=%s age=%lds", pid, ifn, (up >= 0 && now >= 0) ? (now - up) / 100 : -1);
    if (up < 0 || now < 0 || now < up || now - up > FLAG_MAX_AGE * 100L)
        return "wireless flag stale or without time";
    if (pid <= 1 || (kill((pid_t)pid, 0) != 0 && errno != EPERM))
        return "wireless flag: translator not running";
    if (!ifname_ok(ifn))
        return "wireless flag: bad interface name";
    snprintf(p, sizeof p, WCP_SYS "/class/net/%s", ifn);
    if (access(p, F_OK) != 0)
        return "Wi-Fi interface missing (dongle out?)";
    if (usb0_in_use())
        return "usb0 in use (wired CarPlay network; operstate not unknown/down)";
    if (apple_usb_present())
        return "Apple USB device present (or USB unreadable)";
    return 0;
}

/* What the car shows at decision time, for the logs: usb0 and its operstate, any Apple USB device. */
static void observe(char *o, int size)
{
    char st[16] = "";
    int usb0 = access(WCP_SYS "/class/net/usb0", F_OK) == 0;
    if (usb0 && read_small(WCP_SYS "/class/net/usb0/operstate", st, sizeof st) > 0)
        st[strcspn(st, "\n")] = 0;
    snprintf(o, size, "[usb0=%s%s%s apple05ac=%s]", usb0 ? "yes" : "no", usb0 ? " oper=" : "", usb0 ? st : "",
             apple_usb_present() ? "yes" : "no");
}

/* ---------- the 11 entry points ---------- */

EXPORT int CarPlayPlatformDeviceInit(void **out, const void *cfg, const char *ifname, cb_t cb, void *ctx)
{
    load_conf();
    if (!resolve())
        return -1; /* what libCarPlayPlatform.so itself returns when the plug-in cannot be loaded */
    pthread_mutex_lock(&loglock);
    int relay_on = events_on;
    pthread_mutex_unlock(&loglock);
    struct ent *e = ent_new(cb, ctx);
    int r = (e && relay_on) ? r_init(out, cfg, ifname, relay, e) : r_init(out, cfg, ifname, cb, ctx);
    void *h = (r == 0 && out) ? *out : 0;
    if (e) {
        if (h) {
            pthread_mutex_lock(&lock);
            e->h = h;
            pthread_mutex_unlock(&lock);
        } else {
            ent_free(e);
        }
    }
    note("Init ifname=%s -> %d handle=%p%s", ifname ? ifname : "(null)", r, h,
         !e ? " (handle table full: stock only, events not logged)" : (e && relay_on) ? " (events relayed)" : "");
    return r;
}

EXPORT int CarPlayPlatformDeviceDeInit(w a, w b, w c, w d)
{
    fn4_t f = r_fn[F_DEINIT];
    if (!f)
        return -1;
    int r = f(a, b, c, d);
    ent_drop_handle((void *)a);
    note("DeInit handle=%p -> %d", (void *)a, r);
    return r;
}

EXPORT int CarPlayDeviceActivateNetwork(w a, w b, w c, w d)
{
    fn4_t f = r_fn[F_ACTNET];
    if (!f)
        return -1;
    int r = f(a, b, c, d); /* the stock code runs first, always */
    void *h = (void *)a;
    cb_t cb = 0;
    void *ctx = 0;
    if (!c) {
        say("ActivateNetwork(off) handle=%p x=%lu -> %d", h, (unsigned long)b, r);
        return r;
    }
    load_conf();
    int n = ent_count_on(h, &cb, &ctx);
    if (n < 2 || r != 0 || !cb) {
        char obs[64];
        observe(obs, sizeof obs);
        say("ActivateNetwork(on) handle=%p x=%lu call %d -> %d: mode stock (%s) %s", h, (unsigned long)b, n, r,
            n == 0 ? "unknown handle" : n == 1 ? "first call, from CarPlayCreate" : "stock call failed", obs);
        return r;
    }
    char detail[96], obs[64];
    const char *why = wireless_ok(detail, sizeof detail);
    observe(obs, sizeof obs);
    if (why) {
        note("ActivateNetwork(on) handle=%p call %d -> %d: mode stock (%s) %s %s", h, n, r, why, detail, obs);
        return r;
    }
    note("ActivateNetwork(on) handle=%p call %d -> %d: mode WIRELESS (%s) %s; adding event 0x%x network-ready", h,
         n, r, detail, obs, EV_NETWORK_READY);
    cb(ctx, EV_NETWORK_READY, 1);
    return r;
}

/* nullret: what libCarPlayPlatform.so returns for an empty slot (never reached after a good Init) */
#define FORWARD(name, idx, nullret)                                                                        \
    EXPORT int name(w a, w b, w c, w d)                                                                    \
    {                                                                                                      \
        fn4_t f = r_fn[idx];                                                                               \
        if (!f)                                                                                            \
            return (nullret);                                                                              \
        int r = f(a, b, c, d);                                                                             \
        say(#name " handle=%p %lx %lx -> %d", (void *)a, (unsigned long)b, (unsigned long)c, r);           \
        return r;                                                                                          \
    }
FORWARD(CarPlayDeviceGetInfo, F_GETINFO, -1)
FORWARD(CarPlayDeviceGetUSBMode, F_GETUSBMODE, 0)
FORWARD(CarPlayDeviceSetUSBMode, F_SETUSBMODE, -1)
FORWARD(CarPlayDeviceStartBonjour, F_STARTBJ, -1)
FORWARD(CarPlayDeviceStopBonjour, F_STOPBJ, -1)
FORWARD(CarPlayDeviceOpenIAP2, F_OPENIAP2, -1)
FORWARD(CarPlayDeviceCloseIAP2, F_CLOSEIAP2, -1)
FORWARD(CarPlayDeviceSendRoleSwitchCmd, F_ROLESWITCH, -1)
