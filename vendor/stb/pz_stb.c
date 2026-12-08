/*
 * pz glue for the vendored stb_image.h and stb_image_write.h.
 *
 * pz reads and writes JPEG with these two headers (src/core/image_jpeg.zig) and
 * reads GIF with them (src/core/image_gif.zig), memory to memory: no file, no
 * stdio, no threads. The Zig side declares the six functions at the bottom of
 * this file by hand and calls nothing else.
 *
 * The defines pick the smallest, most predictable build of stb_image:
 *
 *  - STBI_ONLY_JPEG        the JPEG decoder (baseline and progressive).
 *  - STBI_ONLY_GIF         the GIF decoder (the first frame of an animation).
 *  - STBI_NO_STDIO         no FILE; the decoder reads from a buffer.
 *  - STBI_NO_LINEAR/HDR    no float pipeline, so no libm.
 *  - STBI_NO_SIMD          the scalar IDCT on every target. SSE2 (x86_64) and
 *                          NEON (aarch64) paths give the same pixels as the
 *                          scalar one by design, but one code path means the
 *                          x86_64-linux build that the tests run on and the
 *                          aarch64-windows build that ships decode alike.
 *  - STBI_MAX_DIMENSIONS   65536: a JPEG cannot be wider than 65535 anyway.
 *  - STBI_WRITE_NO_STDIO   the writer's callback variant only.
 */
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

#define STBI_ONLY_JPEG
#define STBI_ONLY_GIF
#define STBI_NO_STDIO
#define STBI_NO_LINEAR
#define STBI_NO_HDR
#define STBI_NO_SIMD
#define STBI_MAX_DIMENSIONS (1 << 16)
#define STB_IMAGE_IMPLEMENTATION
#include "stb_image.h"

#define STBI_WRITE_NO_STDIO
#define STB_IMAGE_WRITE_IMPLEMENTATION
#include "stb_image_write.h"

/* The size of the JPEG in `data` without decoding it. 1 on success. */
int pz_stb_jpeg_info(const unsigned char *data, size_t len, int *w, int *h) {
    int comp = 0;
    if (len == 0 || len > 0x7fffffff) return 0;
    return stbi_info_from_memory(data, (int)len, w, h, &comp);
}

/*
 * The JPEG in `data` as 8-bit RGBA, top row first, or NULL when it is not a
 * JPEG the decoder can read. The buffer is malloc'd: free it with pz_stb_free.
 */
unsigned char *pz_stb_jpeg_decode_rgba(const unsigned char *data, size_t len, int *w, int *h) {
    int comp = 0;
    if (len == 0 || len > 0x7fffffff) return NULL;
    return stbi_load_from_memory(data, (int)len, w, h, &comp, 4);
}

/*
 * The size of the logical screen of the GIF in `data` without decoding it. 1 on
 * success. `data` must start with the GIF signature: the generic probe would
 * also answer for a JPEG, so the signature is checked here.
 */
int pz_stb_gif_info(const unsigned char *data, size_t len, int *w, int *h) {
    int comp = 0;
    if (len < 13 || len > 0x7fffffff) return 0;
    if (memcmp(data, "GIF8", 4) != 0) return 0;
    return stbi_info_from_memory(data, (int)len, w, h, &comp);
}

/*
 * The first frame of the GIF in `data` as 8-bit RGBA, top row first, or NULL
 * when it is not a GIF the decoder can read. stb_image does not composite the
 * later frames of an animation: `pz_stb_gif_decode_rgba` returns what
 * stb_image's plain GIF loader returns, the first frame. malloc'd: free it
 * with pz_stb_free.
 */
unsigned char *pz_stb_gif_decode_rgba(const unsigned char *data, size_t len, int *w, int *h) {
    int comp = 0;
    if (len == 0 || len > 0x7fffffff) return NULL;
    return stbi_load_from_memory(data, (int)len, w, h, &comp, 4);
}

typedef struct {
    unsigned char *p;
    size_t len;
    size_t cap;
    int failed;
} pz_buf;

static void pz_buf_write(void *context, void *data, int size) {
    pz_buf *b = (pz_buf *)context;
    if (b->failed || size <= 0) return;
    if (b->len + (size_t)size > b->cap) {
        size_t cap = b->cap ? b->cap : 4096;
        while (cap < b->len + (size_t)size) cap *= 2;
        unsigned char *q = (unsigned char *)realloc(b->p, cap);
        if (!q) {
            b->failed = 1;
            return;
        }
        b->p = q;
        b->cap = cap;
    }
    memcpy(b->p + b->len, data, (size_t)size);
    b->len += (size_t)size;
}

/*
 * `rgba` (w x h, 8-bit RGBA, top row first) as a JPEG at `quality` (1..100;
 * the alpha channel is dropped). NULL on failure. malloc'd, size in *out_len.
 */
unsigned char *pz_stb_jpeg_encode(const unsigned char *rgba, int w, int h, int quality, size_t *out_len) {
    pz_buf b = {NULL, 0, 0, 0};
    if (w <= 0 || h <= 0 || w > 65535 || h > 65535) return NULL;
    if (quality < 1) quality = 1;
    if (quality > 100) quality = 100;
    int ok = stbi_write_jpg_to_func(pz_buf_write, &b, w, h, 4, rgba, quality);
    if (!ok || b.failed || b.len == 0) {
        free(b.p);
        return NULL;
    }
    *out_len = b.len;
    return b.p;
}

void pz_stb_free(void *p) { free(p); }
