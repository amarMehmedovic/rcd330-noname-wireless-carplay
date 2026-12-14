/* EMULATOR ONLY. cpclient: does what /opt/carplay_App does to make carplayd create and start a CarPlay
 * session, using the radio's own /opt/lib/libCarPlayClient.so (declarations in cpclient.h).
 *
 *   cpclient [options] [ifname]      ifname -> accNetworkInterface (default "lo"; "none" = send none,
 *                                    like carplay_App, then the device plug-in falls back to "usb0")
 *   -n       create only, do not call CarPlayStart
 *   -w SEC   wait SEC seconds between Create and Start (default 3)
 *   -t SEC   after SEC seconds call CarPlayStop + CarPlayDestroy and exit (default: run until killed;
 *            SIGINT/SIGTERM do the same)
 *   -c       carplay_App-compatible delegate: leave the device-status and input-mode slots
 *            NULL like the stock app (default: all 12 slots set, so "device status" is printed)
 *   -m       minimal accessory info: library defaults from CarPlayInfoInit plus the interface name only
 *   -r N     legacy: return N from every resource request, never call CarPlayAvailableResource
 *   -P LIST  how to answer the phone's SCREEN requests, one letter per request, the last one repeats
 *            (default "d"): d = like carplay_App: return 0 (not now), then call
 *            CarPlayAvailableResource(h, 1) -g ms later from the main thread (the HMI "success" step);
 *            i = return 1 (grant at once); n = return 0 and never grant
 *   -A N     value returned for AUDIO requests (default 1 = grant; carplay_App returns 1 after the
 *            HMI has released audio)
 *   -g MS    delay before the deferred CarPlayAvailableResource (default 1000)
 *   -x S:T:ACTION  run ACTION T seconds after AirPlay session number S started (notification 4);
 *            repeatable (max 16). ACTION: avail-screen, avail-audio, take-screen, borrow-screen,
 *            untake-screen, unborrow-screen, take-audio, borrow-audio, untake-audio, unborrow-audio,
 *            applaunch (CarPlayAppLaunch(h, NULL, NULL, NULL), like carplay_App)
 *
 * Meanings of the resource calls and of the request return value: see cpclient.h. Callback return
 * value 1 = grant now, anything else = not now (carplayd, step 3b).
 *
 * Every line starts with "cpclient:". Callbacks arrive on the library's own dispatch thread.
 * carplayd must already be running (it listens on TCP 127.0.0.1:3722). Stop the stock carplay_App
 * first if it runs, or it and cpclient will both talk to carplayd.
 */
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <signal.h>
#include <unistd.h>
#include "cpclient.h"

/* The library copies these structures whole: their sizes must stay as the header defines them. */
_Static_assert(sizeof(cp_info_t) == 132, "info size");
_Static_assert(sizeof(cp_delegate_t) == 52, "delegate size");
_Static_assert(sizeof(cp_start_t) == 28, "start size");

static volatile int g_tick;          /* tenths of a second since start, written by main loop only */
static volatile sig_atomic_t g_quit;
static volatile int g_status_seen = -1, g_start_done = 0, g_start_status = 0;
static int g_res_fixed = 0, g_res_ret = 0, g_audio_ret = 1, g_grant_ms = 1000;
static const char *g_screen_policy = "d";
static volatile int g_screen_reqs, g_sessions;
static volatile int g_avail_due = -1;            /* tick at which to call CarPlayAvailableResource(h, 1) */
static volatile int g_session_tick[64];          /* tick at which session n (1-based) started */

typedef struct { int session, sec, done; const char *action; } cp_action_t;
static cp_action_t g_actions[16];
static int g_nactions;

static void out(const char *fmt, ...)
{
    char b[512];
    int n = snprintf(b, sizeof b, "cpclient: [%3d.%d] ", g_tick / 10, g_tick % 10);
    va_list ap;
    va_start(ap, fmt);
    n += vsnprintf(b + n, sizeof b - (size_t)n, fmt, ap);
    va_end(ap);
    if (n > (int)sizeof b - 2) n = (int)sizeof b - 2;
    b[n++] = '\n';
    if (write(1, b, (size_t)n) < 0) { /* nothing to do */ }
}

