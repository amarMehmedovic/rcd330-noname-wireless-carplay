/* EMULATOR TEST ONLY. Minimal binary property list ("bplist00") writer and reader for apclient.
 * Written for this project from the public format description (CFBinaryPList.c comments). */
#ifndef BPLIST_H
#define BPLIST_H
#include <stddef.h>
#include <stdint.h>

/* ---- writer: build a tree of objects (index = int), then serialize ---- */
enum { BP_NULL, BP_BOOL, BP_INT, BP_REAL, BP_DATE, BP_DATA, BP_STR, BP_ARRAY, BP_DICT, BP_UID };
#define BPW_MAX 512
#define BPW_KIDS 48
typedef struct {
    int type;
    int64_t i;
    double r;
    const void *p;
    size_t len;
    int n;
    int kids[2 * BPW_KIDS];   /* array: kids[0..n-1]; dict: keys kids[0..n-1], values kids[BPW_KIDS..] */
} bpw_obj;
typedef struct { bpw_obj o[BPW_MAX]; int count; } bpw;

void bpw_init(bpw *w);
int bpw_str(bpw *w, const char *s);
int bpw_int(bpw *w, int64_t v);
int bpw_bool(bpw *w, int v);
int bpw_real(bpw *w, double v);
int bpw_data(bpw *w, const void *p, size_t len);
int bpw_array(bpw *w);
int bpw_dict(bpw *w);
void bpw_push(bpw *w, int array, int item);
void bpw_set(bpw *w, int dict, const char *key, int value);
/* returns malloc'd buffer (caller frees), length in *len */
uint8_t *bpw_finish(bpw *w, int root, size_t *len);

/* ---- reader ---- */
typedef struct bp_node {
    int type;
    int64_t i;
    double r;
    char *s;               /* BP_STR: ASCII (UTF-16 chars > 0x7f shown as '?') */
    const uint8_t *data;   /* BP_DATA: points into the parsed buffer */
    size_t len;
    int n;                 /* array items / dict pairs */
    struct bp_node **kids; /* array: n items; dict: 2n (key, value) */
} bp_node;

bp_node *bp_parse(const uint8_t *buf, size_t len);   /* NULL if not a valid bplist00 */
void bp_free(bp_node *n);
const bp_node *bp_get(const bp_node *dict, const char *key);
int64_t bp_get_int(const bp_node *dict, const char *key, int64_t dflt);
/* prints the tree, one line per value, through say("%s") with the given prefix */
void bp_print(const bp_node *n, const char *prefix, void (*say)(const char *fmt, ...));
#endif
