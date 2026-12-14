/* libwcpui-hmi.so: the "Phones" add-on for the App-Connect screen of the Noname 187B, firmware 5614.
 * Design and fail-safe spec: docs/phones-button-research.md (§7.5, §7.6, §8). Nothing here has run on the car.
 *
 * Loaded into /opt/hmi only, by the stub (stub.c). It changes nothing in any file. In hmi's memory it changes two
 * entries of hmi's own link table (ts_read, eglSwapBuffers) and, for one moment under hmi's graphics lock, one
 * alpha value that is put straight back (the frame request, §8).
 *
 * Threads:
 *   worker (ours)        every check, every file, the socket, the frame request. May wait.
 *   hmi's touch thread   hook_ts_read: applies the touch rule (touch.h). Never waits, never prints.
 *   hmi's render thread  hook_swap: reads the layer list, draws on the finished frame. Never waits, never prints.
 *
 * It does nothing (and says why in /pss2/wcpui/why) unless ALL of this holds:
 *   - /pss2/wcpui/enabled exists, /pss2/wcpui/disabled does not;
 *   - /pss2/wcpui/attempt holds "start <this boot's id>" (written by the launch.sh line just before hmi started);
 *   - /opt/hmi is exactly the known file: size, SHA-256, and every code word we rely on, in memory;
 *   - hmi's graphics lock is the nesting kind; the real ts_read / eglSwapBuffers and hmi's link-table slots are
 *     found where expected.
 * Every number about hmi comes from the generated hmi_gen.h (derive.py), never from this file. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <link.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>
#include <ft2build.h>           /* headers only (upstream FreeType 2.4.8); the library is the radio's own, at run time */
#include FT_FREETYPE_H
#include "hmi_gen.h"
#include "sha256.h"
#include "touch.h"
#include "ui.h"

#define DIR "/pss2/wcpui/"
#define P_ENABLED DIR "enabled"
#define P_DISABLED DIR "disabled"
#define P_ATTEMPT DIR "attempt"
#define P_WHY DIR "why"
#define P_START_FAILS DIR "start-fails"
#define P_DRAW_FAILS DIR "draw-fails"
#define UI_SOCK "/tmp/run/wcp/ui.sock"
#define UI_STATE "/tmp/run/wcp/ui-state"
/* The radio's own fonts, opened at run time with the radio's own FreeType. Never copied, never shipped. */
#ifdef WCPUI_TEST_NO_FONT       /* test build: as if the radio's font were missing */
#define FONT_MAIN "/opt/gresfiles/no-such-font.ttf"
#else
#define FONT_MAIN "/opt/gresfiles/VWThesis MQB Regular.ttf"
#endif
#ifdef WCPUI_TEST_NO_ICON       /* test build: as if the radio's list picture were missing */
#undef HMI_ICON_PATH
#define HMI_ICON_PATH "/opt/gresfiles/no-such-picture.bin"
#endif
#define FONT_CJK "/opt/gresfiles/FZHT_GB18030.ttf"

enum {
    START_HEALTHY_MS = 30000,   /* hooks in place this long with hmi alive: the start counts as good */
    DRAW_GOOD_FRAMES = 50,      /* frames with our drawing before the draw counts as good */
    BURN_IN_MS = 60,            /* frame requests this far apart until then */
    BACKEND_POLL_MS = 1000,
    STATE_POLL_MS = 500,        /* ui-state is read this often */
    SOCK_TIMEOUT_MS = 300,
    ACTION_TIMEOUT_MS = 3000,   /* select / pair / forget wait this long for wcpd's answer */
    LABEL_CAP_PX = 15,          /* height of the capital I of the stock "Info" label on the bar */
    FRAME_QUIET_MS = 50,        /* no frame request this soon after a frame (see ask_frame) */
    FRAME_WAIT_MS = 150,        /* no frame this long after a request: ask again... */
    FRAME_TRIES = 6,            /* ...this many times at most */
};

#define U32(a) (*(volatile uint32_t *)(uintptr_t)(a))
#define U8(a) (*(volatile uint8_t *)(uintptr_t)(a))
#define LOAD(v) __atomic_load_n(&(v), __ATOMIC_SEQ_CST)
#define STORE(v, x) __atomic_store_n(&(v), (x), __ATOMIC_SEQ_CST)

/* ---- shared between the threads: plain words, atomic access, no lock ---- */
static int g_tripped;           /* something was not as expected: hooks pass everything on, nothing is drawn */
static int g_backend;           /* wcpd's ui.sock answered the last poll */
static int g_draw_armed;        /* the draw marker is on disk: drawing and taking touches is allowed */
static int g_want_arm;          /* render thread: App-Connect is up and we would draw */
static int g_last_rule;         /* last frame: App-Connect alone on top */
static uint32_t g_last_layers;  /* last frame, for the log: screen on layer 0, on layer 1, first other layer in use and its screen */
static int g_last_btn;          /* last frame: our button was on it */
static int g_popup;             /* our list is open (written by the worker only) */
static int g_closed;            /* render thread: another screen came up while the list was open */
static int g_want_frame;        /* our picture changed */
static int g_gl_failed;         /* render thread: shaders or textures could not be made: draw nothing */
static char g_gl_why[200];      /* ... and why (written once, before g_gl_failed is set) */
static int g_burn;              /* worker: the first frames after the draw marker: run every drawing path once */
static uint32_t g_tap_ms, g_open_ms;    /* when the last tap ended; when the list was first on a frame after opening */
static int g_open_wait;         /* worker: the list was just opened, tell me when it is on a frame */
/* The touch hook goes in before hmi starts reading touches (see early_touch). Until the worker has finished its
 * checks it hands everything through untouched and only notes whether anything came. */
enum { TOUCH_EARLY_CLEAN, TOUCH_EARLY_DIRTY, TOUCH_ON };
static int g_touch_mode, g_clean_start;
static uint32_t *g_slot_ts;     /* hmi's link-table entry for ts_read, once we have changed it */
static struct { int x, y; } g_tapq[8];      /* taps we own: touch thread writes, worker reads */
static unsigned g_tap_w, g_tap_r;
static unsigned g_frames, g_drawn, g_taps, g_hidden, g_passed;
static uint32_t g_frame_ms;     /* time of the last frame (low 32 bits of now_ms) */
static int g_wake[2] = { -1, -1 };      /* non-blocking pipe: hooks wake the worker */
#ifdef WCPUI_TEST_CRASH
static int g_test_crash;        /* test build only (never packaged): crash inside the draw path */
#endif

static uint64_t now_ms(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000 + (uint64_t)(t.tv_nsec / 1000000);
}

static void say(const char *fmt, ...)       /* worker and action threads; never from the hooks */
{
    char b[256];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(b, sizeof b, fmt, ap);
    va_end(ap);
    if (n > (int)sizeof b - 1) n = sizeof b - 1;
    uint64_t t = now_ms();
    fprintf(stderr, "wcpui: %u.%03u %s\n", (unsigned)(t / 1000), (unsigned)(t % 1000), b);
}

static void wake(void)
{
    if (g_wake[1] >= 0) { char c = 0; if (write(g_wake[1], &c, 1) < 0) { /* full pipe: the worker is awake */ } }
}

/* ---- small files on /pss2 (worker thread; the crash handler has its own code) ---- */
static int put(const char *path, const char *text)
{
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_SYNC, 0644);
    if (fd < 0) return -1;
    size_t n = strlen(text);
    int ok = write(fd, text, n) == (ssize_t)n;
    if (fsync(fd)) ok = 0;
    if (close(fd)) ok = 0;
    return ok ? 0 : -1;
}

static int get(const char *path, char *out, size_t size)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    ssize_t n = read(fd, out, size - 1);
    close(fd);
    if (n < 0) return -1;
    out[n] = 0;
    out[strcspn(out, "\r\n")] = 0;
    return 0;
}

static int g_marker_ours;       /* this boot's start marker was found: ours to remove */

typedef int (*ts_read_fn)(void *, struct ts_sample_radio *, int);
static ts_read_fn real_ts_read;
static void untouch(void)               /* hmi's touch reads go straight to the real function again */
{
    if (g_slot_ts) __atomic_store_n(g_slot_ts, (uint32_t)(uintptr_t)real_ts_read, __ATOMIC_SEQ_CST);
}

static int nothing(const char *why)     /* stay stock, say why */
{
    char b[160];
    snprintf(b, sizeof b, "%s\n", why);
    put(P_WHY, b);
    if (g_marker_ours) unlink(P_ATTEMPT);   /* we declined in good order: not a failed start */
    untouch();
    say("doing nothing: %s", why);
    return 0;
}

static void trip(const char *why)       /* after the hooks are in: go quiet for the rest of this boot */
{
    if (LOAD(g_tripped)) return;
    STORE(g_tripped, 1);
    char b[160];
    snprintf(b, sizeof b, "stopped: %s\n", why);
    put(P_WHY, b);
    say("stopped for this boot: %s", why);
}

/* ---- crash handler: note it on /pss2 (synchronous mount), then let hmi die as it would have ---- */
static const int crash_sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE };
static struct sigaction crash_old[5];

