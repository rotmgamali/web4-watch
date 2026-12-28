// Off-device pictures: the watch's own screen code (src/web4_ui.cpp, the real backend web4_backend.cpp, the
// demo rows, the art) drawn by the same LVGL into a 240x240 RGB565 buffer, one raw file per screen.
// First every screen as it is before any SYNC (empty), then filled by the watch door's example answer sent in
// SYNC pieces as the phone sends them (v1d), then the same screens after "demo on", then "demo off".
// host/render.sh builds and runs it.
#include <lvgl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../src/web4_store.h"
#include "../src/web4_ui.h"
#include "../src/web4_art.h"
#include "../src/web4_logic.h"
#include "../src/web4_sync.h"  // update 20: the conversation count
#include "../test/sync_example.h"

static uint16_t fb[240 * 240];
static uint8_t drawBuf[240 * 240 * 2] __attribute__((aligned(4)));
static uint32_t fakeMs = 1;
static lv_display_t *disp;
static const char *outDir;
static int shots = 0;

void web4HwLog(const char *line) { fprintf(stderr, "%s\n", line); }
void web4HwBuzz(Web4Buzz b) { fprintf(stderr, "BUZZ %d\n", (int)b); }
void web4HwWifiSetup() { fprintf(stderr, "WIFI SETUP\n"); }
void web4HwSelfTest() { fprintf(stderr, "SELFTEST\n"); }
void web4HwTalk(bool start) { fprintf(stderr, "TALK %s\n", start ? "start" : "stop"); }  // the bar is set below
bool web4HwPhoneKeyboard() { fprintf(stderr, "PHONE KEYBOARD\n"); return true; }
bool web4HwHidOn() { return true; }
static int keyPress = -1;  // update 25: what he answered (1 Allow, 0 no), -1 nothing
bool web4HwKeyPress(bool allow) { keyPress = allow; return true; }
static int keyOpened;  // his press on "Allow a phone"
void web4HwKeyOpen() { keyOpened++; }
bool web4HwHidSet(bool on) { fprintf(stderr, "HID %s\n", on ? "on" : "off"); return true; }

// Live talk's bar as web4_talk.cpp writes it, in its three states.
static void talkBar(Web4TalkMode m, const char *text, uint16_t heard, uint16_t sent, uint16_t taken, uint8_t level)
{
    web4Store.talk.mode = m;
    web4Copy(web4Store.talk.text, text);
    web4Store.talk.heard = heard;
    web4Store.talk.sent = sent;
    web4Store.talk.taken = taken;
    web4Store.talk.level = level;
    web4UiTalkLevel();
    web4Touch();
}
static unsigned char seenNvs[512];
static size_t seenLen = 0;
bool web4HwLoadSeen(void *b, size_t n) { return n == seenLen && memcpy(b, seenNvs, n); }
void web4HwSaveSeen(const void *b, size_t n)
{
    if (n > sizeof(seenNvs)) exit(1);
    memcpy(seenNvs, b, n);
    seenLen = n;
}
void web4HwLoadZone(char *z, size_t) { z[0] = 0; }
void web4HwSaveZone(const char *) {}

// As the phone sends a SYNC: pieces of 239 bytes after the part byte (MTU 247), bit 7 on the last. Returns the ACK.
static int sendSync(uint16_t seq, const char *json)
{
    size_t n = strlen(json), off = 0;
    int ack = -1;
    for (uint8_t part = 0;; part++) {
        size_t k = n - off < 239 ? n - off : 239;
        uint8_t p[240];
        p[0] = (uint8_t)((part & 0x7F) | (off + k >= n ? 0x80 : 0));
        memcpy(p + 1, json + off, k);
        off += k;
        int a = web4OnSync(seq, p, k + 1);
        if (a >= 0) ack = a;
        if (off >= n) break;
    }
    fprintf(stderr, "SYNC ack=%d\n", ack);
    return ack;
}

// The clock as main.cpp writes it, at Friday 18 December 2026 16:41 UTC, in the zone the last SYNC gave.
static void clockToStore()
{
    web4ClockText(1797612060, web4Store.zone, web4Store.clock, sizeof(web4Store.clock), web4Store.date, sizeof(web4Store.date));
    web4Touch();
}
// The link, as the pictures need it: a linked phone whose app answers, and every ACT acknowledged at once.
static Web4Conn hostConn = WEB4_LINKED;
static int pendingAck = -1, acts;
Web4Conn web4LinkConn() { return hostConn; }
bool web4LinkSendAct(uint16_t seq, uint8_t, const char *, const char *)
{
    pendingAck = seq;
    acts++;
    return hostConn == WEB4_LINKED;
}

