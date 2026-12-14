/* The touch rule (docs/phones-button-research.md §7.6), as plain code with no radio in it, so the host test can
 * run it (test/host_test.c).
 *
 * hmi reads up to 3 samples per ts_read call. We may remove samples from what hmi gets, under one rule:
 *   - Decide only on a contact's FIRST pressed sample, and only while hmi has no contact down.
 *     If that press is ours (on the button, or anywhere while our list is open), we own the gesture.
 *   - While we own it, hmi gets no sample of any contact, until every contact is lifted.
 *   - A gesture hmi has seen the start of is never taken over, wherever the finger slides.
 *   - At the start we do not know what hmi has seen: its touch thread was already waiting inside the real
 *     ts_read when our hook went in, so the first sample(s) reach hmi without passing here. Until a lift has
 *     been seen that leaves no known contact down, nothing is taken.
 * So hmi sees a gesture whole or not at all. */
#include <stdint.h>

struct ts_sample_radio {        /* the radio's tslib sample, 24 bytes */
    int x, y;
    unsigned pressure;          /* 0 = lifted */
    unsigned char pad[9];
    unsigned char id;           /* contact number, at offset 21 */
    unsigned char pad2[2];
};

struct touch_state {
    int synced;                 /* a lift has been seen with nothing left down: hmi's state is known */
    uint32_t hmi_down;          /* contacts hmi has seen pressed and not yet lifted */
    uint32_t own_down;          /* contacts down in a gesture we own */
    int own;                    /* we own the current gesture */
    int x0, y0, x1, y1;         /* first press and latest position of the first contact of our gesture */
    unsigned char first_id;
    int multi;                  /* a second contact joined our gesture: not a tap */
};

struct touch_tap { int valid, x0, y0, x1, y1; };

/* `mine(x, y, ctx)` says whether a first press at x,y is ours right now. Returns the number of samples left for
 * hmi (s is compacted in place). *tap is filled when a gesture we own ends as a single-finger tap. */
static int touch_filter(struct touch_state *t, struct ts_sample_radio *s, int n,
                        int (*mine)(int x, int y, void *ctx), void *ctx, struct touch_tap *tap)
{
    int out = 0;
    tap->valid = 0;
    for (int i = 0; i < n; i++) {
        struct ts_sample_radio *p = &s[i];
        uint32_t bit = 1u << (p->id & 31);
        int pressed = p->pressure != 0;
        if (!t->own && pressed && t->synced && !t->hmi_down && mine(p->x, p->y, ctx)) {
            t->own = 1; t->own_down = 0; t->multi = 0; t->first_id = p->id;
            t->x0 = t->x1 = p->x; t->y0 = t->y1 = p->y;
        }
        if (t->own) {
            if (pressed) {
                if (p->id != t->first_id) t->multi = 1;
                else { t->x1 = p->x; t->y1 = p->y; }
                t->own_down |= bit;
            } else t->own_down &= ~bit;
            if (!t->own_down) {             /* every contact lifted: the gesture is over */
                t->own = 0;
                if (!t->multi) { tap->valid = 1; tap->x0 = t->x0; tap->y0 = t->y0; tap->x1 = t->x1; tap->y1 = t->y1; }
            }
            continue;                       /* hidden from hmi */
        }
        if (pressed) t->hmi_down |= bit; else t->hmi_down &= ~bit;
        if (!pressed && !t->hmi_down) t->synced = 1;
        if (out != i) s[out] = *p;
        out++;
    }
    return out;
}
