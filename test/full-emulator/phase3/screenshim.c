/*
 * Emulator only. Logging stand-in for the radio's /opt/lib/libCarPlayPlatformScreen.so (5614), used by
 * phase3.sh passes D, E and M. The stock plug-in decodes H.264 on the i.MX6 VPU; the emulator has no VPU
 * firmware, so its CarPlayScreenCreate fails ("Error in opening firmware binary file", assert in
 * VpuWrapperCreate, seen in run 8) and carplayd closes the screen connection at once. This stand-in accepts
 * everything and prints what carplayd hands to the decoder, so apclient can check the decrypted video.
 * Never for the real radio.
 *
 * Test pattern (step 3c, §13 of docs/design/phase3-airplay-server.md): for every picture that reaches the plug-in
 * it paints a band across the middle of /dev/fb0 with a bar that moves one step per picture (green after an
 * IDR, orange after a P picture) and a row of 16 small blocks showing the picture count in binary.
 *   - It paints only while everything outside the band and below the status bar is black, i.e. while the
 *     HMI shows the (empty, black) CarPlay page 29. On any other page (FM, App-Connect, ...) it paints nothing, so a person can tell the
 *     two apart. Frames keep arriving after the car takes the screen back (§11), so without this check the
 *     bar would also show over the App-Connect page.
 *   - The HMI renders into its own buffer and copies the changed rows to /dev/fb0 (gl_fb_shim); it never
 *     reads /dev/fb0, so painting cannot disturb it. But while anything on its screen animates (runM2/M3:
 *     the "Loading iPod..." spinner in the status bar) it redraws whole frames and wipes the band at once,
 *     and pictures arrive only about once a second. So a small thread repaints the band every 50 ms from
 *     the first picture until Stop. Expect some flicker. On Stop/Finalize the band is cleared if the page is
 *     still black; otherwise the HMI's next redraw removes it.
 *   - Off switch: the file /tmp/p3-nopattern (console: "p3 pattern off", checked at every repaint), or
 *     P3_SCREEN_PATTERN=0 in carplayd's environment.
 *
 * Interface (from the stock plug-in's entry points; libCarPlayPlatform.so dlsym()s these names):
 *   int  CarPlayScreenInit(void)                        -> 0
 *   void CarPlayScreenDeInit(void)
 *   int  CarPlayScreenCreate(void **handle)            stock: calloc(1, 24), *handle = it, 0 on success
 *   int  CarPlayScreenFinalize(void *h)
 *   int  CarPlayScreenStart(void *h, ...)               second argument kept by the stock code
 *   int  CarPlayScreenStop(void *h)
 *   int  CarPlayScreenProcessData(void *h, const uint8_t *p, uint32_t len, uint64_t ts)
 *   int  CarPlayScreenProcessHeader(void *h, const uint8_t *p, uint32_t len)   = ProcessData(.., ts 0)
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <linux/fb.h>
#include <pthread.h>
#include <time.h>

static int frames;

static void dump(const char *what, const uint8_t *p, uint32_t len, uint64_t ts)
{
    char h[3 * 24 + 1];
    uint32_t m = len < 24 ? len : 24;
    h[0] = 0;
    for (uint32_t i = 0; p && i < m; i++) snprintf(h + 3 * i, 4, "%02x ", p[i]);
    /* carplayd hands over Annex B (start code 00 00 00 01, run 11); the NAL type is the low 5 bits after it */
    const char *kind = "?";
    if (p && len > 5) {
        if (p[0] == 0 && p[1] == 0 && p[2] == 0 && p[3] == 1) {
            switch (p[4] & 0x1f) {
            case 5: kind = "Annex B IDR slice"; break;
            case 1: kind = "Annex B non-IDR slice"; break;
            case 7: kind = "Annex B SPS (+PPS)"; break;
            default: kind = "Annex B, other NAL"; break;
            }
        } else if (p[0] == 1 && len > 8) kind = "looks like avcC (version 1)";
        else kind = "no start code (garbage?)";
    }
    fprintf(stderr, "screenshim: %s len=%u ts=%llu [%s] %s\n", what, len, (unsigned long long)ts, kind, h);
}

/* ---- test pattern on /dev/fb0 (emulator only) ---- */

static struct {
    int tried, ok, painted, visible;
    uint8_t *mem;
    size_t size;
    int w, h, bpp, stride;
    struct fb_bitfield r, g, b, t;
} fb;

#define BAND_H 120

