// Small streaming baseline JPEG encoder: constant memory, no dependencies.
// Colour is YCbCr 4:2:0 (what Brother's own driver sends); gray is one component.
#ifndef JPEGENC_H
#define JPEGENC_H
#include <stddef.h>
#include <stdint.h>
typedef void (*jpg_write_fn)(void *ctx, const uint8_t *buf, size_t len);
typedef struct jpg jpg_t;
jpg_t *jpg_begin(int width, int height, int dpi, int channels /*1 or 3*/, int quality, jpg_write_fn fn, void *ctx);
void jpg_row(jpg_t *j, const uint8_t *row);   // one row, width*channels bytes
void jpg_end(jpg_t *j);                       // pads missing rows with white, writes EOI, frees
#endif