static void on_crash(int sig, siginfo_t *si, void *ctx)
{
    (void)si;
    char b[48] = "signal 00 pc 00000000\n";
    unsigned long pc = ((ucontext_t *)ctx)->uc_mcontext.arm_pc;
    b[7] = (char)('0' + sig / 10 % 10); b[8] = (char)('0' + sig % 10);
    for (int i = 0; i < 8; i++) b[13 + i] = "0123456789abcdef"[(pc >> (28 - 4 * i)) & 15];
    int fd = open(P_DISABLED, O_WRONLY | O_CREAT | O_TRUNC | O_SYNC, 0644);
    if (fd >= 0) { if (write(fd, b, 22) < 0) { /* nothing more can be done */ } close(fd); }
    for (unsigned i = 0; i < 5; i++)
        if (crash_sigs[i] == sig) sigaction(sig, &crash_old[i], 0);
    raise(sig);     /* a real fault also repeats on return; either way the earlier action now applies */
}

static void crash_handler(int first)
{
    for (unsigned i = 0; i < 5; i++) {
        struct sigaction cur, sa;
        if (sigaction(crash_sigs[i], 0, &cur)) continue;
        if (cur.sa_sigaction == on_crash && (cur.sa_flags & SA_SIGINFO)) continue;
        if (!first) say("signal %d handler was replaced; putting ours back in front", crash_sigs[i]);
        crash_old[i] = cur;
        memset(&sa, 0, sizeof sa);
        sa.sa_sigaction = on_crash;
        sa.sa_flags = SA_SIGINFO;
        sigemptyset(&sa.sa_mask);
        sigaction(crash_sigs[i], &sa, 0);
    }
}

/* ---- the exact-hmi check ---- */
static int check_file(void)
{
    static const uint8_t want[32] = HMI_SHA256;
    static uint8_t buf[16384];
    uint8_t got[32];
    struct sha256 s;
    int fd = open("/opt/hmi", O_RDONLY);
    if (fd < 0) return 0;
    long size = (long)lseek(fd, 0, SEEK_END);
    if (size != HMI_SIZE || lseek(fd, 0, SEEK_SET) != 0) { close(fd); return 0; }
    pid_t tid = (pid_t)syscall(SYS_gettid);
    setpriority(PRIO_PROCESS, (id_t)tid, 19);       /* low priority: hmi is starting up */
    sha256_init(&s);
    long total = 0;
    for (;;) {
        ssize_t n = read(fd, buf, sizeof buf);
        if (n <= 0) break;
        sha256_update(&s, buf, (size_t)n);
        total += n;
    }
    close(fd);
    setpriority(PRIO_PROCESS, (id_t)tid, 0);
    sha256_final(&s, got);
#ifdef WCPUI_TEST_BAD_HASH
    got[0] ^= 1;                                    /* test build only: as if the file were another one */
#endif
    return total == HMI_SIZE && memcmp(got, want, 32) == 0;
}

static int check_memory(void)
{
    static const struct { uint32_t at, want; } g[] = HMI_GUARDS;
    for (unsigned i = 0; i < sizeof g / sizeof g[0]; i++)
        if (U32(g[i].at) != g[i].want) return 0;
    return 1;
}

/* ---- hmi's link table: where it keeps the addresses of ts_read and eglSwapBuffers ---- */
static int main_program(struct dl_phdr_info *i, size_t size, void *out)
{
    (void)size;
    *(struct dl_phdr_info *)out = *i;
    return 1;       /* the first entry is the program itself */
}

static uint32_t *got_slot(const char *name)
{
    struct dl_phdr_info m;
    memset(&m, 0, sizeof m);
    dl_iterate_phdr(main_program, &m);
    const ElfW(Dyn) *dyn = 0;
    for (int i = 0; i < m.dlpi_phnum; i++)
        if (m.dlpi_phdr[i].p_type == PT_DYNAMIC) dyn = (const ElfW(Dyn) *)(m.dlpi_addr + m.dlpi_phdr[i].p_vaddr);
    if (!dyn) return 0;
    const ElfW(Rel) *rel = 0; const ElfW(Sym) *sym = 0; const char *str = 0; size_t relsz = 0;
    for (; dyn->d_tag != DT_NULL; dyn++) {
        if (dyn->d_tag == DT_JMPREL) rel = (const ElfW(Rel) *)dyn->d_un.d_ptr;
        if (dyn->d_tag == DT_PLTRELSZ) relsz = dyn->d_un.d_val;
        if (dyn->d_tag == DT_SYMTAB) sym = (const ElfW(Sym) *)dyn->d_un.d_ptr;
        if (dyn->d_tag == DT_STRTAB) str = (const char *)dyn->d_un.d_ptr;
    }
    if (!rel || !sym || !str) return 0;
    for (size_t i = 0; i < relsz / sizeof *rel; i++)
        if (ELF32_R_TYPE(rel[i].r_info) == R_ARM_JUMP_SLOT && !strcmp(str + sym[ELF32_R_SYM(rel[i].r_info)].st_name, name))
            return (uint32_t *)(m.dlpi_addr + rel[i].r_offset);
    return 0;
}

/* The real function, from its own library. Never by name through hmi: hmi exports these names as its own
 * link-table stubs, which would lead straight back into our hook. */
static void *real_function(const char *lib, const char *name)
{
    void *h = dlopen(lib, RTLD_NOLOAD | RTLD_LAZY);
    return h ? dlsym(h, name) : 0;
}

/* A slot is as expected when it still points into hmi's own code (not yet used) or at the real function. */
static int slot_ok(uint32_t *slot, uint32_t expect_at, void *real)
{
    if (!slot || (uintptr_t)slot != expect_at || ((uintptr_t)slot & 3)) return 0;
    uint32_t v = *slot;
    return v == (uint32_t)(uintptr_t)real || (v >= HMI_TEXT_LO && v < HMI_TEXT_HI);
}

/* ---- the layer rule (render thread; hmi holds its graphics lock around the swap) ---- */
static int rule_now(void)
{
    const volatile uint8_t *l = (const volatile uint8_t *)(uintptr_t)HMI_LAYERS;
    if (l[1] != HMI_SCR_APPCONN) return 0;
    /* Layer 0 is not asked: after a CarPlay session hmi leaves the CarPlay screen there, under App-Connect, until
     * another page replaces it, and the button must be back right then (owner, research §11). While a session
     * shows, layer 1 is empty or holds the "phone connected" screen, never this one. */
    for (int i = 2; i < HMI_NLAYERS; i++) if (l[i] != 0xff) return 0;
    uint32_t a = U32(HMI_FBO_A), b = U32(HMI_FBO_B);    /* hmi's off-screen picture must exist */
    return a && b && a != HMI_FBO_NONE && b != HMI_FBO_NONE;
}

/* ---- pictures handed from the worker to the render thread ----
 * The worker paints into its own memory, then copies into these under hmi's graphics lock. The render thread
 * reads them inside eglSwapBuffers, where hmi holds that lock (§7.2), so neither sees a half-written picture. */
enum { BTN_W = UI_SLOT_W + 2, BTN_H = UI_BAR_H, POP_MAX_H = (UI_MAX_SHOWN + 1) * UI_ROW_H + 2 + UI_PTR_H };
struct surf { int x, y, w, h; unsigned ver; uint8_t *px; };      /* RGBA, row 0 on top, straight alpha */
static uint8_t s_btn_px[BTN_W * BTN_H * 4], s_pop_px[UI_POP_W * POP_MAX_H * 4];
static struct surf s_btn = { UI_SLOT_X, UI_BAR_Y, BTN_W, BTN_H, 0, s_btn_px };
static struct surf s_pop = { UI_POP_X, 0, UI_POP_W, 0, 0, s_pop_px };
static uint8_t s_name_px[UI_NAME_W * UI_NAME_H * 4];
static struct surf s_name = { UI_NAME_X, UI_NAME_Y, UI_NAME_W, UI_NAME_H, 0, s_name_px };
static int s_name_on;           /* there is a name to show (changed under the graphics lock, like the pictures) */

/* ---- drawing (render thread, inside eglSwapBuffers, on hmi's context, after hmi's last draw) ----
 * Two small programs (a textured and a plain rectangle) and two textures. Everything touched is read first and
 * put back (§7.3). On any failure to set up, nothing is drawn for the rest of this boot. */
