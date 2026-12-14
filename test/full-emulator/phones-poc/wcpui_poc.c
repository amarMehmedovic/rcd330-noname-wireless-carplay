/* EMULATOR ONLY, proof of concept (never on the radio, never in a package).
 * Question: can a library preloaded into the radio's screen program (opt/hmi) add a "Phones" button to the
 * App-Connect screen without patching hmi and without knowing any address inside it?
 * It uses only functions hmi imports from shared libraries, so the dynamic linker routes them through here:
 *   log_simple     -> learns which screen hmi just showed (hmi logs "VPageManager::ShowPage <id>")
 *   ts_read        -> sees every touch sample before hmi does; may hide samples from hmi
 *   eglSwapBuffers -> draws on top of hmi's finished frame just before it goes to the screen
 * Behaviour: on screen 4 (App-Connect, no phone) it draws a box in the free second slot of the bottom bar.
 * A tap in that box is hidden from hmi and opens a big box (stand-in for the phone list); while that is open
 * every touch is hidden from hmi and a tap closes it. Lines on stderr start with "wcpui:".
 * Loaded through /etc/ld.so.preload in the emulator layer; does nothing unless the process is /opt/hmi. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

static int active = -1;                 /* -1 unknown, 0 not hmi, 1 hmi */
static volatile int cur_screen = -1;    /* last ShowPage id */
static volatile int popup_open;
static volatile int want_redraw;
static volatile unsigned n_swap, n_touch, n_hidden;

/* button and pop-up in screen pixels (800x480, origin top left) */
enum { BX0 = 140, BY0 = 404, BX1 = 250, BY1 = 474, PX0 = 100, PY0 = 60, PX1 = 700, PY1 = 380 };

/* Optional second step (emulator only): ask hmi for a new frame after our pop-up opens or closes. hmi draws only
 * when something in its own scene changes, so without this the pop-up shows up late. The 5614-specific way to ask
 * is kept outside the public repository (build/re/phones/redraw_kick.h, gitignored); build with -DWCPUI_REDRAW_KICK
 * and -I to that folder. It must define: static void redraw_kick(void). */
#ifdef WCPUI_REDRAW_KICK
#include "redraw_kick.h"
#else
static void redraw_kick(void) {}
#endif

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

__attribute__((constructor)) static void start(void)
{
    if (is_hmi()) fprintf(stderr, "wcpui: loaded into /opt/hmi pid %d\n", (int)getpid());
}

/* ---- screen tracking: hmi's own log calls (10 word-sized arguments are passed on unchanged) ---- */
typedef void (*log_fn)(const char *, const char *, unsigned long, unsigned long, unsigned long, unsigned long,
                       unsigned long, unsigned long, unsigned long, unsigned long, unsigned long, unsigned long);
void log_simple(const char *tag, const char *fmt, unsigned long a1, unsigned long a2, unsigned long a3,
                unsigned long a4, unsigned long a5, unsigned long a6, unsigned long a7, unsigned long a8,
                unsigned long a9, unsigned long a10)
{
    static log_fn real;
    if (!real) real = (log_fn)dlsym(RTLD_NEXT, "log_simple");
    if (is_hmi() && fmt && strstr(fmt, "VPageManager::ShowPage %d")) {
        int was = cur_screen;
        cur_screen = (int)a1;
        if ((int)a1 != 4 && popup_open) popup_open = 0;   /* another screen came up: close our pop-up */
        fprintf(stderr, "wcpui: screen %d -> %d\n", was, cur_screen);
    }
    if (real) real(tag, fmt, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10);
}

/* ---- touch: the radio's tslib fork returns 24-byte samples: x, y, pressure, then time; contact id at +0x15 ---- */
struct sample { int x, y; unsigned pressure; unsigned char rest[12]; };
typedef int (*tsread_fn)(void *, struct sample *, int);
static int in(int x, int y, int x0, int y0, int x1, int y1) { return x >= x0 && x < x1 && y >= y0 && y < y1; }

