// The watch's screens. Layout is for 240x240; colours and type follow the Web4OS style:
// gold means "this needs you" and nothing else, red is the microphone (live talk), green is work in flight,
// violet is the prompt menu. The built-in font is ASCII plus LVGL's symbols: keep text plain.
#include <lvgl.h>
#include <stdio.h>
#include "web4_ui.h"
#include "web4_art.h"
#include "web4_logic.h"
#include "web4_batt.h"
#include "web4_sync.h"  // the two pages' counts and the pressed cards (update 20)

#define C_BG lv_color_hex(0x16161F)
#define C_SURF lv_color_hex(0x22222D)
#define C_ELEV lv_color_hex(0x2D2D3A)
#define C_TEXT lv_color_hex(0xE8E8ED)
#define C_SEC lv_color_hex(0x8B8B96)
#define C_MUT lv_color_hex(0x82828F)
#define C_GOLD lv_color_hex(0xC9A84C)
#define C_GOLDL lv_color_hex(0xE2C87A)
#define C_CYAN lv_color_hex(0x22D3EE)
#define C_GREEN lv_color_hex(0x34D399)
#define C_VIOLET lv_color_hex(0xC084FC)
#define C_RED lv_color_hex(0xEF4444)

static const uint32_t UNDO_MS = 3000;  // an answer waits this long, tap to undo, before it is sent
static const char *SEP = " " LV_SYMBOL_BULLET " ";

// ---------- state ----------
static const int TILES = WEB4_SCR_WATCH + 1;  // the screens swiped left and right
static lv_obj_t *tv, *tiles[TILES], *dots[TILES], *overlay[WEB4_SCR_COUNT], *watchText;
static Web4Screen cur = WEB4_SCR_HOME, cardBack = WEB4_SCR_NEEDS, overlayBack = WEB4_SCR_HOME;
static uint32_t seenVersion = 0xFFFFFFFF, seenLineSeq = 0;
static bool lineSeqKnown = false;
static uint32_t seenResult = 0, listsHash = 0;
static bool heldFail = false;  // a send failed while an undo bar was up: said when the bar closes

// home
static lv_obj_t *homeDot, *homeConn, *homeBatt, *homeTime, *homeDate, *homeStrip, *homeStripTxt, *homeLine;
// lists
static lv_obj_t *needsTitle, *needsList, *convTitle, *convList, *nowList, *promptList;
static lv_obj_t *asOfLbl[4];  // "as of" on Needs you, the conversation, Now, Say it
// card
static lv_obj_t *cardScroll;
static Web4Card openCard;     // a copy: the store may change while he reads
static bool openIsNow = false;
static lv_obj_t *repliesTitle, *repliesList;
static int openRow = 255;     // for VIEW: the card's place in the SYNC's cards (0-29) or 100 + its Now row
// live talk's bar, over every page (design section 4); the back buttons' words move under it while it shows
static lv_obj_t *talkBar, *talkDot, *talkText, *talkCount, *backLbl[3];
static int nBack = 0, talkDotSize = 0;
static bool lineHeld;  // a line with a buzz not yet shown (it came during a talk)
static bool talkOn() { return web4Store.talk.mode == WEB4_TALK_LIVE || web4Store.talk.mode == WEB4_TALK_AMBER; }
// notice, locked, no link
static lv_obj_t *noticeFrom, *noticeText, *noticeScroll, *lockTime, *lockDots[4], *lockHint, *nolinkText;
static char pin[5];
// update 25: "Let this phone control itself?"
static const uint32_t ASK_DEAF_MS = 1000;  // a tap meant for the page before must never land on Allow
static lv_obj_t *askDigits;
static bool askOn;         // a question waits for him
static uint32_t askAt;
static Web4Screen askBack = WEB4_SCR_HOME;
static bool askUnsent;     // an answer the question found waiting did not go: said after it
// undo bar
static lv_obj_t *toast, *toastTxt;
static lv_timer_t *toastTimer;
static bool toastUndo = false;
static struct {
    Web4ActKind kind;
    char id[sizeof(Web4Card::id)];
    char text[512];
    Web4Screen after;
} pending;

static void show(Web4Screen s, bool anim);
static void rebuild();

// ---------- small builders ----------
static lv_obj_t *plain(lv_obj_t *parent)
{
    lv_obj_t *o = lv_obj_create(parent);
    lv_obj_remove_style_all(o);
    lv_obj_remove_flag(o, LV_OBJ_FLAG_SCROLLABLE);
    return o;
}

static lv_obj_t *label(lv_obj_t *parent, const lv_font_t *font, lv_color_t color, const char *text)
{
    lv_obj_t *l = lv_label_create(parent);
    lv_obj_set_style_text_font(l, font, 0);
    lv_obj_set_style_text_color(l, color, 0);
    lv_label_set_text(l, text);
    return l;
}

static lv_obj_t *wrapLabel(lv_obj_t *parent, const lv_font_t *font, lv_color_t color, const char *text, int width)
{
    lv_obj_t *l = label(parent, font, color, text);
    lv_label_set_long_mode(l, LV_LABEL_LONG_MODE_WRAP);
    lv_obj_set_width(l, width);
    return l;
}

// A full-screen page with its cover art behind everything.
static lv_obj_t *page(lv_obj_t *parent, Web4ArtId art)
{
    lv_obj_t *p = plain(parent);
    lv_obj_set_size(p, 240, 240);
    lv_obj_set_style_bg_color(p, C_BG, 0);
    const lv_image_dsc_t *img = web4Art(art);
    // The art is opaque and covers all 240x240: no fill under it, so a slide draws each pixel once, not twice.
    if (!img) lv_obj_set_style_bg_opa(p, LV_OPA_COVER, 0);
    if (img) {
        lv_obj_t *i = lv_image_create(p);
        lv_image_set_src(i, img);
        lv_obj_set_pos(i, 0, 0);
        lv_obj_remove_flag(i, LV_OBJ_FLAG_CLICKABLE);
    }
    return p;
}

static lv_obj_t *smallTitle(lv_obj_t *parent, const char *text)
{
    lv_obj_t *l = label(parent, &lv_font_montserrat_12, C_MUT, text);
    lv_obj_set_style_text_letter_space(l, 1, 0);
    lv_obj_set_pos(l, 16, 12);
    return l;
}

