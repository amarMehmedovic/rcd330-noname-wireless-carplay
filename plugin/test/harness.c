/*
 * BUILD-MACHINE TEST ONLY (native, not ARM). Loads the wrapper (built with WCP_TMP/WCP_SYS pointing at a
 * scratch tree and ORIG_PATH at stub_orig.so) the way libCarPlayPlatform.so does, and checks:
 *   - pass-through: every argument reaches the stub unchanged, every return value comes back unchanged,
 *     the caller gets the stub's own handle, no callback is ever made without the wireless flag;
 *   - wireless: exactly one 0x1004 (value 1, carplayd's ctx) after the 2nd and later ActivateNetwork(on)
 *     per handle, only when the flag is fresh, its pid lives, its interface exists, and neither usb0 nor
 *     an Apple USB device is present; never after a failed ActivateNetwork or an "off" call.
 * Usage: harness <wrapper.so> <scratch root>   (run by run_host_test.sh)
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

typedef uintptr_t w;
typedef void (*cb_t)(void *, uint32_t, uint32_t);
typedef int (*init_t)(void **, const void *, const char *, cb_t, void *);
typedef int (*fn4_t)(w, w, w, w);

struct rec { const char *fn; w a[5]; };
static struct rec *last;
static int *calls, *actnet_ret;
static int fails, checks;
static int ev_n;
static void *ev_ctx;
static uint32_t ev_e, ev_v;
static char root[512];

static void cb(void *ctx, uint32_t e, uint32_t v) { ev_n++; ev_ctx = ctx; ev_e = e; ev_v = v; }

#define CHECK(c, ...) do { checks++; if (!(c)) { fails++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void sh(const char *tmpl) /* runs tmpl with every "@" replaced by the scratch root */
{
    char cmd[2048]; size_t n = 0;
    for (const char *p = tmpl; *p && n < sizeof cmd - 600; p++)
        if (*p == '@') n += snprintf(cmd + n, sizeof cmd - n, "%s", root); else cmd[n++] = *p;
    cmd[n] = 0;
    if (system(cmd) != 0) { printf("FAIL: %s\n", cmd); fails++; }
}

static double uptime(void)
{
    double u = 0;
    FILE *f = fopen("/proc/uptime", "r");
    if (f) { if (fscanf(f, "%lf", &u) != 1) u = 0; fclose(f); }
    return u;
}

static void flag(long pid, const char *ifn, double age)
{
    char p[600];
    snprintf(p, sizeof p, "%s/tmp/wireless-session", root);
    FILE *f = fopen(p, "w");
    fprintf(f, "pid=%ld\nif=%s\nup=%.2f\n", pid, ifn, uptime() - age);
    fclose(f);
}
static void noflag(void) { sh("rm -f @/tmp/wireless-session"); }
static void conf(const char *text)
{
    char p[600];
    snprintf(p, sizeof p, "%s/tmp/plugin.conf", root);
    FILE *f = fopen(p, "w");
    fputs(text, f);
    fclose(f);
}

