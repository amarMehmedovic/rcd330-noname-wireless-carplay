/* EMULATOR TEST ONLY. Minimal bplist00 writer/reader for apclient (see bplist.h). */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "bplist.h"

/* ---------------- writer ---------------- */
void bpw_init(bpw *w) { w->count = 0; }

static int add(bpw *w, int type)
{
    if (w->count >= BPW_MAX) { fprintf(stderr, "bplist: too many objects\n"); exit(3); }
    bpw_obj *o = &w->o[w->count];
    memset(o, 0, sizeof *o);
    o->type = type;
    return w->count++;
}
int bpw_str(bpw *w, const char *s) { int k = add(w, BP_STR); w->o[k].p = s; w->o[k].len = strlen(s); return k; }
int bpw_int(bpw *w, int64_t v) { int k = add(w, BP_INT); w->o[k].i = v; return k; }
int bpw_bool(bpw *w, int v) { int k = add(w, BP_BOOL); w->o[k].i = !!v; return k; }
int bpw_real(bpw *w, double v) { int k = add(w, BP_REAL); w->o[k].r = v; return k; }
int bpw_data(bpw *w, const void *p, size_t len) { int k = add(w, BP_DATA); w->o[k].p = p; w->o[k].len = len; return k; }
int bpw_array(bpw *w) { return add(w, BP_ARRAY); }
int bpw_dict(bpw *w) { return add(w, BP_DICT); }
void bpw_push(bpw *w, int a, int item)
{
    if (w->o[a].n >= 2 * BPW_KIDS) { fprintf(stderr, "bplist: array too long\n"); exit(3); }
    w->o[a].kids[w->o[a].n++] = item;
}
void bpw_set(bpw *w, int d, const char *key, int value)
{
    bpw_obj *o = &w->o[d];
    if (o->n >= BPW_KIDS) { fprintf(stderr, "bplist: dict too big\n"); exit(3); }
    int k = bpw_str(w, key);
    o = &w->o[d];
    o->kids[o->n] = k;
    o->kids[BPW_KIDS + o->n] = value;
    o->n++;
}

typedef struct { uint8_t *b; size_t n, cap; } buf_t;
static void put(buf_t *b, const void *p, size_t n)
{
    if (b->n + n > b->cap) {
        b->cap = (b->n + n) * 2 + 256;
        b->b = realloc(b->b, b->cap);
        if (!b->b) { fprintf(stderr, "bplist: out of memory\n"); exit(3); }
    }
    memcpy(b->b + b->n, p, n);
    b->n += n;
}
static void put1(buf_t *b, unsigned v) { uint8_t c = (uint8_t)v; put(b, &c, 1); }
static void putbe(buf_t *b, uint64_t v, int bytes) { for (int i = bytes - 1; i >= 0; i--) put1(b, (unsigned)(v >> (8 * i))); }
static void put_int_obj(buf_t *b, int64_t v)
{
    if (v >= 0 && v <= 0xff) { put1(b, 0x10); putbe(b, (uint64_t)v, 1); }
    else if (v >= 0 && v <= 0xffff) { put1(b, 0x11); putbe(b, (uint64_t)v, 2); }
    else if (v >= 0 && v <= 0xffffffffLL) { put1(b, 0x12); putbe(b, (uint64_t)v, 4); }
    else { put1(b, 0x13); putbe(b, (uint64_t)v, 8); }
}
static void put_marker(buf_t *b, unsigned hi, size_t n)
{
    if (n < 15) put1(b, hi | (unsigned)n);
    else { put1(b, hi | 0xf); put_int_obj(b, (int64_t)n); }
}

uint8_t *bpw_finish(bpw *w, int root, size_t *len)
{
    buf_t b = { 0 };
    uint64_t *off = calloc((size_t)w->count, sizeof *off);
    int refsz = w->count < 256 ? 1 : 2, offsz;
    put(&b, "bplist00", 8);
    for (int k = 0; k < w->count; k++) {
        bpw_obj *o = &w->o[k];
        off[k] = b.n;
        switch (o->type) {
        case BP_BOOL: put1(&b, o->i ? 0x09 : 0x08); break;
        case BP_INT: put_int_obj(&b, o->i); break;
        case BP_REAL: { uint64_t u; memcpy(&u, &o->r, 8); put1(&b, 0x23); putbe(&b, u, 8); } break;
        case BP_DATA: put_marker(&b, 0x40, o->len); put(&b, o->p, o->len); break;
        case BP_STR: put_marker(&b, 0x50, o->len); put(&b, o->p, o->len); break;
        case BP_ARRAY:
            put_marker(&b, 0xa0, (size_t)o->n);
            for (int i = 0; i < o->n; i++) putbe(&b, (uint64_t)o->kids[i], refsz);
            break;
        case BP_DICT:
            put_marker(&b, 0xd0, (size_t)o->n);
            for (int i = 0; i < o->n; i++) putbe(&b, (uint64_t)o->kids[i], refsz);
            for (int i = 0; i < o->n; i++) putbe(&b, (uint64_t)o->kids[BPW_KIDS + i], refsz);
            break;
        default: put1(&b, 0x00);
        }
    }
    uint64_t table = b.n;
    offsz = table < 0x100 ? 1 : table < 0x10000 ? 2 : 4;
    for (int k = 0; k < w->count; k++) putbe(&b, off[k], offsz);
    uint8_t tr[6] = { 0, 0, 0, 0, 0, 0 };
    put(&b, tr, 6);
    put1(&b, (unsigned)offsz);
    put1(&b, (unsigned)refsz);
    putbe(&b, (uint64_t)w->count, 8);
    putbe(&b, (uint64_t)root, 8);
    putbe(&b, table, 8);
    free(off);
    *len = b.n;
    return b.b;
}