static void hex(const char *what, const void *p, unsigned len)
{
    char b[3 * 48 + 1];
    unsigned i, m = len > 48 ? 48 : len;
    b[0] = 0;
    for (i = 0; p && i < m; i++) snprintf(b + 3 * i, 4, "%02x ", ((const unsigned char *)p)[i]);
    out("    %s (%u bytes%s): %s", what, len, len > m ? ", first 48" : "", p ? b : "(null)");
}

static const char *status_name(int s)
{
    switch (s) {
    case 1: return "identified (0x100c)";
    case 2: return "disconnected / deactivated";
    case 3: return "NETWORK READY -> carplayd starts the AirPlay server";
    case 4: return "network error (0x1005)";
    default: return "?";
    }
}

/* ---- delegate stubs: print the slot and arguments, return 0 ---- */
static void cb_status(void *c, int st, const char *serial)
{ g_status_seen = st; out("CB deviceStatusChanged ctx=%p status=%d (%s) serial=%s", c, st, status_name(st), serial ? serial : "(null)"); }
static void cb_iap2(void *c, uint32_t h)
{ out("CB iap2Session ctx=%p iap2handle=0x%08x", c, h); }
static void cb_inputmode(void *c, const void *m)
{ out("CB setInputMode ctx=%p mode=%p", c, m); hex("accHIDInputMode", m, 12); }
static void cb_disbt(void *c, const uint8_t a[6])
{ out("CB disableBluetooth ctx=%p", c); hex("accBluetoothAddress", a, 6); }
static int cb_resreq(void *c, int res, int type)
{
    int ret;
    const char *why;
    if (g_res_fixed) { ret = g_res_ret; why = "fixed (-r)"; }
    else if (res == 1) {
        size_t n = strlen(g_screen_policy);
        char p = n ? g_screen_policy[(size_t)g_screen_reqs < n ? (size_t)g_screen_reqs : n - 1] : 'd';
        g_screen_reqs++;
        if (p == 'i') { ret = 1; why = "policy i: grant now"; }
        else if (p == 'n') { ret = 0; why = "policy n: not now, never granted"; }
        else { ret = 0; why = "policy d: not now, CarPlayAvailableResource(1) follows"; g_avail_due = g_tick + g_grant_ms / 100; }
    } else { ret = g_audio_ret; why = "audio (-A)"; }
    out("CB resourceRequest ctx=%p resource=%d (1 screen, 2 audio) requestType=%d -> returning %d [%s]", c, res, type, ret, why);
    return ret;
}
static void cb_reschg(void *c, int scr, int aud)
{ out("CB resourceChanged ctx=%p screenEntity=%d audioEntity=%d", c, scr, aud); }
static void cb_appstate(void *c, int st, int ent, int speech)
{ out("CB appStateChanged ctx=%p appState=%d entity=%d speechMode=%d", c, st, ent, speech); }
static void cb_nativeui(void *c)
{ out("CB nativeUILaunch ctx=%p", c); }
static void cb_duck(void *c, int ms, int db)
{ out("CB duckAudio ctx=%p durationMs=%d volumedB=%d", c, ms, db); }
static void cb_unduck(void *c, int ms)
{ out("CB unduckAudio ctx=%p durationMs=%d", c, ms); }
static void cb_notify(void *c, int n, int p1, int p2, int p3)
{
    out("CB notification ctx=%p notify=%d p1=0x%x p2=0x%x p3=0x%x%s", c, n, p1, p2, p3,
        n == 4 ? " (AirPlay session started)" : n == 6 || n == 7 ? " (session ending)" : "");
    if (n == 4 && g_sessions < 63) { g_session_tick[g_sessions + 1] = g_tick; g_sessions++; }
}
static void cb_platinfo(void *c, int res, void *d, uint32_t len)
{ out("CB getPlatformInfo ctx=%p resource=%d data=%p len=%u (left unchanged, echoed back)", c, res, d, len); hex("accPlatformInfo", d, len); }