#define GL_TEXTURE_2D 0x0DE1
#define GL_BLEND 0x0BE2
#define GL_SCISSOR_TEST 0x0C11
#define GL_DEPTH_TEST 0x0B71
#define GL_CULL_FACE 0x0B44
#define GL_STENCIL_TEST 0x0B90
#define GL_VIEWPORT 0x0BA2
#define GL_COLOR_WRITEMASK 0x0C23
#define GL_FRAMEBUFFER_BINDING 0x8CA6
#define GL_FRAMEBUFFER 0x8D40
#define GL_CURRENT_PROGRAM 0x8B8D
#define GL_ARRAY_BUFFER 0x8892
#define GL_ARRAY_BUFFER_BINDING 0x8894
#define GL_ACTIVE_TEXTURE 0x84E0
#define GL_TEXTURE0 0x84C0
#define GL_TEXTURE_BINDING_2D 0x8069
#define GL_BLEND_DST_RGB 0x80C8
#define GL_BLEND_SRC_RGB 0x80C9
#define GL_BLEND_DST_ALPHA 0x80CA
#define GL_BLEND_SRC_ALPHA 0x80CB
#define GL_SRC_ALPHA 0x0302
#define GL_ONE_MINUS_SRC_ALPHA 0x0303
#define GL_FLOAT 0x1406
#define GL_UNSIGNED_BYTE 0x1401
#define GL_RGBA 0x1908
#define GL_TRIANGLE_STRIP 5
#define GL_VERTEX_SHADER 0x8B31
#define GL_FRAGMENT_SHADER 0x8B30
#define GL_COMPILE_STATUS 0x8B81
#define GL_LINK_STATUS 0x8B82
#define GL_NEAREST 0x2600
#define GL_CLAMP_TO_EDGE 0x812F
#define GL_VA_ENABLED 0x8622
#define GL_VA_SIZE 0x8623
#define GL_VA_STRIDE 0x8624
#define GL_VA_TYPE 0x8625
#define GL_VA_NORMALIZED 0x886A
#define GL_VA_POINTER 0x8645
#define GL_VA_BUFFER_BINDING 0x889F
extern void glEnable(unsigned), glDisable(unsigned), glUseProgram(unsigned), glActiveTexture(unsigned);
extern unsigned char glIsEnabled(unsigned);
extern void glGetIntegerv(unsigned, int *), glGetBooleanv(unsigned, unsigned char *);
extern void glColorMask(unsigned char, unsigned char, unsigned char, unsigned char);
extern void glBindFramebuffer(unsigned, unsigned), glBindBuffer(unsigned, unsigned), glBindTexture(unsigned, unsigned);
extern void glViewport(int, int, int, int), glBlendFuncSeparate(unsigned, unsigned, unsigned, unsigned);
extern void glGenTextures(int, unsigned *), glTexParameteri(unsigned, unsigned, int);
extern void glTexImage2D(unsigned, int, int, int, int, int, unsigned, unsigned, const void *);
extern unsigned glCreateShader(unsigned), glCreateProgram(void);
extern void glShaderSource(unsigned, int, const char **, const int *), glCompileShader(unsigned);
extern void glGetShaderiv(unsigned, unsigned, int *), glGetProgramiv(unsigned, unsigned, int *);
extern void glGetShaderInfoLog(unsigned, int, int *, char *), glGetProgramInfoLog(unsigned, int, int *, char *);
extern void glAttachShader(unsigned, unsigned), glBindAttribLocation(unsigned, unsigned, const char *), glLinkProgram(unsigned);
extern int glGetUniformLocation(unsigned, const char *);
extern void glUniform1i(int, int), glUniform1f(int, float), glUniform4f(int, float, float, float, float);
extern void glUniformMatrix4fv(int, int, unsigned char, const float *);
extern void glEnableVertexAttribArray(unsigned), glDisableVertexAttribArray(unsigned);
extern void glVertexAttribPointer(unsigned, int, unsigned, unsigned char, int, const void *);
extern void glGetVertexAttribiv(unsigned, unsigned, int *), glGetVertexAttribPointerv(unsigned, unsigned, void **);
extern void glDrawArrays(unsigned, int, int);

/* Shaders. The names follow hmi's own (position, texture position, matrix, alpha, colour): plain GLSL ES for the
 * radio's GPU, and the emulator's GL stand-in, which knows no GLSL and goes by these names, draws them too. */
#define DIM 0.45f       /* how much the rest of the screen darkens while the list is open */
static const char VS[] =
    "attribute vec3 a_position; attribute vec2 tpos; uniform mat4 MVPMatrix; varying vec2 v_t;\n"
    "void main() { gl_Position = MVPMatrix * vec4(a_position, 1.0); v_t = tpos; }\n";
static const char FS_TEX[] =
    "precision mediump float; uniform sampler2D s_texture; uniform float Alpha; uniform vec4 v_skin_color;\n"
    "varying vec2 v_t;\n"
    "void main() { vec4 c = texture2D(s_texture, v_t); gl_FragColor = vec4(c.rgb * v_skin_color.rgb, c.a * Alpha); }\n";
static const char FS_FILL[] =
    "precision mediump float; uniform vec4 fillColor;\n"
    "void main() { gl_FragColor = fillColor; }\n";

static struct {
    int ready;
    unsigned p_tex, p_fill, t_btn, t_pop, t_name, v_btn, v_pop, v_name;
    int u_mvp_t, u_tex, u_alpha, u_skin, u_mvp_f, u_fill;
} G;

/* Why the GPU said no: kept for the worker, which writes it to /pss2/wcpui/why (this thread never writes files). */
static unsigned gl_no(const char *what, unsigned shader, unsigned program)
{
    char log[120] = "";
    int n = 0;
    if (shader) glGetShaderInfoLog(shader, sizeof log - 1, &n, log);
    else if (program) glGetProgramInfoLog(program, sizeof log - 1, &n, log);
    if (n < 0 || n > (int)sizeof log - 1) n = 0;
    log[n] = 0;
    for (char *c = log; *c; c++) if (*c == '\n' || *c == '\r') *c = ' ';
    snprintf(g_gl_why, sizeof g_gl_why, "GPU: %s: %s", what, log[0] ? log : "no reason given");
    return 0;
}

static unsigned gl_program(const char *fs, const char *name)
{
    char what[48];
    int ok = 0;
    const char *v = VS;
    unsigned a = glCreateShader(GL_VERTEX_SHADER), b = glCreateShader(GL_FRAGMENT_SHADER), p = glCreateProgram();
    if (!a || !b || !p) return gl_no("no shader or program object", 0, 0);
    glShaderSource(a, 1, &v, 0); glCompileShader(a); glGetShaderiv(a, GL_COMPILE_STATUS, &ok);
    if (!ok) return gl_no("vertex shader refused", a, 0);
    snprintf(what, sizeof what, "%s shader refused", name);
    ok = 0; glShaderSource(b, 1, &fs, 0); glCompileShader(b); glGetShaderiv(b, GL_COMPILE_STATUS, &ok);
    if (!ok) return gl_no(what, b, 0);
    glAttachShader(p, a); glAttachShader(p, b);
    glBindAttribLocation(p, 0, "a_position"); glBindAttribLocation(p, 1, "tpos");
    snprintf(what, sizeof what, "%s program refused", name);
    ok = 0; glLinkProgram(p); glGetProgramiv(p, GL_LINK_STATUS, &ok);
    return ok ? p : gl_no(what, 0, p);
}

static int gl_init(void)        /* the caller has saved the state this touches */
{
    static const float one[16] = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    unsigned t[3] = { 0, 0, 0 };
#ifdef WCPUI_TEST_NO_GPU
    return (int)gl_no("picture shader refused", 0, 0);      /* test build: as if the GPU refused our shader */
#endif
    G.p_tex = gl_program(FS_TEX, "picture");
    if (!G.p_tex) return 0;
    G.p_fill = gl_program(FS_FILL, "dimming");
    if (!G.p_fill) return 0;
    G.u_mvp_t = glGetUniformLocation(G.p_tex, "MVPMatrix"); G.u_tex = glGetUniformLocation(G.p_tex, "s_texture");
    G.u_alpha = glGetUniformLocation(G.p_tex, "Alpha"); G.u_skin = glGetUniformLocation(G.p_tex, "v_skin_color");
    G.u_mvp_f = glGetUniformLocation(G.p_fill, "MVPMatrix"); G.u_fill = glGetUniformLocation(G.p_fill, "fillColor");
    if (G.u_mvp_t < 0 || G.u_tex < 0 || G.u_alpha < 0 || G.u_skin < 0 || G.u_mvp_f < 0 || G.u_fill < 0)
        return (int)gl_no("a shader variable is missing", 0, 0);
    glUseProgram(G.p_tex);
    glUniformMatrix4fv(G.u_mvp_t, 1, 0, one); glUniform1i(G.u_tex, 0); glUniform1f(G.u_alpha, 1.0f);
    glUniform4f(G.u_skin, 1, 1, 1, 1);
    glUseProgram(G.p_fill);
    glUniformMatrix4fv(G.u_mvp_f, 1, 0, one); glUniform4f(G.u_fill, 0, 0, 0, DIM);
    glGenTextures(3, t);
    if (!t[0] || !t[1] || !t[2]) return (int)gl_no("no texture objects", 0, 0);
    for (int i = 0; i < 3; i++) {
        glBindTexture(GL_TEXTURE_2D, t[i]);
        glTexParameteri(GL_TEXTURE_2D, 0x2801, GL_NEAREST); glTexParameteri(GL_TEXTURE_2D, 0x2800, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, 0x2802, GL_CLAMP_TO_EDGE); glTexParameteri(GL_TEXTURE_2D, 0x2803, GL_CLAMP_TO_EDGE);
    }
    G.t_btn = t[0]; G.t_pop = t[1]; G.t_name = t[2];
    return 1;
}

