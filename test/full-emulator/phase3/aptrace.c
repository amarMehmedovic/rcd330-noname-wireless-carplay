/*
 * Emulator only. Preloaded into carplayd by phase3.sh pass D, as an oracle for apclient: shows what the
 * radio's own libAirPlay does with the screen stream, without a video decoder to look at.
 *   AES_CTR_Init(ctx, key16, nonce16)        -> the screen key and IV the radio derived
 *   AES_CTR_Update(ctx, src, len, dst)       -> first bytes of each decrypted body (plaintext)
 *   SHA512_Update_compat(ctx, data, len)     -> the key-derivation inputs (short inputs only)
 *   ScreenStreamProcessData(...)             -> length, first bytes and the status it returns
 * All four are imported by libAirPlay.so from libAirPlaySupport.so, so LD_PRELOAD interposes them.
 * Step 3b adds (all reached through a PLT slot, so the preload interposes them too):
 *   AirPlayReceiverSessionSendCommand        -> radio -> iPhone commands on the event channel; logs the
 *                                               result (libAirPlay calls it through its own PLT) and, only
 *                                               if built with -DAPTRACE_EVC_OFFSET=<n>, the session's event
 *                                               HTTP client (NULL = no channel). That offset is 5614-only
 *                                               reverse-engineering data: emu3.sh reads it from the gitignored
 *                                               build/re/phase3/aptrace-offsets.txt when that file exists
 *   HTTPClientSendMessage                    -> the send itself (libAirPlay -> libAirPlaySupport)
 *   AirPlayReceiverSessionChangeModes, AirPlayReceiverSessionRequestUI,
 *   AirPlayReceiverSessionSetScreenResourceState / SetAudioResourceState   (carplayd -> libAirPlay)
 *   AirPlayReceiverSessionScreen_SendCommand -> the screen receiver's internal command byte ('r', 'f', ...)
 * Argument lists follow the call sites in libAirPlay (see docs/design/phase3-airplay-server.md, section 10).
 * Audio byte order (docs/research/audio-format-research.md §9.4), also through a PLT slot (libAirPlaySupport):
 *   Swap16Mem(src, len, dst)                 -> every 16-bit sample swapped between the network's big-endian and
 *                                               the CPU; logs the caller (library + offset: which libAirPlay path),
 *                                               the length and the first bytes before and after, for the first 16
 *                                               calls per caller and then every 1000th
 * Output goes to stderr (the console) with "aptrace:" in front. Never for the real radio.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static void hexs(char *o, const void *p, size_t n)
{
    o[0] = 0;
    for (size_t i = 0; i < n; i++) sprintf(o + 2 * i, "%02x", ((const uint8_t *)p)[i]);
}

int AES_CTR_Init(void *ctx, const uint8_t *key, const uint8_t *nonce)
{
    static int (*real)(void *, const uint8_t *, const uint8_t *);
    char k[40], n[40];
    if (!real) real = (int (*)(void *, const uint8_t *, const uint8_t *))dlsym(RTLD_NEXT, "AES_CTR_Init");
    int r = real(ctx, key, nonce);
    hexs(k, key, 16); hexs(n, nonce, 16);
    fprintf(stderr, "aptrace: AES_CTR_Init ctx=%p key=%s nonce=%s -> %d\n", ctx, k, n, r);
    return r;
}

int AES_CTR_Update(void *ctx, const void *src, size_t len, void *dst)
{
    static int (*real)(void *, const void *, size_t, void *);
    static int calls;
    char h[80];
    if (!real) real = (int (*)(void *, const void *, size_t, void *))dlsym(RTLD_NEXT, "AES_CTR_Update");
    int r = real(ctx, src, len, dst);
    if (++calls <= 30) {
        hexs(h, dst, len < 24 ? len : 24);
        fprintf(stderr, "aptrace: AES_CTR_Update #%d ctx=%p len=%zu -> %d; output starts %s\n", calls, ctx, len, r, h);
    }
    return r;
}

int SHA512_Update_compat(void *ctx, const void *data, size_t len)
{
    static int (*real)(void *, const void *, size_t);
    static int calls;
    if (!real) real = (int (*)(void *, const void *, size_t))dlsym(RTLD_NEXT, "SHA512_Update_compat");
    if (len <= 48 && ++calls <= 20) {
        char h[100], a[50];
        size_t i;
        hexs(h, data, len);
        for (i = 0; i < len; i++) { uint8_t c = ((const uint8_t *)data)[i]; a[i] = c >= 0x20 && c < 0x7f ? (char)c : '.'; }
        a[i] = 0;
        fprintf(stderr, "aptrace: SHA512_Update len=%zu \"%s\" %s\n", len, a, h);
    }
    return real(ctx, data, len);
}

int ScreenStreamProcessData(void *obj, const void *buf, size_t len, int a3, uint64_t ticks, int a5, int a6, int a7)
{
    static int (*real)(void *, const void *, size_t, int, uint64_t, int, int, int);
    static int calls;
    if (!real) real = (int (*)(void *, const void *, size_t, int, uint64_t, int, int, int))dlsym(RTLD_NEXT, "ScreenStreamProcessData");
    int r = real(obj, buf, len, a3, ticks, a5, a6, a7);
    if (++calls <= 20) {
        char h[80];
        hexs(h, buf, len < 24 ? len : 24);
        fprintf(stderr, "aptrace: ScreenStreamProcessData #%d len=%zu data starts %s -> %d\n", calls, len, h, r);
    }
    return r;
}

/* ---- step 3b: resources and the event channel. Extra stack words are passed on unchanged, so the
 *      wrappers work whatever the real argument count is (the callers' frames hold them). ---- */
