/* Emulator only (never on the radio): watches why the stock 5614 opt/hmi stops redrawing.
 * Loaded through /etc/ld.so.preload into every process; does nothing unless the process is /opt/hmi and its code
 * matches 5614. Once a second it prints to stderr:
 *   - the IGDT scene "dirty" byte,
 *   - the IGDT "needs redraw" flag that hmi_wrapper_igdt_show checks and clears,
 *   - which of the pages the render tick (igdtTask::OnTimeOut) asks "busy?" exist,
 *     and the tuner page's busy byte,
 *   - how many eglSwapBuffers / glDraw* calls happened since the last line.
 * The hmi addresses (5614, no symbols) are reverse-engineering data kept out of the public repository, in the
 * gitignored build/re/hmi-screen/hmi_diag_5614.h (apply.sh diag adds it to the include path; in the build
 * container it is mounted at /re-hmi-screen by ../native.sh). */
#define _GNU_SOURCE
#if __has_include("hmi_diag_5614.h")
#include "hmi_diag_5614.h"
#else
#error "missing build/re/hmi-screen/hmi_diag_5614.h (5614-only hmi addresses, kept out of the repository)"
#endif
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define U8(a)  (*(volatile uint8_t *)(uintptr_t)(a))
#define U32(a) (*(volatile uint32_t *)(uintptr_t)(a))

static volatile unsigned n_swap, n_draw, n_clear;

typedef void *(*findpage_fn)(void *, int);

static int is_5614_hmi(void)
{
    char exe[64] = {0};
    if (readlink("/proc/self/exe", exe, sizeof exe - 1) <= 0 || strcmp(exe, "/opt/hmi") != 0) return 0;
    /* the render tick, the show function and the tuner busy check start with the expected instructions */
    return U32(HMI_ONTIMEOUT) == HMI_ONTIMEOUT_WORD && U32(HMI_SHOW) == HMI_SHOW_WORD
        && U32(HMI_TUNER_BUSY) == HMI_TUNER_BUSY_WORD;
}

static void *watch(void *arg)
{
    (void)arg;
    static const int ids[] = HMI_PAGE_IDS;
    while (!n_swap) usleep(100000);             /* start after hmi's first frame */
    for (unsigned t = 0;; t++) {
        void *pm = (void *)(uintptr_t)U32(HMI_PAGEMGR_PTR); /* VPageManager::Instance()'s object; never create it here */
        if (!pm) { sleep(1); continue; }
        char pages[96] = "";
        int busy = -1;
        for (unsigned i = 0; i < sizeof ids / sizeof ids[0]; i++) {
            void *p = ((findpage_fn)HMI_FINDPAGE)(pm, ids[i]);
            if (!p) continue;
            snprintf(pages + strlen(pages), sizeof pages - strlen(pages), " %02x", ids[i]);
            if (ids[i] == HMI_PAGE_TUNER && U32((uintptr_t)p + HMI_PAGE_DATA_OFF))
                busy = U8(U32((uintptr_t)p + HMI_PAGE_DATA_OFF) + HMI_TUNER_BUSY_OFF);
        }
        uint32_t task = U32(HMI_IGDT_TASK_PTR), timer = task ? U32(task + HMI_TASK_TIMER_OFF) : 0;
        fprintf(stderr, "hmi_diag %u: igdt_dirty=%u redraw=%u inited=%u inshow=%u " HMI_FLAG4_LABEL "=%u timer_id=%d pages[%s ] tuner_busy=%d"
                " swaps=%u draws=%u clears=%u\n", t, U8(HMI_IGDT_DIRTY), U32(HMI_IGDT_REDRAW), U8(HMI_IGDT_INITED),
                U8(HMI_IGDT_INSHOW), U8(HMI_FLAG4), timer ? (int)U32(timer + HMI_TIMER_ID_OFF) : -99, pages, busy,
                n_swap, n_draw, n_clear);
        n_swap = n_draw = n_clear = 0;
        sleep(1);
    }
    return 0;
}

__attribute__((constructor)) static void start(void)
{
    if (!is_5614_hmi()) return;
    pthread_t th;
    pthread_create(&th, 0, watch, 0);
    fprintf(stderr, "hmi_diag: watching 5614 hmi\n");
}

/* Counters: these sit in front of the emulator's GL shim (libEGL/libGLESv2) in symbol lookup. */
#define NEXT(name) static __typeof__(name) *real; if (!real) real = dlsym(RTLD_NEXT, #name)
unsigned eglSwapBuffers(void *d, void *s);
unsigned eglSwapBuffers(void *d, void *s) { NEXT(eglSwapBuffers); n_swap++; return real(d, s); }
void glDrawArrays(unsigned m, int f, int c);
void glDrawArrays(unsigned m, int f, int c) { NEXT(glDrawArrays); n_draw++; real(m, f, c); }
void glDrawElements(unsigned m, int c, unsigned t, const void *i);
void glDrawElements(unsigned m, int c, unsigned t, const void *i) { NEXT(glDrawElements); n_draw++; real(m, c, t, i); }
void glClear(unsigned m);
void glClear(unsigned m) { NEXT(glClear); n_clear++; real(m); }
