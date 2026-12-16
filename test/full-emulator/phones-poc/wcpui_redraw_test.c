/* EMULATOR ONLY (never on the radio, never in a package). Step 1 of the Phones button work: the redraw test from
 * docs/research/phones-button-research.md §7.1; results in §8.
 * Questions: (1) can a thread of ours make hmi put out one frame when we want it, and (2) does hmi's own layer
 * list tell reliably that App-Connect alone is on top?
 * Every number that is only valid for the owner's 5614 hmi (positions, expected code words) comes from a header
 * outside the public repository: build/re/phones/redraw_test.h (gitignored). Without it this file does not build.
 * Loaded through /etc/ld.so.preload by hmi-screen/apply.sh redraw; does nothing unless the process is /opt/hmi,
 * its size matches and every code word checks out.
 * Commands: one word written to /tmp/wc (polled by our own thread, never by the hooks):
 *   st      status (checks, lock kind, alpha, layers, counters)
 *   idle    count hmi's own frames for 5 s
 *   neg     negative control: set the same alpha again under the lock
 *   t1      trigger 1: alpha ^1 and straight back, under the lock, with hmi's own setter
 *   t2      trigger 2: set the element's changed bit and the scene-dirty byte under the lock
 *   p1 / p0 pop-up flag on / off (drawn only while the layer rule holds)
 *   soak1 / soak2   300 x trigger 1 / 2, one every 200 ms
 * Lines on stderr start with "wcpui:". */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <fcntl.h>
#include <time.h>
#include <unistd.h>
#include "redraw_test.h"

#define U32(a) (*(volatile uint32_t *)(uintptr_t)(a))
#define U8(a) (*(volatile uint8_t *)(uintptr_t)(a))
#define LAYERS ((volatile uint8_t *)(uintptr_t)H_LAYERS)
typedef int (*alpha_fn)(uint32_t tag, uint32_t alpha);

static int active = -1;                 /* -1 unknown, 0 not hmi, 1 hmi */
static volatile int checked;            /* 1 = size and code words match: hmi's memory may be read */
static volatile int popup_on;
static volatile unsigned n_swap, n_btn, n_pop;   /* frames; frames with our button; with our pop-up */
static volatile double t_swap;          /* time of the last frame */
static volatile int trace_until_set;    /* log each frame while now() < trace_until */
static volatile double trace_until;

enum { BX0 = 140, BY0 = 404, BX1 = 250, BY1 = 474, PX0 = 100, PY0 = 60, PX1 = 700, PY1 = 380 };

static int is_hmi(void)
{
    if (active < 0) {
        char exe[64] = {0};
        active = readlink("/proc/self/exe", exe, sizeof exe - 1) > 0 && strcmp(exe, "/opt/hmi") == 0;
    }
    return active;
}

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void layers_text(const uint8_t *l, char *out)   /* non-empty layers only, e.g. "0=f9 1=04" */
{
    char *p = out;
    *p = 0;
    for (int i = 0; i < H_NLAYERS; i++)
        if (l[i] != 0xff) p += sprintf(p, "%d=%02x ", i, l[i]);
    if (p == out) strcpy(out, "(all empty)");
}

static void read_layers(uint8_t *l) { for (int i = 0; i < H_NLAYERS; i++) l[i] = LAYERS[i]; }

/* The owner's rule: App-Connect (no phone) on its layer, nothing on any layer above, CarPlay not underneath. */
static int rule(const uint8_t *l)
{
    if (l[1] != H_SCR_APPCONN || l[0] == H_SCR_CARPLAY) return 0;
    for (int i = 2; i < H_NLAYERS; i++) if (l[i] != 0xff) return 0;
    return 1;
}

