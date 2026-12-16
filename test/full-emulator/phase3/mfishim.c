/*
 * Emulator only. Stand-in for the radio's /opt/lib/libCarPlayPlatformMFI.so (5614).
 *
 * The emulator has no Apple authentication chip. The stock plug-in asks mfid through libmfi, whose
 * private copy of the RPC code clashes with libiap2's same-named copy inside carplayd; when mfid's
 * reply arrives, carplayd aborts on a mutex assertion in libiap2's RPCAddReceiveMsgClient (seen in
 * the emulator, December 2026). This stand-in answers without mfid: a dummy certificate and an
 * all-zero 128-byte signature. Anything that checks them (an iPhone's /auth-setup) will fail; the
 * session itself does not need them (see docs/design/phase3-airplay-server.md). Never for the real radio.
 *
 * Interface, from the stock plug-in and libAirPlaySupport's APSMFiPlatform_* callers:
 *   int  CarPlayMFIInit(void)                          -> 0
 *   void CarPlayMFIDeInit(void)
 *   int  CarPlayMFIOpen(int *h)                        -> *h = 1, 0
 *   int  CarPlayMFIGetCertificate(int h, uint8_t *buf, uint32_t *len)   buf NULL: length only
 *   int  CarPlayMFICreateSignature(int h, const uint8_t *data, uint32_t len, uint8_t *sig128)
 *   void CarPlayMFIClose(int h)
 */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define CERT_LEN 608 /* about the size of a CarPlay 3.0 chip certificate; content is a placeholder */

static void say(const char *s) { fprintf(stderr, "mfishim: %s\n", s); }

int CarPlayMFIInit(void) { say("Init"); return 0; }
void CarPlayMFIDeInit(void) { say("DeInit"); }
int CarPlayMFIOpen(int *h) { say("Open"); if (h) *h = 1; return 0; }
void CarPlayMFIClose(int h) { (void)h; }

int CarPlayMFIGetCertificate(int h, uint8_t *buf, uint32_t *len)
{
    (void)h;
    say(buf ? "GetCertificate (data)" : "GetCertificate (length)");
    if (buf)
        for (int i = 0; i < CERT_LEN; i++)
            buf[i] = "EMULATOR-DUMMY-CERT "[i % 20];
    if (len)
        *len = CERT_LEN;
    return 0;
}

int CarPlayMFICreateSignature(int h, const uint8_t *data, uint32_t n, uint8_t *sig)
{
    (void)h; (void)data; (void)n;
    say("CreateSignature (zeros)");
    if (sig)
        memset(sig, 0, 128);
    return 0;
}
