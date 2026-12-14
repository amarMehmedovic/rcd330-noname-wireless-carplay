/*
 * BUILD-MACHINE TEST ONLY. A stand-in for the stock libCarPlayPlatformDevice.so with the same 11 entry
 * points. It records every call's arguments so the harness can check that the wrapper passes them through
 * unchanged, returns distinctive values so it can check the return path, and never calls the callback
 * itself (so every callback the harness sees came from the wrapper). Nothing here is the radio's code.
 */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef uintptr_t w;
typedef void (*cb_t)(void *, uint32_t, uint32_t);

struct rec {
    const char *fn;
    w a[5];
};
struct rec stub_last;     /* last call */
int stub_calls;           /* number of calls */
int stub_actnet_ret;      /* what ActivateNetwork returns (default 0) */
static char handles[4][0x358];
static cb_t init_cb;      /* what Init was given, to send events like the stock plug-in does */
static void *init_ctx;
void stub_fire(uint32_t e, uint32_t v) { if (init_cb) init_cb(init_ctx, e, v); }
static int next_handle;

static int note(const char *fn, w a, w b, w c, w d, w e)
{
    stub_last.fn = fn;
    stub_last.a[0] = a, stub_last.a[1] = b, stub_last.a[2] = c, stub_last.a[3] = d, stub_last.a[4] = e;
    stub_calls++;
    return 0;
}

int CarPlayPlatformDeviceInit(void **out, const void *cfg, const char *ifname, cb_t cb, void *ctx)
{
    note("Init", (w)out, (w)cfg, (w)ifname, (w)cb, (w)ctx);
    init_cb = cb, init_ctx = ctx;
    if (!out)
        return -2;
    *out = handles[next_handle++ % 4];
    return 0;
}
int CarPlayPlatformDeviceDeInit(w a, w b, w c, w d) { note("DeInit", a, b, c, d, 0); return a ? 0 : -2; }
int CarPlayDeviceGetInfo(w a, w b, w c, w d) { note("GetInfo", a, b, c, d, 0); return 0x101; }
int CarPlayDeviceGetUSBMode(w a, w b, w c, w d) { note("GetUSBMode", a, b, c, d, 0); return 2; }
int CarPlayDeviceSetUSBMode(w a, w b, w c, w d) { note("SetUSBMode", a, b, c, d, 0); return 0x103; }
int CarPlayDeviceActivateNetwork(w a, w b, w c, w d) { note("ActivateNetwork", a, b, c, d, 0); return stub_actnet_ret; }
int CarPlayDeviceStartBonjour(w a, w b, w c, w d) { note("StartBonjour", a, b, c, d, 0); return 0x105; }
int CarPlayDeviceStopBonjour(w a, w b, w c, w d) { note("StopBonjour", a, b, c, d, 0); return 0x106; }
int CarPlayDeviceOpenIAP2(w a, w b, w c, w d) { note("OpenIAP2", a, b, c, d, 0); return 0x107; }
int CarPlayDeviceCloseIAP2(w a, w b, w c, w d) { note("CloseIAP2", a, b, c, d, 0); return 0x108; }
int CarPlayDeviceSendRoleSwitchCmd(w a, w b, w c, w d) { note("SendRoleSwitchCmd", a, b, c, d, 0); return -156; }