/* ---- touch: passed on untouched; only logged with the layer list ---- */
struct sample { int x, y; unsigned pressure; unsigned char rest[12]; };
typedef int (*tsread_fn)(void *, struct sample *, int);
int ts_read(void *ts, struct sample *s, int nr)
{
    static tsread_fn real;
    static int down;
    if (!real) real = (tsread_fn)dlsym(RTLD_NEXT, "ts_read");
    int n = real(ts, s, nr);
    if (!is_hmi() || !checked || n <= 0) return n;
    for (int i = 0; i < n; i++) {
        int pressed = s[i].pressure > 0;
        if (pressed && !down) {
            uint8_t l[H_NLAYERS]; char txt[160];
            read_layers(l); layers_text(l, txt);
            fprintf(stderr, "wcpui: %.3f touch down %d,%d layers %srule=%d\n", now(), s[i].x, s[i].y, txt, rule(l));
        }
        down = pressed;
    }
    return n;
}

/* ---- drawing: scissored clears only, state saved and restored (as the first proof of concept) ---- */
#define GL_SCISSOR_TEST 0x0C11
#define GL_SCISSOR_BOX 0x0C10
#define GL_COLOR_CLEAR_VALUE 0x0C22
#define GL_FRAMEBUFFER_BINDING 0x8CA6
#define GL_COLOR_BUFFER_BIT 0x4000
#define GL_FRAMEBUFFER 0x8D40
extern void glScissor(int, int, int, int);
extern void glClearColor(float, float, float, float);
extern void glClear(unsigned);
extern void glEnable(unsigned);
extern void glDisable(unsigned);
extern unsigned char glIsEnabled(unsigned);
extern void glGetIntegerv(unsigned, int *);
extern void glGetFloatv(unsigned, float *);
extern void glBindFramebuffer(unsigned, unsigned);

static void box(int x0, int y0, int x1, int y1, float r, float g, float b)
{
    glScissor(x0, 480 - y1, x1 - x0, y1 - y0);
    glClearColor(r, g, b, 1);
    glClear(GL_COLOR_BUFFER_BIT);
}

typedef unsigned (*swap_fn)(void *, void *);
unsigned eglSwapBuffers(void *d, void *s)
{
    static swap_fn real;
    static uint8_t last[H_NLAYERS];
    static int have_last;
    if (!real) real = (swap_fn)dlsym(RTLD_NEXT, "eglSwapBuffers");
    if (is_hmi() && checked) {
        uint8_t l[H_NLAYERS];
        read_layers(l);                 /* hmi holds its graphics lock here: the list matches this frame */
        int ok = rule(l), fbo = U32(H_FBO_A) != H_FBO_NONE && U32(H_FBO_B) != H_FBO_NONE;
        int pop = ok && fbo && popup_on;
        double t = now();
        if (!have_last || memcmp(l, last, sizeof l)) {
            char txt[160];
            layers_text(l, txt);
            fprintf(stderr, "wcpui: %.3f frame %u layers %srule=%d fbo=%d\n", t, n_swap + 1, txt, ok, fbo);
            memcpy(last, l, sizeof l); have_last = 1;
        } else if (trace_until_set && t < trace_until)
            fprintf(stderr, "wcpui: %.3f frame %u rule=%d pop=%d\n", t, n_swap + 1, ok, pop);
        if (ok && fbo) {
            int fb = 0, sc[4], en = glIsEnabled(GL_SCISSOR_TEST);
            float cc[4];
            glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fb);
            glGetIntegerv(GL_SCISSOR_BOX, sc);
            glGetFloatv(GL_COLOR_CLEAR_VALUE, cc);
            if (fb) glBindFramebuffer(GL_FRAMEBUFFER, 0);
            glEnable(GL_SCISSOR_TEST);
            box(BX0, BY0, BX1, BY1, 0.55f, 0.55f, 0.55f);
            box(BX0 + 4, BY0 + 4, BX1 - 4, BY1 - 4, 0.10f, 0.10f, 0.10f);
            box(BX0 + 20, BY0 + 30, BX1 - 20, BY0 + 36, 0.8f, 0.0f, 0.0f);
            if (pop) {
                box(PX0, PY0, PX1, PY1, 0.8f, 0.8f, 0.8f);
                box(PX0 + 3, PY0 + 3, PX1 - 3, PY1 - 3, 0.05f, 0.05f, 0.05f);
                for (int r = 0; r < 4; r++)
                    box(PX0 + 20, PY0 + 20 + r * 75, PX1 - 20, PY0 + 85 + r * 75, 0.2f, 0.2f, r == 0 ? 0.5f : 0.25f);
                n_pop++;
            }
            glScissor(sc[0], sc[1], sc[2], sc[3]);
            glClearColor(cc[0], cc[1], cc[2], cc[3]);
            if (!en) glDisable(GL_SCISSOR_TEST);
            if (fb) glBindFramebuffer(GL_FRAMEBUFFER, (unsigned)fb);
            n_btn++;
        }
        t_swap = t;
        n_swap++;
    }
    return real(d, s);
}