static void start_done(void *ud, int st, const void *blob)
{
    g_start_status = st; g_start_done = 1;
    out("CB start completion userData=%p status=%d (%s)", ud, st, st == 0 ? "OK" : "FAILED");
    hex("completion blob", blob, 24);
}

static void on_sig(int s) { (void)s; g_quit = 1; }

static int num(const char *s)
{
    int v = 0, neg = 0;
    if (*s == '-') { neg = 1; s++; }
    while (*s >= '0' && *s <= '9') v = v * 10 + (*s++ - '0');
    return neg ? -v : v;
}

static void run_action(cp_handle_t h, const char *a)
{
    static const cp_constraints_t take = { 2, 2, 1 }, borrow = { 2, 0, 3 };   /* carplay_App's values */
    int res = strstr(a, "audio") ? 2 : 1, rc;
    if (!strncmp(a, "avail-", 6)) {
        rc = CarPlayAvailableResource(h, res);
        out("ACTION %s: CarPlayAvailableResource(h, %d) -> %d", a, res, rc);
    } else if (!strncmp(a, "take-", 5)) {
        rc = CarPlayAcquireResource(h, res, 1, &take);
        out("ACTION %s: CarPlayAcquireResource(h, %d, Take, {User, User, Anytime}) -> %d", a, res, rc);
    } else if (!strncmp(a, "borrow-", 7)) {
        rc = CarPlayAcquireResource(h, res, 3, &borrow);
        out("ACTION %s: CarPlayAcquireResource(h, %d, Borrow, {User, Invalid, Never}) -> %d", a, res, rc);
    } else if (!strncmp(a, "untake-", 7)) {
        rc = CarPlayReleaseResource(h, res, 2);
        out("ACTION %s: CarPlayReleaseResource(h, %d, Untake) -> %d", a, res, rc);
    } else if (!strncmp(a, "unborrow-", 9)) {
        rc = CarPlayReleaseResource(h, res, 4);
        out("ACTION %s: CarPlayReleaseResource(h, %d, Unborrow) -> %d", a, res, rc);
    } else if (!strcmp(a, "applaunch")) {
        rc = CarPlayAppLaunch(h, NULL, NULL, NULL);
        out("ACTION %s: CarPlayAppLaunch(h, NULL, NULL, NULL) -> %d", a, rc);
    } else out("ACTION %s: unknown", a);
}

/* Accessory values. Structure (which keys are sent, data sizes, numbers) mirrors carplay_App's
   CPA_InterfaceCreate; the text values are neutral test strings. */
static const char k_platform[] = "AirPlayVirtualTouchScreen";
static const uint8_t k_bt[6] = { 0x02, 0x00, 0x00, 0x00, 0x00, 0x01 };            /* fake, locally administered */
static const uint8_t k_screen[16] = { 0xe0,0x01, 0x20,0x03, 0x55,0x00, 0x8e,0x00, 0x3c,0x00, 0,0, 1,0,0,0 }; /* 480x800, 85x142 mm, 60 fps */
static const uint8_t k_touch[16]  = { 0x21,0x00,0xa9,0x2b,0xc1,0x4e,0x00,0x00, 0,0, 0x20,0x03, 0,0, 0xe0,0x01 }; /* x 0..800, y 0..480 */
static const uint8_t k_play[12]   = { 0x21,0x00,0xa9,0x2b,0xc1,0x4e,0x00,0x00, 0x60,0,0,0 };
static const uint8_t k_tel[12]    = { 0x21,0x00,0xa9,0x2b,0xc1,0x4e,0x00,0x00, 0x04,0,0,0 };