static void fb_open(void)
{
    if (fb.tried) return;
    fb.tried = 1;
    const char *env = getenv("P3_SCREEN_PATTERN");
    if (env && env[0] == '0') { fprintf(stderr, "screenshim: test pattern off (P3_SCREEN_PATTERN=0)\n"); return; }
    int fd = open("/dev/fb0", O_RDWR);
    if (fd < 0) { perror("screenshim: /dev/fb0"); return; }
    struct fb_var_screeninfo v;
    struct fb_fix_screeninfo f;
    if (ioctl(fd, FBIOGET_VSCREENINFO, &v) || ioctl(fd, FBIOGET_FSCREENINFO, &f)) {
        perror("screenshim: fb ioctl"); close(fd); return;
    }
    fb.w = (int)v.xres; fb.h = (int)v.yres; fb.bpp = (int)v.bits_per_pixel; fb.stride = (int)f.line_length;
    fb.size = f.smem_len;
    fb.r = v.red; fb.g = v.green; fb.b = v.blue; fb.t = v.transp;
    if ((fb.bpp != 16 && fb.bpp != 32) || fb.h < BAND_H + 40 || (size_t)fb.stride * (size_t)fb.h > fb.size) {
        fprintf(stderr, "screenshim: fb0 %dx%d bpp=%d stride=%d size=%zu: not supported, no pattern\n",
                fb.w, fb.h, fb.bpp, fb.stride, fb.size);
        close(fd); return;
    }
    fb.mem = mmap(NULL, fb.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (fb.mem == MAP_FAILED) { fb.mem = NULL; perror("screenshim: fb mmap"); return; }
    fb.ok = 1;
    fb.visible = -1;
    fprintf(stderr, "screenshim: fb0 %dx%d bpp=%d stride=%d red@%u green@%u blue@%u: test pattern on\n",
            fb.w, fb.h, fb.bpp, fb.stride, fb.r.offset, fb.g.offset, fb.b.offset);
}

static uint32_t chan(unsigned v, const struct fb_bitfield *bf)
{
    if (!bf->length) return 0;
    return (uint32_t)(v >> (8 - (bf->length > 8 ? 8 : bf->length))) << bf->offset;
}

static uint32_t rgb(unsigned r, unsigned g, unsigned b)
{
    return chan(r, &fb.r) | chan(g, &fb.g) | chan(b, &fb.b) | chan(255, &fb.t);
}

static uint32_t px_get(int x, int y)
{
    uint8_t *row = fb.mem + (size_t)y * fb.stride;
    return fb.bpp == 32 ? ((uint32_t *)row)[x] : ((uint16_t *)row)[x];
}

static void px_set(int x, int y, uint32_t c)
{
    uint8_t *row = fb.mem + (size_t)y * fb.stride;
    if (fb.bpp == 32) ((uint32_t *)row)[x] = c; else ((uint16_t *)row)[x] = (uint16_t)c;
}

static void fill(int x0, int y0, int x1, int y1, uint32_t c)
{
    for (int y = y0; y < y1; y++)
        for (int x = x0; x < x1; x++) px_set(x, y, c);
}

/* each colour channel below about 1/16 of full scale counts as black */
static int dark(uint32_t c)
{
    const struct fb_bitfield *bf[3] = { &fb.r, &fb.g, &fb.b };
    for (int i = 0; i < 3; i++) {
        uint32_t v = (c >> bf[i]->offset) & ((1u << bf[i]->length) - 1);
        if (bf[i]->length && v > ((1u << bf[i]->length) >> 4)) return 0;
    }
    return 1;
}

/* 1 when every sampled pixel below the status bar and outside the band is black: the HMI shows the empty
   CarPlay page. The status bar (top 64 rows) is skipped: it stays on page 29 (runM2 showed "Loading iPod..."
   there after p3 plug). */
#define STATUS_BAR_H 66
static int page_black(int by0, int by1)
{
    for (int y = STATUS_BAR_H; y < fb.h; y += 4) {
        if (y >= by0 - 2 && y < by1 + 2) continue;
        for (int x = 0; x < fb.w; x += 4)
            if (!dark(px_get(x, y))) return 0;
    }
    return 1;
}

static void pattern(int kind)   /* kind: 5 IDR, 1 P, other; called with lock held */
{
    if (!fb.ok || access("/tmp/p3-nopattern", F_OK) == 0) return;
    int by0 = fb.h / 2 - BAND_H / 2, by1 = by0 + BAND_H;
    int vis = page_black(by0, by1);
    if (vis != fb.visible) {
        fprintf(stderr, "screenshim: picture %d: %s\n", frames,
                vis ? "screen black outside the band (CarPlay page): painting test pattern"
                    : "HMI page visible (not the black CarPlay page): no pattern");
        fb.visible = vis;
    }
    if (!vis) return;
    fill(0, by0, fb.w, by1, rgb(16, 32, 96));                          /* dark blue band */
    int bw = 60, span = fb.w - bw, step = 50;
    int bx = (frames * step) % (span > 0 ? span : 1);
    uint32_t bar = kind == 5 ? rgb(40, 220, 60) : kind == 1 ? rgb(255, 150, 0) : rgb(200, 200, 200);
    fill(bx, by0 + 10, bx + bw, by1 - 30, bar);                        /* moving bar */
    for (int i = 0; i < 16; i++) {                                      /* picture count, MSB left */
        int on = (frames >> (15 - i)) & 1;
        int x0 = fb.w / 2 - 16 * 14 / 2 + i * 14;
        fill(x0, by1 - 22, x0 + 10, by1 - 12, on ? rgb(255, 255, 255) : rgb(60, 60, 90));
    }
    fb.painted = 1;
}

static void pattern_clear(const char *why)
{
    if (!fb.ok || !fb.painted) return;
    int by0 = fb.h / 2 - BAND_H / 2, by1 = by0 + BAND_H;
    if (page_black(by0, by1)) {
        fill(0, by0, fb.w, by1, rgb(0, 0, 0));
        fprintf(stderr, "screenshim: %s: test pattern cleared\n", why);
    }
    fb.painted = 0;
}

/* repaint thread: the HMI may overwrite the band at every frame it draws */
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int running, last_kind, gen;
static pthread_t painter;

static void *paint_loop(void *arg)
{
    int mine = (int)(intptr_t)arg;
    struct timespec ts = { 0, 50 * 1000 * 1000 };
    for (;;) {
        pthread_mutex_lock(&lock);
        int r = running && mine == gen;
        if (r) pattern(last_kind);
        pthread_mutex_unlock(&lock);
        if (!r) break;
        nanosleep(&ts, NULL);
    }
    return NULL;
}

static void painter_start(void)
{
    pthread_mutex_lock(&lock);
    int start = !running;
    if (start) { fb_open(); start = fb.ok; }
    if (start) { running = 1; gen++; }
    int mine = gen;
    pthread_mutex_unlock(&lock);
    if (!start) return;
    if (pthread_create(&painter, NULL, paint_loop, (void *)(intptr_t)mine)) { running = 0; return; }
    pthread_detach(painter);
}

static void painter_stop(const char *why)
{
    pthread_mutex_lock(&lock);
    running = 0;
    pattern_clear(why);
    pthread_mutex_unlock(&lock);
}

/* ---- plug-in entry points ---- */

int CarPlayScreenInit(void) { fprintf(stderr, "screenshim: Init\n"); return 0; }
void CarPlayScreenDeInit(void) { fprintf(stderr, "screenshim: DeInit\n"); }

int CarPlayScreenCreate(void **handle)
{
    void *h = calloc(1, 24);
    fprintf(stderr, "screenshim: Create -> %p\n", h);
    if (handle) *handle = h;
    return h ? 0 : -1;
}

int CarPlayScreenFinalize(void *h)
{
    fprintf(stderr, "screenshim: Finalize %p (%d data calls)\n", h, frames);
    painter_stop("Finalize");
    free(h);
    return 0;
}
int CarPlayScreenStart(void *h, void *arg) { fprintf(stderr, "screenshim: Start %p arg=%p\n", h, arg); return 0; }
int CarPlayScreenStop(void *h) { fprintf(stderr, "screenshim: Stop %p\n", h); painter_stop("Stop"); return 0; }

int CarPlayScreenProcessData(void *h, const uint8_t *p, uint32_t len, uint64_t ts)
{
    (void)h;
    if (++frames <= 12 || frames % 30 == 0) dump("ProcessData", p, len, ts);
    int kind = (p && len > 4 && p[0] == 0 && p[1] == 0 && p[2] == 0 && p[3] == 1) ? (p[4] & 0x1f) : 0;
    pthread_mutex_lock(&lock);
    last_kind = kind;
    pattern(kind);          /* moves the bar one step; the thread keeps it on screen in between */
    pthread_mutex_unlock(&lock);
    painter_start();
    return 0;
}

int CarPlayScreenProcessHeader(void *h, const uint8_t *p, uint32_t len)
{
    (void)h;
    dump("ProcessHeader", p, len, 0);
    return 0;
}