/* ---------------- reader ---------------- */
typedef struct { const uint8_t *b; size_t len; int offsz, refsz; uint64_t nobj, table; } rd_t;

static uint64_t getbe(const uint8_t *p, int n) { uint64_t v = 0; for (int i = 0; i < n; i++) v = (v << 8) | p[i]; return v; }

static bp_node *parse_obj(rd_t *r, uint64_t idx, int depth);

static int read_count(rd_t *r, size_t *pos, unsigned low, size_t *out)
{
    if (low != 0xf) { *out = low; return 0; }
    if (*pos >= r->len) return -1;
    unsigned m = r->b[*pos];
    if ((m & 0xf0) != 0x10) return -1;
    int n = 1 << (m & 0xf);
    if (*pos + 1 + (size_t)n > r->len || n > 8) return -1;
    *out = (size_t)getbe(r->b + *pos + 1, n);
    *pos += 1 + (size_t)n;
    return 0;
}

static bp_node *parse_obj(rd_t *r, uint64_t idx, int depth)
{
    if (idx >= r->nobj || depth > 24) return NULL;
    size_t pos = (size_t)getbe(r->b + r->table + idx * (uint64_t)r->offsz, r->offsz);
    if (pos >= r->len) return NULL;
    unsigned m = r->b[pos++], hi = m >> 4, low = m & 0xf;
    bp_node *n = calloc(1, sizeof *n);
    size_t cnt;
    switch (hi) {
    case 0x0: n->type = low == 8 || low == 9 ? BP_BOOL : BP_NULL; n->i = low == 9; break;
    case 0x1: { int k = 1 << low; if (k > 16 || pos + (size_t)k > r->len) goto bad;
                n->type = BP_INT; n->i = (int64_t)getbe(r->b + pos + (k == 16 ? 8 : 0), k == 16 ? 8 : k); } break;
    case 0x2: { int k = 1 << low; if (pos + (size_t)k > r->len) goto bad; n->type = BP_REAL;
                if (k == 8) { uint64_t u = getbe(r->b + pos, 8); memcpy(&n->r, &u, 8); }
                else if (k == 4) { uint32_t u = (uint32_t)getbe(r->b + pos, 4); float f; memcpy(&f, &u, 4); n->r = f; } } break;
    case 0x3: { uint64_t u = getbe(r->b + pos, 8); n->type = BP_DATE; memcpy(&n->r, &u, 8); } break;
    case 0x4: if (read_count(r, &pos, low, &cnt) || pos + cnt > r->len) goto bad;
              n->type = BP_DATA; n->data = r->b + pos; n->len = cnt; break;
    case 0x5: case 0x6: {
        if (read_count(r, &pos, low, &cnt)) goto bad;
        size_t bytes = hi == 5 ? cnt : 2 * cnt;
        if (pos + bytes > r->len) goto bad;
        n->type = BP_STR; n->s = malloc(cnt + 1);
        for (size_t i = 0; i < cnt; i++) {
            unsigned c = hi == 5 ? r->b[pos + i] : (unsigned)getbe(r->b + pos + 2 * i, 2);
            n->s[i] = c >= 0x20 && c < 0x7f ? (char)c : '?';
        }
        n->s[cnt] = 0; n->len = cnt;
    } break;
    case 0x8: n->type = BP_UID; n->i = (int64_t)getbe(r->b + pos, (int)low + 1); break;
    case 0xa: case 0xd: {
        if (read_count(r, &pos, low, &cnt)) goto bad;
        size_t refs = hi == 0xa ? cnt : 2 * cnt;
        if (pos + refs * (size_t)r->refsz > r->len) goto bad;
        n->type = hi == 0xa ? BP_ARRAY : BP_DICT; n->n = (int)cnt;
        n->kids = calloc(refs ? refs : 1, sizeof *n->kids);
        for (size_t i = 0; i < cnt; i++) {
            if (hi == 0xa) n->kids[i] = parse_obj(r, getbe(r->b + pos + i * (size_t)r->refsz, r->refsz), depth + 1);
            else {
                n->kids[2 * i] = parse_obj(r, getbe(r->b + pos + i * (size_t)r->refsz, r->refsz), depth + 1);
                n->kids[2 * i + 1] = parse_obj(r, getbe(r->b + pos + (cnt + i) * (size_t)r->refsz, r->refsz), depth + 1);
            }
        }
    } break;
    default: n->type = BP_NULL; break;
    }
    return n;
bad:
    free(n);
    return NULL;
}

