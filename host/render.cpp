// Off-device pictures: the watch's own screen code (src/web4_ui.cpp, the fake store, the art) drawn by
// the same LVGL into a 240x240 RGB565 buffer, one raw file per screen. host/render.sh builds and runs it.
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
    web4Copy(web4Store.date, "Friday 18 December");
    web4Store.battery = 82;
    web4Touch();
    web4UiBegin();
    advance(200);
    // the same check the watch's self-test makes: card art at (8,230) is the plain page colour
    const uint16_t *card = (const uint16_t *)web4Art(WEB4_ART_CARD)->data;
    if (card[230 * 240 + 8] != web4To565(8, 230, 0x16, 0x16, 0x1F)) {
        fprintf(stderr, "ART CHECK fail px=%04x\n", card[230 * 240 + 8]);
        return 1;
    }
    puts("ART CHECK ok");

    snap("home");
    web4UiShow(WEB4_SCR_NEEDS);
    snap("needs-you");
    web4UiShow(WEB4_SCR_NOW);
    snap("now");
    web4UiShow(WEB4_SCR_PROMPTS);
    snap("prompts");
    web4UiShow(WEB4_SCR_CARD, 0);
    snap("card");
    web4UiScrollCard(150);
    snap("card-scrolled");
    web4UiScrollCard(1000);
    snap("card-end");
    web4UiShow(WEB4_SCR_REPLIES, 0);
    snap("card-replies");
    web4UiShow(WEB4_SCR_CARD, 0);
    web4UiDemoUndo();
    advance(600);  // the slide back to Needs you
    snap("answer-undo");
    advance(6000);  // let it send and the "Sent" bar go, so later pictures are not under it
    web4UiShow(WEB4_SCR_CARD, 1);  // card 0 was answered and left the list: card 1 is now the payment
    snap("card-phone-only");
    web4UiShow(WEB4_SCR_PHONE);
    snap("open-on-phone");
    web4UiShow(WEB4_SCR_CARD, 101);
    snap("now-item");
    web4UiShow(WEB4_SCR_HOME);
    web4UiShow(WEB4_SCR_LISTEN);
    advance(6000);
    snap("listening");
    web4UiPressSingle();
    snap("you-said");
    web4UiPressSingle();  // back to Home, the words dropped
    web4Copy(web4Store.line.from, "Calendar");
    web4Copy(web4Store.line.text, "Team call in 10 minutes.");
    web4UiShow(WEB4_SCR_NOTICE);
    snap("notification");
    web4UiShow(WEB4_SCR_LOCKED);
    snap("locked");
    web4Store.conn = WEB4_NO_LINK;
    web4Touch();
    web4UiShow(WEB4_SCR_NOLINK);
    snap("no-connection");
    web4UiShow(WEB4_SCR_HOME);
    snap("home-no-connection");
    return 0;
}