static uint32_t tick() { return fakeMs; }

// A finger, for the one screen whose buttons must be where they look (update 25).
static lv_point_t finger;
static bool fingerDown;
static void readFinger(lv_indev_t *, lv_indev_data_t *d)
{
    d->point = finger;
    d->state = fingerDown ? LV_INDEV_STATE_PRESSED : LV_INDEV_STATE_RELEASED;
}

static void flush(lv_display_t *d, const lv_area_t *a, uint8_t *px)
{
    int w = a->x2 - a->x1 + 1;
    for (int y = a->y1; y <= a->y2; y++) memcpy(&fb[y * 240 + a->x1], px + (size_t)(y - a->y1) * w * 2, (size_t)w * 2);
    lv_display_flush_ready(d);
}

static void advance(uint32_t ms)
{
    for (uint32_t t = 0; t < ms; t += 10) {
        fakeMs += 10;
        if (pendingAck >= 0 && t == 500) {  // the phone answers half a second later
            web4OnAck((uint16_t)pendingAck, 0);
            pendingAck = -1;
        }
        web4BackendLoop(fakeMs);
        web4UiLoop();
        lv_timer_handler();
    }
}

static void tap(int x, int y)
{
    finger = {x, y};
    fingerDown = true;
    advance(100);
    fingerDown = false;
    advance(100);
}

static int wrong;  // each is said, the pictures go on, and the run fails at its end
static void must(bool ok, const char *what)
{
    if (ok) return;
    fprintf(stderr, "ASK wrong: %s\n", what);
    wrong++;
}

// Presses the button with these words, wherever the open page's list has it.
static void press(const char *text)
{
    lv_obj_t *l = NULL;
    auto look = [&](auto &self, lv_obj_t *o) -> void {
        if (lv_obj_has_flag(o, LV_OBJ_FLAG_HIDDEN)) return;
        if (lv_obj_check_type(o, &lv_label_class) && !strcmp(lv_label_get_text(o), text)) l = o;
        for (uint32_t i = 0; i < lv_obj_get_child_count(o); i++) self(self, lv_obj_get_child(o, i));
    };
    look(look, lv_screen_active());
    must(l, text);
    if (!l) return;
    lv_obj_scroll_to_view_recursive(lv_obj_get_parent(l), LV_ANIM_OFF);
    advance(50);
    lv_area_t a;
    lv_obj_get_coords(l, &a);
    tap((a.x1 + a.x2) / 2, (a.y1 + a.y2) / 2);
}
static int red(int x, int y) { return fb[y * 240 + x] >> 11; }  // the last picture: gold is over 20 of 31, a plain button under 8