bp_node *bp_parse(const uint8_t *b, size_t len)
{
    rd_t r;
    if (!b || len < 40 || memcmp(b, "bplist0", 7)) return NULL;
    const uint8_t *t = b + len - 32;
    r.b = b; r.len = len;
    r.offsz = t[6]; r.refsz = t[7];
    r.nobj = getbe(t + 8, 8);
    uint64_t top = getbe(t + 16, 8);
    r.table = getbe(t + 24, 8);
    if (r.offsz < 1 || r.offsz > 8 || r.refsz < 1 || r.refsz > 8 || r.table + r.nobj * (uint64_t)r.offsz > len - 32) return NULL;
    return parse_obj(&r, top, 0);
}

void bp_free(bp_node *n)
{
    if (!n) return;
    if (n->kids) {
        int k = n->type == BP_DICT ? 2 * n->n : n->n;
        for (int i = 0; i < k; i++) bp_free(n->kids[i]);
        free(n->kids);
    }
    free(n->s);
    free(n);
}

const bp_node *bp_get(const bp_node *d, const char *key)
{
    if (!d || d->type != BP_DICT) return NULL;
    for (int i = 0; i < d->n; i++)
        if (d->kids[2 * i] && d->kids[2 * i]->s && !strcmp(d->kids[2 * i]->s, key)) return d->kids[2 * i + 1];
    return NULL;
}

int64_t bp_get_int(const bp_node *d, const char *key, int64_t dflt)
{
    const bp_node *v = bp_get(d, key);
    return v && (v->type == BP_INT || v->type == BP_BOOL) ? v->i : dflt;
}

static void print_rec(const bp_node *n, const char *prefix, const char *label, int depth, void (*say)(const char *, ...))
{
    char ind[64];
    int k = depth * 2 < 60 ? depth * 2 : 60;
    memset(ind, ' ', (size_t)k); ind[k] = 0;
    if (!n) { say("%s%s%s(bad object)", prefix, ind, label); return; }
    switch (n->type) {
    case BP_NULL: say("%s%s%snull", prefix, ind, label); break;
    case BP_BOOL: say("%s%s%s%s", prefix, ind, label, n->i ? "true" : "false"); break;
    case BP_INT: say("%s%s%s%lld (0x%llx)", prefix, ind, label, (long long)n->i, (unsigned long long)n->i); break;
    case BP_REAL: say("%s%s%s%g", prefix, ind, label, n->r); break;
    case BP_DATE: say("%s%s%sdate %.0f", prefix, ind, label, n->r); break;
    case BP_UID: say("%s%s%suid %lld", prefix, ind, label, (long long)n->i); break;
    case BP_STR: say("%s%s%s\"%s\"", prefix, ind, label, n->s); break;
    case BP_DATA: {
        char h[3 * 32 + 1]; size_t m = n->len < 32 ? n->len : 32; h[0] = 0;
        for (size_t i = 0; i < m; i++) snprintf(h + 3 * i, 4, "%02x ", n->data[i]);
        say("%s%s%s<data %zu bytes%s> %s", prefix, ind, label, n->len, n->len > 32 ? ", first 32" : "", h);
    } break;
    case BP_ARRAY:
        say("%s%s%s[ %d items", prefix, ind, label, n->n);
        for (int i = 0; i < n->n; i++) print_rec(n->kids[i], prefix, "", depth + 1, say);
        say("%s%s]", prefix, ind);
        break;
    case BP_DICT:
        say("%s%s%s{ %d keys", prefix, ind, label, n->n);
        for (int i = 0; i < n->n; i++) {
            char l[96];
            snprintf(l, sizeof l, "%s = ", n->kids[2 * i] && n->kids[2 * i]->s ? n->kids[2 * i]->s : "?");
            print_rec(n->kids[2 * i + 1], prefix, l, depth + 1, say);
        }
        say("%s%s}", prefix, ind);
        break;
    }
}

void bp_print(const bp_node *n, const char *prefix, void (*say)(const char *fmt, ...))
{
    print_rec(n, prefix, "", 0, say);
}
