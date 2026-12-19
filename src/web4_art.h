// The cover art behind every screen: nine 240x240 pictures in the Web4OS style (art/*.svg),
// kept in flash as PNG (src/web4_art_data.c, made by scripts/make_art_c.py) and decoded once,
// on first use, to RGB565 with a dither.
#pragma once
#include <lvgl.h>

enum Web4ArtId {
    WEB4_ART_HOME = 0,
    WEB4_ART_NEEDS,
    WEB4_ART_NOW,
    WEB4_ART_PROMPTS,
    WEB4_ART_CARD,
    WEB4_ART_LISTEN,
    WEB4_ART_SAID,
    WEB4_ART_PHONE,
    WEB4_ART_LOCKED,
    WEB4_ART_COUNT
};

// The picture, or nullptr if it could not be decoded (the screen then shows its plain colour).
const lv_image_dsc_t *web4Art(Web4ArtId id);

// The self-test's art check (the watch's SELFTEST art and host/render.cpp's ART CHECK): a 4x4 block of the card
// art's plain corner, (8..11, 228..231), must be the page colour #16161F with the dither, which covers all
// sixteen dither thresholds. Returns the number of wrong pixels (16 if the art did not decode).
int web4ArtCheck();
