#include "web4_art.h"
#include "web4_logic.h"

// From src/web4_art_data.c, in the order of Web4ArtId.
extern "C" const unsigned char *const WEB4_ART_PNG[WEB4_ART_COUNT];
extern "C" const unsigned int WEB4_ART_PNG_SIZE[WEB4_ART_COUNT];
// LVGL's own copy of lodepng (LV_USE_LODEPNG). LVGL changed it: *out is an lv_draw_buf_t (from lv_malloc,
// PSRAM on the watch) whose data holds the packed RGB rows, and it is freed with lv_draw_buf_destroy.
extern "C" unsigned lodepng_decode24(unsigned char **out, unsigned *w, unsigned *h, const unsigned char *in, size_t insize);

static lv_image_dsc_t art[WEB4_ART_COUNT];

const lv_image_dsc_t *web4Art(Web4ArtId id)
{
    if (id < 0 || id >= WEB4_ART_COUNT) return nullptr;
    lv_image_dsc_t &d = art[id];
    if (d.data) return &d;
    unsigned char *out = nullptr;
    unsigned w = 0, h = 0;
    unsigned err = lodepng_decode24(&out, &w, &h, WEB4_ART_PNG[id], WEB4_ART_PNG_SIZE[id]);
    lv_draw_buf_t *buf = (lv_draw_buf_t *)out;
    uint16_t *px = (!err && buf && w == 240 && h == 240) ? (uint16_t *)lv_malloc(w * h * 2) : nullptr;
    if (!px) {
        if (buf) lv_draw_buf_destroy(buf);
        return nullptr;
    }
    const unsigned char *rgb = buf->data;
    for (unsigned y = 0; y < h; y++)
        for (unsigned x = 0; x < w; x++) {
            const unsigned char *p = rgb + (y * w + x) * 3;
            px[y * w + x] = web4To565(x, y, p[0], p[1], p[2]);
        }
    lv_draw_buf_destroy(buf);
    d.header.magic = LV_IMAGE_HEADER_MAGIC;
    d.header.cf = LV_COLOR_FORMAT_RGB565;
    d.header.w = w;
    d.header.h = h;
    d.header.stride = w * 2;
    d.data_size = w * h * 2;
    d.data = (const uint8_t *)px;
    return &d;
}

int web4ArtCheck()
{
    const lv_image_dsc_t *a = web4Art(WEB4_ART_CARD);
    if (!a) return 16;
    const uint16_t *px = (const uint16_t *)a->data;
    int bad = 0;
    for (int y = 228; y < 232; y++)
        for (int x = 8; x < 12; x++) bad += px[y * 240 + x] != web4To565(x, y, 0x16, 0x16, 0x1F);
    return bad;
}
