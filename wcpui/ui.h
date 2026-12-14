/* The Phones list: what it holds, where things are on the screen, and what a tap means. Plain code with no radio
 * in it, so the host test can run it (test/host_test.c). Screen pixels, 800x480, origin top left.
 * Look and behaviour follow mofman's Desay version (docs/phones-button-research.md §10). */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Texts, in one place so they can be translated later. */
#define UI_STR_PHONES "Phones"
#define UI_STR_ADD "+ Add phone"
#define UI_STR_FORGET "Forget this phone?"

enum {
    UI_SLOT_X = 131, UI_SLOT_W = 121,       /* the bar's second slot: between the separators at x=131 and x=252 */
    UI_BAR_Y = 400, UI_BAR_H = 76,
    UI_POP_X = 20, UI_POP_W = 400,          /* the list box */
    UI_POP_BOTTOM = 384,                    /* its bottom edge, just above the bar's red line (y=396) */
    UI_ROW_H = 57,
    UI_PTR_H = 10, UI_PTR_X = 192,          /* the small pointer under the box, at the middle of the button */
    UI_X_ZONE = 57,                         /* right end of a phone row: the forget cross */
    UI_MAX_PHONES = 8,                      /* as wcpd keeps */
    UI_MAX_SHOWN = 5,                       /* phones that fit above the bar, most recent first (no scrolling) */
    UI_ARM_MS = 5000,                       /* "Forget this phone?" waits this long for the second tap */
    UI_NAME_X = 272, UI_NAME_Y = 424,       /* the phone's name: in the bar's empty part, right of the button */
    UI_NAME_W = 508, UI_NAME_H = 34,
};

struct ui_phone { char addr[18]; char name[65]; int active; };
struct ui_model {
    int n;                                  /* phones known (0..8), most recent first */
    struct ui_phone ph[UI_MAX_PHONES];
    char shown[65];                         /* name for the bar: the phone connecting or connected, else the last used */
    int live;                               /* ... 1 while connecting or connected */
    int open;                               /* the list is showing */
    int armed;                              /* row showing "Forget this phone?", or -1 */
    uint64_t armed_until;
};

enum ui_act { UI_NONE, UI_REDRAW, UI_SELECT, UI_PAIR, UI_FORGET };

static int ui_shown(const struct ui_model *m) { return m->n < UI_MAX_SHOWN ? m->n : UI_MAX_SHOWN; }
static int ui_rows(const struct ui_model *m) { return ui_shown(m) + 1; }                /* + "Add phone" */
static int ui_pop_h(const struct ui_model *m) { return ui_rows(m) * UI_ROW_H + 2; }    /* 1 px border */
static int ui_pop_y(const struct ui_model *m) { return UI_POP_BOTTOM - ui_pop_h(m); }
static int ui_in_button(int x, int y)
{
    return x >= UI_SLOT_X && x < UI_SLOT_X + UI_SLOT_W && y >= UI_BAR_Y && y < UI_BAR_Y + UI_BAR_H;
}

/* /tmp/run/wcp/ui-state as wcpd writes it (wcpd/src/phones.rs ui_state): "phone=<addr>|<0/1>|<name>" lines, most
 * recent first. Returns 1 if the phones differ from what the model held. Anything malformed is skipped. */