/* ---- the triggers (our own thread only) ---- */
static pthread_mutex_t *const gfx = (pthread_mutex_t *)(uintptr_t)H_MUTEX;
static int lock_kind(void) { return (int)(U32(H_MUTEX + 12) & 0x7f); }   /* glibc: 1 = recursive */

struct result { int ok_rule; int a0, a1, a2; int r1, r2; int swaps; double first_ms, dirty_ms; unsigned redraw_seen; };

/* kind: 0 = negative control, 1 = trigger 1, 2 = trigger 2. Watches for `window` seconds afterwards. */
static void fire(int kind, double window, struct result *o)
{
    alpha_fn set = (alpha_fn)(uintptr_t)(lock_kind() == 1 ? H_ALPHA_SET : H_ALPHA_INNER);
    uint8_t l[H_NLAYERS];
    memset(o, 0, sizeof *o);
    o->first_ms = o->dirty_ms = -1; o->r1 = o->r2 = -9;
    pthread_mutex_lock(gfx);
    read_layers(l);
    o->ok_rule = rule(l);
    o->a0 = U8(H_INFO_ALPHA);
    if (kind == 0) { o->r1 = set(H_INFO_TAG, (uint32_t)o->a0); o->a1 = U8(H_INFO_ALPHA); }
    else if (kind == 1) {
        o->r1 = set(H_INFO_TAG, (uint32_t)(o->a0 ^ 1)); o->a1 = U8(H_INFO_ALPHA);
        o->r2 = set(H_INFO_TAG, (uint32_t)o->a0);
    } else {
        U8(H_CHG_BYTE) |= (uint8_t)(1u << H_CHG_BIT); U8(H_DIRTY) = 1; o->a1 = U8(H_INFO_ALPHA);
    }
    o->a2 = U8(H_INFO_ALPHA);
    unsigned s0 = n_swap;
    double t0 = now();
    pthread_mutex_unlock(gfx);
    while (now() - t0 < window) {
        if (o->dirty_ms < 0 && U8(H_DIRTY) == 0) o->dirty_ms = (now() - t0) * 1000;
        if (U32(H_REDRAW)) o->redraw_seen++;
        if (o->first_ms < 0 && n_swap != s0) o->first_ms = (t_swap - t0) * 1000;
        usleep(2000);
    }
    o->swaps = (int)(n_swap - s0);
    o->a2 = U8(H_INFO_ALPHA);
}

static void one(const char *name, int kind)
{
    struct result r;
    trace_until = now() + 1.2; trace_until_set = 1;
    fprintf(stderr, "wcpui: %.3f %s fired (pop-up flag %d)\n", now(), name, popup_on);
    fire(kind, 1.0, &r);
    fprintf(stderr, "wcpui: %s result: rule=%d alpha before=%d inside=%d after=%d set=%d,%d frames in 1 s=%d "
            "first frame after %.0f ms, dirty byte cleared after %.0f ms, redraw word seen %u\n",
            name, r.ok_rule, r.a0, r.a1, r.a2, r.r1, r.r2, r.swaps, r.first_ms, r.dirty_ms, r.redraw_seen);
}

