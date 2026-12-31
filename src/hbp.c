#include "hbp.h"
#include <stdlib.h>
#include <string.h>

// Paper code and margins (1/600 in): top, bottom, left, left when rotated 180 degrees, right.
typedef struct { const char *name; uint8_t code; uint16_t m[5], b[5]; uint8_t y; } paper_t;
#include "papers.inc"
#include "ink.inc"

#define BLOCK 769                       // JPEG block size Brother's driver uses
struct hbp {
    hbp_options o; const paper_t *p; jpg_write_fn fn; void *ctx;
    int raster, rot, page, w, h, y;     // raster: we halftone; otherwise the printer does
    jpg_t *jpg; uint8_t *all;           // all: page buffer for 180 degree rotation
    uint8_t *ink; size_t bpl; int np;   // 2-bit ink planes, C M Y K or K
    uint8_t *used;                      // per plane and row
    uint8_t blk[4 + BLOCK]; int nblk;
    uint8_t out[16384]; size_t n;
};

static void flush(hbp_t *h) { if (h->n) h->fn(h->ctx, h->out, h->n); h->n = 0; }
static void put(hbp_t *h, const void *p, size_t n) {
    if (h->n + n > sizeof h->out) flush(h);
    if (n > sizeof h->out) { h->fn(h->ctx, p, n); return; }
    memcpy(h->out + h->n, p, n); h->n += n;
}
static void nulls(hbp_t *h, int n) { static const uint8_t z[512]; for (; n > 0; n -= 512) put(h, z, n < 512 ? (size_t)n : 512); }
#define PUT(h, ...) do { const int v_[] = {__VA_ARGS__}; uint8_t t_[sizeof v_ / sizeof *v_]; \
    for (size_t i_ = 0; i_ < sizeof t_; i_++) t_[i_] = (uint8_t)v_[i_]; put(h, t_, sizeof t_); } while (0)

static void sendblk(hbp_t *h) {
    if (!h->nblk) return;
    h->blk[0] = 'G'; h->blk[1] = h->nblk & 255; h->blk[2] = (uint8_t)(h->nblk >> 8); h->blk[3] = 0;
    put(h, h->blk, 4 + (size_t)h->nblk); h->nblk = 0;
}
static void jpgsink(void *ctx, const uint8_t *p, size_t n) {
    hbp_t *h = ctx;
    while (n) {
        size_t k = BLOCK - (size_t)h->nblk; if (k > n) k = n;
        memcpy(h->blk + 4 + h->nblk, p, k); h->nblk += (int)k; p += k; n -= k;
        if (h->nblk == BLOCK) sendblk(h);
    }
}
static const paper_t *find(const char *s) {
    for (size_t i = 0; s && i < sizeof papers / sizeof *papers; i++) if (!strcmp(papers[i].name, s)) return &papers[i];
    return NULL;
}
int hbp_paper_known(const char *s) { return find(s) != NULL; }

hbp_t *hbp_open(const hbp_options *o, jpg_write_fn fn, void *ctx) {
    const paper_t *p = find(o->size); if (!p) return NULL;
    int env = !strncmp(p->name, "Env", 3), photo = o->media != HBP_PLAIN;
    if (o->duplex && (photo || env || o->borderless)) return NULL;
    hbp_t *h = calloc(1, sizeof *h); if (!h) return NULL;
    h->o = *o; h->p = p; h->fn = fn; h->ctx = ctx; h->o.size = p->name;
    // The printer does not accept JPEG pages for two-sided jobs; gray uses black ink only.
    h->raster = o->duplex || env || (o->gray && !photo && o->quality == HBP_NORMAL);
    if (h->raster) h->o.quality = HBP_NORMAL;
    else if (photo && o->quality == HBP_NORMAL) h->o.quality = HBP_FINE;
    nulls(h, 4608); PUT(h, 0x1b,'|',h->raster ? 1 : 2,0,0x0b, 0x1b,'@');
    return h;
}
int hbp_page(hbp_t *h, int w, int ht) {
    if (w < 16 || ht < 16 || w > 9000 || ht > 13000) return -1;
    const hbp_options *o = &h->o; const paper_t *p = h->p;
    h->w = w; h->h = ht; h->y = 0; h->page++;
    int front = h->page & 1, env = !strncmp(p->name, "Env", 3), gray = o->gray && h->raster && !o->duplex && !env;   // two-sided gray stays in colour mode, black ink only
    h->rot = o->duplex && !o->tumble && front;      // long-edge binding: the front is printed rotated
    int photo = o->media == HBP_GLOSSY || o->media == HBP_BP61 || o->media == HBP_BP71, r0 = 2, r1 = 2, uni = 0;
    if (o->quality == HBP_FINE) { r0 = photo ? 2 : 3; r1 = 3; uni = o->media != HBP_PLAIN; }
    if (o->quality == HBP_PHOTO) { r0 = 3; r1 = 4; uni = 1; }
    PUT(h, 0x1b,'|',h->raster ? 1 : 2,0,0x0b, 'R',r0,r1);
    if (!h->raster) PUT(h, 'q',2,2, 'p',w&255,w>>8,ht&255,ht>>8);
    PUT(h, 'I',gray ? '0' : '1');
    if (h->raster) PUT(h, 'M',8);
    PUT(h, 'D',uni ? 255 : 0, 'N',4,0, 'N',5,o->media);
    if (h->raster) PUT(h, 'P',0x80,!gray && !env, env ? 0x5e : 0x5d);
    const uint16_t *m = o->borderless ? p->b : p->m; int mt = m[h->rot], mb = m[!h->rot], ml = m[h->rot ? 3 : 2];
    PUT(h, 'T',o->tray == 1 || o->tray == 2 ? o->tray : 3, 's',p->code, 'S',mt&255,mt>>8, mb&255,mb>>8, ml&255,ml>>8, m[4]&255,m[4]>>8);
    if (o->duplex) PUT(h, '2','S',0, '2','R',front ? 1 : 2);
    if (!h->raster) PUT(h, 'h',(o->slowdry ? 1 : 0) | (o->vivid ? 2 : 0));
    PUT(h, 'y',p->y, 'Y',0,0, 'X',0,0);
    if (h->raster) {
        h->np = gray ? 1 : 4; h->bpl = ((size_t)w + 3) / 4;
        h->ink = calloc((size_t)ht * h->np, h->bpl); h->used = calloc((size_t)ht, (size_t)h->np);
        return h->ink && h->used ? 0 : -1;
    }
    return (h->jpg = jpg_begin(w, ht, 600, 3, 90, jpgsink, h)) ? 0 : -1;
}

