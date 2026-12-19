// The watch's screens. Layout is for 240x240; colours and type follow the Web4OS style:
// gold means "this needs you" and nothing else, cyan is listening, green is work in flight,
// violet is the prompt menu. The built-in font is ASCII plus LVGL's symbols: keep text plain.
#include <lvgl.h>
#include <stdio.h>
#include "web4_ui.h"
#include "web4_art.h"
#include "web4_logic.h"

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
static lv_obj_t *needsTitle, *needsList, *nowList, *promptList, *asOfLbl[3];  // "as of" on Needs you, Now, Say it
// card
static lv_obj_t *cardScroll;
static Web4Card openCard;     // a copy: the store may change while he reads
static bool openIsNow = false;
static lv_obj_t *repliesTitle, *repliesList;
// listening / you said
static lv_obj_t *listenTime, *listenWords, *listenDemo, *bars[13], *saidWords, *saidSend;
static uint32_t listenStartMs = 0;
static bool listening = false;
static char listenContext[sizeof(Web4Card::id)];
static lv_timer_t *listenTimer;
// notice, locked, no link
static lv_obj_t *noticeFrom, *noticeText, *noticeScroll, *lockTime, *lockDots[4], *lockHint, *nolinkText;
static char pin[5];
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
    toastInfo(heldFail ? "Not sent, nor the earlier one" : "Not sent");
    heldFail = false;
}

// ---------- navigation ----------
static void hideOverlays()
{
    for (int i = WEB4_SCR_CARD; i < WEB4_SCR_COUNT; i++)
        if (overlay[i]) lv_obj_add_flag(overlay[i], LV_OBJ_FLAG_HIDDEN);
}