static void soak(int kind)
{
    int n_rule = 0, n_rule_frame = 0, n_off = 0, n_off_frame = 0, bad_alpha = 0;
    double sum = 0, mn = 1e9, mx = 0;
    unsigned s0 = n_swap, b0 = n_btn;
    double t0 = now();
    fprintf(stderr, "wcpui: %.3f soak start (trigger %d, 300 x 200 ms)\n", t0, kind);
    for (int i = 0; i < 300; i++) {
        struct result r;
        fire(kind, 0.2, &r);
        if (r.a2 != r.a0) bad_alpha++;
        if (r.ok_rule) {
            n_rule++;
            if (r.swaps) { n_rule_frame++; sum += r.first_ms; if (r.first_ms < mn) mn = r.first_ms; if (r.first_ms > mx) mx = r.first_ms; }
            else fprintf(stderr, "wcpui: soak %d: rule held but no frame in 200 ms\n", i);
        } else { n_off++; if (r.swaps) n_off_frame++; }
    }
    fprintf(stderr, "wcpui: %.3f soak end: %.1f s, App-Connect on top at %d triggers -> frame after %d of them "
            "(first frame min %.0f avg %.0f max %.0f ms); other screens %d triggers, %d with a frame in the window; "
            "frames %u, with button %u; alpha not restored %d times\n", now(), now() - t0, n_rule, n_rule_frame,
            n_rule_frame ? mn : 0, n_rule_frame ? sum / n_rule_frame : 0, mx, n_off, n_off_frame,
            n_swap - s0, n_btn - b0, bad_alpha);
}

static void status(void)
{
    uint8_t l[H_NLAYERS]; char txt[160];
    read_layers(l); layers_text(l, txt);
    fprintf(stderr, "wcpui: %.3f status: lock kind %d, Info alpha %d, layers %srule=%d fbo %x/%x dirty %d redraw %u "
            "frames %u (button %u, pop-up %u) pop-up flag %d\n", now(), lock_kind(), U8(H_INFO_ALPHA), txt, rule(l),
            U32(H_FBO_A), U32(H_FBO_B), U8(H_DIRTY), U32(H_REDRAW), n_swap, n_btn, n_pop, popup_on);
}

static int check_hmi(void)
{
    static const struct { uint32_t at, want; } g[] = H_GUARDS;
    int fd = open("/opt/hmi", O_RDONLY);     /* no stat(): the radio's glibc 2.13 has no such symbol */
    long size = fd < 0 ? -1 : (long)lseek(fd, 0, SEEK_END);
    if (fd >= 0) close(fd);
    if (size != H_HMI_SIZE) return 0;
    for (unsigned i = 0; i < sizeof g / sizeof g[0]; i++) if (U32(g[i].at) != g[i].want) return 0;
    return 1;
}

static void *worker(void *arg)
{
    (void)arg;
    sleep(2);
    if (!check_hmi()) { fprintf(stderr, "wcpui: not the known hmi: doing nothing\n"); return 0; }
    checked = 1;
    fprintf(stderr, "wcpui: redraw test ready in /opt/hmi pid %d\n", (int)getpid());
    for (;;) {
        char w[16] = {0};
        FILE *f = fopen("/tmp/wc", "r");
        if (!f) { usleep(50000); continue; }
        if (!fgets(w, sizeof w, f)) w[0] = 0;
        fclose(f); unlink("/tmp/wc");
        w[strcspn(w, "\r\n ")] = 0;
        if (!strcmp(w, "st")) status();
        else if (!strcmp(w, "idle")) { unsigned s0 = n_swap; sleep(5); fprintf(stderr, "wcpui: idle: %u frames in 5 s\n", n_swap - s0); }
        else if (!strcmp(w, "neg")) one("negative control", 0);
        else if (!strcmp(w, "t1")) one("trigger 1", 1);
        else if (!strcmp(w, "t2")) one("trigger 2", 2);
        else if (!strcmp(w, "p1") || !strcmp(w, "p0")) { popup_on = w[1] == '1'; fprintf(stderr, "wcpui: pop-up flag %d\n", popup_on); }
        else if (!strcmp(w, "soak1")) soak(1);
        else if (!strcmp(w, "soak2")) soak(2);
        else fprintf(stderr, "wcpui: unknown command \"%s\"\n", w);
    }
}

__attribute__((constructor)) static void start(void)
{
    if (!is_hmi()) return;
    pthread_t th;
    if (!pthread_create(&th, 0, worker, 0)) pthread_detach(th);
}