int main(int argc, char **argv)
{
    const char *ifname = "lo";
    int create_only = 0, wait_s = 3, run_s = -1, compat = 0, minimal = 0, i, rc;
    cp_info_t info;
    cp_delegate_t dlg;
    cp_start_t st;
    cp_transfer_info_t audio_ti = { 1, 1, 1 }, screen_ti = { 1, 1, 1 };
    cp_handle_t h = NULL;
    static int userdata_cookie = 0x5a5a;

    setvbuf(stdout, NULL, _IONBF, 0);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);

    for (i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (!strcmp(a, "-n")) create_only = 1;
        else if (!strcmp(a, "-c")) compat = 1;
        else if (!strcmp(a, "-m")) minimal = 1;
        else if (!strcmp(a, "-w") && i + 1 < argc) wait_s = num(argv[++i]);
        else if (!strcmp(a, "-t") && i + 1 < argc) run_s = num(argv[++i]);
        else if (!strcmp(a, "-r") && i + 1 < argc) { g_res_fixed = 1; g_res_ret = num(argv[++i]); }
        else if (!strcmp(a, "-P") && i + 1 < argc) g_screen_policy = argv[++i];
        else if (!strcmp(a, "-A") && i + 1 < argc) g_audio_ret = num(argv[++i]);
        else if (!strcmp(a, "-g") && i + 1 < argc) g_grant_ms = num(argv[++i]);
        else if (!strcmp(a, "-x") && i + 1 < argc) {
            const char *v = argv[++i], *c1 = strchr(v, ':'), *c2 = c1 ? strchr(c1 + 1, ':') : NULL;
            if (!c2 || g_nactions >= 16) { out("bad -x %s (S:T:ACTION, max 16)", v); return 2; }
            g_actions[g_nactions].session = num(v); g_actions[g_nactions].sec = num(c1 + 1);
            g_actions[g_nactions].action = c2 + 1; g_nactions++;
        }
        else if (a[0] == '-') { out("unknown option %s (see source header)", a); return 2; }
        else ifname = !strcmp(a, "none") ? NULL : a;
    }

    out("start: libCarPlayClient version: %s", CarPlayGetVersion() ? CarPlayGetVersion() : "(null)");
    out("options: interface=%s create_only=%d wait=%ds run=%ds delegate=%s info=%s",
        ifname ? ifname : "(none: carplayd/plug-in default usb0)", create_only, wait_s, run_s,
        compat ? "carplay_App-like (device status/input mode NULL)" : "all 12 slots", minimal ? "minimal" : "carplay_App-like");
    if (g_res_fixed) out("resource requests: always return %d (-r), no CarPlayAvailableResource", g_res_ret);
    else out("resource requests: screen policy \"%s\" (d deferred grant after %d ms, i at once, n never), audio returns %d",
             g_screen_policy, g_grant_ms, g_audio_ret);
    for (i = 0; i < g_nactions; i++)
        out("scheduled: %s at session %d start + %d s", g_actions[i].action, g_actions[i].session, g_actions[i].sec);

    memset(&info, 0, sizeof info);
    rc = CarPlayInfoInit(&info);
    out("CarPlayInfoInit -> %d (defaults: name=%s model=%s inputMask=0x%x screen=%p)", rc,
        info.name ? info.name : "-", info.model ? info.model : "-", info.inputMask, info.screenParams);
    if (!minimal) {
        info.platform = k_platform; info.platformLen = sizeof k_platform - 1;
        info.btAddrs = k_bt; info.btCount = 1;
        info.name = "CPCLIENT TEST"; info.model = "cpclient"; info.firmware = "5614"; info.hardware = "0";
        info.manufacturer = "phase3 test"; info.serial = "000000";
        info.oemIcons = NULL; info.oemIconCount = 0; info.oemIconLabel = "Exit"; info.oemIconEnabled = 1;
        info.osInfo = "LINUX_3.0.10_ARM"; info.rightHandMode = 0;
        info.settingsIconPath = NULL; info.screenParams = k_screen;
        info.limitedUI = 0; info.limitedUIElements = 0;
        info.inputMask = 0x3a; info.touchInfo = k_touch; info.knobInfo = NULL;
        info.playKeysInfo = k_play; info.telKeysInfo = k_tel; info.touchpadInfo = NULL;
        info.hidGeneric = NULL; info.hidGenericCount = 0;   /* carplay_App sends one 57-byte HID descriptor; left out */
    }
    info.interfaceName = ifname;

    memset(&dlg, 0, sizeof dlg);
    dlg.context = &dlg;
    dlg.deviceStatusChanged = compat ? NULL : cb_status;
    dlg.iap2Session = cb_iap2;
    dlg.setInputMode = compat ? NULL : cb_inputmode;
    dlg.disableBluetooth = cb_disbt;
    dlg.resourceRequest = cb_resreq;
    dlg.resourceChanged = cb_reschg;
    dlg.appStateChanged = cb_appstate;
    dlg.nativeUILaunch = cb_nativeui;
    dlg.duckAudio = cb_duck;
    dlg.unduckAudio = cb_unduck;
    dlg.notification = cb_notify;
    dlg.getPlatformInfo = cb_platinfo;

    out("CarPlayCreate: connecting to carplayd (127.0.0.1:3722), sending accInfo ...");
    rc = CarPlayCreate(&h, &info, &dlg);
    out("CarPlayCreate -> %d handle=%p%s", rc, h,
        rc == 0 ? " (OK: carplayd made the device object and the AirPlay server object)" :
        rc == -1 ? " (IPC connect/send failed: is carplayd running and listening on 127.0.0.1:3722?)" :
        rc == -100 ? " (handle not NULL)" : " (FAILED; see carplayd log for _CarPlayServer_CarPlayCreate)");
    if (rc != 0) { out("giving up"); return 1; }

    if (!create_only) {
        /* Do not wait for a device status here: the device state machine is idle (SM3 s2) until
           CarPlayStart -> CarPlayDeviceActivate, so nothing arrives before Start. */
        for (i = 0; i < wait_s * 10 && !g_quit; i++) { usleep(100000); g_tick++; }
        memset(&st, 0, sizeof st);
        st.nightMode = 0; st.phoneAppState = 0; st.turnByTurnAppState = 0; st.speechMode = 0;
        st.mainAudioTransfer = 1; st.audioTransferInfo = &audio_ti;       /* carplay_App's normal case */
        st.screenTransfer = 1; st.screenTransferInfo = &screen_ti;
        out("CarPlayStart: nightMode=0 audioTransfer=1 {1,1,1} screenTransfer=1 {1,1,1}, completion=%p userData=%p",
            (void *)start_done, (void *)&userdata_cookie);
        rc = CarPlayStart(h, &st, start_done, &userdata_cookie);
        out("CarPlayStart -> %d (%s)", rc, rc == 0 ? "accepted; expect device status 3 and a completion" : "FAILED");
    }

    out("waiting for callbacks (Ctrl-C / SIGTERM: stop + destroy)");
    for (i = 0; !g_quit; i++) {
        if (run_s >= 0 && i >= run_s * 10) break;
        usleep(100000); g_tick++;
        if (g_avail_due >= 0 && g_tick >= g_avail_due) {
            g_avail_due = -1;
            rc = CarPlayAvailableResource(h, 1);
            out("deferred grant: CarPlayAvailableResource(h, 1 screen) -> %d (what carplay_App does on CMD_CPS_HMI_SUCCESS)", rc);
        }
        for (int k = 0; k < g_nactions; k++) {
            cp_action_t *x = &g_actions[k];
            if (!x->done && x->session >= 1 && x->session <= g_sessions && x->session < 64 &&
                g_tick >= g_session_tick[x->session] + x->sec * 10) { x->done = 1; run_action(h, x->action); }
        }
        if (i % 100 == 99)
            out("alive: last device status=%d, start completion=%s%d", g_status_seen,
                g_start_done ? "status " : "none yet ", g_start_done ? g_start_status : 0);
    }
    if (!create_only) { rc = CarPlayStop(h); out("CarPlayStop -> %d", rc); }
    rc = CarPlayDestroy(h);
    out("CarPlayDestroy -> %d; exit", rc);
    return 0;
}
