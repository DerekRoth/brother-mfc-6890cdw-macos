#include "jpegenc.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

static const uint8_t ZZ[64] = {0,1,8,16,9,2,3,10,17,24,32,25,18,11,4,5,12,19,26,33,40,48,41,34,27,20,13,6,7,14,21,28,
    35,42,49,56,57,50,43,36,29,22,15,23,30,37,44,51,58,59,52,45,38,31,39,46,53,60,61,54,47,55,62,63};
static const uint8_t QL[64] = {16,11,10,16,24,40,51,61,12,12,14,19,26,58,60,55,14,13,16,24,40,57,69,56,14,17,22,29,51,87,80,62,
    18,22,37,56,68,109,103,77,24,35,55,64,81,104,113,92,49,64,78,87,103,121,120,101,72,92,95,98,112,100,103,99};
static const uint8_t QC[64] = {17,18,24,47,99,99,99,99,18,21,26,66,99,99,99,99,24,26,56,99,99,99,99,99,47,66,99,99,99,99,99,99,
    99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99};
// Standard Huffman tables (ITU T.81 Annex K): 16 length counts, then symbols.
static const uint8_t DCL[] = {0,1,5,1,1,1,1,1,1,0,0,0,0,0,0,0, 0,1,2,3,4,5,6,7,8,9,10,11};
static const uint8_t DCC[] = {0,3,1,1,1,1,1,1,1,1,1,0,0,0,0,0, 0,1,2,3,4,5,6,7,8,9,10,11};
static const uint8_t ACL[] = {0,2,1,3,3,2,4,3,5,5,4,4,0,0,1,0x7d,
 0x01,0x02,0x03,0x00,0x04,0x11,0x05,0x12,0x21,0x31,0x41,0x06,0x13,0x51,0x61,0x07,0x22,0x71,0x14,0x32,0x81,0x91,0xa1,0x08,
 0x23,0x42,0xb1,0xc1,0x15,0x52,0xd1,0xf0,0x24,0x33,0x62,0x72,0x82,0x09,0x0a,0x16,0x17,0x18,0x19,0x1a,0x25,0x26,0x27,0x28,
 0x29,0x2a,0x34,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,0x49,0x4a,0x53,0x54,0x55,0x56,0x57,0x58,0x59,
 0x5a,0x63,0x64,0x65,0x66,0x67,0x68,0x69,0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x83,0x84,0x85,0x86,0x87,0x88,0x89,
 0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,0xb5,0xb6,
 0xb7,0xb8,0xb9,0xba,0xc2,0xc3,0xc4,0xc5,0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,0xe1,0xe2,
 0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,0xf9,0xfa};
static const uint8_t ACC[] = {0,2,1,2,4,4,3,4,7,5,4,4,0,1,2,0x77,
 0x00,0x01,0x02,0x03,0x11,0x04,0x05,0x21,0x31,0x06,0x12,0x41,0x51,0x07,0x61,0x71,0x13,0x22,0x32,0x81,0x08,0x14,0x42,0x91,
 0xa1,0xb1,0xc1,0x09,0x23,0x33,0x52,0xf0,0x15,0x62,0x72,0xd1,0x0a,0x16,0x24,0x34,0xe1,0x25,0xf1,0x17,0x18,0x19,0x1a,0x26,
 0x27,0x28,0x29,0x2a,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,0x49,0x4a,0x53,0x54,0x55,0x56,0x57,0x58,
 0x59,0x5a,0x63,0x64,0x65,0x66,0x67,0x68,0x69,0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x82,0x83,0x84,0x85,0x86,0x87,
 0x88,0x89,0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,
 0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xc2,0xc3,0xc4,0xc5,0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,
 0xe2,0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,0xf9,0xfa};

typedef struct { uint16_t code[256]; uint8_t len[256]; } huff_t;
struct jpg {
    int w, h, ch, mcu, bw, y, fill;      // bw = padded width, fill = rows held in band
    uint8_t *band;                       // mcu rows, bw*ch bytes each
    uint8_t q[2][64]; float fq[2][64];
    huff_t dc[2], ac[2];
    int pred[3];
    uint64_t bits; int nbits;
    uint8_t out[8192]; size_t n;
    jpg_write_fn fn; void *ctx;
};

