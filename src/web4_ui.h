// The watch's own screens: a small Web4OS for the wrist, 240x240, drawn with LVGL.
// Reads web4Store, emits web4Emit() (web4_store.h). No hardware here: the same file draws
// on the watch and in the off-device pictures (host/render.cpp).
#pragma once
#include <stdint.h>
#include "web4_store.h"

enum Web4Screen {
    WEB4_SCR_HOME = 0,  // the four main screens, swiped left and right
    WEB4_SCR_NEEDS,
    WEB4_SCR_NOW,
    WEB4_SCR_PROMPTS,
    WEB4_SCR_CARD,      // one card (or a Now item) read in full
    WEB4_SCR_REPLIES,   // likely replies to the open card
    WEB4_SCR_LISTEN,
    WEB4_SCR_SAID,
    WEB4_SCR_NOTICE,
    WEB4_SCR_LOCKED,
    WEB4_SCR_PHONE,     // "Open on your phone"
    WEB4_SCR_NOLINK,
    WEB4_SCR_COUNT
};

static const uint32_t WEB4_LISTEN_MAX_S = 60;  // listening stops by itself after this (a guess to tune)

void web4UiBegin();        // build every screen; LVGL and its display must be up
void web4UiLoop();         // redraw from the store when it changed
void web4UiPressSingle();  // side button once: stop listening, else back to Home
void web4UiPressDouble();  // side button twice: start listening, from any screen
void web4UiLock();         // show Locked (nothing calls it on the watch yet: the stored code comes with pairing)
Web4Screen web4UiCurrent();

// For the pictures: open a screen directly. item = card or Now index for WEB4_SCR_CARD
// (Now items are numbered from 100), the card for WEB4_SCR_REPLIES.
void web4UiShow(Web4Screen s, int item = 0);
void web4UiScrollCard(int y);  // scroll the open card down by y pixels
void web4UiDemoUndo();         // show the undo bar as after pressing Approve on the open card

// Provided by main.cpp (the watch) or host/render.cpp.
void web4HwBuzz(Web4Buzz pattern);
