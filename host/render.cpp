// Off-device pictures: the watch's own screen code (src/web4_ui.cpp, the real backend web4_backend.cpp, the
// demo rows, the art) drawn by the same LVGL into a 240x240 RGB565 buffer, one raw file per screen.
// First every screen as it is with no watch door (empty), then the same screens after "demo on".
// host/render.sh builds and runs it.
#include <lvgl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "../src/web4_store.h"
#include "../src/web4_ui.h"
#include "../src/web4_art.h"
#include "../src/web4_logic.h"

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
// The link, as the pictures need it: a linked phone whose app answers, and every ACT acknowledged at once.
static Web4Conn hostConn = WEB4_LINKED;
static int pendingAck = -1;
Web4Conn web4LinkConn() { return hostConn; }
bool web4LinkSendAct(uint16_t seq, uint8_t, const char *, const char *)
{
    pendingAck = seq;
    return hostConn == WEB4_LINKED;
}

static uint32_t tick() { return fakeMs; }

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
    web4Copy(web4Store.sys, "Version 0.3.0 (4), build 00000000\nBattery 82%, 4.02 V\n\nPhone: paired, Web4 Relay app answers. "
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
    web4UiShow(WEB4_SCR_LISTEN);
    advance(3000);
    snap("empty-listening");
    web4UiPressSingle();
    snap("empty-you-said");
    web4UiPressSingle();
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
    web4UiShow(WEB4_SCR_HOME);
    web4UiShow(WEB4_SCR_LISTEN);
    advance(6000);
    snap("demo-listening");
    web4UiPressSingle();
    snap("demo-you-said");
    web4UiPressSingle();  // back to Home, the words dropped
    web4UiShow(WEB4_SCR_LOCKED);
    snap("demo-locked-never-called");
    return 0;
}