static int ui_parse(struct ui_model *m, const char *text)
{
    struct ui_phone ph[UI_MAX_PHONES];
    char name[65] = "", last[65] = "";
    int n = 0, live = 0;
    memset(ph, 0, sizeof ph);
    for (const char *l = text; l && *l && n < UI_MAX_PHONES; ) {
        const char *e = strchr(l, '\n');
        size_t len = e ? (size_t)(e - l) : strlen(l);
        if (len >= 6 + 17 + 3 && !strncmp(l, "phone=", 6) && l[23] == '|' && (l[24] == '0' || l[24] == '1') && l[25] == '|') {
            size_t nl = len - 26;
            if (nl > sizeof ph[n].name - 1) nl = sizeof ph[n].name - 1;
            memcpy(ph[n].addr, l + 6, 17);
            ph[n].active = l[24] == '1';
            memcpy(ph[n].name, l + 26, nl);
            if (!nl) memcpy(ph[n].name, ph[n].addr, 18);
            n++;
        }
        else if (len > 6 && !strncmp(l, "state=", 6)) live = strncmp(l + 6, "idle", len - 6) != 0;
        else if (len > 5 && !strncmp(l, "name=", 5)) { size_t k = len - 5 > 64 ? 64 : len - 5; memcpy(name, l + 5, k); name[k] = 0; }
        else if (len > 5 && !strncmp(l, "last=", 5)) { size_t k = len - 5 > 64 ? 64 : len - 5; memcpy(last, l + 5, k); last[k] = 0; }
        l = e ? e + 1 : 0;
    }
    if (!live || !name[0]) { live = 0; memcpy(name, last, sizeof name); }
    int same_name = live == m->live && !strcmp(name, m->shown);
    memcpy(m->shown, name, sizeof name);
    m->live = live;
    if (n == m->n && !memcmp(ph, m->ph, sizeof ph)) return !same_name;
    memcpy(m->ph, ph, sizeof ph);
    m->n = n;
    m->armed = -1;      /* the rows moved: never forget the wrong phone */
    return 1;
}

/* A tap that we own. `can_open`: the list can be shown (font and textures are there). `*phone` is the phone the
 * action is for (UI_SELECT, UI_FORGET). */
static enum ui_act ui_tap(struct ui_model *m, int x, int y, uint64_t now, int can_open, int *phone)
{
    *phone = -1;
    if (!m->open) {
        if (!can_open || !ui_in_button(x, y)) return UI_NONE;
        m->open = 1; m->armed = -1;
        return UI_REDRAW;
    }
    int py = ui_pop_y(m), row = (y - py - 1) / UI_ROW_H;
    int inside = x >= UI_POP_X && x < UI_POP_X + UI_POP_W && y > py && y < UI_POP_BOTTOM - 1 && row < ui_rows(m);
    int armed = m->armed >= 0 && now < m->armed_until ? m->armed : -1;
    m->armed = -1;
    if (!inside) {                              /* outside the box: close it (or just drop the question) */
        if (armed < 0) m->open = 0;
        return UI_REDRAW;
    }
    if (armed >= 0) {                           /* the question is up: only a tap on that row answers yes */
        if (row != armed) return UI_REDRAW;
        *phone = row;
        return UI_FORGET;
    }
    if (row == ui_shown(m)) { m->open = 0; return UI_PAIR; }
    if (x >= UI_POP_X + UI_POP_W - UI_X_ZONE) {
        m->armed = row; m->armed_until = now + UI_ARM_MS;
        return UI_REDRAW;
    }
    m->open = 0;
    *phone = row;
    return UI_SELECT;
}

/* The question timed out? */
static int ui_tick(struct ui_model *m, uint64_t now)
{
    if (m->armed >= 0 && now >= m->armed_until) { m->armed = -1; return 1; }
    return 0;
}

/* The radio's pictures: bare run-length-packed pixels, 4 bytes each. A control byte with the top bit set means
 * "the next pixel, (low 7 bits + 1) times"; without it "(byte + 1) pixels as they are". Returns 1 only if the
 * input is used up exactly and fills the output exactly. */
static int ui_unpack(const uint8_t *in, size_t n, uint8_t *out, size_t cap)
{
    size_t i = 0, o = 0;
    while (i < n && o < cap) {
        unsigned ctl = in[i++], k = (ctl & 0x7f) + 1;
        if (ctl & 0x80) {
            if (i + 4 > n || o + k * 4 > cap) return 0;
            for (unsigned j = 0; j < k; j++, o += 4) memcpy(out + o, in + i, 4);
            i += 4;
        } else {
            if (i + k * 4 > n || o + k * 4 > cap) return 0;
            memcpy(out + o, in + i, k * 4); i += k * 4; o += k * 4;
        }
    }
    return i == n && o == cap;
}