int ts_read(void *ts, struct sample *s, int nr)
{
    static tsread_fn real;
    static int hiding;          /* hiding the current contact from hmi until it is released */
    static int down_x, down_y;
    if (!real) real = (tsread_fn)dlsym(RTLD_NEXT, "ts_read");
    int n = real(ts, s, nr);
    if (!is_hmi() || n <= 0) return n;
    int out = 0;
    for (int i = 0; i < n; i++) {
        struct sample *p = &s[i];
        n_touch++;
        int pressed = p->pressure > 0;
        if (!hiding && pressed && cur_screen == 4 &&
            (popup_open || in(p->x, p->y, BX0, BY0, BX1, BY1))) {
            hiding = 1; down_x = p->x; down_y = p->y;
            fprintf(stderr, "wcpui: touch down %d,%d hidden from hmi (%s)\n", p->x, p->y,
                    popup_open ? "pop-up open" : "Phones button");
        }
        if (hiding) {
            n_hidden++;
            if (!pressed) {     /* release: act on it */
                hiding = 0;
                if (!popup_open && in(down_x, down_y, BX0, BY0, BX1, BY1)) {
                    popup_open = 1; fprintf(stderr, "wcpui: Phones tapped -> pop-up open\n");
                } else if (popup_open) {
                    popup_open = 0; fprintf(stderr, "wcpui: tap %d,%d in pop-up -> closed\n", down_x, down_y);
                }
                want_redraw = 1;
                redraw_kick();
            }
            continue;
        }
        if (pressed && n_touch < 400) fprintf(stderr, "wcpui: touch %d,%d p=%u to hmi (screen %d)\n", p->x, p->y,
                                             p->pressure, cur_screen);
        if (out != i) s[out] = *p;
        out++;
    }
    return out;     /* 0 = every sample of this read was hidden */
}

/* ---- drawing: scissored clears only (no shaders), state saved and restored ---- */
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
    glScissor(x0, 480 - y1, x1 - x0, y1 - y0);      /* GL counts y from the bottom */
    glClearColor(r, g, b, 1);
    glClear(GL_COLOR_BUFFER_BIT);
}

typedef unsigned (*swap_fn)(void *, void *);
unsigned eglSwapBuffers(void *d, void *s)
{
    static swap_fn real;
    static double last;
    static unsigned last_n = ~0u;
    if (!real) real = (swap_fn)dlsym(RTLD_NEXT, "eglSwapBuffers");
    if (is_hmi()) {
        n_swap++;
        double t = now();
        if (t - last >= 5) {
            if (n_swap || last_n) fprintf(stderr, "wcpui: %u frames in %.0f s (screen %d, touches %u, hidden %u)\n",
                                          n_swap, last ? t - last : 0, cur_screen, n_touch, n_hidden);
            last_n = n_swap; n_swap = 0; last = t;
        }
        if (cur_screen == 4) {
            int fb = 0, sc[4], en = glIsEnabled(GL_SCISSOR_TEST);
            float cc[4];
            glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fb);
            glGetIntegerv(GL_SCISSOR_BOX, sc);
            glGetFloatv(GL_COLOR_CLEAR_VALUE, cc);
            if (fb) glBindFramebuffer(GL_FRAMEBUFFER, 0);
            glEnable(GL_SCISSOR_TEST);
            box(BX0, BY0, BX1, BY1, 0.55f, 0.55f, 0.55f);           /* the button */
            box(BX0 + 4, BY0 + 4, BX1 - 4, BY1 - 4, 0.10f, 0.10f, 0.10f);
            box(BX0 + 20, BY0 + 30, BX1 - 20, BY0 + 36, 0.8f, 0.0f, 0.0f);   /* a red bar as its "label" */
            if (popup_open) {
                box(PX0, PY0, PX1, PY1, 0.8f, 0.8f, 0.8f);
                box(PX0 + 3, PY0 + 3, PX1 - 3, PY1 - 3, 0.05f, 0.05f, 0.05f);
                for (int r = 0; r < 4; r++)    /* four list rows */
                    box(PX0 + 20, PY0 + 20 + r * 75, PX1 - 20, PY0 + 85 + r * 75, 0.2f, 0.2f, r == 0 ? 0.5f : 0.25f);
            }
            glScissor(sc[0], sc[1], sc[2], sc[3]);
            glClearColor(cc[0], cc[1], cc[2], cc[3]);
            if (!en) glDisable(GL_SCISSOR_TEST);
            if (fb) glBindFramebuffer(GL_FRAMEBUFFER, (unsigned)fb);
        }
    }
    return real(d, s);
}
