/* Host test for the parts with no radio in them: the touch rule (touch.h) and SHA-256 (sha256.h).
 * build.sh compiles and runs it; any failure stops the build. */
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include "../sha256.h"
#include "../touch.h"
#include "../ui.h"

static int fails;
#define CHECK(c) do { if (!(c)) { printf("FAILED line %d: %s\n", __LINE__, #c); fails++; } } while (0)

static int button_open;     /* what "mine" answers */
static int mine(int x, int y, void *ctx) { (void)ctx; return button_open && x >= 140 && x < 250 && y >= 404; }
static int all;             /* list open: every first press is ours */
static int mine_all(int x, int y, void *ctx) { return all || mine(x, y, ctx); }

static struct ts_sample_radio S(int x, int y, unsigned p, unsigned char id)
{
    struct ts_sample_radio s;
    memset(&s, 0, sizeof s);
    s.x = x; s.y = y; s.pressure = p; s.id = id;
    return s;
}

int main(void)
{
    struct touch_state t;
    struct touch_tap tap;
    struct ts_sample_radio s[3];
    CHECK(sizeof(struct ts_sample_radio) == 24 && offsetof(struct ts_sample_radio, id) == 21);

    /* SHA-256("abc") */
    static const uint8_t abc[32] = { 0xba,0x78,0x16,0xbf,0x8f,0x01,0xcf,0xea,0x41,0x41,0x40,0xde,0x5d,0xae,0x22,0x23,
                                     0xb0,0x03,0x61,0xa3,0x96,0x17,0x7a,0x9c,0xb4,0x10,0xff,0x61,0xf2,0x00,0x15,0xad };
    uint8_t out[32]; struct sha256 h;
    sha256_init(&h); sha256_update(&h, (const uint8_t *)"abc", 3); sha256_final(&h, out);
    CHECK(!memcmp(out, abc, 32));
    /* one million 'a', fed in odd pieces */
    static const uint8_t mil[4] = { 0xcd, 0xc7, 0x6e, 0x5c };
    sha256_init(&h);
    for (int left = 1000000; left;) { uint8_t b[997]; int n = left < 997 ? left : 997; memset(b, 'a', sizeof b); sha256_update(&h, b, (size_t)n); left -= n; }
    sha256_final(&h, out);
    CHECK(!memcmp(out, mil, 4));

    /* 0. start: hmi got a press we never saw (its read was already waiting when the hook went in). The rest of
     *    that gesture is hmi's, even on the button; only after its lift may we take a press. */
    memset(&t, 0, sizeof t); button_open = 1; all = 0;
    s[0] = S(190, 440, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1 && !t.own);
    s[0] = S(190, 440, 0, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1 && !tap.valid && t.synced);

    /* 1. a tap on the button: hmi sees nothing, we get one tap */
    s[0] = S(190, 440, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0 && !tap.valid && t.own);
    s[0] = S(192, 441, 255, 0); s[1] = S(192, 441, 0, 0);
    CHECK(touch_filter(&t, s, 2, mine_all, 0, &tap) == 0 && tap.valid && tap.x0 == 190 && tap.x1 == 192 && !t.own);
    CHECK(t.hmi_down == 0);

    /* 2. a tap elsewhere: passed on whole */
    s[0] = S(60, 440, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1 && !t.own && t.hmi_down == 1);
    s[0] = S(60, 440, 0, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1 && !tap.valid && t.hmi_down == 0);

    /* 3. a finger hmi has seen slides onto the button: never taken over, release reaches hmi */
    s[0] = S(60, 440, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1);
    s[0] = S(190, 440, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1 && !t.own);
    s[0] = S(190, 440, 0, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1 && !tap.valid);

    /* 4. while hmi has a finger down, a second finger on the button is not ours */
    s[0] = S(600, 200, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1);
    s[0] = S(190, 440, 255, 1); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1 && !t.own && t.hmi_down == 3);
    s[0] = S(190, 440, 0, 1); s[1] = S(600, 200, 0, 0); CHECK(touch_filter(&t, s, 2, mine_all, 0, &tap) == 2 && t.hmi_down == 0);

    /* 5. our gesture, a second finger joins anywhere: all hidden until both are up, and it is no tap */
    s[0] = S(190, 440, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0);
    s[0] = S(600, 200, 255, 1); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0 && t.own);
    s[0] = S(190, 440, 0, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0 && t.own && !tap.valid);
    s[0] = S(600, 200, 255, 1); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0);
    s[0] = S(600, 200, 0, 1); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0 && !t.own && !tap.valid && t.hmi_down == 0);

    /* 6. the button goes away in the middle of our gesture: still hidden to the end */
    s[0] = S(190, 440, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0);
    button_open = 0;
    s[0] = S(190, 440, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0);
    s[0] = S(190, 440, 0, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0 && tap.valid);
    s[0] = S(190, 440, 255, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1);       /* button gone: hmi's */
    s[0] = S(190, 440, 0, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1);

    /* 7. list open: a press anywhere is ours; press and release in one read */
    button_open = 1; all = 1;
    s[0] = S(700, 100, 255, 0); s[1] = S(700, 100, 0, 0); s[2] = S(60, 440, 255, 0);
    all = 1;
    int n = touch_filter(&t, s, 3, mine_all, 0, &tap);
    CHECK(n == 0 && t.own);     /* the third sample is a new first press while the list is still open: ours too */
    all = 0;
    s[0] = S(60, 440, 0, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 0 && tap.valid && !t.own);

    /* 8. a lift for a contact hmi never saw pressed (we started mid-touch): passed on */
    s[0] = S(10, 10, 0, 0); CHECK(touch_filter(&t, s, 1, mine_all, 0, &tap) == 1 && t.hmi_down == 0);

    /* ---- the list (ui.h) ---- */
    struct ui_model m; int ph;
    memset(&m, 0, sizeof m); m.armed = -1;
    CHECK(ui_parse(&m, "state=connected\naddr=A4:C1:38:11:22:33\nname=One\nlast=One\n"
                       "phone=A4:C1:38:11:22:33|1|One\nphone=F0:99:B6:44:55:66|0|Two | with bar\nphone=bad\nphone=5C:1B:F4:77:88:99|0|\n") == 1);
    CHECK(m.n == 3 && m.ph[0].active && !strcmp(m.ph[1].name, "Two | with bar") && !strcmp(m.ph[2].name, "5C:1B:F4:77:88:99"));
    CHECK(ui_parse(&m, "state=connected\nname=One\nphone=A4:C1:38:11:22:33|1|One\nphone=F0:99:B6:44:55:66|0|Two | with bar\nphone=5C:1B:F4:77:88:99|0|\n") == 0);
    CHECK(ui_rows(&m) == 4 && ui_pop_h(&m) == 4 * UI_ROW_H + 2);
    int y0 = ui_pop_y(&m) + 1;                                  /* first row's top */
    CHECK(ui_tap(&m, 190, 440, 0, 0, &ph) == UI_NONE && !m.open);            /* no font: the list cannot open */
    CHECK(ui_tap(&m, 60, 440, 0, 1, &ph) == UI_NONE && !m.open);             /* not the button */
    CHECK(ui_tap(&m, 190, 440, 0, 1, &ph) == UI_REDRAW && m.open);
    CHECK(ui_tap(&m, 100, y0 + UI_ROW_H + 5, 0, 1, &ph) == UI_SELECT && ph == 1 && !m.open);   /* row 1: select, closes */
    m.open = 1;
    CHECK(ui_tap(&m, 400, y0 + 5, 1000, 1, &ph) == UI_REDRAW && m.armed == 0 && m.open);      /* cross of row 0 */
    CHECK(ui_tap(&m, 100, y0 + UI_ROW_H + 5, 2000, 1, &ph) == UI_REDRAW && m.armed < 0 && m.open);  /* elsewhere: cancel only */
    CHECK(ui_tap(&m, 400, y0 + 5, 3000, 1, &ph) == UI_REDRAW && m.armed == 0);
    CHECK(ui_tap(&m, 100, y0 + 5, 7999, 1, &ph) == UI_FORGET && ph == 0 && m.open);            /* same row within 5 s */
    CHECK(ui_tap(&m, 400, y0 + 5, 10000, 1, &ph) == UI_REDRAW && m.armed == 0);
    CHECK(!ui_tick(&m, 14999) && ui_tick(&m, 15000) && m.armed < 0);                           /* timed out */
    CHECK(ui_tap(&m, 400, y0 + 5, 20000, 1, &ph) == UI_REDRAW && m.armed == 0);
    CHECK(ui_tap(&m, 700, 100, 21000, 1, &ph) == UI_REDRAW && m.open && m.armed < 0);          /* outside: drops the question */
    CHECK(ui_tap(&m, 100, y0 + 3 * UI_ROW_H + 5, 22000, 1, &ph) == UI_PAIR && !m.open);        /* last row: add */
    m.open = 1;
    CHECK(ui_tap(&m, 700, 100, 23000, 1, &ph) == UI_REDRAW && !m.open);                        /* outside: close */
    m.open = 1; m.armed = 2; m.armed_until = 99999;
    CHECK(ui_parse(&m, "phone=A4:C1:38:11:22:33|0|One\n") == 1 && m.armed < 0 && m.n == 1);    /* list changed: disarm */
    char big[2048] = ""; for (int i = 0; i < 12; i++) sprintf(big + strlen(big), "phone=A4:C1:38:11:22:%02d|0|P%d\n", i, i);
    CHECK(ui_parse(&m, big) == 1 && m.n == 8 && ui_rows(&m) == 6 && ui_pop_y(&m) >= 40);
    CHECK(ui_parse(&m, "state=idle\n") == 1 && m.n == 0 && ui_rows(&m) == 1);

    /* the name for the bar */
    CHECK(ui_parse(&m, "state=connected\naddr=A4:C1:38:11:22:33\nname=One\nlast=Old\nphone=A4:C1:38:11:22:33|1|One\n") == 1);
    CHECK(m.live && !strcmp(m.shown, "One"));
    CHECK(ui_parse(&m, "state=connecting\naddr=A4:C1:38:11:22:33\nname=One\nlast=Old\nphone=A4:C1:38:11:22:33|1|One\n") == 0);
    CHECK(ui_parse(&m, "state=idle\nlast=Old\nphone=A4:C1:38:11:22:33|1|One\n") == 1 && !m.live && !strcmp(m.shown, "Old"));
    CHECK(ui_parse(&m, "state=idle\nphone=A4:C1:38:11:22:33|1|One\n") == 1 && !m.shown[0]);
    CHECK(ui_parse(&m, "state=connected\nphone=A4:C1:38:11:22:33|1|One\n") == 0 && !m.live);     /* no name: nothing */

    /* ---- the picture unpacker ---- */
    {
        const uint8_t good[] = { 0x81, 1, 2, 3, 4,  0x01, 5, 6, 7, 8, 9, 10, 11, 12 };       /* 2 x one pixel, 2 as they are */
        uint8_t out[16], want[16] = { 1, 2, 3, 4, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
        CHECK(ui_unpack(good, sizeof good, out, 16) == 1 && !memcmp(out, want, 16));
        CHECK(ui_unpack(good, sizeof good, out, 12) == 0);              /* picture larger than expected */
        CHECK(ui_unpack(good, sizeof good, out, 20) == 0);              /* picture smaller than expected */
        CHECK(ui_unpack(good, sizeof good - 1, out, 16) == 0);          /* cut short */
        CHECK(ui_unpack(good, 3, out, 16) == 0);
        const uint8_t over[] = { 0xff, 1, 2, 3, 4 };                    /* 128 pixels into room for 4 */
        CHECK(ui_unpack(over, sizeof over, out, 16) == 0);
        const uint8_t tail[] = { 0x83, 1, 2, 3, 4, 0x00 };              /* bytes left over */
        CHECK(ui_unpack(tail, sizeof tail, out, 16) == 0);
        CHECK(ui_unpack(good, 0, out, 16) == 0);
    }

    printf(fails ? "host test: %d FAILED\n" : "host test: all passed\n", fails);
    return fails != 0;
}