static void rect(int x, int y, int w, int h)        /* screen pixels -> a strip of 4 corners, texture upright */
{
    static float v[20];
    float x0 = x / 400.0f - 1, x1 = (x + w) / 400.0f - 1, y0 = 1 - y / 240.0f, y1 = 1 - (y + h) / 240.0f;
    const float q[20] = { x0, y0, 0, 0, 0,  x1, y0, 0, 1, 0,  x0, y1, 0, 0, 1,  x1, y1, 0, 1, 1 };
    memcpy(v, q, sizeof v);
    glVertexAttribPointer(0, 3, GL_FLOAT, 0, 20, v);
    glVertexAttribPointer(1, 2, GL_FLOAT, 0, 20, v + 3);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}

static void picture(unsigned tex, unsigned *have, const struct surf *s)
{
    if (!s->ver) return;                    /* nothing painted yet */
    glBindTexture(GL_TEXTURE_2D, tex);
    if (*have != s->ver) {
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, s->w, s->h, 0, GL_RGBA, GL_UNSIGNED_BYTE, s->px);
        *have = s->ver;
    }
    rect(s->x, s->y, s->w, s->h);
}

static void draw(int popup)
{
    struct { int en, size, stride, type, norm, buf; void *ptr; } va[2];
    int fb = 0, vp[4] = { 0, 0, 800, 480 }, prog = 0, abuf = 0, atex = GL_TEXTURE0, tex = 0;
    int bs = 0, bd = 0, bsa = 0, bda = 0, nva = 0, more[14];
    unsigned char cm[4] = { 1, 1, 1, 1 };
    /* read what we are about to change */
    int blend = glIsEnabled(GL_BLEND), scis = glIsEnabled(GL_SCISSOR_TEST), depth = glIsEnabled(GL_DEPTH_TEST);
    int cull = glIsEnabled(GL_CULL_FACE), sten = glIsEnabled(GL_STENCIL_TEST);
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &fb);
    glGetIntegerv(GL_VIEWPORT, vp);
    glGetIntegerv(GL_CURRENT_PROGRAM, &prog);
    glGetIntegerv(GL_ARRAY_BUFFER_BINDING, &abuf);
    glGetIntegerv(GL_ACTIVE_TEXTURE, &atex);
    glGetIntegerv(GL_BLEND_SRC_RGB, &bs); glGetIntegerv(GL_BLEND_DST_RGB, &bd);
    glGetIntegerv(GL_BLEND_SRC_ALPHA, &bsa); glGetIntegerv(GL_BLEND_DST_ALPHA, &bda);
    glGetBooleanv(GL_COLOR_WRITEMASK, cm);
    for (unsigned i = 0; i < 2; i++) {
        memset(&va[i], 0, sizeof va[i]);
        glGetVertexAttribiv(i, GL_VA_ENABLED, &va[i].en); glGetVertexAttribiv(i, GL_VA_SIZE, &va[i].size);
        glGetVertexAttribiv(i, GL_VA_STRIDE, &va[i].stride); glGetVertexAttribiv(i, GL_VA_TYPE, &va[i].type);
        glGetVertexAttribiv(i, GL_VA_NORMALIZED, &va[i].norm); glGetVertexAttribiv(i, GL_VA_BUFFER_BINDING, &va[i].buf);
        glGetVertexAttribPointerv(i, GL_VA_POINTER, &va[i].ptr);
    }
    glGetIntegerv(0x8869 /* GL_MAX_VERTEX_ATTRIBS */, &nva);
    if (nva < 8) nva = 8;
    if (nva > 16) nva = 16;
    for (int i = 2; i < nva; i++) { more[i - 2] = 0; glGetVertexAttribiv((unsigned)i, GL_VA_ENABLED, &more[i - 2]); }
    if (atex < GL_TEXTURE0) atex = GL_TEXTURE0;
    glActiveTexture(GL_TEXTURE0);
    glGetIntegerv(GL_TEXTURE_BINDING_2D, &tex);
#ifdef WCPUI_TEST_CRASH
    if (LOAD(g_test_crash)) *(volatile int *)0 = 0;
#endif
    if (!G.ready) {
        if (gl_init()) G.ready = 1; else STORE(g_gl_failed, 1);
    }
    if (G.ready) {
        if (fb) glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glViewport(0, 0, 800, 480);
        if (scis) glDisable(GL_SCISSOR_TEST);
        if (depth) glDisable(GL_DEPTH_TEST);
        if (cull) glDisable(GL_CULL_FACE);
        if (sten) glDisable(GL_STENCIL_TEST);
        glColorMask(1, 1, 1, 1);
        glEnable(GL_BLEND);
        /* colour blended over hmi's picture; the frame buffer's own alpha (opaque) is left as hmi made it (§7.3) */
        glBlendFuncSeparate(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, 0, 1);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        glEnableVertexAttribArray(0); glEnableVertexAttribArray(1);
        for (int i = 2; i < nva; i++) if (more[i - 2]) glDisableVertexAttribArray((unsigned)i);     /* arrays hmi left on */
        glUseProgram(G.p_tex);
        picture(G.t_btn, &G.v_btn, &s_btn);
        if (s_name_on) picture(G.t_name, &G.v_name, &s_name);
        /* The list. In the first frames after the draw marker it is drawn too, fully transparent, so that the
         * marker covers every drawing path before the user ever opens it. */
        int ghost = !popup && LOAD(g_burn);
        if ((popup || ghost) && s_pop.h > 0) {
            glUseProgram(G.p_fill);
            if (ghost) glUniform4f(G.u_fill, 0, 0, 0, 0);
            rect(0, 0, 800, 480);
            if (ghost) glUniform4f(G.u_fill, 0, 0, 0, DIM);
            glUseProgram(G.p_tex);
            if (ghost) glUniform1f(G.u_alpha, 0.0f);
            picture(G.t_pop, &G.v_pop, &s_pop);
            if (ghost) glUniform1f(G.u_alpha, 1.0f);
            else if (LOAD(g_open_wait)) { STORE(g_open_ms, (uint32_t)now_ms()); STORE(g_open_wait, 0); }
        }
    }
    /* put everything back */
    if (G.ready) for (int i = 2; i < nva; i++) if (more[i - 2]) glEnableVertexAttribArray((unsigned)i);
    for (unsigned i = 0; i < 2; i++) {
        if (va[i].size) {
            glBindBuffer(GL_ARRAY_BUFFER, (unsigned)va[i].buf);
            glVertexAttribPointer(i, va[i].size, (unsigned)va[i].type, (unsigned char)va[i].norm, va[i].stride, va[i].ptr);
        }
        if (va[i].en) glEnableVertexAttribArray(i); else glDisableVertexAttribArray(i);
    }
    glBindBuffer(GL_ARRAY_BUFFER, (unsigned)abuf);
    glBindTexture(GL_TEXTURE_2D, (unsigned)tex);
    glActiveTexture((unsigned)atex);
    glUseProgram((unsigned)prog);
    if (bs | bd | bsa | bda) glBlendFuncSeparate((unsigned)bs, (unsigned)bd, (unsigned)bsa, (unsigned)bda);
    if (!blend) glDisable(GL_BLEND);
    glColorMask(cm[0], cm[1], cm[2], cm[3]);
    if (sten) glEnable(GL_STENCIL_TEST);
    if (cull) glEnable(GL_CULL_FACE);
    if (depth) glEnable(GL_DEPTH_TEST);
    if (scis) glEnable(GL_SCISSOR_TEST);
    glViewport(vp[0], vp[1], vp[2], vp[3]);
    if (fb) glBindFramebuffer(GL_FRAMEBUFFER, (unsigned)fb);
}

typedef unsigned (*swap_fn)(void *, void *);
static swap_fn real_swap;

static uint32_t layers_now(void)
{
    const volatile uint8_t *l = (const volatile uint8_t *)(uintptr_t)HMI_LAYERS;
    uint32_t v = l[0] | (uint32_t)l[1] << 8;
    for (int i = 2; i < HMI_NLAYERS; i++) if (l[i] != 0xff) return v | (uint32_t)i << 16 | (uint32_t)l[i] << 24;
    return v | 0xff000000u;
}

static unsigned hook_swap(void *dpy, void *surface)
{
    if (!LOAD(g_tripped)) {
        int ok = rule_now(), arm = 0;
        int show = ok && LOAD(g_backend);
        if (!ok && LOAD(g_popup)) STORE(g_closed, 1);       /* another screen came up: our list is gone */
        if (show && !LOAD(g_draw_armed)) {
            arm = !LOAD(g_want_arm);
            show = 0;                                       /* not before the draw marker is on disk */
        }
        if (show && LOAD(g_gl_failed)) show = 0;
        if (show) {
            draw(LOAD(g_popup) && !LOAD(g_closed));
            if (LOAD(g_gl_failed)) show = 0;        /* nothing was drawn: take no touches either */
            else __atomic_add_fetch(&g_drawn, 1, __ATOMIC_SEQ_CST);
        }
        STORE(g_last_rule, ok);
        STORE(g_last_layers, layers_now());
        STORE(g_last_btn, show);
        STORE(g_frame_ms, (uint32_t)now_ms());
        __atomic_add_fetch(&g_frames, 1, __ATOMIC_SEQ_CST);
        /* Wake the worker only now: it may run at once (one CPU) and must see this frame's state. */
        if (arm) { STORE(g_want_arm, 1); wake(); }
    }
    return real_swap(dpy, surface);
}