#define REAL(name, type) static type real; if (!real) real = (type)dlsym(RTLD_NEXT, name)
typedef int (*fn6)(void *, void *, void *, void *, void *, void *);
typedef int (*fn4)(void *, void *, void *, void *);
typedef int (*fn2)(void *, void *);
typedef int (*fnpi)(void *, int);
typedef int (*fnscr)(void *, int, const void *, size_t);

int AirPlayReceiverSessionSendCommand(void *session, void *cmd, void *done, void *ctx)
{
    REAL("AirPlayReceiverSessionSendCommand", fn4);
#ifdef APTRACE_EVC_OFFSET
    void *evc = session ? *(void **)((char *)session + APTRACE_EVC_OFFSET) : NULL;
#endif
    int r = real(session, cmd, done, ctx);
#ifdef APTRACE_EVC_OFFSET
    fprintf(stderr, "aptrace: AirPlayReceiverSessionSendCommand session=%p eventClient=%p cmd=%p completion=%p -> %d\n",
            session, evc, cmd, done, r);
#else
    fprintf(stderr, "aptrace: AirPlayReceiverSessionSendCommand session=%p cmd=%p completion=%p -> %d\n",
            session, cmd, done, r);
#endif
    return r;
}

int HTTPClientSendMessage(void *client, void *msg)
{
    REAL("HTTPClientSendMessage", fn2);
    int r = real(client, msg);
    fprintf(stderr, "aptrace: HTTPClientSendMessage client=%p msg=%p -> %d\n", client, msg, r);
    return r;
}

int AirPlayReceiverSessionChangeModes(void *a, void *b, void *c, void *d, void *e, void *f)
{
    REAL("AirPlayReceiverSessionChangeModes", fn6);
    int r = real(a, b, c, d, e, f);
    fprintf(stderr, "aptrace: AirPlayReceiverSessionChangeModes session=%p args %p %p %p -> %d\n", a, b, c, d, r);
    return r;
}

int AirPlayReceiverSessionRequestUI(void *a, void *b, void *c, void *d, void *e, void *f)
{
    REAL("AirPlayReceiverSessionRequestUI", fn6);
    int r = real(a, b, c, d, e, f);
    fprintf(stderr, "aptrace: AirPlayReceiverSessionRequestUI session=%p url=%p -> %d\n", a, b, r);
    return r;
}

int AirPlayReceiverSessionSetScreenResourceState(void *session, int state)
{
    REAL("AirPlayReceiverSessionSetScreenResourceState", fnpi);
    int r = real(session, state);
    fprintf(stderr, "aptrace: SetScreenResourceState session=%p state=%d (0 = CarPlay may use the screen) -> %d\n", session, state, r);
    return r;
}

int AirPlayReceiverSessionSetAudioResourceState(void *session, int state)
{
    REAL("AirPlayReceiverSessionSetAudioResourceState", fnpi);
    int r = real(session, state);
    fprintf(stderr, "aptrace: SetAudioResourceState session=%p state=%d (0 = CarPlay may use main audio) -> %d\n", session, state, r);
    return r;
}

int AirPlayReceiverSessionScreen_SendCommand(void *screen, int op, const void *data, size_t len)
{
    REAL("AirPlayReceiverSessionScreen_SendCommand", fnscr);
    static int calls;
    int r = real(screen, op, data, len);
    if (++calls <= 40)
        fprintf(stderr, "aptrace: Screen_SendCommand screen=%p op=0x%02x '%c' len=%zu -> %d\n", screen, op & 0xff,
                (op & 0xff) >= 0x20 && (op & 0xff) < 0x7f ? op & 0xff : '?', len, r);
    return r;
}

typedef void (*fnswap)(const void *, size_t, void *);
void Swap16Mem(const void *src, size_t len, void *dst)
{
    static fnswap real;
    static struct { uintptr_t at; unsigned n; } seen[8];
    char a[40], b[40];
    if (!real) real = (fnswap)dlsym(RTLD_NEXT, "Swap16Mem");
    size_t k = len < 12 ? len : 12;
    hexs(a, src, k);
    real(src, len, dst);
    hexs(b, dst, k);
    void *ret = __builtin_return_address(0);
    Dl_info di;
    const char *lib = "?";
    uintptr_t off = (uintptr_t)ret;
    if (dladdr(ret, &di) && di.dli_fname) {
        lib = strrchr(di.dli_fname, '/') ? strrchr(di.dli_fname, '/') + 1 : di.dli_fname;
        off = (uintptr_t)ret - (uintptr_t)di.dli_fbase;
    }
    unsigned i, n = 0;
    for (i = 0; i < 8; i++) {
        if (seen[i].at == off || seen[i].at == 0) {
            seen[i].at = off;
            n = ++seen[i].n;
            break;
        }
    }
    if (n <= 16 || n % 1000 == 0)
        fprintf(stderr, "aptrace: Swap16Mem #%u from %s+0x%lx len=%zu in-place=%d before %s after %s\n", n, lib,
                (unsigned long)off, len, src == dst, a, b);
}
