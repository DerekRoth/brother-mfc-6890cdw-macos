// rgb->printer data: hbptool SIZE W H "duplex tumble gray quality media borderless tray vivid slowdry" < raw rgb pages > out
#include "../src/hbp.h"
#include <stdio.h>
#include <stdlib.h>
static void wr(void *c, const uint8_t *p, size_t n) { (void)c; fwrite(p, 1, n, stdout); }
int main(int c, char **v) {
    if (c < 5) return 2;
    hbp_options o = {.size = v[1]}; sscanf(v[4], "%d %d %d %d %d %d %d %d %d", &o.duplex, &o.tumble, &o.gray, &o.quality, &o.media, &o.borderless, &o.tray, &o.vivid, &o.slowdry);
    int w = atoi(v[2]), h = atoi(v[3]); hbp_t *b = hbp_open(&o, wr, 0); uint8_t *r = malloc((size_t)w * 3); if (!b) return 1;
    while (fread(r, 3, (size_t)w, stdin) == (size_t)w) { if (hbp_page(b, w, h)) return 1; hbp_row(b, r); for (int y = 1; y < h && fread(r, 3, (size_t)w, stdin) == (size_t)w; y++) hbp_row(b, r); hbp_end_page(b); }
    hbp_close(b); return 0;
}