/* ---- touch (hmi's touch thread) ---- */
static struct touch_state g_touch;      /* touch thread only */

static int press_is_ours(int x, int y, void *ctx)
{
    (void)ctx;
    if (LOAD(g_tripped) || !LOAD(g_last_btn)) return 0;     /* only while our button is on the screen */
    return (LOAD(g_popup) && !LOAD(g_closed)) || ui_in_button(x, y);
}

static int hook_ts_read(void *ts, struct ts_sample_radio *s, int nr)
{
    int n = real_ts_read(ts, s, nr);
    if (n <= 0) return n;
    int mode = LOAD(g_touch_mode);
    if (mode == TOUCH_EARLY_CLEAN) {            /* the first samples ever: note it, unless the worker just went live */
        int want = TOUCH_EARLY_CLEAN;
        __atomic_compare_exchange_n(&g_touch_mode, &want, TOUCH_EARLY_DIRTY, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
        mode = LOAD(g_touch_mode);
    }
    if (mode != TOUCH_ON) return n;             /* checks not finished: hmi gets everything, untouched and unread */
    static int started;
    if (!started) {
        started = 1;
        /* Every sample since power-on came through here and there was none: no finger can be down, so the very
         * first touch can already be ours. Otherwise wait for a moment with nothing down (touch.h). */
        if (LOAD(g_clean_start)) g_touch.synced = 1;
    }
    struct touch_tap tap = { 0, 0, 0, 0, 0 };
    int out = touch_filter(&g_touch, s, n, press_is_ours, 0, &tap);
    __atomic_add_fetch(&g_hidden, (unsigned)(n - out), __ATOMIC_SEQ_CST);
    __atomic_add_fetch(&g_passed, (unsigned)out, __ATOMIC_SEQ_CST);
    /* A tap = down and up within 30 px. What it means is the worker's business (ui.h). */
    if (tap.valid && abs(tap.x1 - tap.x0) <= 30 && abs(tap.y1 - tap.y0) <= 30) {
        unsigned w = LOAD(g_tap_w);
        if (w - LOAD(g_tap_r) < 8) {
            g_tapq[w & 7].x = tap.x0; g_tapq[w & 7].y = tap.y0;
            STORE(g_tap_ms, (uint32_t)now_ms());
            STORE(g_tap_w, w + 1);
        }
        __atomic_add_fetch(&g_taps, 1, __ATOMIC_SEQ_CST);
        wake();
    }
    return out;     /* 0: hmi's read loop simply reads again (it blocks in the real ts_read) */
}

/* ---- the frame request (worker thread): §8, trigger 1 ----
 * In case a request is ever lost (none was in the emulator), the worker leaves FRAME_QUIET_MS after a frame and
 * asks again if no frame follows. A repeated request is harmless. */
typedef int (*alpha_fn)(uint32_t tag, uint32_t alpha);

static void ask_frame(void)
{
    pthread_mutex_t *gfx = (pthread_mutex_t *)(uintptr_t)HMI_MUTEX;
    alpha_fn set = (alpha_fn)(uintptr_t)HMI_ALPHA_SET;
    if (pthread_mutex_lock(gfx)) { trip("graphics lock refused"); return; }
    if (rule_now()) {
        uint8_t a = U8(HMI_INFO_ALPHA);
        set(HMI_INFO_TAG, (uint32_t)(a ^ 1));
        int moved = U8(HMI_INFO_ALPHA) == (uint8_t)(a ^ 1);
        set(HMI_INFO_TAG, a);
        int back = U8(HMI_INFO_ALPHA) == a;
        pthread_mutex_unlock(gfx);
        if (!moved || !back) trip("the alpha value did not follow the frame request");
        return;
    }
    pthread_mutex_unlock(gfx);
}

/* ---- wcpd (worker thread, action threads): docs/phones-button-research.md §10 ----
 * The phones are read from wcpd's ui-state file. The socket is used to see that wcpd is there (a connect, nothing
 * sent) and for the three actions, each on its own short-lived thread with a time limit. */
static int sock_connect(int timeout_ms)
{
    struct sockaddr_un a;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct timeval tv = { timeout_ms / 1000, (timeout_ms % 1000) * 1000 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
    memset(&a, 0, sizeof a);
    a.sun_family = AF_UNIX;
    strcpy(a.sun_path, UI_SOCK);
    fcntl(fd, F_SETFL, O_NONBLOCK);     /* a local connect answers at once or not at all */
    if (connect(fd, (struct sockaddr *)&a, sizeof a)) { close(fd); return -1; }
    fcntl(fd, F_SETFL, 0);
    return fd;
}

static int backend_poll(void)
{
    int fd = sock_connect(SOCK_TIMEOUT_MS);
    if (fd < 0) return 0;
    close(fd);
    return access(UI_STATE, R_OK) == 0;
}

static int get_all(const char *path, char *out, size_t size)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    ssize_t n = read(fd, out, size - 1);
    close(fd);
    if (n < 0) return -1;
    out[n] = 0;
    return 0;
}

static void *action_thread(void *arg)
{
    char *line = arg, reply[64] = "no answer";
    int fd = sock_connect(ACTION_TIMEOUT_MS);
    if (fd >= 0) {
        size_t len = strlen(line);
        line[len] = '\n';
        if (send(fd, line, len + 1, MSG_NOSIGNAL) == (ssize_t)(len + 1)) {
            ssize_t n = recv(fd, reply, sizeof reply - 1, 0);
            if (n > 0) { reply[n] = 0; reply[strcspn(reply, "\r\n")] = 0; } else strcpy(reply, "no answer");
        }
        line[len] = 0;
        close(fd);
    } else strcpy(reply, "no connection");
    say("sent \"%s\" -> %s", line, reply);
    free(line);
    return 0;
}

static void action(const char *verb, const char *addr)
{
    char *line = malloc(64);
    pthread_t th;
    pthread_attr_t at;
    if (!line) return;
    snprintf(line, 62, addr ? "%s %s" : "%s", verb, addr);
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    if (pthread_create(&th, &at, action_thread, line)) free(line);
}

/* ---- painting (worker thread): plain memory pictures, RGBA, straight alpha ---- */
struct canvas { int w, h; uint8_t *px; };
static uint8_t w_btn_px[BTN_W * BTN_H * 4], w_pop_px[UI_POP_W * POP_MAX_H * 4], w_name_px[UI_NAME_W * UI_NAME_H * 4];

static void dot(struct canvas *c, int x, int y, unsigned rgb, unsigned a)      /* blend one pixel over what is there */
{
    if (x < 0 || y < 0 || x >= c->w || y >= c->h || !a) return;
    uint8_t *p = c->px + (y * c->w + x) * 4;
    unsigned src[3] = { rgb >> 16 & 255, rgb >> 8 & 255, rgb & 255 };
    unsigned da = p[3], oa = a + da * (255 - a) / 255;
    for (int i = 0; i < 3; i++) p[i] = (uint8_t)((src[i] * a + p[i] * da * (255 - a) / 255) / (oa ? oa : 1));
    p[3] = (uint8_t)oa;
}

static void fill(struct canvas *c, int x, int y, int w, int h, unsigned rgb, unsigned a)   /* set, not blend */
{
    for (int j = y; j < y + h; j++)
        for (int i = x; i < x + w; i++) {
            if (i < 0 || j < 0 || i >= c->w || j >= c->h) continue;
            uint8_t *p = c->px + (j * c->w + i) * 4;
            p[0] = rgb >> 16 & 255; p[1] = rgb >> 8 & 255; p[2] = rgb & 255; p[3] = (uint8_t)a;
        }
}

/* a soft-edged shape from a distance function: disc (r) or line segment (half width r) */
static void shape(struct canvas *c, float x0, float y0, float x1, float y1, float r, unsigned rgb)
{
    int ax = (int)((x0 < x1 ? x0 : x1) - r - 1), bx = (int)((x0 > x1 ? x0 : x1) + r + 2);
    int ay = (int)((y0 < y1 ? y0 : y1) - r - 1), by = (int)((y0 > y1 ? y0 : y1) + r + 2);
    float dx = x1 - x0, dy = y1 - y0, len2 = dx * dx + dy * dy;
    for (int y = ay; y < by; y++)
        for (int x = ax; x < bx; x++) {
            float px = x + 0.5f - x0, py = y + 0.5f - y0, t = len2 > 0 ? (px * dx + py * dy) / len2 : 0;
            if (t < 0) t = 0;
            if (t > 1) t = 1;
            float ex = px - t * dx, ey = py - t * dy, d2 = ex * ex + ey * ey, lim = r + 0.5f;
            if (d2 >= lim * lim) continue;
            float in = r - 0.5f, cov = d2 <= in * in ? 1.0f : (lim * lim - d2) / (lim * lim - in * in);
            dot(c, x, y, rgb, (unsigned)(cov * 255));
        }
}

/* ---- text (worker thread): the radio's FreeType and the radio's fonts, found at run time ---- */
static struct {
    int ok, cjk_tried, ver[3];
    FT_Library lib;
    FT_Face face[2];            /* 0 = VWThesis, 1 = the Chinese font for what VWThesis lacks (opened when needed) */
    int size[2];
    int label_px, list_px, list_cap;
    FT_Error (*Init)(FT_Library *);
    FT_Error (*New_Face)(FT_Library, const char *, FT_Long, FT_Face *);
    FT_Error (*Set_Pixel_Sizes)(FT_Face, FT_UInt, FT_UInt);
    FT_UInt (*Get_Char_Index)(FT_Face, FT_ULong);
    FT_Error (*Load_Glyph)(FT_Face, FT_UInt, FT_Int32);
} T;

static FT_GlyphSlot glyph(unsigned cp, int px)      /* rendered glyph, or 0 */
{
    for (int f = 0; f < 2; f++) {
        if (f == 1 && !T.face[1]) {
            if (T.cjk_tried) break;
            T.cjk_tried = 1;
            if (T.New_Face(T.lib, FONT_CJK, 0, &T.face[1])) { T.face[1] = 0; break; }
        }
        FT_UInt gi = T.Get_Char_Index(T.face[f], cp);
        if (!gi) continue;
        if (T.size[f] != px) { if (T.Set_Pixel_Sizes(T.face[f], 0, (FT_UInt)px)) continue; T.size[f] = px; }
        if (T.Load_Glyph(T.face[f], gi, FT_LOAD_RENDER)) continue;
        if (T.face[f]->glyph->bitmap.pixel_mode != FT_PIXEL_MODE_GRAY) continue;
        return T.face[f]->glyph;
    }
    return 0;
}

static unsigned utf8(const char **s)        /* next code point; bad bytes read as '?' */
{
    const unsigned char *p = (const unsigned char *)*s;
    unsigned c = *p++, n = c < 0x80 ? 0 : c >> 5 == 6 ? 1 : c >> 4 == 14 ? 2 : c >> 3 == 30 ? 3 : 9;
    if (n == 9) { *s = (const char *)p; return '?'; }
    if (n) c &= 0x3f >> n;
    for (unsigned i = 0; i < n; i++) {
        if ((*p & 0xc0) != 0x80) { *s = (const char *)p; return '?'; }
        c = c << 6 | (*p++ & 0x3f);
    }
    *s = (const char *)p;
    return c;
}

/* Draws (c != 0) or only measures one glyph; returns its advance. What neither font has becomes '?'. */
static int put_glyph(struct canvas *c, int x, int base, unsigned cp, int px, unsigned rgb)
{
    FT_GlyphSlot g = glyph(cp, px);
    if (!g && cp != '?') g = glyph('?', px);
    if (!g) return 0;
    if (c)
        for (int j = 0; j < (int)g->bitmap.rows; j++)
            for (int i = 0; i < (int)g->bitmap.width; i++)
                dot(c, x + g->bitmap_left + i, base - g->bitmap_top + j, rgb, g->bitmap.buffer[j * g->bitmap.pitch + i]);
    return (int)(g->advance.x >> 6);
}

static int text_width(const char *s, int px)
{
    int w = 0;
    while (*s) w += put_glyph(0, 0, 0, utf8(&s), px, 0);
    return w;
}

/* Text starting at x on baseline `base`, at most max_w wide; a name that does not fit ends with "…". */
static int text(struct canvas *c, int x, int base, int max_w, const char *s, int px, unsigned rgb)
{
    int x0 = x, fits = text_width(s, px) <= max_w;
    unsigned ell = glyph(0x2026, px) ? 0x2026 : '.';
    int ell_w = put_glyph(0, 0, 0, ell, px, 0) * (ell == '.' ? 3 : 1);
    while (*s) {
        const char *q = s;
        unsigned cp = utf8(&q);
        int adv = put_glyph(0, 0, 0, cp, px, 0);
        if (!fits && x - x0 + adv + ell_w > max_w) {
            for (int i = 0; i < (ell == '.' ? 3 : 1); i++) x += put_glyph(c, x, base, ell, px, rgb);
            break;
        }
        x += put_glyph(c, x, base, cp, px, rgb);
        s = q;
    }
    return x - x0;
}

static int text_init(void)
{
    void *h = dlopen("libfreetype.so.6", RTLD_NOLOAD | RTLD_LAZY);     /* hmi has it loaded already */
    if (!h) return 0;
    T.Init = dlsym(h, "FT_Init_FreeType"); T.New_Face = dlsym(h, "FT_New_Face");
    T.Set_Pixel_Sizes = dlsym(h, "FT_Set_Pixel_Sizes"); T.Get_Char_Index = dlsym(h, "FT_Get_Char_Index");
    T.Load_Glyph = dlsym(h, "FT_Load_Glyph");
    void (*version)(FT_Library, FT_Int *, FT_Int *, FT_Int *) = dlsym(h, "FT_Library_Version");
    if (!T.Init || !T.New_Face || !T.Set_Pixel_Sizes || !T.Get_Char_Index || !T.Load_Glyph || !version) return 0;
    if (T.Init(&T.lib)) return 0;                   /* our own instance: nothing shared with hmi's text code */
    version(T.lib, &T.ver[0], &T.ver[1], &T.ver[2]);
    if (T.ver[0] != 2 || T.ver[1] < 3) return 0;    /* the headers we build with describe FreeType 2.4.x */
    if (T.New_Face(T.lib, FONT_MAIN, 0, &T.face[0])) return 0;
    /* The size at which a capital I is as tall as on the stock "Info" label; the list text a little larger. */
    T.label_px = 22;
    for (int px = 16; px <= 30; px++) {
        FT_GlyphSlot g = glyph('I', px);
        if (g && (int)g->bitmap.rows == LABEL_CAP_PX) { T.label_px = px; break; }
    }
    T.list_px = T.label_px + 2;
    FT_GlyphSlot g = glyph('I', T.list_px);
    if (!g) return 0;
    T.list_cap = (int)g->bitmap.rows;
    T.ok = 1;
    return 1;
}

/* ---- the list icon: the radio's own station-list picture, read from the radio at run time ----
 * The radio's pictures are bare run-length-packed RGBA with no header; size and packing come from hmi's picture
 * table at build time (hmi_gen.h). If the file is not exactly as expected, the icon is drawn instead. */
#ifdef HMI_ICON_PATH
static uint8_t icon_px[HMI_ICON_W * HMI_ICON_H * 4];
#endif
static int icon_load(void)
{
#ifdef HMI_ICON_PATH
    static uint8_t in[HMI_ICON_SIZE];
    int fd = open(HMI_ICON_PATH, O_RDONLY);
    if (fd < 0) return 0;
    long size = (long)lseek(fd, 0, SEEK_END);
    int ok = size == HMI_ICON_SIZE && lseek(fd, 0, SEEK_SET) == 0 && read(fd, in, sizeof in) == (ssize_t)sizeof in;
    close(fd);
    if (!ok) return 0;
    return ui_unpack(in, sizeof in, icon_px, sizeof icon_px);
#else
    return 0;
#endif
}

static void publish(struct surf *s, const struct canvas *c, int y)
{
    pthread_mutex_t *gfx = (pthread_mutex_t *)(uintptr_t)HMI_MUTEX;
    if (pthread_mutex_lock(gfx)) return;
    memcpy(s->px, c->px, (size_t)c->w * c->h * 4);
    s->w = c->w; s->h = c->h; s->y = y;
    s->ver++;
    pthread_mutex_unlock(gfx);
}

/* The button: separators like the bar's other ones, the label where "Info" has its label (one slot to the
 * right), the icon where "Info" has its icon. Measured on the stock screen: separators x=131 and x=252,
 * y=407..472, grey 132; label base line y=423; icon picture (58x39) at y=434. */
static void paint_button(int have_text, int have_icon)
{
    struct canvas c = { BTN_W, BTN_H, w_btn_px };
    memset(c.px, 0, sizeof w_btn_px);
    fill(&c, 0, 407 - UI_BAR_Y, 1, 66, 0x848484, 255);
    fill(&c, UI_SLOT_W, 407 - UI_BAR_Y, 1, 66, 0x848484, 255);
    int mid = UI_SLOT_W / 2 + 1;
    if (have_text) text(&c, mid - text_width(UI_STR_PHONES, T.label_px) / 2, 423 - UI_BAR_Y, UI_SLOT_W - 8, UI_STR_PHONES, T.label_px, 0xffffff);
    int iy = 434 - UI_BAR_Y;
#ifdef HMI_ICON_PATH
    if (have_icon) {
        int ix = mid - HMI_ICON_W / 2;
        for (int y = 0; y < HMI_ICON_H; y++)
            for (int x = 0; x < HMI_ICON_W; x++) {
                const uint8_t *p = icon_px + (y * HMI_ICON_W + x) * 4;
                dot(&c, ix + x, iy + y, (unsigned)p[0] << 16 | (unsigned)p[1] << 8 | p[2], p[3]);
            }
    } else
#endif
    {
        (void)have_icon;
        for (int r = 0; r < 4; r++) {           /* the same sign, drawn: four lines, each with a dot in front */
            int y = iy + 9 + r * 7;
            fill(&c, mid - 16, y, 3, 2, 0xffffff, 255);
            fill(&c, mid - 10, y, 26, 2, 0xffffff, 255);
        }
    }
    publish(&s_btn, &c, UI_BAR_Y);
}

/* The phone's name in the bar, right of the button, in the bar's white: the phone connecting or connected, else
 * the one used last. The bar is empty there on App-Connect, so nothing of the radio's is covered. */
static void paint_name(const struct ui_model *m)
{
    struct canvas c = { UI_NAME_W, UI_NAME_H, w_name_px };
    pthread_mutex_t *gfx = (pthread_mutex_t *)(uintptr_t)HMI_MUTEX;
    memset(c.px, 0, sizeof w_name_px);
    if (m->shown[0]) text(&c, 0, 448 - UI_NAME_Y, UI_NAME_W, m->shown, T.list_px, 0xffffff);
    if (pthread_mutex_lock(gfx)) return;
    memcpy(s_name.px, c.px, sizeof w_name_px);
    s_name.ver++;
    s_name_on = m->shown[0] != 0;
    pthread_mutex_unlock(gfx);
}

/* The list: black box, thin light border, rows parted by thin grey lines, a pointer down to the button. */
static void paint_popup(const struct ui_model *m, uint64_t now)
{
    int rows = ui_rows(m), bh = ui_pop_h(m);
    struct canvas c = { UI_POP_W, bh + UI_PTR_H, w_pop_px };
    memset(c.px, 0, (size_t)c.w * c.h * 4);
    fill(&c, 0, 0, UI_POP_W, bh, 0xb4b4b4, 255);
    fill(&c, 1, 1, UI_POP_W - 2, bh - 2, 0x000000, 255);
    int px = T.list_px;
    for (int r = 0; r < rows; r++) {
        int top = 1 + r * UI_ROW_H, base = top + (UI_ROW_H + T.list_cap) / 2, x = 20;
        if (r) fill(&c, 1, top, UI_POP_W - 2, 1, 0x464646, 255);
        if (r == ui_shown(m)) { text(&c, x, base, UI_POP_W - 40, UI_STR_ADD, px, 0xffffff); continue; }
        if (m->armed == r && now < m->armed_until) {
            fill(&c, 1, top + 1, UI_POP_W - 2, UI_ROW_H - 1, 0x46000a, 255);
            text(&c, x, base, UI_POP_W - 40, UI_STR_FORGET, px, 0xffffff);
            continue;
        }
        if (m->ph[r].active) { shape(&c, x + 4, top + UI_ROW_H / 2 + 1, x + 4, top + UI_ROW_H / 2 + 1, 4, 0xffffff); x += 18; }
        text(&c, x, base, UI_POP_W - UI_X_ZONE - 8 - x, m->ph[r].name, px, 0xffffff);
        float cx = UI_POP_W - UI_X_ZONE / 2.0f, cy = top + UI_ROW_H / 2.0f + 0.5f;
        shape(&c, cx - 7, cy - 7, cx + 7, cy + 7, 1.0f, 0xc8c8c8);
        shape(&c, cx - 7, cy + 7, cx + 7, cy - 7, 1.0f, 0xc8c8c8);
    }
    int tip = UI_PTR_X - UI_POP_X;                  /* the pointer: a black triangle with the border's edge */
    for (int r = 0; r <= UI_PTR_H; r++) {
        int half = UI_PTR_H - r;
        if (half) fill(&c, tip - half, bh - 1 + r, 2 * half + 1, 1, 0x000000, 255);
        fill(&c, tip - half, bh - 1 + r, 1, 1, 0xb4b4b4, 255);
        fill(&c, tip + half, bh - 1 + r, 1, 1, 0xb4b4b4, 255);
    }
    publish(&s_pop, &c, ui_pop_y(m));
}

/* ---- the touch hook, early ----
 * hmi's touch thread sits inside the real ts_read within seconds of starting. A hook put in later is not passed
 * by that first read, so the first touch after power-on used to go to hmi whatever it hit (on the Phones button:
 * Info opened). So this one entry is changed here, before hmi's own code runs, after the quick checks only
 * (enabled, not disabled, this boot's start marker, the entry is where the build expects it and still points
 * into hmi or at the real function). Until the worker has finished all its checks the hook is a plain hand-through
 * that does not even look at the samples; if a check fails, the entry is pointed at the real function again. */
static int quick_checks(char *boot, size_t size)
{
    char att[96], want[96];
    if (access(P_ENABLED, F_OK) || !access(P_DISABLED, F_OK)) return 0;
    if (get("/proc/sys/kernel/random/boot_id", boot, size) || !boot[0]) return 0;
    snprintf(want, sizeof want, "start %s", boot);
    return !get(P_ATTEMPT, att, sizeof att) && !strcmp(att, want);
}

static void early_touch(void)
{
    char boot[64];
    if (!quick_checks(boot, sizeof boot)) return;
    real_ts_read = (ts_read_fn)real_function("libts-1.0.so.0", "ts_read");
    uint32_t *slot = got_slot("ts_read");
    if (!real_ts_read || !slot_ok(slot, HMI_GOT_TS_READ, real_ts_read)) return;
    g_slot_ts = slot;
    __atomic_store_n(slot, (uint32_t)(uintptr_t)hook_ts_read, __ATOMIC_SEQ_CST);
}

/* ---- the worker ---- */
static void *worker(void *arg)
{
    (void)arg;
    char boot[64], att[96], want[96];
    sleep(3);                                       /* let hmi get going first */
    if (access(P_ENABLED, F_OK)) return (void *)(intptr_t)nothing("not enabled");
    if (!access(P_DISABLED, F_OK)) { untouch(); say("doing nothing: disabled"); return 0; }
    if (get("/proc/sys/kernel/random/boot_id", boot, sizeof boot) || !boot[0]) return (void *)(intptr_t)nothing("no boot id");
    snprintf(want, sizeof want, "start %s", boot);
    if (get(P_ATTEMPT, att, sizeof att) || strcmp(att, want)) return (void *)(intptr_t)nothing("no start marker for this boot");
    g_marker_ours = 1;      /* from here on a marker left behind tells the next boot that this one went wrong */
    if (!check_file()) return (void *)(intptr_t)nothing("hmi is not the known file (size or SHA-256)");
    if (!check_memory()) return (void *)(intptr_t)nothing("hmi's code in memory is not as known");
    if ((U32(HMI_MUTEX + 12) & 0x7f) != PTHREAD_MUTEX_RECURSIVE) return (void *)(intptr_t)nothing("graphics lock is not the nesting kind");
    if (!g_slot_ts) real_ts_read = (ts_read_fn)real_function("libts-1.0.so.0", "ts_read");
    real_swap = (swap_fn)real_function("libEGL.so.1", "eglSwapBuffers");
    if (!real_ts_read || !real_swap) return (void *)(intptr_t)nothing("real ts_read / eglSwapBuffers not found");
    uint32_t *slot_ts = got_slot("ts_read"), *slot_swap = got_slot("eglSwapBuffers");
    int ts_fine = g_slot_ts ? slot_ts == g_slot_ts && *slot_ts == (uint32_t)(uintptr_t)hook_ts_read   /* ours since the start */
                            : slot_ok(slot_ts, HMI_GOT_TS_READ, real_ts_read);
    if (!ts_fine || !slot_ok(slot_swap, HMI_GOT_SWAP, real_swap))
        return (void *)(intptr_t)nothing("hmi's link table is not as expected");
    if (pipe(g_wake) || fcntl(g_wake[0], F_SETFL, O_NONBLOCK) || fcntl(g_wake[1], F_SETFL, O_NONBLOCK))
        return (void *)(intptr_t)nothing("no pipe");
    crash_handler(1);
    /* The button's picture is made before the hooks go in, so the first frame already has it. */
    int have_text = text_init();
    if (!have_text) {                               /* no dead button: stay stock, and take our crash handler out again */
        for (unsigned i = 0; i < 5; i++) {
            struct sigaction cur;
            if (!sigaction(crash_sigs[i], 0, &cur) && cur.sa_sigaction == on_crash) sigaction(crash_sigs[i], &crash_old[i], 0);
        }
        return (void *)(intptr_t)nothing("the radio's font or FreeType could not be used");
    }
    int have_icon = icon_load();
    say("font from the radio (FreeType %d.%d.%d, label %d px: \"Info\" would be %d px wide, list %d px), list icon %s",
        T.ver[0], T.ver[1], T.ver[2], T.label_px, text_width("Info", T.label_px), T.list_px,
        have_icon ? "from the radio's pictures" : "drawn (the radio's picture is missing or not as expected)");
    paint_button(have_text, have_icon);
    __atomic_store_n(slot_swap, (uint32_t)(uintptr_t)hook_swap, __ATOMIC_SEQ_CST);
    int first_touch = 0;
    if (g_slot_ts) {                /* in since the start: go live; ours from the first touch if none came yet */
        int want = TOUCH_EARLY_CLEAN;
        STORE(g_clean_start, 1);
        first_touch = __atomic_compare_exchange_n(&g_touch_mode, &want, TOUCH_ON, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
        if (!first_touch) { STORE(g_clean_start, 0); STORE(g_touch_mode, TOUCH_ON); }
    } else {                        /* the early hook was not possible: as before, the first touch is hmi's */
        STORE(g_touch_mode, TOUCH_ON);
        g_slot_ts = slot_ts;
        __atomic_store_n(slot_ts, (uint32_t)(uintptr_t)hook_ts_read, __ATOMIC_SEQ_CST);
    }
    unlink(P_WHY);
    say("active in hmi (pid %d): checks passed, hooks in place; %s", (int)getpid(),
        first_touch ? "touch hook in since the start and no touch yet: the first touch can be ours"
                    : "the first touch goes to hmi (touched before the checks ended, or no early hook)");

    enum { PH_START, PH_READY, PH_DRAW, PH_DONE } phase = PH_START;
    uint64_t t_hooks = now_ms(), t_backend = 0, t_ask = 0, t_slow = t_hooks;
    unsigned said_frames = 0, said_taps = 0, ask_frames = 0, asks = 0, again = 0, lost = 0;
    uint64_t t_state = 0;
    static struct ui_model m;
    m.armed = -1;
    int said_gl = 0;
    uint32_t open_tap_ms = 0, said_lay = 0;
    int tries = 0;                                  /* > 0: a frame request is waiting for its frame */
    int said_popup = 0, said_btn = 0;
    for (;;) {
        struct pollfd p = { g_wake[0], POLLIN, 0 };
        poll(&p, 1, tries || LOAD(g_want_frame) ? 20 : phase == PH_DRAW ? BURN_IN_MS : m.armed >= 0 ? 100 : 250);
        char junk[64];
        while (read(g_wake[0], junk, sizeof junk) > 0) { }
        if (LOAD(g_tripped)) { sleep(5); continue; }
        uint64_t t = now_ms();

        int redraw = 0;
        if (LOAD(g_gl_failed) && !said_gl) {            /* the render thread gave up: say why where it can be read */
            char b[240];
            said_gl = 1;
            snprintf(b, sizeof b, "nothing drawn: %s\n", g_gl_why);
            put(P_WHY, b);
            say("nothing is drawn: %s", g_gl_why);
            /* A refusal in good order, not a crash: the draw marker must not count against us at the next boot. */
            if (phase == PH_DRAW) { unlink(P_ATTEMPT); STORE(g_burn, 0); phase = PH_DONE; }
        }
        if (LOAD(g_open_ms) && !LOAD(g_open_wait)) {
            say("list on screen %u ms after the tap ended", LOAD(g_open_ms) - open_tap_ms);
            STORE(g_open_ms, 0);
        }
        if (t - t_state >= STATE_POLL_MS) {             /* the phones, from wcpd's ui-state file */
            char text[4096];
            t_state = t;
            if (get_all(UI_STATE, text, sizeof text) == 0 && ui_parse(&m, text)) {
                redraw = 1;
                paint_name(&m);
                say("phones: %d known; name in the bar: \"%s\"%s", m.n, m.shown, m.shown[0] ? m.live ? " (in use)" : " (last used)" : "");
            }
        }
        if (LOAD(g_closed)) {                           /* the render thread saw another screen: the list is closed */
            m.open = 0; m.armed = -1;
            STORE(g_popup, 0); STORE(g_closed, 0);
        }
        while (LOAD(g_tap_r) != LOAD(g_tap_w)) {
            unsigned r = LOAD(g_tap_r);
            int x = g_tapq[r & 7].x, y = g_tapq[r & 7].y, ph = -1;
            STORE(g_tap_r, r + 1);
            if (!LOAD(g_last_btn)) continue;
            int was_open = m.open;
            enum ui_act a = ui_tap(&m, x, y, now_ms(), !LOAD(g_gl_failed), &ph);
            if (m.open && !was_open) { open_tap_ms = LOAD(g_tap_ms); STORE(g_open_ms, 0); STORE(g_open_wait, 1); }
            if (a == UI_SELECT) action("select", m.ph[ph].addr);
            else if (a == UI_FORGET) action("forget", m.ph[ph].addr);
            else if (a == UI_PAIR) action("pair", 0);
            if (a != UI_NONE) redraw = 1;
        }
        if (ui_tick(&m, now_ms())) redraw = 1;
        if (redraw) {
            if (m.open) paint_popup(&m, now_ms());
            STORE(g_popup, m.open);
            STORE(g_want_frame, 1);
        }
        if (t - t_backend >= BACKEND_POLL_MS) {
            int b = backend_poll();
            t_backend = now_ms();
            if (b != LOAD(g_backend)) {
                STORE(g_backend, b);
                STORE(g_want_frame, 1);
                say(b ? "back end found (ui.sock and ui-state): button allowed" : "back end gone (no ui.sock or ui-state): button hidden");
            }
        }

        if (phase == PH_START && t - t_hooks >= START_HEALTHY_MS) {
            unlink(P_ATTEMPT); unlink(P_START_FAILS);
            phase = PH_READY;
            say("start is good (%u s, %u frames): start marker removed", START_HEALTHY_MS / 1000, LOAD(g_frames));
        }
        if (phase == PH_READY && LOAD(g_want_arm)) {
            snprintf(want, sizeof want, "draw %s\n", boot);
            if (put(P_ATTEMPT, want)) trip("cannot write the draw marker");
            else {
                paint_popup(&m, now_ms());      /* the list too, unseen, while the marker stands (see draw) */
                STORE(g_burn, 1);
                STORE(g_draw_armed, 1); STORE(g_want_frame, 1); phase = PH_DRAW; say("draw marker written: drawing allowed");
            }
        }
        if (phase == PH_DRAW) {
            if (LOAD(g_drawn) >= DRAW_GOOD_FRAMES) {
                STORE(g_burn, 0);
                unlink(P_ATTEMPT); unlink(P_DRAW_FAILS);
                phase = PH_DONE;
                say("drawing is good (%u frames with our picture): draw marker removed", LOAD(g_drawn));
            } else if (LOAD(g_last_btn)) STORE(g_want_frame, 1);    /* get the 50 frames over with */
        }
#ifdef WCPUI_TEST_CRASH
        if (!access("/tmp/wcpui-crash", F_OK) && !LOAD(g_test_crash)) { STORE(g_test_crash, 1); STORE(g_want_frame, 1); say("TEST: crash armed"); }
#endif
        /* Ask for a frame only when App-Connect alone was on top in the last frame. Otherwise the next frame
         * hmi makes by itself shows the right thing anyway. */
        t = now_ms();
        if (tries && LOAD(g_frames) != ask_frames) tries = 0;               /* the frame came */
        if (tries && t - t_ask >= FRAME_WAIT_MS) {
            if (tries >= FRAME_TRIES || !LOAD(g_last_rule)) { tries = 0; lost++; }
            else { STORE(g_want_frame, 1); again++; }
        }
        if (LOAD(g_want_frame) && (!tries || t - t_ask >= FRAME_WAIT_MS) &&
            (uint32_t)t - LOAD(g_frame_ms) >= FRAME_QUIET_MS) {
            STORE(g_want_frame, 0);
            if (LOAD(g_last_rule)) { ask_frames = LOAD(g_frames); ask_frame(); t_ask = now_ms(); tries++; asks++; }
            else tries = 0;
        }

        int popup = LOAD(g_popup), btn = LOAD(g_last_btn);
        unsigned taps = LOAD(g_taps);
        uint32_t lay = LOAD(g_last_layers);
        if (popup != said_popup || btn != said_btn || taps != said_taps || lay != said_lay) {
            say("button %s, list %s, taps taken %u (samples hidden %u, passed %u), frames %u (ours %u), last frame %u ms ago, requests %u (%u repeated); screens: layer 0 = %u, layer 1 = %u, above: %u on layer %u",
                btn ? "on screen" : "off", popup ? "open" : "closed", taps, LOAD(g_hidden), LOAD(g_passed),
                LOAD(g_frames), LOAD(g_drawn), (uint32_t)now_ms() - LOAD(g_frame_ms), asks, again,
                lay & 255, lay >> 8 & 255, lay >> 24, lay >> 16 & 255);
            said_popup = popup; said_btn = btn; said_taps = taps; said_lay = lay;
        }
        if (t - t_slow >= 5000) {
            t_slow = t;
            crash_handler(0);
            if (LOAD(g_frames) != said_frames) {
                said_frames = LOAD(g_frames);
                say("frames %u (ours %u), samples hidden %u, passed %u; frame requests %u (%u repeated, %u given up)",
                    said_frames, LOAD(g_drawn), LOAD(g_hidden), LOAD(g_passed), asks, again, lost);
            }
        }
    }
    return 0;
}

__attribute__((constructor)) static void wcpui_start(void)
{
    char exe[32];
    ssize_t n = readlink("/proc/self/exe", exe, sizeof exe);
    if (n != 8 || memcmp(exe, "/opt/hmi", 8)) return;      /* the stub checked already; twice is cheap */
    pthread_t th;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    early_touch();
    pthread_create(&th, &at, worker, 0);
}
