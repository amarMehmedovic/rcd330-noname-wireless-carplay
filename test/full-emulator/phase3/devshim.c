/*
 * Emulator only. Stand-in for the radio's /opt/lib/libCarPlayPlatformDevice.so (5614).
 *
 * libCarPlayPlatform.so dlopen()s this library and looks up the 11 functions below. The stand-in
 * says "an iPhone is connected and its network is ready", so carplayd starts its AirPlay server
 * without a USB cable. See docs/design/phase3-device-plugin.md, sections 3, 4 and 8.
 *
 * Everything is logged to stderr and, if it exists, appended to /tmp/devshim.log.
 * Nothing here goes into an update package.
 */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void (*cb_t)(void *ctx, uint32_t event, uint32_t value);

/* Event numbers sent to libCarPlayDevice (docs/design/phase3-device-plugin.md, section 6). */
enum {
    EV_DETACHED = 0x1001,      /* in the device machine: "disconnected" -> status 2 */
    EV_USB_MODE_OK = 0x1002,
    EV_NETWORK_READY = 0x1004, /* -> device status 3 -> AirPlayReceiverServerControl("startServer") */
    EV_IAP2_AUTH_OK = 0x1008,
    EV_IAP2_IDENTIFIED = 0x100a,
};

/* Our handle starts with an area at least as big as the stock plug-in's handle, with our own fields after
 * it, and every call reports bytes in that area that someone else changed (callers should not touch it). */
#define STOCK_SIZE 1024
struct dev {
    unsigned char stock_area[STOCK_SIZE];
    unsigned char seen[STOCK_SIZE];
    cb_t cb;
    void *ctx;
    char ifname[64];
    int activations;
};

static void say(const char *fmt, ...)
{
    char line[256];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    fprintf(stderr, "devshim: %s\n", line);
    FILE *f = fopen("/tmp/devshim.log", "a");
    if (f) {
        fprintf(f, "%s\n", line);
        fclose(f);
    }
}

static void check(struct dev *d, const char *where)
{
    if (!d)
        return;
    for (int i = 0; i < STOCK_SIZE; i += 4)
        if (memcmp(d->stock_area + i, d->seen + i, 4)) {
            say("%s: handle+0x%03x changed to %08x by the caller", where, i, *(unsigned int *)(d->stock_area + i));
            memcpy(d->seen + i, d->stock_area + i, 4);
        }
}

static void send_ev(struct dev *d, uint32_t ev, uint32_t val)
{
    say("-> event 0x%x value %u", ev, val);
    if (d && d->cb)
        d->cb(d->ctx, ev, val);
}

int CarPlayPlatformDeviceInit(void **out, const uint8_t *cfg, const char *ifname, cb_t cb, void *ctx)
{
    struct dev *d = calloc(1, sizeof *d);
    if (!d)
        return -4;
    d->cb = cb;
    d->ctx = ctx;
    snprintf(d->ifname, sizeof d->ifname, "%s", ifname ? ifname : "usb0");
    say("Init handle=%p size=0x%x ifname=%s cfg=%p cb=%p ctx=%p", (void *)d, (unsigned)sizeof *d, d->ifname, (void *)cfg, (void *)cb, ctx);
    if (out)
        *out = d;
    return 0;
}

int CarPlayPlatformDeviceDeInit(void *h)
{
    say("DeInit %p", h);
    if (!h)
        return -2;
    free(h);
    return 0;
}

int CarPlayDeviceGetInfo(void *h, uint32_t x, int *type, char *info)
{
    say("GetInfo x=%u", x);
    if (!h)
        return -1;
    if (type)
        *type = 1;
    if (info)
        strncpy(info, "WCPSHIM0001", 128);
    return 0;
}

int CarPlayDeviceGetUSBMode(void *h, uint32_t x)
{
    say("GetUSBMode x=%u -> 2", x);
    return 2;
}

int CarPlayDeviceSetUSBMode(void *h, uint32_t x, int mode)
{
    say("SetUSBMode x=%u mode=%d", x, mode);
    send_ev(h, EV_USB_MODE_OK, 1);
    return 0;
}

/* carplayd calls this once from CarPlayCreate and again from CarPlayStart (CarPlayDeviceActivate).
 * The stock plug-in reports "network ready" only after the second call; one sent earlier is dropped. */
int CarPlayDeviceActivateNetwork(void *h, uint32_t x, int on)
{
    struct dev *d = h;
    if (!d)
        return -2;
    if (on)
        d->activations++;
    check(d, "ActivateNetwork");
    say("ActivateNetwork x=%u on=%d (call %d, if %s)", x, on, d->activations, d->ifname);
    if (on && d->activations >= 2)
        send_ev(d, EV_NETWORK_READY, 1);
    return 0;
}

int CarPlayDeviceStartBonjour(void *h)
{
    check(h, "StartBonjour");
    say("StartBonjour");
    return 0;
}

int CarPlayDeviceStopBonjour(void *h)
{
    check(h, "StopBonjour");
    say("StopBonjour");
    return 0;
}

int CarPlayDeviceOpenIAP2(void *h, uint32_t x, const char **strs, void **iap2_out)
{
    static int dummy;
    say("OpenIAP2 x=%u", x);
    if (iap2_out)
        *iap2_out = &dummy;
    send_ev(h, EV_IAP2_IDENTIFIED, 1);
    send_ev(h, EV_IAP2_AUTH_OK, 1);
    return 0;
}

int CarPlayDeviceCloseIAP2(void *h, uint32_t x, void *iap2)
{
    say("CloseIAP2 x=%u", x);
    return 0;
}

int CarPlayDeviceSendRoleSwitchCmd(void *h)
{
    say("SendRoleSwitchCmd");
    send_ev(h, EV_DETACHED, 1); /* in the role-switch machine 0x1001 means "command sent" */
    return 0;
}
