// The watch's own screens: a small Web4OS for the wrist, 240x240, drawn with LVGL.
// Reads web4Store, emits web4Emit() (web4_store.h). No hardware here: the same file draws
// on the watch and in the off-device pictures (host/render.cpp).
#pragma once
#include <stdint.h>
#include "web4_store.h"

enum Web4Screen {
    WEB4_SCR_HOME = 0,  // the six main screens, swiped left and right
    WEB4_SCR_NEEDS,
    WEB4_SCR_CONV,      // update 20: the conversation (answers and what he said), newest first
    WEB4_SCR_NOW,
    WEB4_SCR_PROMPTS,
    WEB4_SCR_WATCH,     // the watch itself: version, Bluetooth, Wi-Fi setup, self-test (the fifth swipe)
    WEB4_SCR_CARD,      // one card (or a Now item) read in full
    WEB4_SCR_REPLIES,   // likely replies to the open card (VIEW's page numbers are web4UiView's, not these: PIPE.md)
    WEB4_SCR_NOTICE,
    WEB4_SCR_LOCKED,
    WEB4_SCR_PHONE,     // "Open on your phone"
    WEB4_SCR_NOLINK,
    WEB4_SCR_ASK,       // update 25: "Let this phone control itself?" (web4UiAsk opens it, never web4UiShow)
    WEB4_SCR_COUNT
};

void web4UiBegin();        // build every screen; LVGL and its display must be up
void web4UiLoop();         // redraw from the store when it changed
void web4UiPressSingle();  // side button once: back to Home (never stops a talk)
void web4UiPressDouble();  // side button twice: start or stop live talk, from any screen but Locked
// An app on the phone asks to control it: the question with its six digits, over any page but Locked (then it waits for the
// unlock). Only Allow says yes; No, the side button and any other page say no. on false: the question is over.
void web4UiAsk(bool on, uint32_t number);
void web4UiLock();         // show Locked. v1c never calls it: no code is stored and no unlock exists (never a trap)
Web4Screen web4UiCurrent();
// What he is looking at, for live talk's VIEW (PIPE.md): page as on the wire (0 home, 1 needs you, 2 now, 3 say it,
// 4 watch, 5 a card, 6 replies, 7 the conversation, 8 and up other), row (0-29 a card in the last SYNC's cards, 100 + n
// the n-th Now item, 255 none) and the open card's handle ("" when none).
void web4UiView(uint8_t &page, uint8_t &row, const char *&id);
void web4UiTalkLevel();    // every loop while a talk is on: the red dot follows web4Store.talk.level (no redraw of the rest)
const char *web4UiName(Web4Screen s);  // for the serial lines: "home", "needs", ...

// For the pictures: open a screen directly. item = card or Now index for WEB4_SCR_CARD
// (Now items are numbered from 100), the card for WEB4_SCR_REPLIES.
void web4UiShow(Web4Screen s, int item = 0);
void web4UiScrollCard(int y);  // scroll the open card down by y pixels
void web4UiDemoUndo();         // show the undo bar as after pressing Approve on the open card

// Provided by main.cpp (the watch) or host/render.cpp.
void web4HwBuzz(Web4Buzz pattern);
void web4HwWifiSetup();  // the Watch screen's "Set up Wi-Fi": open the setup network (a press on the watch)
void web4HwSelfTest();   // the Watch screen's "Self-test"
void web4HwTalk(bool start);  // the double press: start live talk (web4_talk.cpp), or stop it
bool web4HwPhoneKeyboard();   // the Watch screen's "Show phone keyboard" (consumer 0x1AE); false: no phone took it
void web4HwKeyOpen();             // the Watch screen's "Allow a phone": an app may ask for the next 2 minutes, at no other time
bool web4HwKeyPress(bool allow);  // his answer to web4UiAsk's question; false: Allow, but it could not be kept
bool web4HwHidOn();           // the phone keyboard and pointer are on
bool web4HwHidSet(bool on);   // the Watch screen's "Phone control": saved, then the watch restarts; false: refused (a talk is on)