static const char *const NAMES[WEB4_SCR_COUNT] = {"home", "needs", "now", "prompts", "watch", "card", "replies", "listen",
                                                  "said", "notice", "locked", "phone", "nolink"};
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
    } else {
        wrapLabel(cardScroll, &lv_font_montserrat_12, C_MUT, "Press the button twice to answer in words.", 206);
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

// ---------- listening ----------
static void listenTick(lv_timer_t *)
{
    if (!listening) return;
    uint32_t secs = lv_tick_elaps(listenStartMs) / 1000;
    char t[8];
    web4Clock(t, sizeof(t), secs);
    setText(listenTime, t);
    uint32_t ph = lv_tick_get() / 120;  // a slow ripple: shows the watch is listening, not a sound level
    for (int i = 0; i < 13; i++) {
        int h = 8 + (int)((ph + i * 3) % 7) * 4 + (6 - (i > 6 ? i - 6 : 6 - i)) * 3;
        lv_obj_set_height(bars[i], h);
    }
    if (secs >= WEB4_LISTEN_MAX_S) web4UiPressSingle();
}

static void showHeard()
{
    const char *h = web4Store.heard;
    size_t n = strlen(h);
    char tail[120];
    if (n > 100) snprintf(tail, sizeof(tail), "...%s", h + n - 97);  // the newest words; the rest is on "You said"
    else snprintf(tail, sizeof(tail), "%s", n ? h : web4Store.demo ? "Speak now" : "No sound is recorded yet.");  // v1c read, should 5
    setText(listenWords, tail);
    lv_obj_set_style_text_color(listenWords, n ? C_TEXT : C_MUT, 0);
    setText(saidWords, n ? h : "Nothing was heard.");
    if (n) lv_obj_remove_state(saidSend, LV_STATE_DISABLED);
    else lv_obj_add_state(saidSend, LV_STATE_DISABLED);
}

static void startListening()
{
    if (web4Store.conn != WEB4_LINKED) {
        overlayBack = cur < WEB4_SCR_CARD ? cur : WEB4_SCR_HOME;
        show(WEB4_SCR_NOLINK, true);
        return;
    }
    // never a phone-only card: his voice must not answer what only the phone may answer
    bool answerable = (cur == WEB4_SCR_CARD || cur == WEB4_SCR_REPLIES) && !openIsNow && !web4CardPhoneOnly(openCard);
    web4Copy(listenContext, answerable ? openCard.id : "");
    web4Store.heard[0] = 0;
    listening = true;
    listenStartMs = lv_tick_get();
    showHeard();
    // listenDemo stays shown: v1c records no sound (no microphone, nothing streamed), demo or not
    show(WEB4_SCR_LISTEN, false);
    listenTick(NULL);
    lv_timer_resume(listenTimer);
    web4HwBuzz(WEB4_BUZZ_KNOW);
    Web4Action a = {WEB4_ACT_RECORD_START, listenContext, ""};
    web4Emit(a);
}

static void stopListening()
{
    listening = false;
    lv_timer_pause(listenTimer);
    web4HwBuzz(WEB4_BUZZ_KNOW);
    Web4Action a = {WEB4_ACT_RECORD_STOP, listenContext, ""};
    web4Emit(a);
    showHeard();
    show(WEB4_SCR_SAID, false);
}

static void onStop(lv_event_t *) { stopListening(); }

static void onSaidCancel(lv_event_t *)
{
    Web4Action a = {WEB4_ACT_RECORD_CANCEL, listenContext, ""};
    web4Emit(a);
    web4Store.heard[0] = 0;
    show(WEB4_SCR_HOME, false);
}

static void onSaidSend(lv_event_t *)
{
    if (!web4Store.heard[0]) return;
    sendWithUndo(WEB4_ACT_SAY, listenContext, web4Store.heard, "Sending", WEB4_SCR_HOME);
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
        else setText(lockHint, "Wrong code");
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

    // listening
    o = buildOverlay(scr, WEB4_SCR_LISTEN, WEB4_ART_LISTEN);
    lv_obj_t *l = label(o, &lv_font_montserrat_12, C_CYAN, "LISTENING");
    lv_obj_set_style_text_letter_space(l, 1, 0);
    lv_obj_set_pos(l, 16, 12);
    listenTime = label(o, &lv_font_montserrat_16, C_TEXT, "0:00");
    lv_obj_align(listenTime, LV_ALIGN_TOP_RIGHT, -16, 9);
    lv_obj_t *wave = plain(o);
    lv_obj_set_size(wave, 240, 56);
    lv_obj_set_pos(wave, 0, 40);
    lv_obj_set_flex_flow(wave, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(wave, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(wave, 5, 0);
    for (int i = 0; i < 13; i++) {
        bars[i] = plain(wave);
        lv_obj_set_size(bars[i], 4, 12);
        lv_obj_set_style_radius(bars[i], 2, 0);
        lv_obj_set_style_bg_opa(bars[i], LV_OPA_COVER, 0);
        lv_obj_set_style_bg_color(bars[i], C_CYAN, 0);
        lv_obj_set_style_bg_grad_color(bars[i], lv_color_hex(0x0891B2), 0);
        lv_obj_set_style_bg_grad_dir(bars[i], LV_GRAD_DIR_VER, 0);
    }
    listenWords = wrapLabel(o, &lv_font_montserrat_16, C_TEXT, "", 208);
    lv_obj_set_pos(listenWords, 16, 104);
    listenDemo = wrapLabel(o, &lv_font_montserrat_12, C_GOLDL, "DEMO: no sound is recorded", 208);
    lv_obj_set_style_text_align(listenDemo, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_pos(listenDemo, 16, 172);
    lv_obj_t *stop = button(o, "Stop  " LV_SYMBOL_BULLET "  or press once", false, onStop, NULL);
    lv_obj_set_style_border_color(stop, C_CYAN, 0);
    lv_obj_set_style_border_width(stop, 1, 0);
    lv_obj_set_size(stop, 208, 40);
    lv_obj_set_pos(stop, 16, 192);
    listenTimer = lv_timer_create(listenTick, 200, NULL);
    lv_timer_pause(listenTimer);

    // you said
    o = buildOverlay(scr, WEB4_SCR_SAID, WEB4_ART_SAID);
    smallTitle(o, "YOU SAID");
    lv_obj_t *sw = plain(o);
    lv_obj_add_flag(sw, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(sw, LV_DIR_VER);
    lv_obj_set_pos(sw, 16, 36);
    lv_obj_set_size(sw, 212, 140);
    saidWords = wrapLabel(sw, &lv_font_montserrat_18, C_TEXT, "", 206);
    lv_obj_set_style_text_line_space(saidWords, 3, 0);
    lv_obj_t *row = buttonRow(o);
    lv_obj_set_size(row, 212, 44);
    lv_obj_set_pos(row, 14, 186);
    lv_obj_set_flex_grow(button(row, "Cancel", false, onSaidCancel, NULL), 1);
    saidSend = button(row, "Send", true, onSaidSend, NULL);
    lv_obj_set_flex_grow(saidSend, 1);
    lv_obj_set_style_bg_opa(saidSend, LV_OPA_40, LV_STATE_DISABLED);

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
    static const Web4ArtId ART[TILES] = {WEB4_ART_HOME, WEB4_ART_NEEDS, WEB4_ART_NOW, WEB4_ART_PROMPTS, WEB4_ART_CARD};
    for (int i = 0; i < TILES; i++) {
        uint8_t dir = (i == 0 ? 0 : LV_DIR_LEFT) | (i == TILES - 1 ? 0 : LV_DIR_RIGHT);
        tiles[i] = lv_tileview_add_tile(tv, i, 0, (lv_dir_t)dir);
        lv_obj_set_scrollbar_mode(tiles[i], LV_SCROLLBAR_MODE_OFF);
        page(tiles[i], ART[i]);
    }
    lv_obj_add_event_cb(tv, onTileChanged, LV_EVENT_VALUE_CHANGED, NULL);
    buildHome(lv_obj_get_child(tiles[0], 0));
    needsTitle = smallTitle(lv_obj_get_child(tiles[1], 0), "NEEDS YOU");
    for (int i = 0; i < 3; i++) {  // what was last known, never shown as if fresh
        asOfLbl[i] = label(lv_obj_get_child(tiles[1 + i], 0), &lv_font_montserrat_12, C_SEC, "");
        lv_obj_align(asOfLbl[i], LV_ALIGN_TOP_RIGHT, -16, 12);
    }
    needsList = list(lv_obj_get_child(tiles[1], 0), 34, 190);
    smallTitle(lv_obj_get_child(tiles[2], 0), "NOW");
    nowList = list(lv_obj_get_child(tiles[2], 0), 34, 190);
    lv_obj_set_style_pad_row(nowList, 0, 0);
    smallTitle(lv_obj_get_child(tiles[3], 0), "SAY IT FOR ME");
    promptList = list(lv_obj_get_child(tiles[3], 0), 34, 190);
    lv_obj_t *wt = lv_obj_get_child(tiles[WEB4_SCR_WATCH], 0);
    smallTitle(wt, "WATCH");
    lv_obj_t *wl = list(wt, 34, 190);
    lv_obj_t *wc = chip(wl, C_SURF, false);
    lv_obj_remove_flag(wc, LV_OBJ_FLAG_CLICKABLE);
    watchText = wrapLabel(wc, &lv_font_montserrat_12, C_SEC, "", 196);
    lv_obj_set_width(button(wl, "Set up Wi-Fi", false, [](lv_event_t *) { web4HwWifiSetup(); }, NULL), lv_pct(100));
    lv_obj_set_width(button(wl, "Self-test", false, [](lv_event_t *) { web4HwSelfTest(); }, NULL), lv_pct(100));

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
    snprintf(t, sizeof(t), "%s%s", hc == WEB4_LINKED ? "Linked" : hc == WEB4_NO_APP ? "Open the phone app" : "No connection",
             s.demo ? "  demo" : "");
    setText(homeConn, t);
    if (s.battery >= 0) snprintf(t, sizeof(t), "%s%d%%", s.charging ? LV_SYMBOL_CHARGE " " : "", s.battery);
    else snprintf(t, sizeof(t), "no battery");
    setText(homeBatt, t);
    setText(homeTime, s.clock[0] ? s.clock : "--:--");
    setText(homeDate, s.date);
    bool need = s.waiting > 0;  // the door's count: the same number her Home and Inbox show
    if (need) snprintf(t, sizeof(t), "%u need%s you", (unsigned)s.waiting, s.waiting == 1 ? "s" : "");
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
    for (int i = 0; i < 3; i++) {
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
    mix(&s.waiting, sizeof(s.waiting));
    mix(&s.nCards, 1);
    mix(s.cards, sizeof(Web4Card) * s.nCards);
    mix(&s.nNow, 1);
    mix(s.now, sizeof(Web4Now) * s.nNow);
    mix(&s.nPrompts, 1);
    mix(s.prompts, sizeof(Web4Prompt) * s.nPrompts);
    if (h != listsHash) {
        listsHash = h;
        // needs you
        snprintf(t, sizeof(t), "NEEDS YOU%s%u", SEP, (unsigned)s.nCards);
        setText(needsTitle, t);
        lv_obj_clean(needsList);
        for (int i = 0; i < s.nCards; i++) {
            const Web4Card &c = s.cards[i];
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
        if (s.waiting > s.nCards) {  // questions and items with no card are answered on the phone
            snprintf(t, sizeof(t), s.nCards ? "+%u more on your phone" : "%u wait on your phone.", (unsigned)(s.waiting - s.nCards));
            label(needsList, &lv_font_montserrat_14, C_SEC, t);
        } else if (!s.nCards) {
            label(needsList, &lv_font_montserrat_16, C_SEC, "Nothing needs you.");
        }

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

    // listening, locked, no link
    if (listening || cur == WEB4_SCR_SAID) showHeard();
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
    if (r.seq != seenResult) {  // the phone's answer to a send: the only source of "Sent"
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
    const Web4Line &ln = web4Store.line;
    if (!lineSeqKnown) {  // the line already there at start is not news
        lineSeqKnown = true;
        seenLineSeq = ln.seq;
    }
    if (ln.seq != seenLineSeq) {
        seenLineSeq = ln.seq;
        if (ln.buzz != WEB4_BUZZ_NONE) {
            web4HwBuzz(ln.buzz);
            // never over his own speech or the lock: the buzz alone tells him
            if (!listening && cur != WEB4_SCR_LOCKED && cur != WEB4_SCR_SAID) {
                fillNotice();
                if (cur != WEB4_SCR_NOTICE) overlayBack = cur == WEB4_SCR_CARD || cur == WEB4_SCR_REPLIES ? cur : (cur < WEB4_SCR_CARD ? cur : WEB4_SCR_HOME);
                show(WEB4_SCR_NOTICE, false);
            }
        }
    }
}

// ---------- the side button ----------
void web4UiPressSingle()
{
    if (listening) {
        stopListening();
        return;
    }
    if (cur == WEB4_SCR_LOCKED) return;
    if (cur == WEB4_SCR_SAID) {
        Web4Action a = {WEB4_ACT_RECORD_CANCEL, listenContext, ""};
        web4Emit(a);
        web4Store.heard[0] = 0;
    }
    show(WEB4_SCR_HOME, cur < WEB4_SCR_CARD);
}

void web4UiPressDouble()
{
    if (listening || cur == WEB4_SCR_LOCKED) return;
    startListening();
}

void web4UiLock()
{
    if (listening) stopListening();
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
            cardBack = WEB4_SCR_NEEDS;
        }
        fillCard();
    } else if (s == WEB4_SCR_REPLIES) {
        if (item >= 0 && item < web4Store.nCards && cur != WEB4_SCR_CARD) {
            openCard = web4Store.cards[item];
            openIsNow = false;
            cardBack = WEB4_SCR_NEEDS;
            fillCard();
        }
        fillReplies();
    } else if (s == WEB4_SCR_LISTEN) {
        startListening();
        return;
    } else if (s == WEB4_SCR_SAID) {
        showHeard();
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
