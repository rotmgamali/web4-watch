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