static inline void lookup(const uint8_t *c, uint8_t *v) {   // tetrahedral interpolation keeps grays clean
    int i[3], f[3]; for (int k = 0; k < 3; k++) { int t = c[k] * 16 * 257 / 255; i[k] = t / 257; f[k] = t % 257; if (i[k] == 16) { i[k] = 15; f[k] = 257; } }
    static const int S[3] = {17*17*4, 17*4, 4};
    const uint8_t *p = ink_rgb + i[0]*S[0] + i[1]*S[1] + i[2]*S[2];
    int a = 0, b = 1, d = 2, t;
    if (f[a] < f[b]) { t = a; a = b; b = t; }
    if (f[b] < f[d]) { t = b; b = d; d = t; }
    if (f[a] < f[b]) { t = a; a = b; b = t; }
    const uint8_t *q = p + S[a], *r = q + S[b], *s = r + S[d];
    for (int k = 0; k < 4; k++) v[k] = (uint8_t)((p[k]*(257-f[a]) + q[k]*(f[a]-f[b]) + r[k]*(f[b]-f[d]) + s[k]*f[d] + 128) / 257);
}
void hbp_row(hbp_t *h, const uint8_t *rgb) {
    if (h->y >= h->h) return;
    int w = h->w, y = h->y++;
    if (!h->raster) {
        if (!h->o.gray) { jpg_row(h->jpg, rgb); return; }
        if (!h->all && !(h->all = malloc((size_t)w * 3))) return;
        for (int x = 0; x < w; x++) memset(h->all + x*3, (77*rgb[x*3] + 150*rgb[x*3+1] + 29*rgb[x*3+2] + 128) >> 8, 3);
        jpg_row(h->jpg, h->all); return;
    }
    if (h->rot) y = h->h - 1 - y;
    static const uint8_t ox[4] = {0, 23, 41, 11}, oy[4] = {0, 37, 13, 51};   // separate the planes' patterns
    uint32_t last = 0xffffffff; uint8_t v[4] = {0};
    for (int x = 0; x < w; x++) {
        const uint8_t *c = rgb + x*3; uint32_t key = (uint32_t)c[0] << 16 | (uint32_t)c[1] << 8 | c[2];
        if (key == 0xffffff) continue;
        if (key != last) { last = key; if (h->o.gray) v[h->np - 1] = ink_gray[(77*c[0] + 150*c[1] + 29*c[2] + 128) >> 8]; else lookup(c, v); }
        int dx = h->rot ? w - 1 - x : x;
        for (int k = 0; k < h->np; k++) if (v[k]) {
            const uint8_t *m = ink_mix + v[k]*3; int t = ink_mask[((y + oy[k]) & 63)*64 + ((dx + ox[k]) & 63)];
            int l = t < m[0] ? 3 : t < m[1] ? 2 : t < m[2] ? 1 : 0;
            if (l) { h->ink[((size_t)y*h->np + k)*h->bpl + dx/4] |= (uint8_t)(l << (6 - 2*(dx & 3))); h->used[y*h->np + k] = 1; }
        }
    }
}
// Row packing: a control byte holds a zero-run (low 5 bits) and a literal count (top 3), literals follow.
static void sendrow(hbp_t *h, int y, int k) {
    if (y < 0 || y >= h->h || !h->used[y*h->np + k]) { PUT(h, 'Z'); return; }
    const uint8_t *s = h->ink + ((size_t)y*h->np + k)*h->bpl; size_t n = h->bpl, i = 0, o = 3; uint8_t b[3 + 2*2304];
    while (i < n) {
        int z = 0, l = 0; while (i < n && z < 31 && !s[i]) { z++; i++; }
        size_t c = o++;
        while (i < n && l < 7 && (s[i] || (i + 1 < n && s[i+1]))) { b[o++] = s[i++]; l++; }
        b[c] = (uint8_t)(l << 5 | z);
    }
    b[0] = 'G'; b[1] = (uint8_t)((o-3) & 255); b[2] = (uint8_t)((o-3) >> 8); put(h, b, o);
}
static int any(hbp_t *h, int k, int y0, int step, int n) { for (; n--; y0 += step) if (y0 >= 0 && y0 < h->h && h->used[y0*h->np + k]) return 1; return 0; }
// Envelopes: groups of four passes one row apart, 94 nozzles, so the paper moves in few large steps.
// The last group is aligned with the bottom edge and skips rows that were already printed.
static void sendenvelope(hbp_t *h) {
    int H = h->h, groups = (H + 2 + 375) / 376, pos = 0, done = -1;
    nulls(h, 768); PUT(h, 'I','1');
    for (int g = 0; g < groups; g++) {
        int base = g == groups - 1 ? H - 1 : 373 + 376*g, from = done + 1;
        for (int p = 0; p < 4; p++) {
            int to = base + p, f = (to - pos) * 40, y = to - 375, ink = 0;
            PUT(h, 'F', f & 255, f >> 8); pos = to;
            #define ENV(r) ((r) >= from ? (r) : -1)
            for (int j = 0; j < 94 && !ink; j++) for (int k = 0; k < 4; k++) { int r = ENV(y + 4*j); if (r >= 0 && r < H && h->used[r*4 + k]) ink = 1; if (k == 3 && p < 2 && j < 93) { r = ENV(y + 4*j + 2); if (r >= 0 && r < H && h->used[r*4 + 3]) ink = 1; } }
            if (!ink) continue;
            PUT(h, 'i',0x76,0x54,0x32,0x01);
            for (int j = 0; j < 94; j++) {
                for (int k = 0; k < 3; k++) sendrow(h, ENV(y + 4*j), k);
                sendrow(h, p < 2 || j == 93 ? ENV(y + 4*j) : -1, 3);        // black: passes 1 and 2 cover all but
                sendrow(h, p < 2 && j < 93 ? ENV(y + 4*j + 2) : -1, 3);     // the last two rows of the group
            }
            #undef ENV
        }
        done = base;      // rows base-375 .. base
    }
    PUT(h, 0x0c);
}
static void sendpage(hbp_t *h) {
    // The head has 93 nozzles 1/150 in apart per colour and twice as many, twice as close, for black
    // (188 in black-only mode). Passes interleave to fill every 1/600 in row.
    int mono = h->np == 1, colour = 0, H = h->h;
    nulls(h, 768); PUT(h, 'I', mono ? '0' : '1');
    if (!mono) for (int y = 0; y < H && !colour; y++) colour = h->used[y*4] | h->used[y*4+1] | h->used[y*4+2];
    int step = mono ? 187 : colour ? 93 : 185, first = mono ? 187 : 93;
    int bands = mono ? (H + 186)/187 + 1 : colour ? (H + 2 + 92)/93 + 3 : (H + 92 + 184)/185 + 1, extra = colour ? 0 : 2;
    for (int b = 0, pos = first; b < bands + extra; b++, pos += step) {
        int f = (b ? step : first) * 40; PUT(h, 'F', f & 255, f >> 8);
        if (b >= bands) continue;
        if (mono) {
            int y = pos - 375; if (!any(h, 0, y + 2, 2, 187)) continue;
            PUT(h, 'i',0x76,0x54,0x32,0x01, 'Z'); for (int i = 1; i < 188; i++) sendrow(h, y + 2*i, 0);
            continue;
        }
        int y = pos - 371, k0 = colour ? 93 : 1, ink = any(h, 3, y + 2*k0, 2, 186 - k0);
        for (int k = 0; k < 3 && colour && !ink; k++) ink = any(h, k, y, 4, 93);
        if (!ink) continue;
        PUT(h, 'i',0x76,0x54,0x32,0x01);
        for (int j = 0; j < 93; j++) {
            for (int k = 0; k < 3; k++) sendrow(h, colour ? y + 4*j : -1, k);
            for (int n = 2*j; n < 2*j + 2; n++) sendrow(h, n >= k0 ? y + 2*n : -1, 3);
        }
    }
    PUT(h, 0x0c);
}
int hbp_end_page(hbp_t *h) {
    if (h->raster && !strncmp(h->p->name, "Env", 3)) sendenvelope(h);
    else if (h->raster) sendpage(h);
    else { jpg_end(h->jpg); h->jpg = NULL; sendblk(h); PUT(h, 'G',0,0,0xff); }
    free(h->ink); free(h->used); free(h->all); h->ink = h->used = h->all = NULL;
    return 0;
}
void hbp_close(hbp_t *h) {
    if (h->jpg || h->ink) hbp_end_page(h);
    if (h->page) { PUT(h, 0x1b,'@'); nulls(h, 4608); }
    flush(h); free(h);
}
