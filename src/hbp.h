// Brother MFC-6890CDW page data encoder. Format notes: docs/PROTOCOL.md
#ifndef HBP_H
#define HBP_H
#include "jpegenc.h"
enum { HBP_NORMAL, HBP_FINE, HBP_PHOTO };
enum { HBP_PLAIN = 0, HBP_INKJET = 1, HBP_GLOSSY = 2, HBP_BP61 = 5, HBP_BP71 = 7 };
typedef struct {
    const char *size;           // key in papers.inc: "A4", "Letter", "4x6", ...
    int borderless, quality, media;
    int tray;                   // 1, 2, or 0 = automatic
    int gray, duplex, tumble;   // tumble: short-edge binding
    int vivid, slowdry;
} hbp_options;
typedef struct hbp hbp_t;
int hbp_paper_known(const char *size);
hbp_t *hbp_open(const hbp_options *o, jpg_write_fn fn, void *ctx);   // NULL if the options are not printable
int hbp_page(hbp_t *h, int width, int height);                       // starts a 600 dpi page; 0 = ok
void hbp_row(hbp_t *h, const uint8_t *rgb);                          // width * 3 bytes
int hbp_end_page(hbp_t *h);
void hbp_close(hbp_t *h);
#endif