int main(int argc, char **argv)
{
    if (argc < 3) return 2;
    snprintf(root, sizeof root, "%s", argv[2]);
    /* as libCarPlayPlatform.so: by bare name through LD_LIBRARY_PATH, flag 1 (RTLD_LAZY, local). The stock
     * stand-in has the same soname and is only loaded by the wrapper's first Init, as in carplayd. */
    void *wr = dlopen(argv[1], RTLD_LAZY);
    if (!wr) { printf("wrapper: %s\n", dlerror()); return 1; }
    void *stub = 0;
    static const char *names[] = { "CarPlayPlatformDeviceDeInit", "CarPlayDeviceGetInfo", "CarPlayDeviceGetUSBMode",
        "CarPlayDeviceSetUSBMode", "CarPlayDeviceActivateNetwork", "CarPlayDeviceStartBonjour", "CarPlayDeviceStopBonjour",
        "CarPlayDeviceOpenIAP2", "CarPlayDeviceCloseIAP2", "CarPlayDeviceSendRoleSwitchCmd" };
    static const char *stubnames[] = { "DeInit", "GetInfo", "GetUSBMode", "SetUSBMode", "ActivateNetwork",
        "StartBonjour", "StopBonjour", "OpenIAP2", "CloseIAP2", "SendRoleSwitchCmd" };
    static const int rets[] = { 0, 0x101, 2, 0x103, 0, 0x105, 0x106, 0x107, 0x108, -156 };
    init_t init = (init_t)dlsym(wr, "CarPlayPlatformDeviceInit");
    fn4_t f[10];
    for (int i = 0; i < 10; i++) { f[i] = (fn4_t)dlsym(wr, names[i]); CHECK(f[i], "missing %s", names[i]); }
    CHECK(init, "missing Init");
    fn4_t deinit = f[0], actnet = f[4];

    void (*fire)(uint32_t, uint32_t) = 0;

    /* ---- events=0 from the installed base file (no /tmp file yet, as at boot): callback untouched ---- */
    noflag();
    sh("mkdir -p @/etc && printf 'events=0\\n' > @/etc/plugin.conf && rm -f @/tmp/plugin.conf");
    void *h = 0; char cfg[16]; void *ctx = (void *)0x5a5a;
    int r = init(&h, cfg, "usb0", cb, ctx);
    CHECK(r == 0 && h, "Init -> %d %p", r, h);
    stub = dlopen(getenv("STUB"), RTLD_LAZY | RTLD_NOLOAD);          /* loaded by the wrapper just now */
    if (!stub) { printf("FAIL: the stock stand-in was not loaded by Init: %s\n", dlerror()); return 1; }
    last = dlsym(stub, "stub_last"); calls = dlsym(stub, "stub_calls"); actnet_ret = dlsym(stub, "stub_actnet_ret");
    fire = (void (*)(uint32_t, uint32_t))dlsym(stub, "stub_fire");
    CHECK(stub != wr, "the wrapper loaded itself");
    CHECK(dlopen(argv[1], RTLD_LAZY) == wr, "a second bare-name dlopen (next CarPlayCreate) did not return the wrapper");
    CHECK(!strcmp(last->fn, "Init") && last->a[0] == (w)&h && last->a[1] == (w)cfg && !strcmp((char *)last->a[2], "usb0")
          && last->a[3] == (w)cb && last->a[4] == (w)ctx, "Init arguments changed with events=0");
    fire(0x1002, 1);
    CHECK(ev_n == 1 && ev_e == 0x1002 && ev_v == 1 && ev_ctx == ctx, "stock event not delivered (events=0)");
    ev_n = 0;

    /* ---- the /tmp file overrides the base file: events=1, log to a chosen file; the relay delivers the same
     * event to the same ctx ---- */
    {   char c2[700], lp[600]; snprintf(lp, sizeof lp, "%s/sd/wcp-plugin.txt", root); sh("mkdir -p @/sd");
        snprintf(c2, sizeof c2, "log=%s\nevents=1\n", lp); conf(c2); }
    h = 0;
    r = init(&h, cfg, "usb0", cb, ctx);
    CHECK(r == 0 && h, "Init (events=1) -> %d %p", r, h);
    CHECK(last->a[0] == (w)&h && last->a[1] == (w)cfg && last->a[3] != (w)cb, "events=1: relay not installed");
    fire(0x1004, 7);
    CHECK(ev_n == 1 && ev_e == 0x1004 && ev_v == 7 && ev_ctx == ctx, "relay changed the event (n=%d e=%x v=%u)", ev_n, ev_e, ev_v);
    ev_n = 0;
    sh("grep -q 'event 0x1004 network-ready value 7' @/sd/wcp-plugin.txt");
    sh("grep -q 'log now at' @/sd/wcp-plugin.txt");
    void *h0 = h;
    for (int i = 1; i < 10; i++) {
        if (i == 4) continue;
        int c0 = *calls;
        r = f[i]((w)h, 0x11111111u + i, 0x22222222u + i, 0x33333333u + i);
        CHECK(*calls == c0 + 1 && !strcmp(last->fn, stubnames[i]), "%s not forwarded once", names[i]);
        CHECK(last->a[0] == (w)h && last->a[1] == 0x11111111u + i && last->a[2] == 0x22222222u + i && last->a[3] == 0x33333333u + i,
              "%s arguments changed", names[i]);
        CHECK(r == rets[i], "%s returned %d, stub %d", names[i], r, rets[i]);
    }
    for (int k = 0; k < 4; k++) {
        r = actnet((w)h, 0, 1, 0x44);
        CHECK(r == 0 && !strcmp(last->fn, "ActivateNetwork") && last->a[0] == (w)h && last->a[2] == 1 && last->a[3] == 0x44,
              "ActivateNetwork pass-through");
    }
    CHECK(ev_n == 0, "callback without the flag (%d)", ev_n);

    /* ---- wireless flag, all conditions met ---- */
    sh("mkdir -p @/sys/class/net/wlan0 @/sys/bus/usb/devices/1-1 && echo 0bda > @/sys/bus/usb/devices/1-1/idVendor");
    h = 0; init(&h, cfg, 0, cb, ctx);                                    /* a new device object */
    flag(getpid(), "wlan0", 1);
    actnet((w)h, 0, 1, 0);                                                /* 1st call (Create): never */
    CHECK(ev_n == 0, "event on the first ActivateNetwork");
    actnet((w)h, 0, 1, 0);                                                /* 2nd (CarPlayStart) */
    CHECK(ev_n == 1 && ev_e == 0x1004 && ev_v == 1 && ev_ctx == ctx, "no/wrong network-ready: n=%d e=%x v=%u", ev_n, ev_e, ev_v);
    actnet((w)h, 0, 0, 0);                                                /* off */
    CHECK(ev_n == 1, "event on ActivateNetwork(off)");
    actnet((w)h, 0, 1, 0);                                                /* next session */
    CHECK(ev_n == 2, "no event on the 3rd on-call");

    /* ---- every guard ---- */
    int n0;
    #define NOEV(setup, undo, what) do { setup; n0 = ev_n; actnet((w)h, 0, 1, 0); CHECK(ev_n == n0, "event although %s", what); undo; } while (0)
    NOEV(flag(getpid(), "wlan0", 61), flag(getpid(), "wlan0", 1), "the flag is 61 s old");
    NOEV(flag(getpid(), "wlan0", -5), flag(getpid(), "wlan0", 1), "the flag is from the future");
    NOEV(flag(999999, "wlan0", 1), flag(getpid(), "wlan0", 1), "the translator is dead");
    NOEV(flag(1, "wlan0", 1), flag(getpid(), "wlan0", 1), "pid 1");
    NOEV(flag(getpid(), "wlan1", 1), flag(getpid(), "wlan0", 1), "the interface is missing");
    NOEV(flag(getpid(), "../../x", 1), flag(getpid(), "wlan0", 1), "a bad interface name");
    NOEV(sh("mkdir -p @/sys/class/net/usb0"), sh("rmdir @/sys/class/net/usb0"), "usb0 exists, operstate unreadable");
    NOEV(sh("mkdir -p @/sys/class/net/usb0 && echo up > @/sys/class/net/usb0/operstate"), sh("rm -rf @/sys/class/net/usb0"), "usb0 is up (cable session)");
    NOEV(sh("mkdir -p @/sys/class/net/usb0 && echo dormant > @/sys/class/net/usb0/operstate"), sh("rm -rf @/sys/class/net/usb0"), "usb0 is dormant");
    /* usb0 without a link (the car from boot: unknown; after a cable session: down/lowerlayerdown): wireless allowed */
    {
        const char *st[] = { "unknown", "down", "lowerlayerdown", "notpresent" };
        for (int i = 0; i < 4; i++) {
            char c[160];
            snprintf(c, sizeof c, "mkdir -p @/sys/class/net/usb0 && echo %s > @/sys/class/net/usb0/operstate", st[i]);
            sh(c); n0 = ev_n; actnet((w)h, 0, 1, 0);
            CHECK(ev_n == n0 + 1, "no event although usb0 has no link (operstate %s)", st[i]);
            sh("rm -rf @/sys/class/net/usb0");
        }
    }
    NOEV(sh("mkdir -p @/sys/bus/usb/devices/2-1 && echo 05ac > @/sys/bus/usb/devices/2-1/idVendor"),
         sh("rm -rf @/sys/bus/usb/devices/2-1"), "an Apple USB device is present");
    NOEV(sh("mv @/sys/bus/usb @/sys/bus/usb.x"), sh("mv @/sys/bus/usb.x @/sys/bus/usb"), "USB is unreadable");
    NOEV(noflag(), flag(getpid(), "wlan0", 1), "there is no flag");
    NOEV(*actnet_ret = -153, *actnet_ret = 0, "ActivateNetwork failed");
    n0 = ev_n; r = actnet((w)h, 0, 1, 0); CHECK(ev_n == n0 + 1 && r == 0, "conditions restored, but no event");
    *actnet_ret = -153; r = actnet((w)h, 0, 1, 0); CHECK(r == -153, "return value changed (%d)", r); *actnet_ret = 0;

    /* ---- handles: unknown, freed and reused, first handle still counted ---- */
    n0 = ev_n; actnet((w)0x1234, 0, 1, 0); actnet((w)0x1234, 0, 1, 0);
    CHECK(ev_n == n0, "event for a handle Init never returned");
    n0 = ev_n; actnet((w)h0, 0, 1, 0);
    CHECK(ev_n == n0 + 1, "the first handle (4 on-calls already) got no event");
    deinit((w)h, 0, 0, 0);
    n0 = ev_n; actnet((w)h, 0, 1, 0); actnet((w)h, 0, 1, 0);
    CHECK(ev_n == n0, "event after DeInit");
    noflag();
    printf("%d checks, %d failed\n", checks, fails);
    return fails ? 1 : 0;
}