static void snap(const char *name)
{
    advance(50);
    lv_obj_invalidate(lv_screen_active());
    lv_obj_invalidate(lv_layer_top());
    lv_refr_now(disp);
    char path[512];
    snprintf(path, sizeof(path), "%s/%02d-%s.rgb565", outDir, ++shots, name);
    FILE *f = fopen(path, "wb");
    if (!f || fwrite(fb, sizeof(fb), 1, f) != 1) {
        fprintf(stderr, "cannot write %s\n", path);
        exit(1);
    }
    fclose(f);
    printf("SHOT %s\n", path);
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: render <out dir>\n");
        return 2;
    }
    outDir = argv[1];
    lv_init();
    lv_tick_set_cb(tick);
    disp = lv_display_create(240, 240);
    lv_display_set_color_format(disp, LV_COLOR_FORMAT_RGB565);
    lv_display_set_buffers(disp, drawBuf, NULL, sizeof(drawBuf), LV_DISPLAY_RENDER_MODE_FULL);
    lv_display_set_flush_cb(disp, flush);

    web4BackendBegin();
    web4Copy(web4Store.clock, "9:41");  // what main.cpp writes from the clock chip on the watch
    web4Copy(web4Store.date, "Friday 18 December UTC");
    web4Store.battery = 82;
    web4Copy(web4Store.sys, "Version 0.4.0 (6), build 00000000\nBattery 82%, 4.02 V\n\nPhone: paired, Web4 Relay app answers. "
                            "Pipe in 12 out 12, MTU 247. Notifications: on\n\nWi-Fi: none saved: tap Set up Wi-Fi\n\n"
                            "Update: no check yet\nSelf-test: PMU ok, touch ok, haptic ok, accel BMA423, RTC ok, art ok, charge limit 125 mA");
    web4Touch();
    web4UiBegin();
    advance(200);
    int bad = web4ArtCheck();  // the same check the watch's self-test makes
    if (bad) {
        fprintf(stderr, "ART CHECK fail bad_px=%d of 16\n", bad);
        return 1;
    }
    puts("ART CHECK ok (16 px)");

    // ---- empty: what the watch shows with a phone linked and no watch door yet ----
    snap("empty-home");
    web4UiShow(WEB4_SCR_NEEDS);
    snap("empty-needs-you");
    web4UiShow(WEB4_SCR_NOW);
    snap("empty-now");
    web4UiShow(WEB4_SCR_PROMPTS);
    snap("empty-prompts");
    web4UiShow(WEB4_SCR_WATCH);
    snap("empty-watch");
    web4UiShow(WEB4_SCR_HOME);
    web4OnNotification("com.apple.MobileSMS", "Sam", "Running 5 min late \xE2\x80\x94 sorry!", WEB4_BUZZ_KNOW);
    advance(50);
    snap("empty-notification");
    web4UiShow(WEB4_SCR_HOME);
    hostConn = WEB4_NO_APP;
    advance(50);
    snap("empty-home-open-the-app");
    web4UiShow(WEB4_SCR_NOLINK);
    snap("empty-no-connection-app");
    hostConn = WEB4_NO_LINK;
    advance(50);
    web4UiShow(WEB4_SCR_HOME);
    snap("empty-home-no-connection");
    web4UiShow(WEB4_SCR_NOLINK);
    snap("empty-no-connection");
    hostConn = WEB4_LINKED;
    advance(50);

    // ---- real: the watch door's example answer over the pipe (the first SYNC after the link: no buzz) ----
    if (sendSync(1, WEB4_SYNC_EXAMPLE) != 0) {
        fprintf(stderr, "SYNC example not taken\n");
        return 1;
    }
    clockToStore();  // zone America/Denver: 9:41, no "UTC"
    web4UiShow(WEB4_SCR_HOME);
    snap("sync-home");
    web4UiShow(WEB4_SCR_NEEDS);
    snap("sync-needs-you");
    web4UiShow(WEB4_SCR_CARD, 0);
    snap("sync-card-yes-no");
    web4UiScrollCard(1000);
    snap("sync-card-yes-no-end");
    web4UiShow(WEB4_SCR_CARD, 1);
    snap("sync-card-choice");
    web4UiScrollCard(1000);
    snap("sync-card-choice-end");
    web4UiShow(WEB4_SCR_CARD, 2);
    snap("sync-card-phone");
    web4UiShow(WEB4_SCR_NOW);
    snap("sync-now");
    web4UiShow(WEB4_SCR_CARD, 102);  // the "needs you" row carries a card: it opens that card
    snap("sync-now-row-opens-card");
    web4UiShow(WEB4_SCR_PROMPTS);
    snap("sync-say-it-for-me");
    // a later SYNC: a new card (cut, answered in words) and a newer line: two short, the line shown once
    {
        static char next[4096];
        const char *add = "{\"handle\":\"evt_5a6b7c8d\",\"kind\":\"A question\",\"from\":\"Your team\",\"when\":\"just now\","
                          "\"title\":\"Which price list is current?\",\"text\":\"Two price lists were found in the shared folder, one from "
                          "March and one from June. They differ on four items. The team will use the newer one unless you say "
                          "otherwise; the four differences are listed on your phone with both prices side by side.\","
                          "\"more\":true,\"answer\":\"here\"},";
        const char *at = strstr(WEB4_SYNC_EXAMPLE, "\"cards\":[") + 9;
        snprintf(next, sizeof(next), "%.*s%s%s", (int)(at - WEB4_SYNC_EXAMPLE), WEB4_SYNC_EXAMPLE, add, at);
        char *w = strstr(next, "\"waiting\":3");
        w[10] = '4';
        char *ln = strstr(next, "\"line\":{");
        snprintf(ln, sizeof(next) - (ln - next), "\"line\":{\"n\":4183,\"text\":\"\xE2\x80\x9CMonday\xE2\x80\x9D is booked with the bank "
                 "for 10 am. They asked for last year's statements \xE2\x80\x94 the team is gathering them now.\",\"more\":true},"
                 "\"zone\":\"America/Denver\",\"nextPollSec\":300}");
        if (sendSync(2, next) != 0) {
            fprintf(stderr, "SYNC second not taken\n");
            return 1;
        }
    }
    advance(50);
    snap("sync-ceo-line");
    web4UiShow(WEB4_SCR_CARD, 0);
    snap("sync-card-cut-words-only");
    web4UiScrollCard(1000);
    snap("sync-card-cut-end");
    // ---- live talk: the bar on every page, in its three states (green live, amber waiting, red stopped) ----
    {
        struct { Web4Screen s; int item; const char *name; } pages[] = {
            {WEB4_SCR_HOME, 0, "home"}, {WEB4_SCR_NEEDS, 0, "needs-you"}, {WEB4_SCR_CARD, 1, "card"},
            {WEB4_SCR_NOW, 0, "now"}, {WEB4_SCR_PROMPTS, 0, "say-it-for-me"}, {WEB4_SCR_WATCH, 0, "watch"}};
        struct { Web4TalkMode m; const char *text; uint16_t h, se, t; uint8_t lv; const char *name; } states[] = {
            {WEB4_TALK_LIVE, "the March figures look", 12, 12, 12, 70, "live"},
            {WEB4_TALK_AMBER, "Phone holding 2", 14, 12, 12, 30, "amber"},
            {WEB4_TALK_STOPPED, "Stopped: Web4 not reached. 3 phrases waiting.", 15, 12, 12, 0, "stopped"}};
        for (auto &st : states)
            for (auto &pg : pages) {
                web4UiShow(pg.s, pg.item);
                talkBar(st.m, st.text, st.h, st.se, st.t, st.lv);
                char nm[64];
                snprintf(nm, sizeof(nm), "talk-%s-%s", st.name, pg.name);
                snap(nm);
            }
        uint8_t page, row;  // VIEW reads the open card: Needs you row 1 and its handle
        const char *id;
        web4UiShow(WEB4_SCR_CARD, 1);
        web4UiView(page, row, id);
        if (page != 5 || row != 1 || !id[0] || strcmp(id, web4Store.cards[1].id)) {  // 5: a card, on the wire (PIPE.md VIEW)
            fprintf(stderr, "VIEW wrong page=%u row=%u\n", page, row);
            return 1;
        }
        talkBar(WEB4_TALK_LIVE, "", 0, 0, 0, 10);  // the fallback road: sent, never taken
        talkBar(WEB4_TALK_LIVE, "send it to the bank", 3, 3, 0, 40);
        snap("talk-live-card-sent-not-taken");
        talkBar(WEB4_TALK_STOPPED, "Not started: the link to your phone is still setting up. Try again in a minute.", 0, 0, 0, 0);
        snap("talk-stopped-longest-line");
        talkBar(WEB4_TALK_STOPPED, "Not started: update Web4 Relay on your phone", 0, 0, 0, 0);
        snap("talk-stopped-old-app");
        talkBar(WEB4_TALK_AMBER, "Mic test, nothing sent", 0, 0, 0, 60);
        snap("talk-test-mic-on");
        talkBar(WEB4_TALK_AMBER, "Mic test: talk after it", 0, 0, 0, 20);
        snap("talk-test-press-ignored");
        talkBar(WEB4_TALK_OFF, "", 0, 0, 0, 0);
        snap("talk-off-card-back-again");
    }
    // ---- update 20: the conversation on a page of its own (Needs you counts only what needs him), Got it gone at once,
    // and the talk bar while the watch holds the sound ----
    {
        static char conv[8192];
        const char *add =
            "{\"handle\":\"answer-12\",\"kind\":\"An answer\",\"from\":\"Your CEO\",\"when\":\"9:41\",\"title\":\"9:41 The bank is "
            "booked for ten on Monday\",\"text\":\"The bank is booked for ten on Monday. They asked for last year's statements; "
            "the team is gathering them now and will send them Friday.\",\"answer\":\"here\",\"yes\":\"Got it\"},"
            "{\"handle\":\"said-11\",\"kind\":\"You said\",\"from\":\"You\",\"when\":\"9:39\",\"title\":\"9:39 Book the bank "
            "for Monday morning\",\"text\":\"Book the bank for Monday morning, and ask what they need from us.\",\"answer\":\"here\"},"
            "{\"handle\":\"answer-9\",\"kind\":\"An answer\",\"from\":\"Your CEO\",\"when\":\"Thu 17 Dec 17:02\",\"title\":\"17:02 "
            "The March figures are in\",\"text\":\"The March figures are in your folder.\",\"answer\":\"here\",\"yes\":\"Got it\"},";
        const char *at = strstr(WEB4_SYNC_EXAMPLE, "\"cards\":[") + 9;
        snprintf(conv, sizeof(conv), "%.*s%s%s", (int)(at - WEB4_SYNC_EXAMPLE), WEB4_SYNC_EXAMPLE, add, at);
        if (sendSync(7, conv) != 0) {
            fprintf(stderr, "SYNC conversation not taken\n");
            return 1;
        }
        advance(50);
        web4UiShow(WEB4_SCR_CONV);
        snap("u20-conversation");
        web4UiShow(WEB4_SCR_NEEDS);
        snap("u20-needs-you-counts-only-needs");
        web4UiShow(WEB4_SCR_CARD, 0);  // the newest answer, read whole, with Got it
        snap("u20-answer-card");
        web4UiScrollCard(1000);
        snap("u20-answer-card-got-it");
        web4UiShow(WEB4_SCR_CARD, 1);
        snap("u20-you-said-card");
        web4UiShow(WEB4_SCR_CONV);
        talkBar(WEB4_TALK_AMBER, "Holding: phone out of reach. 12 s held", 4, 4, 4, 60);
        snap("u20-talk-holding-out-of-reach");
        talkBar(WEB4_TALK_AMBER, "Holding: phone not taking sound. 64 s held", 4, 4, 4, 60);
        snap("u20-talk-holding-not-taking");
        talkBar(WEB4_TALK_AMBER, "Sending held sound: 40 s", 6, 5, 5, 60);
        snap("u20-talk-sending-held");
        talkBar(WEB4_TALK_STOPPED, "Stopped: phone out of reach for 2 minutes. 95 s not sent.", 6, 5, 5, 0);
        snap("u20-talk-stopped-out-of-reach");
        talkBar(WEB4_TALK_STOPPED, "Stopped: your phone took no sound for 2 minutes. Open Web4 Relay. 120 s not sent.", 6, 5, 5, 0);
        snap("u20-talk-stopped-longest");
        talkBar(WEB4_TALK_OFF, "", 0, 0, 0, 0);
        web4UiShow(WEB4_SCR_CARD, 0);
        web4UiDemoUndo();  // the press on the open card (Got it): off the list at once, with the turn it answers
        advance(600);
        web4UiShow(WEB4_SCR_CONV);
        snap("u20-got-it-gone-at-once");
        if (web4ConvShown(web4Store) != 1) {
            fprintf(stderr, "Got it did not take the answer and its turn off at once (%d shown)\n", web4ConvShown(web4Store));
            return 1;
        }
        advance(6000);  // the undo window ends, it goes, the phone acknowledges: still gone
        if (web4ConvShown(web4Store) != 1 || sendSync(8, WEB4_SYNC_EXAMPLE) != 0) return 1;  // the door no longer lists them
        clockToStore();
    }
    // the link goes: Home says so, the lists show what was last known "as of" the last SYNC
    hostConn = WEB4_NO_LINK;
    advance(50);
    web4UiShow(WEB4_SCR_HOME);
    snap("sync-home-no-connection-as-of");
    web4UiShow(WEB4_SCR_NEEDS);
    snap("sync-needs-you-as-of");
    web4UiShow(WEB4_SCR_NOW);
    snap("sync-now-as-of");
    // linked again, but no SYNC for 3 x nextPollSec (15 min): "Open the phone app", still "as of"
    hostConn = WEB4_LINKED;
    advance(901000);
    web4UiShow(WEB4_SCR_HOME);
    snap("sync-home-overdue");
    web4Copy(web4Store.clock, "12:59");  // Home B: the longest strings at once must not touch
    web4Copy(web4Store.date, "Wednesday 30 September UTC");
    web4Touch();
    snap("sync-home-longest");
    // a SYNC that is not JSON: ACK 1, the store keeps what it had
    if (sendSync(3, "{\"waiting\":") != 1) {
        fprintf(stderr, "a broken SYNC was taken\n");
        return 1;
    }
    if (sendSync(4, WEB4_SYNC_EXAMPLE) != 0) return 1;  // fresh again (same handles, same line: no buzz)
    clockToStore();

    // ---- update 23: the battery in words, beside the longest link text ----
    web4UiShow(WEB4_SCR_HOME);
    hostConn = WEB4_NO_APP;
    struct { int8_t pct; bool cable, charging; const char *name; } BATT[] = {
        {0, true, true, "batt-charging-0"}, {100, true, true, "batt-charging-100"}, {100, true, false, "batt-charged"},
        {60, true, false, "batt-on-cable"}, {9, false, false, "batt-low"}};
    for (auto &b : BATT) {
        web4Store.battery = b.pct;
        web4Store.onCable = b.cable;
        web4Store.charging = b.charging;
        web4Touch();
        snap(b.name);
    }
    web4Store.battery = 82;
    web4Store.onCable = web4Store.charging = false;
    hostConn = WEB4_LINKED;
    web4Touch();

    // ---- update 25: an app asks to control the phone. Only Allow says yes ----
    {
        lv_indev_t *in = lv_indev_create();
        lv_indev_set_type(in, LV_INDEV_TYPE_POINTER);
        lv_indev_set_read_cb(in, readFinger);
        web4UiShow(WEB4_SCR_WATCH);
        auto ask = [](uint32_t n) { keyPress = -1; web4UiAsk(true, n); must(web4UiCurrent() == WEB4_SCR_ASK && keyPress < 0, "not shown"); };
        snap("u25-watch");
        press("Allow a phone");
        must(keyOpened == 1 && keyPress < 0 && web4UiCurrent() == WEB4_SCR_WATCH, "the row Allow a phone");
        snap("u25-allow-a-phone");
        ask(304921);  // its words lie where the buttons are: gone at once
        snap("u25-ask");
        must(red(30, 192) > 20 && red(210, 192) < 8, "No is the gold button, Allow the plain one");
        advance(1100);
        tap(170, 206);
        must(keyPress == 1, "Allow under the row's words");
        snap("u25-ask-allowed");
        web4UiShow(WEB4_SCR_WATCH);
        // a card answer still waits in the undo bar: it goes at once, and neither bar lies over the two buttons
        advance(2000);
        web4UiShow(WEB4_SCR_CARD, 1);
        web4UiDemoUndo();
        advance(300);
        int before = acts;
        ask(304921);
        must(acts == before + 1, "the waiting card answer did not go at once");
        snap("u25-ask-after-a-card-answer");
        advance(1100);  // the phone's "Sent" comes during it
        snap("u25-ask-when-sent-arrives");
        tap(70, 206);
        must(keyPress == 0 && web4UiCurrent() == WEB4_SCR_NEEDS, "No under a bar");
        snap("u25-ask-sent-is-said-after");
        advance(2000);
        // ... and with the app gone quiet it cannot go: nothing over the buttons, the card is back, and that is said after
        web4UiShow(WEB4_SCR_CARD, 0);
        web4UiDemoUndo();
        advance(300);
        hostConn = WEB4_NO_APP;
        advance(50);
        before = acts;
        int cards = web4NeedsShown(web4Store);
        ask(304921);
        advance(1100);
        must(acts == before && web4NeedsShown(web4Store) == cards + 1, "the answer that could not go: its card is not back");
        snap("u25-ask-answer-could-not-go");
        tap(70, 206);
        must(keyPress == 0, "No, with the app gone quiet");
        snap("u25-ask-not-sent-is-said-after");
        hostConn = WEB4_LINKED;
        advance(2000);
        // "Open on phone" is answered during it: that page comes after the question, not over it
        int phoneOnly = 0;
        while (phoneOnly < web4Store.nCards && !(web4Store.cards[phoneOnly].id[0] && web4CardPhoneOnly(web4Store.cards[phoneOnly]))) phoneOnly++;
        must(phoneOnly < web4Store.nCards, "no phone-only card in the example");
        web4UiShow(WEB4_SCR_CARD, phoneOnly);
        advance(500);
        snap("u25-phone-only-card");
        before = acts;
        press("Open on phone");
        must(acts == before + 1, "the press on Open on phone");
        ask(304921);
        advance(1100);
        must(keyPress < 0 && web4UiCurrent() == WEB4_SCR_ASK, "Open on phone's page answered it");
        tap(70, 206);
        must(keyPress == 0 && web4UiCurrent() == WEB4_SCR_PHONE, "Open on phone's page did not come after");
        web4UiShow(WEB4_SCR_WATCH);
        ask(7);
        snap("u25-ask-leading-zeros");
        web4UiAsk(false, 0);
        must(keyPress < 0 && web4UiCurrent() == WEB4_SCR_WATCH, "over: no answer, and back where he was");
        ask(888888);  // the widest digits
        talkBar(WEB4_TALK_AMBER, "Holding: phone out of reach. 12 s held", 4, 4, 4, 60);
        snap("u25-ask-during-a-talk");
        talkBar(WEB4_TALK_OFF, "", 0, 0, 0, 0);
        web4UiAsk(false, 0);
        ask(304921);
        tap(170, 206);
        must(keyPress < 0 && web4UiCurrent() == WEB4_SCR_ASK, "a tap in the first second counted");
        advance(1000);
        tap(120, 100);
        must(keyPress < 0, "a tap beside the buttons counted");
        web4OnNotification("com.apple.MobileSMS", "Sam", "Hello", WEB4_BUZZ_KNOW);
        advance(100);
        must(keyPress < 0 && web4UiCurrent() == WEB4_SCR_ASK, "a notification answered it");
        tap(170, 206);
        must(keyPress == 1, "Allow");
        advance(200);
        must(web4UiCurrent() == WEB4_SCR_NOTICE, "the notification that waited did not come after");
        snap("u25-ask-allowed-then-the-notification");
        ask(304921);
        advance(1100);
        tap(70, 206);
        must(keyPress == 0 && web4UiCurrent() != WEB4_SCR_ASK, "No");
        ask(304921);
        web4UiPressSingle();
        must(keyPress == 0 && web4UiCurrent() == WEB4_SCR_HOME, "the side button");
        ask(304921);
        web4UiPressDouble();
        must(keyPress == 0 && web4UiCurrent() == WEB4_SCR_HOME, "the side button twice");
        ask(304921);
        web4UiShow(WEB4_SCR_NEEDS);
        must(keyPress == 0, "another page");
        web4UiLock();
        keyPress = -1;
        web4UiAsk(true, 304921);
        advance(100);
        must(web4UiCurrent() == WEB4_SCR_LOCKED && keyPress < 0, "shown on a locked watch");
        web4UiAsk(false, 0);
        must(web4UiCurrent() == WEB4_SCR_LOCKED, "its end unlocked the watch");
        lv_indev_delete(in);
        advance(2000);
    }

    // ---- demo: after the serial command "demo on" ----
    web4DemoSet(true);
    web4UiShow(WEB4_SCR_HOME);
    snap("demo-home");
    web4UiShow(WEB4_SCR_NEEDS);
    snap("demo-needs-you");
    web4UiShow(WEB4_SCR_NOW);
    snap("demo-now");
    web4UiShow(WEB4_SCR_PROMPTS);
    snap("demo-prompts");
    web4UiShow(WEB4_SCR_CARD, 0);
    snap("demo-card");
    web4UiScrollCard(150);
    snap("demo-card-scrolled");
    web4UiScrollCard(1000);
    snap("demo-card-end");
    web4UiShow(WEB4_SCR_REPLIES, 0);
    snap("demo-card-replies");
    web4UiShow(WEB4_SCR_CARD, 0);
    web4UiDemoUndo();
    advance(600);  // the slide back to Needs you
    snap("demo-answer-undo");
    advance(2450);  // the undo window ends: it goes out; the demo acknowledges at once, so "Sent"
    snap("demo-sent");
    advance(6000);  // let the "Sent" bar go, so later pictures are not under it
    web4UiShow(WEB4_SCR_CARD, 1);  // card 0 was answered and left the list: card 1 is now the payment
    snap("demo-card-phone-only");
    web4UiShow(WEB4_SCR_PHONE);
    snap("demo-open-on-phone");
    web4UiShow(WEB4_SCR_CARD, 101);
    snap("demo-now-item");
    web4UiShow(WEB4_SCR_LOCKED);
    snap("demo-locked-never-called");
    web4DemoSet(false);  // back to real data: the last SYNC
    web4UiShow(WEB4_SCR_HOME);
    snap("demo-off-home-real-again");
    web4UiShow(WEB4_SCR_NEEDS);
    snap("demo-off-needs-you-real-again");
    return wrong ? 1 : 0;
}