// A list that scrolls up and down under a title; sideways swipes pass to the screens.
static lv_obj_t *list(lv_obj_t *parent, int y, int h)
{
    lv_obj_t *l = plain(parent);
    lv_obj_add_flag(l, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(l, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(l, LV_SCROLLBAR_MODE_OFF);
    lv_obj_set_pos(l, 10, y);
    lv_obj_set_size(l, 220, h);
    lv_obj_set_flex_flow(l, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_style_pad_row(l, 8, 0);
    lv_obj_set_style_pad_bottom(l, 14, 0);
    return l;
}

// A flat card on the art: readable at any spot of the background.
static lv_obj_t *chip(lv_obj_t *parent, lv_color_t edge, bool edged)
{
    lv_obj_t *c = plain(parent);
    lv_obj_set_width(c, lv_pct(100));
    lv_obj_set_height(c, LV_SIZE_CONTENT);
    lv_obj_set_style_bg_color(c, C_SURF, 0);
    lv_obj_set_style_bg_opa(c, LV_OPA_90, 0);
    lv_obj_set_style_radius(c, 10, 0);
    lv_obj_set_style_border_color(c, lv_color_white(), 0);
    lv_obj_set_style_border_opa(c, LV_OPA_10, 0);
    lv_obj_set_style_border_width(c, 1, 0);
    if (edged) {
        lv_obj_set_style_border_color(c, edge, 0);
        lv_obj_set_style_border_opa(c, LV_OPA_COVER, 0);
        lv_obj_set_style_border_width(c, 3, 0);
        lv_obj_set_style_border_side(c, LV_BORDER_SIDE_LEFT, 0);
    }
    lv_obj_set_style_pad_all(c, 10, 0);
    lv_obj_set_style_pad_left(c, edged ? 12 : 10, 0);
    lv_obj_set_flex_flow(c, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_style_pad_row(c, 3, 0);
    lv_obj_add_flag(c, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_set_style_bg_color(c, C_ELEV, LV_STATE_PRESSED);
    return c;
}

static lv_obj_t *button(lv_obj_t *parent, const char *text, bool gold, lv_event_cb_t cb, void *ud)
{
    lv_obj_t *b = plain(parent);
    lv_obj_set_height(b, 44);
    lv_obj_set_style_radius(b, 10, 0);
    lv_obj_set_style_bg_opa(b, LV_OPA_COVER, 0);
    if (gold) {
        lv_obj_set_style_bg_color(b, C_GOLD, 0);
        lv_obj_set_style_bg_grad_color(b, C_GOLDL, 0);
        lv_obj_set_style_bg_grad_dir(b, LV_GRAD_DIR_HOR, 0);
    } else {
        lv_obj_set_style_bg_color(b, C_ELEV, 0);
    }
    lv_obj_set_style_bg_color(b, lv_color_hex(0x3A3A48), LV_STATE_PRESSED);
    lv_obj_add_flag(b, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_t *l = label(b, &lv_font_montserrat_16, gold ? C_BG : C_TEXT, text);
    lv_obj_center(l);
    if (cb) lv_obj_add_event_cb(b, cb, LV_EVENT_CLICKED, ud);
    return b;
}

// Two buttons side by side, filling the width of their parent.
static lv_obj_t *buttonRow(lv_obj_t *parent)
{
    lv_obj_t *r = plain(parent);
    lv_obj_set_size(r, lv_pct(100), 44);
    lv_obj_set_flex_flow(r, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(r, 8, 0);
    return r;
}

// A flat card for text that would otherwise sit on the art's lines.
static lv_obj_t *flat(lv_obj_t *parent, int y)
{
    lv_obj_t *c = plain(parent);
    lv_obj_set_pos(c, 16, y);
    lv_obj_set_size(c, 208, LV_SIZE_CONTENT);
    lv_obj_set_style_bg_color(c, C_SURF, 0);
    lv_obj_set_style_bg_opa(c, LV_OPA_90, 0);
    lv_obj_set_style_radius(c, 10, 0);
    lv_obj_set_style_pad_all(c, 12, 0);
    lv_obj_set_flex_flow(c, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(c, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_row(c, 6, 0);
    return c;
}

static lv_obj_t *backButton(lv_obj_t *parent, lv_event_cb_t cb)
{
    lv_obj_t *b = plain(parent);
    lv_obj_set_pos(b, 4, 0);
    lv_obj_set_size(b, 96, 40);  // bigger than it looks: a thumb, not a pointer
    lv_obj_set_ext_click_area(b, 2);  // 44 px tall to the touch
    lv_obj_add_flag(b, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_t *l = label(b, &lv_font_montserrat_14, C_SEC, LV_SYMBOL_LEFT "  Back");
    lv_obj_align(l, LV_ALIGN_LEFT_MID, 10, 0);
    if (nBack < 3) backLbl[nBack++] = l;
    lv_obj_add_event_cb(b, cb, LV_EVENT_CLICKED, NULL);
    return b;
}

static void setText(lv_obj_t *l, const char *t) { lv_label_set_text(l, t); }

// ---------- undo bar ----------
static void toastHide(lv_timer_t *)
{
    lv_obj_add_flag(toast, LV_OBJ_FLAG_HIDDEN);
    toastUndo = false;
}

static void toastInfo(const char *text)
{
    toastUndo = false;
    setText(toastTxt, text);
    lv_obj_set_style_border_color(toast, C_ELEV, 0);
    lv_obj_remove_flag(toast, LV_OBJ_FLAG_HIDDEN);
    lv_timer_set_cb(toastTimer, toastHide);
    lv_timer_set_period(toastTimer, 1500);
    lv_timer_reset(toastTimer);
    lv_timer_resume(toastTimer);
}

// Waits for the phone's answer: "Sent" or "Not sent" replaces it (the backend always gives one, 10 s at most).
static void toastWait(const char *text)
{
    toastInfo(text);
    lv_timer_set_period(toastTimer, 15000);
    lv_timer_reset(toastTimer);
}

// Sends the held action now; false (nothing sent) when there is no link.
static bool commitNow()
{
    lv_timer_pause(toastTimer);
    lv_obj_add_flag(toast, LV_OBJ_FLAG_HIDDEN);
    toastUndo = false;
    if (web4Store.conn != WEB4_LINKED) return false;
    Web4Action a = {pending.kind, pending.id, pending.text};
    web4Emit(a);
    return true;
}

static void commitPending(lv_timer_t *)
{
    if (!commitNow()) {  // never pretend it went: say so, send nothing
        if (pending.kind == WEB4_ACT_CARD_ANSWER) web4UnhideNow(pending.id);
        heldFail = false;
        overlayBack = WEB4_SCR_HOME;
        show(WEB4_SCR_NOLINK, true);
        return;
    }
    if (heldFail) {
        heldFail = false;
        toastInfo("Earlier one not sent");
    } else {
        toastWait("Sending...");  // "Sent" only when the phone says it arrived
    }
}

// Hold an action for UNDO_MS with "<what>. Tap to undo." then send it.
static void sendWithUndo(Web4ActKind kind, const char *id, const char *text, const char *what, Web4Screen after)
{
    if (toastUndo && !commitNow()) {  // a second send inside the undo window: the first goes now, or visibly not at all
        heldFail = false;
        toastInfo("Not sent");
        return;
    }
    pending.kind = kind;
    web4Copy(pending.id, id);
    web4Copy(pending.text, text);
    pending.after = after;
    if (kind == WEB4_ACT_CARD_ANSWER) web4HideNow(id);  // update 20: off the screen at once; back only if it does not go
    char t[64];
    snprintf(t, sizeof(t), "%s. Tap to undo.", what);
    setText(toastTxt, t);
    toastUndo = true;
    lv_obj_set_style_border_color(toast, C_GOLD, 0);
    lv_obj_remove_flag(toast, LV_OBJ_FLAG_HIDDEN);
    lv_timer_set_cb(toastTimer, commitPending);
    lv_timer_set_period(toastTimer, UNDO_MS);
    lv_timer_reset(toastTimer);
    lv_timer_resume(toastTimer);
    show(after, true);
}

static void onToast(lv_event_t *)
{
    if (!toastUndo) return;
    lv_timer_pause(toastTimer);
    if (pending.kind == WEB4_ACT_CARD_ANSWER) web4UnhideNow(pending.id);  // undone: the card is back
    toastInfo(heldFail ? "Not sent, nor the earlier one" : "Not sent");
    heldFail = false;
}

// ---------- navigation ----------
static void hideOverlays()
{
    for (int i = WEB4_SCR_CARD; i < WEB4_SCR_COUNT; i++)
        if (overlay[i]) lv_obj_add_flag(overlay[i], LV_OBJ_FLAG_HIDDEN);
}

static const char *const NAMES[WEB4_SCR_COUNT] = {"home", "needs", "conv", "now", "prompts", "watch", "card", "replies",
                                                  "notice", "locked", "phone", "nolink", "ask"};
// VIEW's page numbers on the wire (PIPE.md): the five of update 19 kept, the conversation 7, the rest 8 and up ("Other")
static const uint8_t WIRE[WEB4_SCR_COUNT] = {0, 1, 7, 2, 3, 4, 5, 6, 8, 9, 10, 11, 12};
const char *web4UiName(Web4Screen s) { return s >= 0 && s < WEB4_SCR_COUNT ? NAMES[s] : "?"; }

static void setCur(Web4Screen s)  // one serial line per page change (asked for after v0)
{
    if (s == cur) return;
    cur = s;
    char t[40];
    snprintf(t, sizeof(t), "EVENT page %s", NAMES[s]);
    web4HwLog(t);
}

static void show(Web4Screen s, bool anim)
{
    if (cur == WEB4_SCR_ASK && s != WEB4_SCR_ASK) {
        seenVersion = web4Store.version - 1;  // a line that waited behind the question shows on the next loop
        if (askOn) {  // whatever takes him off the question is a no
            askOn = false;
            web4HwKeyPress(false);
        }
    }
    hideOverlays();
    if (s < WEB4_SCR_CARD) {
        lv_tileview_set_tile_by_index(tv, s, 0, anim ? LV_ANIM_ON : LV_ANIM_OFF);
    } else {
        lv_obj_remove_flag(overlay[s], LV_OBJ_FLAG_HIDDEN);
        lv_obj_move_foreground(overlay[s]);
    }
    setCur(s);
}

static Web4Screen tileNow()
{
    lv_obj_t *t = lv_tileview_get_tile_active(tv);
    for (int i = 0; i < TILES; i++)
        if (tiles[i] == t) return (Web4Screen)i;
    return WEB4_SCR_HOME;
}

static void onTileChanged(lv_event_t *)
{
    Web4Screen t = tileNow();
    for (int i = 0; i < TILES; i++) lv_obj_set_style_bg_color(dots[i], i == t ? C_GOLDL : lv_color_hex(0x4A4A55), 0);
    if (cur < WEB4_SCR_CARD) setCur(t);
}

static void goTile(lv_event_t *e) { show((Web4Screen)(intptr_t)lv_event_get_user_data(e), true); }
static void goBackOverlay(lv_event_t *) { show(overlayBack, true); }

// ---------- update 25: an app asks to control the phone ----------
static void askShow()
{
    askBack = cur;
    // No bar may lie over the two buttons: an answer waiting in it goes now, and what comes of it is said after the question
    if (toastUndo) {
        if (!commitNow()) {
            if (pending.kind == WEB4_ACT_CARD_ANSWER) web4UnhideNow(pending.id);
            heldFail = true;
        }
        askUnsent = askUnsent || heldFail;
        heldFail = false;
    }
    toastHide(NULL);
    askAt = lv_tick_get();
    show(WEB4_SCR_ASK, false);
}

static void onAskAllow(lv_event_t *)
{
    if (!askOn || lv_tick_elaps(askAt) < ASK_DEAF_MS) return;
    askOn = false;
    bool kept = web4HwKeyPress(true);
    show(askBack, false);
    toastInfo(kept ? "Allowed" : "Could not be saved. Try again.");
}

void web4UiAsk(bool on, uint32_t number)
{
    bool was = askOn;
    askOn = on;
    char t[8] = "";
    if (on) web4KeyDigits(t, number);
    setText(askDigits, t);
    if (on && cur != WEB4_SCR_LOCKED) askShow();
    if (was && !on && cur == WEB4_SCR_ASK) show(askBack, false);
}

// ---------- the full card ----------
// The choice goes back as the door wants it (watch_card_answer): "yes", "no", or the option's number.
// user data: 1 yes, 2 no, 11..13 option 1..3.
static void onAnswer(lv_event_t *e)
{
    if (openIsNow || web4CardPhoneOnly(openCard) || !openCard.id[0]) return;  // only what the door allows
    int c = (int)(intptr_t)lv_event_get_user_data(e);
    const char *words = c == 1 ? openCard.yes : c == 2 ? openCard.no : c >= 11 && c < 11 + openCard.nOptions ? openCard.options[c - 11] : "";
    if (!words[0]) return;
    char choice[4], what[48];
    if (c <= 2) snprintf(choice, sizeof(choice), "%s", c == 1 ? "yes" : "no");
    else snprintf(choice, sizeof(choice), "%d", c - 10);
    if (c == 1 && !strcmp(words, "Approve")) snprintf(what, sizeof(what), "Approved");
    else if (c == 2 && !strcmp(words, "Decline")) snprintf(what, sizeof(what), "Declined");
    else snprintf(what, sizeof(what), "\"%s\"", words);
    sendWithUndo(WEB4_ACT_CARD_ANSWER, openCard.id, choice, what, cardBack);
}

// A full-width button whose words may wrap (the door's button words run to 40 characters, options to 60).
static lv_obj_t *wideButton(lv_obj_t *parent, const char *text, bool gold, int choice)
{
    lv_obj_t *b = button(parent, text, gold, onAnswer, (void *)(intptr_t)choice);
    lv_obj_set_width(b, 206);
    lv_obj_set_height(b, LV_SIZE_CONTENT);
    lv_obj_set_style_min_height(b, 44, 0);
    lv_obj_set_style_pad_ver(b, 10, 0);
    lv_obj_set_flex_flow(b, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(b, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_t *l = lv_obj_get_child(b, 0);
    lv_label_set_long_mode(l, LV_LABEL_LONG_MODE_WRAP);
    lv_obj_set_width(l, 186);
    lv_obj_set_style_text_align(l, LV_TEXT_ALIGN_CENTER, 0);
    if (!gold) {
        lv_obj_set_style_border_color(b, C_GOLD, 0);
        lv_obj_set_style_border_width(b, 1, 0);
    }
    return b;
}

static void onOpenOnPhone(lv_event_t *)
{
    if (web4Store.conn != WEB4_LINKED) {
        overlayBack = WEB4_SCR_CARD;
        show(WEB4_SCR_NOLINK, true);
        return;
    }
    if (toastUndo && !commitNow()) {
        heldFail = false;
        toastInfo("Not sent");
        return;
    }
    Web4Action a = {WEB4_ACT_CARD_PHONE, openCard.id, ""};
    web4Emit(a);
    toastWait("Sending...");  // the Open on phone screen comes only when the phone says it has the card
}

static void onReplies(lv_event_t *) { web4UiShow(WEB4_SCR_REPLIES); }
static void cardBackCb(lv_event_t *) { show(cardBack, true); }

static void fillCard()
{
    lv_obj_clean(cardScroll);
    lv_obj_scroll_to_y(cardScroll, 0, LV_ANIM_OFF);
    lv_obj_t *t = wrapLabel(cardScroll, &lv_font_montserrat_18, C_TEXT, openCard.title, 206);
    lv_obj_set_style_text_line_space(t, 2, 0);
    char meta[64];
    snprintf(meta, sizeof(meta), "%s%s%s", openCard.who, openCard.when[0] ? SEP : "", openCard.when);
    label(cardScroll, &lv_font_montserrat_12, openIsNow ? C_GREEN : C_MUT, meta);
    lv_obj_t *b = wrapLabel(cardScroll, &lv_font_montserrat_14, C_TEXT, openCard.body, 206);
    lv_obj_set_style_text_line_space(b, 3, 0);
    lv_obj_set_style_pad_top(b, 6, 0);
    if (openCard.more) wrapLabel(cardScroll, &lv_font_montserrat_14, C_SEC, "The rest is on your phone.", 206);
    if (openIsNow) return;
    if (!openCard.id[0]) {  // the door gave no usable handle: nothing can be sent about it
        wrapLabel(cardScroll, &lv_font_montserrat_12, C_MUT, "Answer it on your phone.", 206);
        return;
    }
    if (web4CardPhoneOnly(openCard)) {  // the door's "phone": one button and no other
        lv_obj_t *n = wrapLabel(cardScroll, &lv_font_montserrat_12, C_MUT, "Answer it on your phone.", 206);
        lv_obj_set_style_pad_top(n, 6, 0);
        lv_obj_t *p = button(cardScroll, "Open on phone", true, onOpenOnPhone, NULL);
        lv_obj_set_width(p, 206);
        return;
    }
    if (openCard.nOptions) {
        for (int i = 0; i < openCard.nOptions; i++) wideButton(cardScroll, openCard.options[i], false, 11 + i);
    } else if (openCard.yes[0] && strlen(openCard.yes) <= 9 && strlen(openCard.no) <= 9) {  // short words: side by side
        lv_obj_t *row = buttonRow(cardScroll);
        lv_obj_set_width(row, 206);
        if (openCard.no[0]) lv_obj_set_flex_grow(button(row, openCard.no, false, onAnswer, (void *)2), 1);
        lv_obj_set_flex_grow(button(row, openCard.yes, true, onAnswer, (void *)1), 1);
    } else if (openCard.yes[0]) {
        wideButton(cardScroll, openCard.yes, true, 1);
        if (openCard.no[0]) wideButton(cardScroll, openCard.no, false, 2);
    } else if (openCard.conv) {  // what he said: nothing to answer
        wrapLabel(cardScroll, &lv_font_montserrat_12, C_MUT, "Press the button twice to say more.", 206);
    } else {
        // v1d read, should 5: true now. Live talk sends his words to the team with this card as what he is looking at.
        wrapLabel(cardScroll, &lv_font_montserrat_12, C_MUT, "Press the button twice and say your answer: your team gets it with this card.", 206);
    }
    if (openCard.replies[0][0]) {
        lv_obj_t *r = button(cardScroll, "Reply", false, onReplies, NULL);
        lv_obj_set_width(r, 206);
    }
}

static void onCardTap(lv_event_t *e)
{
    web4UiShow(WEB4_SCR_CARD, (int)(intptr_t)lv_event_get_user_data(e));
}

// ---------- prompts and replies ----------
static void onPrompt(lv_event_t *e)
{
    int i = (int)(intptr_t)lv_event_get_user_data(e);
    if (i < 0 || i >= web4Store.nPrompts) return;
    sendWithUndo(WEB4_ACT_PROMPT, "", web4Store.prompts[i].text, "Sending", WEB4_SCR_PROMPTS);
}

static void onReply(lv_event_t *e)
{
    int i = (int)(intptr_t)lv_event_get_user_data(e);
    if (i < 0 || i >= WEB4_MAX_REPLIES || openIsNow || web4CardPhoneOnly(openCard)) return;
    sendWithUndo(WEB4_ACT_SAY, openCard.id, openCard.replies[i], "Sending", WEB4_SCR_NEEDS);
}

static void promptChip(lv_obj_t *parent, const char *text, const char *hint, lv_event_cb_t cb, int i)
{
    lv_obj_t *c = chip(parent, C_VIOLET, true);
    wrapLabel(c, &lv_font_montserrat_16, C_TEXT, text, 190);
    if (hint && hint[0]) label(c, &lv_font_montserrat_12, C_MUT, hint);
    lv_obj_add_event_cb(c, cb, LV_EVENT_CLICKED, (void *)(intptr_t)i);
}

static void orSpeak(lv_obj_t *parent)
{
    lv_obj_t *l = wrapLabel(parent, &lv_font_montserrat_12, C_MUT, "or press the button twice and say it", 220);
    lv_obj_set_style_text_align(l, LV_TEXT_ALIGN_CENTER, 0);
}

static void fillReplies()
{
    lv_obj_clean(repliesList);
    lv_obj_t *head = label(repliesList, &lv_font_montserrat_14, C_SEC, openCard.title);
    lv_label_set_long_mode(head, LV_LABEL_LONG_MODE_DOTS);
    lv_obj_set_size(head, 220, 18);
    for (int i = 0; i < WEB4_MAX_REPLIES; i++)
        if (openCard.replies[i][0]) promptChip(repliesList, openCard.replies[i], "", onReply, i);
    orSpeak(repliesList);
}

// ---------- live talk's bar ----------
// Drawn from web4Store.talk (web4_talk.cpp). It takes no taps: they fall to the page under it, which keeps working.
static void fillTalkBar()
{
    const Web4TalkBar &t = web4Store.talk;
    if (t.mode == WEB4_TALK_OFF) {
        lv_obj_add_flag(talkBar, LV_OBJ_FLAG_HIDDEN);
    } else {
        bool stopped = t.mode == WEB4_TALK_STOPPED;
        lv_color_t edge = stopped ? C_RED : t.mode == WEB4_TALK_AMBER ? C_GOLDL : C_GREEN;
        lv_obj_set_style_bg_color(talkBar, stopped ? lv_color_hex(0x3A1418) : lv_color_hex(0x0E0E15), 0);
        lv_obj_set_style_border_color(talkBar, edge, 0);
        lv_obj_set_style_text_color(talkText, stopped ? C_TEXT : t.mode == WEB4_TALK_AMBER ? C_GOLDL : C_TEXT, 0);
        // stopped: the whole line, wrapped; live: one line beside the dot and the count; amber wraps a long line (update
        // 20: "Holding: phone out of reach. 12 s held" must be read whole)
        bool wrap = stopped || (t.mode == WEB4_TALK_AMBER && strlen(t.text) > 22);
        lv_label_set_long_mode(talkText, wrap ? LV_LABEL_LONG_MODE_WRAP : LV_LABEL_LONG_MODE_CLIP);
        lv_obj_set_width(talkText, stopped ? 224 : 150);
        lv_obj_set_pos(talkText, stopped ? 8 : 26, 4);
        lv_obj_set_height(talkText, wrap ? LV_SIZE_CONTENT : 15);
        setText(talkText, t.text);
        char c[24];
        // taken counts only on the live road; on the fallback road (taken 0) the phone confirms "sent", never "taken"
        if (t.taken) snprintf(c, sizeof(c), "%u " LV_SYMBOL_OK, (unsigned)t.taken);
        else if (t.sent) snprintf(c, sizeof(c), "sent %u", (unsigned)t.sent);
        else snprintf(c, sizeof(c), "%u", (unsigned)t.heard);
        setText(talkCount, c);
        lv_obj_set_style_text_color(talkCount, t.taken && t.taken == t.heard && t.sent == t.heard ? C_GREEN : C_SEC, 0);
        if (stopped) {
            lv_obj_add_flag(talkDot, LV_OBJ_FLAG_HIDDEN);
            lv_obj_add_flag(talkCount, LV_OBJ_FLAG_HIDDEN);
        } else {
            lv_obj_remove_flag(talkDot, LV_OBJ_FLAG_HIDDEN);
            lv_obj_remove_flag(talkCount, LV_OBJ_FLAG_HIDDEN);
        }
        lv_obj_remove_flag(talkBar, LV_OBJ_FLAG_HIDDEN);
        lv_obj_move_foreground(talkBar);
    }
    for (int i = 0; i < nBack; i++) lv_obj_align(backLbl[i], LV_ALIGN_LEFT_MID, 10, t.mode == WEB4_TALK_OFF ? 0 : 10);
}

void web4UiTalkLevel()
{
    int sz = 6 + web4Store.talk.level / 12;  // 6 to 14 px: the dot swells with his voice
    if (sz == talkDotSize) return;
    talkDotSize = sz;
    lv_obj_set_size(talkDot, sz, sz);
    lv_obj_set_pos(talkDot, 13 - sz / 2, 11 - sz / 2);
}

static void buildTalkBar()
{
    talkBar = plain(lv_layer_top());
    lv_obj_remove_flag(talkBar, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_set_pos(talkBar, 0, 0);
    lv_obj_set_width(talkBar, 240);
    lv_obj_set_height(talkBar, LV_SIZE_CONTENT);
    lv_obj_set_style_min_height(talkBar, 22, 0);
    lv_obj_set_style_pad_bottom(talkBar, 4, 0);
    lv_obj_set_style_bg_opa(talkBar, LV_OPA_COVER, 0);
    lv_obj_set_style_border_side(talkBar, LV_BORDER_SIDE_BOTTOM, 0);
    lv_obj_set_style_border_width(talkBar, 2, 0);
    talkDot = plain(talkBar);
    lv_obj_remove_flag(talkDot, LV_OBJ_FLAG_CLICKABLE);  // the bar takes no taps: they fall to the Back button under it
    lv_obj_set_style_radius(talkDot, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_bg_color(talkDot, C_RED, 0);
    lv_obj_set_style_bg_opa(talkDot, LV_OPA_COVER, 0);
    talkText = label(talkBar, &lv_font_montserrat_12, C_TEXT, "");
    talkCount = label(talkBar, &lv_font_montserrat_12, C_SEC, "");
    lv_obj_align(talkCount, LV_ALIGN_TOP_RIGHT, -8, 4);
    web4UiTalkLevel();
    lv_obj_add_flag(talkBar, LV_OBJ_FLAG_HIDDEN);
}

// ---------- locked ----------
static void showPin()
{
    size_t n = strlen(pin);
    for (int i = 0; i < 4; i++) {
        lv_obj_set_style_bg_opa(lockDots[i], (size_t)i < n ? LV_OPA_COVER : LV_OPA_TRANSP, 0);
        lv_obj_set_style_border_color(lockDots[i], (size_t)i < n ? C_GOLDL : lv_color_hex(0x55555F), 0);
    }
}

static void onKey(lv_event_t *e)
{
    lv_obj_t *m = (lv_obj_t *)lv_event_get_target(e);
    const char *k = lv_buttonmatrix_get_button_text(m, lv_buttonmatrix_get_selected_button(m));
    if (!k) return;
    size_t n = strlen(pin);
    if (strcmp(k, LV_SYMBOL_BACKSPACE) == 0) {
        if (n) pin[n - 1] = 0;
    } else if (k[0] >= '0' && k[0] <= '9' && n < 4) {
        pin[n] = k[0];
        pin[n + 1] = 0;
    }
    showPin();
    if (strlen(pin) == 4) {
        // shortcut: no code is stored on the watch yet, so only the demo unlocks (any 4 digits); the stored code
        // and a limit on wrong tries come with pairing.
        bool ok = web4Store.demo;
        pin[0] = 0;
        showPin();
        if (ok) show(WEB4_SCR_HOME, false);
        if (ok && askOn) askShow();
        if (!ok) setText(lockHint, "Wrong code");
    }
}

// ---------- a notification ----------
static void fillNotice()
{
    char from[32];
    snprintf(from, sizeof(from), "%s", web4Store.line.from);
    for (char *p = from; *p; p++)
        if (*p >= 'a' && *p <= 'z') *p -= 32;
    setText(noticeFrom, from);
    setText(noticeText, web4Store.line.text);
    lv_obj_scroll_to_y(noticeScroll, 0, LV_ANIM_OFF);
}

// ---------- building the screens ----------
static void buildHome(lv_obj_t *t)
{
    homeDot = label(t, &lv_font_montserrat_14, C_GREEN, LV_SYMBOL_BULLET);
    lv_obj_set_pos(homeDot, 16, 9);
    homeConn = label(t, &lv_font_montserrat_12, C_SEC, "");
    lv_obj_set_pos(homeConn, 28, 10);
    homeBatt = label(t, &lv_font_montserrat_12, C_SEC, "");
    lv_obj_align(homeBatt, LV_ALIGN_TOP_RIGHT, -16, 10);
    // Home B (19 Dec): room above the clock for the stacked logo in the art. Montserrat 48's line is 52 px with the
    // baseline 9 px up from its bottom, so a top of 71 puts the digits' baseline at 114; 12 px: top 122, baseline 134.
    homeTime = label(t, &lv_font_montserrat_48, C_TEXT, "");
    lv_obj_align(homeTime, LV_ALIGN_TOP_MID, 0, 71);
    homeDate = label(t, &lv_font_montserrat_12, C_SEC, "");
    lv_obj_align(homeDate, LV_ALIGN_TOP_MID, 0, 122);
    homeStrip = plain(t);
    lv_obj_set_pos(homeStrip, 14, 146);
    lv_obj_set_size(homeStrip, 212, 42);
    lv_obj_set_style_radius(homeStrip, 10, 0);
    lv_obj_set_style_border_width(homeStrip, 1, 0);
    lv_obj_set_style_bg_opa(homeStrip, LV_OPA_COVER, 0);
    lv_obj_add_flag(homeStrip, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(homeStrip, goTile, LV_EVENT_CLICKED, (void *)(intptr_t)WEB4_SCR_NEEDS);
    homeStripTxt = label(homeStrip, &lv_font_montserrat_16, C_GOLDL, "");
    lv_obj_align(homeStripTxt, LV_ALIGN_LEFT_MID, 12, 0);
    lv_obj_t *arrow = label(homeStrip, &lv_font_montserrat_14, C_GOLDL, LV_SYMBOL_RIGHT);
    lv_obj_align(arrow, LV_ALIGN_RIGHT_MID, -12, 0);
    homeLine = label(t, &lv_font_montserrat_14, C_SEC, "");
    lv_obj_set_width(homeLine, 212);
    lv_obj_set_style_text_align(homeLine, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_pos(homeLine, 14, 198);  // to y 218: 8 px clear of the page dots (226)
    lv_obj_add_flag(homeLine, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_set_height(homeLine, 20);
    lv_obj_set_ext_click_area(homeLine, 12);  // 44 px to the touch
    lv_obj_add_event_cb(homeLine, goTile, LV_EVENT_CLICKED, (void *)(intptr_t)WEB4_SCR_NOW);
}

static lv_obj_t *buildOverlay(lv_obj_t *scr, Web4Screen s, Web4ArtId art)
{
    lv_obj_t *o = page(scr, art);
    lv_obj_add_flag(o, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(o, LV_OBJ_FLAG_CLICKABLE);  // taps never fall through to the screen below
    overlay[s] = o;
    return o;
}

static void buildOverlays(lv_obj_t *scr)
{
    // the full card
    lv_obj_t *o = buildOverlay(scr, WEB4_SCR_CARD, WEB4_ART_CARD);
    backButton(o, cardBackCb);
    cardScroll = plain(o);
    lv_obj_add_flag(cardScroll, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(cardScroll, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(cardScroll, LV_SCROLLBAR_MODE_ACTIVE);
    lv_obj_set_pos(cardScroll, 0, 36);
    lv_obj_set_size(cardScroll, 240, 204);
    lv_obj_set_style_pad_left(cardScroll, 18, 0);
    lv_obj_set_style_pad_right(cardScroll, 12, 0);
    lv_obj_set_style_pad_bottom(cardScroll, 18, 0);
    lv_obj_set_flex_flow(cardScroll, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_style_pad_row(cardScroll, 8, 0);
    lv_obj_set_style_bg_color(cardScroll, C_GOLD, LV_PART_SCROLLBAR);
    lv_obj_set_style_width(cardScroll, 3, LV_PART_SCROLLBAR);

    // replies
    o = buildOverlay(scr, WEB4_SCR_REPLIES, WEB4_ART_PROMPTS);
    backButton(o, [](lv_event_t *) { show(WEB4_SCR_CARD, true); });
    repliesTitle = label(o, &lv_font_montserrat_12, C_MUT, "REPLY");
    lv_obj_set_style_text_letter_space(repliesTitle, 1, 0);
    lv_obj_align(repliesTitle, LV_ALIGN_TOP_RIGHT, -16, 12);
    repliesList = list(o, 38, 202);

    // a notification
    o = buildOverlay(scr, WEB4_SCR_NOTICE, WEB4_ART_CARD);
    noticeFrom = smallTitle(o, "");
    noticeScroll = plain(o);  // the CEO's line runs to 400 characters: it scrolls above OK
    lv_obj_add_flag(noticeScroll, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(noticeScroll, LV_DIR_VER);
    lv_obj_set_pos(noticeScroll, 16, 40);
    lv_obj_set_size(noticeScroll, 212, 138);
    noticeText = wrapLabel(noticeScroll, &lv_font_montserrat_18, C_TEXT, "", 206);
    lv_obj_set_style_text_line_space(noticeText, 3, 0);
    lv_obj_t *ok = button(o, "OK", false, goBackOverlay, NULL);
    lv_obj_set_size(ok, 208, 44);
    lv_obj_set_pos(ok, 16, 184);
    lv_obj_t *l;

    // locked
    o = buildOverlay(scr, WEB4_SCR_LOCKED, WEB4_ART_LOCKED);
    lockTime = label(o, &lv_font_montserrat_20, C_TEXT, "");
    lv_obj_align(lockTime, LV_ALIGN_TOP_MID, 0, 8);
    lockHint = label(o, &lv_font_montserrat_12, C_SEC, "");
    lv_obj_align(lockHint, LV_ALIGN_TOP_MID, 0, 34);
    lv_obj_t *pd = plain(o);
    lv_obj_set_size(pd, 240, 14);
    lv_obj_set_pos(pd, 0, 54);
    lv_obj_set_flex_flow(pd, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(pd, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(pd, 12, 0);
    for (int i = 0; i < 4; i++) {
        lockDots[i] = plain(pd);
        lv_obj_set_size(lockDots[i], 12, 12);
        lv_obj_set_style_radius(lockDots[i], LV_RADIUS_CIRCLE, 0);
        lv_obj_set_style_border_width(lockDots[i], 2, 0);
        lv_obj_set_style_bg_color(lockDots[i], C_GOLDL, 0);
    }
    static const char *const KEYS[] = {"1", "2", "3", "\n", "4", "5", "6", "\n", "7", "8", "9", "\n", " ", "0", LV_SYMBOL_BACKSPACE, ""};
    lv_obj_t *pad = lv_buttonmatrix_create(o);
    lv_buttonmatrix_set_map(pad, KEYS);
    lv_buttonmatrix_set_button_ctrl(pad, 9, LV_BUTTONMATRIX_CTRL_DISABLED);
    lv_obj_set_size(pad, 216, 162);
    lv_obj_set_pos(pad, 12, 76);
    lv_obj_set_style_bg_opa(pad, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(pad, 0, 0);
    lv_obj_set_style_pad_all(pad, 0, 0);
    lv_obj_set_style_pad_gap(pad, 6, 0);
    lv_obj_set_style_bg_color(pad, C_ELEV, LV_PART_ITEMS);
    lv_obj_set_style_bg_opa(pad, LV_OPA_80, LV_PART_ITEMS);
    lv_obj_set_style_bg_opa(pad, LV_OPA_TRANSP, LV_PART_ITEMS | LV_STATE_DISABLED);
    lv_obj_set_style_shadow_width(pad, 0, LV_PART_ITEMS);
    lv_obj_set_style_radius(pad, 10, LV_PART_ITEMS);
    lv_obj_set_style_text_color(pad, C_TEXT, LV_PART_ITEMS);
    lv_obj_set_style_text_font(pad, &lv_font_montserrat_20, LV_PART_ITEMS);
    lv_obj_add_event_cb(pad, onKey, LV_EVENT_VALUE_CHANGED, NULL);

    // open on phone
    o = buildOverlay(scr, WEB4_SCR_PHONE, WEB4_ART_PHONE);
    backButton(o, goBackOverlay);
    lv_obj_t *fc = flat(o, 44);
    label(fc, &lv_font_montserrat_18, C_TEXT, "Open on your phone");  // one line, so the text clears OK
    l = wrapLabel(fc, &lv_font_montserrat_14, C_SEC,
                  "The card is on your phone now. Money and anything that cannot be undone are answered there.", 184);
    lv_obj_set_style_text_align(l, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_style_text_line_space(l, 3, 0);
    ok = button(o, "OK", false, goBackOverlay, NULL);
    lv_obj_set_size(ok, 208, 44);
    lv_obj_set_pos(ok, 16, 184);

    // no connection
    o = buildOverlay(scr, WEB4_SCR_NOLINK, WEB4_ART_LOCKED);
    fc = flat(o, 30);
    label(fc, &lv_font_montserrat_28, C_RED, LV_SYMBOL_WARNING);
    label(fc, &lv_font_montserrat_20, C_TEXT, "No connection");
    nolinkText = wrapLabel(fc, &lv_font_montserrat_14, C_SEC, "", 184);
    lv_obj_set_style_text_align(nolinkText, LV_TEXT_ALIGN_CENTER, 0);
    ok = button(o, "OK", false, goBackOverlay, NULL);
    lv_obj_set_size(ok, 208, 44);
    lv_obj_set_pos(ok, 16, 184);

    // update 25: an app asks to control the phone. Clear of the talk bar at two lines (40 px); its digits as big as the clock.
    o = buildOverlay(scr, WEB4_SCR_ASK, WEB4_ART_LOCKED);
    l = wrapLabel(o, &lv_font_montserrat_18, C_TEXT, "Let this phone\ncontrol itself?", 220);
    lv_obj_set_style_text_align(l, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_pos(l, 10, 42);
    askDigits = label(o, &lv_font_montserrat_48, C_GOLDL, "");
    lv_obj_align(askDigits, LV_ALIGN_TOP_MID, 0, 85);
    l = wrapLabel(o, &lv_font_montserrat_14, C_TEXT, "Allow only if your phone\nshows this same number.", 220);
    lv_obj_set_style_text_align(l, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_pos(l, 10, 140);
    lv_obj_t *row = buttonRow(o);
    lv_obj_set_width(row, 208);
    lv_obj_set_pos(row, 16, 184);
    lv_obj_set_flex_grow(button(row, "No", true, [](lv_event_t *) { show(askBack, false); }, NULL), 1);  // gold: the safe one
    lv_obj_set_flex_grow(button(row, "Allow", false, onAskAllow, NULL), 1);
}

void web4UiBegin()
{
    lv_obj_t *scr = lv_screen_active();
    lv_obj_set_style_bg_color(scr, C_BG, 0);
    lv_obj_set_style_bg_opa(scr, LV_OPA_COVER, 0);
    lv_obj_remove_flag(scr, LV_OBJ_FLAG_SCROLLABLE);

    tv = lv_tileview_create(scr);
    lv_obj_set_size(tv, 240, 240);
    lv_obj_set_style_bg_opa(tv, LV_OPA_TRANSP, 0);
    lv_obj_set_scrollbar_mode(tv, LV_SCROLLBAR_MODE_OFF);
    // The page stops at the first and last screen instead of stretching past; a flick still picks the next page
    // (LVGL reads the flick, not the momentum flag, for a snapping view), and the snap settles in 200 ms (platformio.ini).
    lv_obj_remove_flag(tv, (lv_obj_flag_t)(LV_OBJ_FLAG_SCROLL_ELASTIC | LV_OBJ_FLAG_SCROLL_MOMENTUM));
    static const Web4ArtId ART[TILES] = {WEB4_ART_HOME, WEB4_ART_NEEDS, WEB4_ART_CARD, WEB4_ART_NOW, WEB4_ART_PROMPTS, WEB4_ART_CARD};
    for (int i = 0; i < TILES; i++) {
        uint8_t dir = (i == 0 ? 0 : LV_DIR_LEFT) | (i == TILES - 1 ? 0 : LV_DIR_RIGHT);
        tiles[i] = lv_tileview_add_tile(tv, i, 0, (lv_dir_t)dir);
        lv_obj_set_scrollbar_mode(tiles[i], LV_SCROLLBAR_MODE_OFF);
        page(tiles[i], ART[i]);
    }
    lv_obj_add_event_cb(tv, onTileChanged, LV_EVENT_VALUE_CHANGED, NULL);
    buildHome(lv_obj_get_child(tiles[0], 0));
    needsTitle = smallTitle(lv_obj_get_child(tiles[WEB4_SCR_NEEDS], 0), "NEEDS YOU");
    for (int i = 0; i < 4; i++) {  // what was last known, never shown as if fresh
        asOfLbl[i] = label(lv_obj_get_child(tiles[WEB4_SCR_NEEDS + i], 0), &lv_font_montserrat_12, C_SEC, "");
        lv_obj_align(asOfLbl[i], LV_ALIGN_TOP_RIGHT, -16, 12);
    }
    needsList = list(lv_obj_get_child(tiles[WEB4_SCR_NEEDS], 0), 34, 190);
    convTitle = smallTitle(lv_obj_get_child(tiles[WEB4_SCR_CONV], 0), "CONVERSATION");
    convList = list(lv_obj_get_child(tiles[WEB4_SCR_CONV], 0), 34, 190);
    smallTitle(lv_obj_get_child(tiles[WEB4_SCR_NOW], 0), "NOW");
    nowList = list(lv_obj_get_child(tiles[WEB4_SCR_NOW], 0), 34, 190);
    lv_obj_set_style_pad_row(nowList, 0, 0);
    smallTitle(lv_obj_get_child(tiles[WEB4_SCR_PROMPTS], 0), "SAY IT FOR ME");
    promptList = list(lv_obj_get_child(tiles[WEB4_SCR_PROMPTS], 0), 34, 190);
    lv_obj_t *wt = lv_obj_get_child(tiles[WEB4_SCR_WATCH], 0);
    smallTitle(wt, "WATCH");
    lv_obj_t *wl = list(wt, 34, 190);
    lv_obj_t *wc = chip(wl, C_SURF, false);
    lv_obj_remove_flag(wc, LV_OBJ_FLAG_CLICKABLE);
    watchText = wrapLabel(wc, &lv_font_montserrat_12, C_SEC, "", 196);
    lv_obj_set_width(button(wl, "Set up Wi-Fi", false, [](lv_event_t *) { web4HwWifiSetup(); }, NULL), lv_pct(100));
    lv_obj_set_width(button(wl, "Self-test", false, [](lv_event_t *) { web4HwSelfTest(); }, NULL), lv_pct(100));
    // Fix round 1 (must 1): iOS hides its on-screen keyboard while the watch is linked as a keyboard
    lv_obj_set_width(button(wl, "Show phone keyboard", false, [](lv_event_t *) {
        toastInfo(web4HwPhoneKeyboard() ? "Sent to your phone" : "No keyboard link to the phone");
    }, NULL), lv_pct(100));
    lv_obj_set_width(button(wl, web4HwHidOn() ? "Phone control: On" : "Phone control: Off", false, [](lv_event_t *) {
        if (!web4HwHidSet(!web4HwHidOn())) toastInfo("End the talk first");
    }, NULL), lv_pct(100));
    if (web4HwHidOn()) lv_obj_set_width(button(wl, "Allow a phone", false, [](lv_event_t *) {  // the only time an app may ask
        web4HwKeyOpen();
        toastInfo("Open for 2 minutes.\nNow ask in the phone app.");
        lv_timer_set_period(toastTimer, 4000);
    }, NULL), lv_pct(100));

    lv_obj_t *dotRow = plain(scr);
    lv_obj_set_size(dotRow, 240, 10);
    lv_obj_set_pos(dotRow, 0, 226);
    lv_obj_remove_flag(dotRow, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_set_flex_flow(dotRow, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(dotRow, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(dotRow, 6, 0);
    for (int i = 0; i < TILES; i++) {
        dots[i] = plain(dotRow);
        lv_obj_set_size(dots[i], 5, 5);
        lv_obj_set_style_radius(dots[i], LV_RADIUS_CIRCLE, 0);
        lv_obj_set_style_bg_opa(dots[i], LV_OPA_COVER, 0);
    }

    buildOverlays(scr);

    toast = plain(lv_layer_top());
    lv_obj_set_size(toast, 220, 44);
    lv_obj_set_pos(toast, 10, 182);
    lv_obj_set_style_radius(toast, 10, 0);
    lv_obj_set_style_bg_color(toast, C_ELEV, 0);
    lv_obj_set_style_bg_opa(toast, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(toast, 1, 0);
    lv_obj_add_flag(toast, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_flag(toast, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_event_cb(toast, onToast, LV_EVENT_CLICKED, NULL);
    toastTxt = wrapLabel(toast, &lv_font_montserrat_14, C_TEXT, "", 204);
    lv_obj_set_style_text_align(toastTxt, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_center(toastTxt);
    toastTimer = lv_timer_create(toastHide, 1500, NULL);
    lv_timer_pause(toastTimer);
    buildTalkBar();

    seenResult = web4Store.result.seq;
    onTileChanged(NULL);
    rebuild();
}

// ---------- redraw from the store ----------
static void rebuild()
{
    const Web4Store &s = web4Store;
    char t[96];

    // home
    // linked but no SYNC for a long while: the app is not forwarding, so say so (the link alone is not news)
    Web4Conn hc = s.conn == WEB4_LINKED && s.overdue ? WEB4_NO_APP : s.conn;
    lv_color_t dc = hc == WEB4_LINKED ? C_GREEN : hc == WEB4_NO_APP ? C_GOLDL : C_RED;
    lv_obj_set_style_text_color(homeDot, dc, 0);
    snprintf(t, sizeof(t), "%s%s", hc == WEB4_LINKED ? "Linked" : hc == WEB4_NO_APP ? "Open phone app" : "No connection",
             s.demo ? "  demo" : "");
    setText(homeConn, t);
    web4BattText(t, sizeof(t), s.battery, s.onCable, s.charging);
    setText(homeBatt, t);
    lv_obj_set_style_text_color(homeBatt, s.battery >= 0 && s.battery < WEB4_LOW_PCT && !s.onCable ? C_RED : C_SEC, 0);
    setText(homeTime, s.clock[0] ? s.clock : "--:--");
    setText(homeDate, s.date);
    uint32_t waiting = web4WaitingShown(s);  // the door's count (her Home and Inbox), less the cards he just pressed
    bool need = waiting > 0;
    if (need) snprintf(t, sizeof(t), "%u need%s you", (unsigned)waiting, waiting == 1 ? "s" : "");
    else snprintf(t, sizeof(t), "Nothing needs you");
    setText(homeStripTxt, t);
    lv_obj_set_style_bg_color(homeStrip, need ? lv_color_hex(0x3A3326) : C_SURF, 0);
    lv_obj_set_style_border_color(homeStrip, need ? C_GOLD : lv_color_white(), 0);
    lv_obj_set_style_border_opa(homeStrip, need ? LV_OPA_60 : LV_OPA_10, 0);
    lv_obj_set_style_text_color(homeStripTxt, need ? C_GOLDL : C_SEC, 0);
    int work = 0, wait = 0;
    for (int i = 0; i < s.nNow; i++) {
        if (s.now[i].tone == WEB4_TONE_WORK) work++;
        else wait++;
    }
    if (s.stale) snprintf(t, sizeof(t), "as of %s", s.asOf);
    else snprintf(t, sizeof(t), "%d working%s%d waiting", work, SEP, wait);
    setText(homeLine, t);
    snprintf(t, sizeof(t), "as of %s", s.asOf);
    for (int i = 0; i < 4; i++) {
        setText(asOfLbl[i], t);
        if (s.stale) lv_obj_remove_flag(asOfLbl[i], LV_OBJ_FLAG_HIDDEN);
        else lv_obj_add_flag(asOfLbl[i], LV_OBJ_FLAG_HIDDEN);
    }

    setText(watchText, s.sys);

    // The lists are remade only when their rows change, not on every clock tick (a scrolled list keeps its place).
    uint32_t h = 2166136261u;
    auto mix = [&h](const void *p, size_t n) {
        for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t *)p)[i]) * 16777619u;
    };
    auto mixStr = [&mix](const char *p) { mix(p, strlen(p) + 1); };
    mix(&s.waiting, sizeof(s.waiting));
    mix(&s.nCards, 1);
    for (int i = 0; i < s.nCards; i++) {  // what the two lists draw (the open card is a copy)
        const Web4Card &c = s.cards[i];
        mixStr(c.id), mixStr(c.who), mixStr(c.when), mixStr(c.title);
        mix(&c.conv, 1), mix(&c.watchAnswerable, 1);
    }
    mix(&s.nHidden, 1);
    mix(s.hidden, sizeof(Web4Hidden) * s.nHidden);
    mix(&s.nNow, 1);
    mix(s.now, sizeof(Web4Now) * s.nNow);
    mix(&s.nPrompts, 1);
    mix(s.prompts, sizeof(Web4Prompt) * s.nPrompts);
    if (h != listsHash) {
        listsHash = h;
        // needs you: only the cards that need him (update 20: the conversation has its own page and counts nowhere here)
        int needs = web4NeedsShown(s);
        snprintf(t, sizeof(t), "NEEDS YOU%s%u", SEP, (unsigned)needs);
        setText(needsTitle, t);
        lv_obj_clean(needsList);
        for (int i = 0; i < s.nCards; i++) {
            const Web4Card &c = s.cards[i];
            if (!web4ShowsAsNeeds(s, c)) continue;
            bool phone = web4CardPhoneOnly(c);
            lv_obj_t *ch = chip(needsList, phone ? C_VIOLET : C_GOLD, true);
            snprintf(t, sizeof(t), "%s%s%s", c.who, c.when[0] ? SEP : "", c.when);
            label(ch, &lv_font_montserrat_12, C_MUT, t);
            lv_obj_t *ti = wrapLabel(ch, &lv_font_montserrat_16, C_TEXT, c.title, 190);
            lv_obj_set_style_max_height(ti, 40, 0);
            lv_label_set_long_mode(ti, LV_LABEL_LONG_MODE_DOTS);
            label(ch, &lv_font_montserrat_12, phone ? C_VIOLET : C_GOLDL, phone ? "Open on phone" : "Tap to read");
            lv_obj_add_event_cb(ch, onCardTap, LV_EVENT_CLICKED, (void *)(intptr_t)i);
        }
        if (waiting > (uint32_t)needs) {  // questions and items with no card are answered on the phone
            snprintf(t, sizeof(t), needs ? "+%u more on your phone" : "%u wait on your phone.", (unsigned)(waiting - needs));
            label(needsList, &lv_font_montserrat_14, C_SEC, t);
        } else if (!needs) {
            label(needsList, &lv_font_montserrat_16, C_SEC, "Nothing needs you.");
        }

        // the conversation, as the door lists it (newest first): time and date as sent, the title; the whole on a tap
        int conv = web4ConvShown(s);
        snprintf(t, sizeof(t), conv ? "CONVERSATION%s%u" : "CONVERSATION", SEP, (unsigned)conv);
        setText(convTitle, t);
        lv_obj_clean(convList);
        for (int i = 0; i < s.nCards; i++) {
            const Web4Card &c = s.cards[i];
            if (!web4ShowsAsConv(s, c)) continue;
            bool said = c.conv == WEB4_CONV_SAID;
            lv_obj_t *ch = chip(convList, said ? C_SEC : C_GREEN, true);
            snprintf(t, sizeof(t), "%s%s%s", c.when, c.when[0] && c.who[0] ? SEP : "", c.who);
            label(ch, &lv_font_montserrat_12, C_MUT, t);
            lv_obj_t *ti = wrapLabel(ch, &lv_font_montserrat_16, C_TEXT, c.title, 190);
            lv_obj_set_style_max_height(ti, 40, 0);
            lv_label_set_long_mode(ti, LV_LABEL_LONG_MODE_DOTS);
            if (c.yes[0]) label(ch, &lv_font_montserrat_12, C_GREEN, "Tap to read, then Got it");
            lv_obj_add_event_cb(ch, onCardTap, LV_EVENT_CLICKED, (void *)(intptr_t)i);
        }
        if (!conv) label(convList, &lv_font_montserrat_16, C_SEC, "No conversation yet.");

        // now
        lv_obj_clean(nowList);
        for (int i = 0; i < s.nNow; i++) {
            const Web4Now &n = s.now[i];
            lv_obj_t *r = plain(nowList);
            lv_obj_set_size(r, lv_pct(100), 42);
            lv_obj_add_flag(r, LV_OBJ_FLAG_CLICKABLE);
            lv_obj_set_style_border_side(r, LV_BORDER_SIDE_BOTTOM, 0);
            lv_obj_set_style_border_width(r, i + 1 < s.nNow ? 1 : 0, 0);
            lv_obj_set_style_border_color(r, lv_color_white(), 0);
            lv_obj_set_style_border_opa(r, LV_OPA_10, 0);
            lv_obj_set_style_bg_color(r, C_ELEV, LV_STATE_PRESSED);
            lv_obj_set_style_bg_opa(r, LV_OPA_COVER, LV_STATE_PRESSED);
            lv_obj_set_flex_flow(r, LV_FLEX_FLOW_ROW);  // the title takes all the width the state word leaves
            lv_obj_set_flex_align(r, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
            lv_obj_set_style_pad_hor(r, 4, 0);
            lv_obj_set_style_pad_column(r, 8, 0);
            lv_color_t tc = n.tone == WEB4_TONE_WORK ? C_GREEN : n.tone == WEB4_TONE_YOU ? C_GOLDL : lv_color_hex(0x6A6A75);
            label(r, &lv_font_montserrat_16, tc, LV_SYMBOL_BULLET);
            lv_obj_t *ti = label(r, &lv_font_montserrat_16, C_TEXT, n.title);
            lv_label_set_long_mode(ti, LV_LABEL_LONG_MODE_DOTS);
            lv_obj_set_size(ti, 1, 20);  // one line: dots need a fixed height; the width comes from flex_grow
            lv_obj_set_flex_grow(ti, 1);
            label(r, &lv_font_montserrat_12, n.tone == WEB4_TONE_YOU ? C_GOLDL : C_MUT, n.state);
            lv_obj_add_event_cb(r, onCardTap, LV_EVENT_CLICKED, (void *)(intptr_t)(100 + i));
        }
        if (!s.nNow) label(nowList, &lv_font_montserrat_16, C_SEC, "Nothing in flight.");

        // prompts
        lv_obj_clean(promptList);
        for (int i = 0; i < s.nPrompts; i++) promptChip(promptList, s.prompts[i].label, s.prompts[i].hint, onPrompt, i);
        if (!s.nPrompts) label(promptList, &lv_font_montserrat_16, C_SEC, "No prompts yet.");
        orSpeak(promptList);
    }

    // live talk's bar, locked, no link
    fillTalkBar();
    setText(lockTime, s.clock[0] ? s.clock : "--:--");
    setText(lockHint, s.demo ? "Your code (demo: any 4 digits)" : "Enter your code");
    setText(nolinkText, s.conn == WEB4_NO_APP ? "Open Web4 Relay on your phone, then try again."
                                              : "Keep your phone close with Bluetooth on, or join a known Wi-Fi.");
}

void web4UiLoop()
{
    if (web4Store.version == seenVersion) return;
    seenVersion = web4Store.version;
    rebuild();
    const Web4Result &r = web4Store.result;
    if (r.seq != seenResult && cur != WEB4_SCR_ASK) {  // the phone's answer to a send: the only source of "Sent"
        seenResult = r.seq;
        if (toastUndo) {
            if (!r.ok) heldFail = true;  // said when the undo bar closes, never hidden
        } else if (!r.ok) {
            static const char *const WHY[] = {"Not sent", "Not sent: Web4OS said no", "Not sent: Web4OS not reached",
                                              "Not sent: the phone app did not answer", "Not sent: no link to the phone",
                                              "Not sent: open the phone app"};
            toastInfo(WHY[r.why <= WEB4_WHY_NO_APP ? r.why : 0]);
        } else if (r.kind == WEB4_ACT_CARD_PHONE) {
            lv_timer_pause(toastTimer);
            lv_obj_add_flag(toast, LV_OBJ_FLAG_HIDDEN);
            overlayBack = WEB4_SCR_NEEDS;
            show(WEB4_SCR_PHONE, true);
        } else {
            toastInfo("Sent");
        }
    }
    if (askUnsent && cur != WEB4_SCR_ASK) {
        askUnsent = false;
        toastInfo("Earlier one not sent");
    }
    const Web4Line &ln = web4Store.line;
    if (!lineSeqKnown) {  // the line already there at start is not news
        lineSeqKnown = true;
        seenLineSeq = ln.seq;
    }
    if (ln.seq != seenLineSeq) {
        seenLineSeq = ln.seq;
        if (ln.buzz != WEB4_BUZZ_NONE) {
            web4HwBuzz(ln.buzz);
            lineHeld = true;
        }
    }
    // never over his talk (it would change the page he is talking about): a line that came during it shows when it
    // stops (talk read, should 4); on the lock the buzz alone tells him, as before
    if (lineHeld && !talkOn() && cur != WEB4_SCR_ASK) {  // nor over the question: it would answer it no
        lineHeld = false;
        if (cur != WEB4_SCR_LOCKED) {
            fillNotice();
            if (cur != WEB4_SCR_NOTICE) overlayBack = cur == WEB4_SCR_CARD || cur == WEB4_SCR_REPLIES ? cur : (cur < WEB4_SCR_CARD ? cur : WEB4_SCR_HOME);
            show(WEB4_SCR_NOTICE, false);
        }
    }
}

// ---------- the side button ----------
void web4UiPressSingle()
{
    if (cur == WEB4_SCR_LOCKED) return;
    show(WEB4_SCR_HOME, cur < WEB4_SCR_CARD);
}

// The same everywhere: on any page, an open card, the replies or a notification. It only starts or stops a talk.
void web4UiPressDouble()
{
    if (cur == WEB4_SCR_LOCKED) return;
    if (talkOn()) {
        web4HwTalk(false);
        return;
    }
    if (cur == WEB4_SCR_ASK) show(askBack, false);  // the side button never allows
    if (web4Store.conn != WEB4_LINKED) {  // no phone app to take the sound: say so, start nothing
        overlayBack = cur == WEB4_SCR_CARD || cur == WEB4_SCR_REPLIES || cur < WEB4_SCR_CARD ? cur : WEB4_SCR_HOME;
        show(WEB4_SCR_NOLINK, true);
        return;
    }
    web4HwTalk(true);
}

void web4UiView(uint8_t &page, uint8_t &row, const char *&id)
{
    page = WIRE[cur];
    bool card = cur == WEB4_SCR_CARD || cur == WEB4_SCR_REPLIES;
    row = card ? (uint8_t)openRow : 255;
    id = card && !openIsNow ? openCard.id : "";
}

void web4UiLock()
{
    if (talkOn()) web4HwTalk(false);
    pin[0] = 0;
    showPin();
    show(WEB4_SCR_LOCKED, false);
}

Web4Screen web4UiCurrent() { return cur; }

// ---------- direct opening (taps and the pictures) ----------
void web4UiShow(Web4Screen s, int item)
{
    if (s == WEB4_SCR_CARD) {
        openIsNow = item >= 100;
        if (openIsNow) {
            int i = item - 100;
            if (i < 0 || i >= web4Store.nNow) return;
            const Web4Now &n = web4Store.now[i];
            int k = -1;  // a row with a card opens that card
            for (int j = 0; n.card[0] && j < web4Store.nCards && k < 0; j++)
                if (!strcmp(web4Store.cards[j].id, n.card)) k = j;
            openRow = item;
            if (k >= 0) {
                openIsNow = false;
                openCard = web4Store.cards[k];
            } else {
                memset(&openCard, 0, sizeof(openCard));
                web4Copy(openCard.title, n.title);
                web4Copy(openCard.who, n.state);
                web4Copy(openCard.body, n.body);
            }
            cardBack = WEB4_SCR_NOW;
        } else {
            if (item < 0 || item >= web4Store.nCards) return;
            openCard = web4Store.cards[item];
            openRow = item;
            cardBack = openCard.conv ? WEB4_SCR_CONV : WEB4_SCR_NEEDS;
        }
        fillCard();
    } else if (s == WEB4_SCR_REPLIES) {
        if (item >= 0 && item < web4Store.nCards && cur != WEB4_SCR_CARD) {
            openCard = web4Store.cards[item];
            openIsNow = false;
            openRow = item;
            cardBack = WEB4_SCR_NEEDS;
            fillCard();
        }
        fillReplies();
    } else if (s == WEB4_SCR_NOTICE) {
        fillNotice();
        overlayBack = WEB4_SCR_HOME;
    } else if (s == WEB4_SCR_LOCKED) {
        web4UiLock();
        return;
    } else if (s == WEB4_SCR_PHONE || s == WEB4_SCR_NOLINK) {
        overlayBack = WEB4_SCR_HOME;
    }
    show(s, false);
}

void web4UiScrollCard(int y) { lv_obj_scroll_by_bounded(cardScroll, 0, -y, LV_ANIM_OFF); }

void web4UiDemoUndo()
{
    sendWithUndo(WEB4_ACT_CARD_ANSWER, openCard.id, "yes", "Approved", WEB4_SCR_NEEDS);
}