static void flush(jpg_t *j) { if (j->n) j->fn(j->ctx, j->out, j->n); j->n = 0; }
static inline void byte(jpg_t *j, int b) { if (j->n == sizeof j->out) flush(j); j->out[j->n++] = (uint8_t)b; }
static void word(jpg_t *j, int v) { byte(j, v >> 8); byte(j, v & 255); }
static inline void put(jpg_t *j, unsigned v, int len) {
    j->bits = (j->bits << len) | v; j->nbits += len;
    while (j->nbits >= 8) {
        int b = (int)(j->bits >> (j->nbits - 8)) & 255;
        byte(j, b); if (b == 255) byte(j, 0);
        j->nbits -= 8;
    }
}
static void mkhuff(huff_t *t, const uint8_t *d) {
    unsigned c = 0; int k = 16;
    memset(t, 0, sizeof *t);
    for (int l = 0; l < 16; l++, c <<= 1)
        for (int i = 0; i < d[l]; i++, k++, c++) { t->code[d[k]] = (uint16_t)c; t->len[d[k]] = (uint8_t)(l + 1); }
}
static void dht(jpg_t *j, int id, const uint8_t *d) {
    int n = 16; for (int i = 0; i < 16; i++) n += d[i];
    word(j, 0xffc4); word(j, n + 3); byte(j, id); for (int i = 0; i < n; i++) byte(j, d[i]);
}
// AAN forward DCT; its scale factors are folded into the quantiser.
static void dct1(float *p, int s) {
    float t0=p[0]+p[7*s],t7=p[0]-p[7*s],t1=p[s]+p[6*s],t6=p[s]-p[6*s],t2=p[2*s]+p[5*s],t5=p[2*s]-p[5*s],t3=p[3*s]+p[4*s],t4=p[3*s]-p[4*s];
    float a=t0+t3,d=t0-t3,b=t1+t2,c=t1-t2;
    p[0]=a+b; p[4*s]=a-b; float z=(c+d)*0.707106781f; p[2*s]=d+z; p[6*s]=d-z;
    a=t4+t5; b=t5+t6; c=t6+t7;
    float z5=(a-c)*0.382683433f, z2=0.541196100f*a+z5, z4=1.306562965f*c+z5, z3=b*0.707106781f, z11=t7+z3, z13=t7-z3;
    p[5*s]=z13+z2; p[3*s]=z13-z2; p[s]=z11+z4; p[7*s]=z11-z4;
}
static inline int cat(int v) { return v ? 32 - __builtin_clz((unsigned)abs(v)) : 0; }
static void coef(jpg_t *j, const huff_t *h, int run, int v) {
    int c = cat(v), s = run << 4 | c;
    put(j, h->code[s], h->len[s]);
    if (c) put(j, (unsigned)(v < 0 ? v + (1 << c) - 1 : v), c);
}
static void block(jpg_t *j, float *b, int comp) {
    int t = comp > 0, q[64], last = 0;
    for (int i = 0; i < 8; i++) dct1(b + i * 8, 1);
    for (int i = 0; i < 8; i++) dct1(b + i, 8);
    for (int i = 0; i < 64; i++) { q[i] = (int)lrintf(b[ZZ[i]] * j->fq[t][ZZ[i]]); if (q[i]) last = i; }
    coef(j, &j->dc[t], 0, q[0] - j->pred[comp]); j->pred[comp] = q[0];
    int run = 0;
    for (int i = 1; i <= last; i++) {
        if (!q[i]) { run++; continue; }
        for (; run > 15; run -= 16) put(j, j->ac[t].code[0xf0], j->ac[t].len[0xf0]);
        coef(j, &j->ac[t], run, q[i]); run = 0;
    }
    if (last < 63) put(j, j->ac[t].code[0], j->ac[t].len[0]);
}
static void band(jpg_t *j) {
    size_t st = (size_t)j->bw * j->ch;
    float b[6][64];
    for (int x = 0; x < j->bw; x += j->mcu) {
        const uint8_t *p = j->band + (size_t)x * j->ch;
        if (j->ch == 1) {
            for (int y = 0; y < 8; y++) for (int i = 0; i < 8; i++) b[0][y*8+i] = p[y*st+i] - 128.f;
            block(j, b[0], 0); continue;
        }
        memset(b[4], 0, sizeof b[4]); memset(b[5], 0, sizeof b[5]);
        for (int y = 0; y < 16; y++) for (int i = 0; i < 16; i++) {
            const uint8_t *c = p + y*st + i*3; float R = c[0], G = c[1], B = c[2];
            b[(y>>3)*2+(i>>3)][(y&7)*8+(i&7)] = 0.299f*R + 0.587f*G + 0.114f*B - 128.f;
            int k = (y>>1)*8 + (i>>1);
            b[4][k] += (-0.168736f*R - 0.331264f*G + 0.5f*B) * .25f;
            b[5][k] += (0.5f*R - 0.418688f*G - 0.081312f*B) * .25f;
        }
        for (int k = 0; k < 4; k++) block(j, b[k], 0);
        block(j, b[4], 1); block(j, b[5], 2);
    }
    j->fill = 0;
}
jpg_t *jpg_begin(int w, int h, int dpi, int ch, int quality, jpg_write_fn fn, void *ctx) {
    static const float A[8] = {1,1.387039845f,1.306562965f,1.175875602f,1,0.785694958f,0.541196100f,0.275899379f};
    jpg_t *j = calloc(1, sizeof *j); if (!j) return NULL;
    j->w = w; j->h = h; j->ch = ch; j->mcu = ch == 3 ? 16 : 8; j->bw = (w + j->mcu - 1) / j->mcu * j->mcu; j->fn = fn; j->ctx = ctx;
    if (!(j->band = malloc((size_t)j->bw * ch * j->mcu))) { free(j); return NULL; }
    if (quality < 1) quality = 1; if (quality > 100) quality = 100;
    int s = quality < 50 ? 5000 / quality : 200 - quality * 2;
    for (int t = 0; t < 2; t++) for (int i = 0; i < 64; i++) {
        int v = ((t ? QC : QL)[i] * s + 50) / 100; v = v < 1 ? 1 : v > 255 ? 255 : v;
        j->q[t][i] = (uint8_t)v; j->fq[t][i] = 1.f / (v * A[i>>3] * A[i&7] * 8.f);
    }
    mkhuff(&j->dc[0], DCL); mkhuff(&j->dc[1], DCC); mkhuff(&j->ac[0], ACL); mkhuff(&j->ac[1], ACC);
    int nt = ch == 3 ? 2 : 1;
    word(j, 0xffd8); word(j, 0xffe0); word(j, 16); for (int i = 0; i < 5; i++) byte(j, "JFIF"[i]);
    word(j, 0x0101); byte(j, 1); word(j, dpi); word(j, dpi); word(j, 0);
    word(j, 0xffdb); word(j, 2 + 65*nt); for (int t = 0; t < nt; t++) { byte(j, t); for (int i = 0; i < 64; i++) byte(j, j->q[t][ZZ[i]]); }
    word(j, 0xffc0); word(j, 8 + 3*ch); byte(j, 8); word(j, h); word(j, w); byte(j, ch);
    for (int c = 0; c < ch; c++) { byte(j, c+1); byte(j, c || ch == 1 ? 0x11 : 0x22); byte(j, c > 0); }
    dht(j, 0x00, DCL); dht(j, 0x10, ACL); if (nt == 2) { dht(j, 0x01, DCC); dht(j, 0x11, ACC); }
    word(j, 0xffda); word(j, 6 + 2*ch); byte(j, ch); for (int c = 0; c < ch; c++) { byte(j, c+1); byte(j, c ? 0x11 : 0); }
    byte(j, 0); byte(j, 63); byte(j, 0);
    return j;
}
void jpg_row(jpg_t *j, const uint8_t *row) {
    if (j->y >= j->h) return;
    uint8_t *d = j->band + (size_t)j->fill * j->bw * j->ch; size_t n = (size_t)j->w * j->ch;
    memcpy(d, row, n);
    for (int x = j->w; x < j->bw; x++, n += j->ch) memcpy(d + n, row + (size_t)(j->w-1)*j->ch, j->ch);
    j->y++;
    if (++j->fill == j->mcu) band(j);
}
void jpg_end(jpg_t *j) {
    size_t st = (size_t)j->bw * j->ch;
    if (j->y < j->h) { uint8_t *w = malloc(st); if (w) { memset(w, 255, st); while (j->y < j->h) jpg_row(j, w); free(w); } }
    if (j->fill) { for (int i = j->fill; i < j->mcu; i++) memcpy(j->band + i*st, j->band + (j->fill-1)*st, st); band(j); }
    if (j->nbits) put(j, (1u << (8 - j->nbits)) - 1, 8 - j->nbits);
    word(j, 0xffd9); flush(j); free(j->band); free(j);
}
