// The real backend: fills web4Store from the Bluetooth link and sends the screens' actions over it.
// What the pipe carries: the link state, the iPhone's notifications (ANCS), the OS agent's lines (PIPE.md LINE),
// the answer to each send (ACK) and, since v1d, the watch door's watch_sync answer (SYNC): the cards, the Now
// list, the prompt menu, the CEO's line and the zone. Before the first SYNC the lists are empty and say so;
// made-up rows appear only after "demo on" (web4_fake.cpp), and "demo off" brings the last SYNC back.
// No sound here: live talk (web4_talk.cpp) streams the microphone to the phone on its own stream.
#include <stdio.h>
#include <stdlib.h>
#include "web4_store.h"
#include "web4_logic.h"
#include "web4_pipe.h"
#include "web4_sync.h"
#include "web4_ui.h"  // web4HwBuzz

static void *bigAlloc(size_t n)  // PSRAM on the watch (8 MB), else the ordinary heap
{
#ifdef ESP_PLATFORM
    void *p = heap_caps_calloc(1, n, MALLOC_CAP_SPIRAM);
    return p ? p : calloc(1, n);
#else
    return calloc(1, n);
#endif
}

static Web4Store *storeAlloc()
{
    Web4Store *p = (Web4Store *)bigAlloc(sizeof(Web4Store));
    if (!p) abort();  // at start, before anything is drawn: nothing to lose
    return p;
}
Web4Store &web4Store = *storeAlloc();

static const uint32_t ACK_WAIT_MS = 10000;  // no ACK by then: "Not sent"
static const int WAITS = 4, RESULTS = 4;

static struct {
    uint16_t seq;
    uint8_t kind;
    uint32_t until;
    char id[129];
} waits[WAITS];
static int nWaits = 0;
static struct {
    uint8_t kind;
    bool ok;
    uint8_t why;
} results[RESULTS];
static int nResults = 0;
static uint16_t actSeq = 0;
static uint32_t lastMs = 0;

// SYNC: pieces are joined in syncAsm, parsed into *stage, and when taken *stage becomes *last (a swap) and is
// copied into the store in one step, so the screens (same loop) never see a half-filled store.
static PipeSyncAsm syncAsm;
static Web4Store *stage, *last;
static bool haveLast = false, firstSinceLink = true;
static char lastAsOf[8];
static uint32_t syncAtMs = 0, linkUpMs = 0, nextPollSec = 300;
static Web4Seen seen;
static const char *MORE_ON_PHONE = "The rest is on your phone.";

static bool isSend(uint8_t k)
{
    return k == WEB4_ACT_CARD_ANSWER || k == WEB4_ACT_CARD_PHONE || k == WEB4_ACT_PROMPT || k == WEB4_ACT_SAY;
}

static void postResult(uint8_t kind, bool ok, uint8_t why)
{
    if (nResults == RESULTS) {  // never lose a failure: the oldest success makes room, else the oldest
        int drop = 0;
        for (int i = 0; i < RESULTS; i++)
            if (results[i].ok) { drop = i; break; }
        for (int i = drop; i + 1 < RESULTS; i++) results[i] = results[i + 1];
        nResults--;
    }
    results[nResults].kind = kind;
    results[nResults].ok = ok;
    results[nResults].why = ok ? WEB4_WHY_OK : why;
    nResults++;
}

static void dropWait(int i)
{
    for (int j = i; j + 1 < nWaits; j++) waits[j] = waits[j + 1];
    nWaits--;
}

// A card answer that did not go: the card he pressed shows again (update 20 hid it at the press).
static void unhideIfAnswer(uint8_t kind, const char *id)
{
    if (kind != WEB4_ACT_CARD_ANSWER) return;
    web4StoreUnhide(web4Store, id);
    web4Touch();
}

void web4HideNow(const char *id)
{
    web4StoreHide(web4Store, id, lastMs);
    web4Touch();
}

void web4UnhideNow(const char *id) { unhideIfAnswer(WEB4_ACT_CARD_ANSWER, id); }

static void applyLast()
{
    if (!haveLast) return;
    web4Store.waiting = last->waiting;
    memcpy(web4Store.cards, last->cards, sizeof(web4Store.cards));
    web4Store.nCards = last->nCards;
    memcpy(web4Store.now, last->now, sizeof(web4Store.now));
    web4Store.nNow = last->nNow;
    memcpy(web4Store.prompts, last->prompts, sizeof(web4Store.prompts));
    web4Store.nPrompts = last->nPrompts;
    if (last->zone[0] && strcmp(web4Store.zone, last->zone) != 0) {  // an answer without a zone leaves the one it has
        web4Copy(web4Store.zone, last->zone);
        web4HwSaveZone(web4Store.zone);
    }
    web4Copy(web4Store.asOf, lastAsOf);
    web4Store.synced = true;
    web4HiddenPrune(web4Store, lastMs);  // a pressed card the server no longer lists is gone for good
    web4Touch();
}

static void setLine(const char *from, const char *text, Web4Buzz buzz)
{
    web4Ascii(web4Store.line.from, sizeof(web4Store.line.from), from);
    web4Ascii(web4Store.line.text, sizeof(web4Store.line.text), text);
    web4Store.line.buzz = buzz;
    web4Store.line.seq++;
    web4Touch();
}

void web4BackendBegin()
{
    stage = (Web4Store *)bigAlloc(sizeof(Web4Store));
    last = (Web4Store *)bigAlloc(sizeof(Web4Store));
    syncAsm.buf = (char *)bigAlloc(PIPE_SYNC_MAX + 1);
    if (!web4HwLoadSeen(&seen, sizeof(seen))) memset(&seen, 0, sizeof(seen));
    web4HwLoadZone(web4Store.zone, sizeof(web4Store.zone));
    web4Store.conn = web4LinkConn();
    web4Touch();
}

int web4OnSync(uint16_t seq, const uint8_t *data, size_t len)
{
    char log[128];
    int r = syncAsm.feed(seq, data, len);
    if (r == PIPE_SYNC_MORE || r == PIPE_SYNC_IGNORED) return -1;
    if (r == PIPE_SYNC_FAILED) {
        snprintf(log, sizeof(log), "SYNC dropped seq=%u (a piece missing, or over %u bytes)", (unsigned)seq, (unsigned)PIPE_SYNC_MAX);
        web4HwLog(log);
        return 1;
    }
    Web4SyncMeta m;
    if (!stage || !last || !web4SyncParse(syncAsm.buf, syncAsm.len, *stage, m)) {
        snprintf(log, sizeof(log), "SYNC bad seq=%u bytes=%u (kept what it had)", (unsigned)seq, (unsigned)syncAsm.len);
        web4HwLog(log);
        return 1;
    }
    Web4Store *t = last;
    last = stage;
    stage = t;
    haveLast = true;
    syncAtMs = lastMs;
    nextPollSec = m.nextPollSec;
    web4Copy(lastAsOf, web4Store.clock);
    Web4Seen before = seen;
    bool lineNew = false;
    Web4Buzz buzz = web4SyncBuzz(seen, *last, m, firstSinceLink, lineNew);
    bool wasFirst = firstSinceLink;
    firstSinceLink = false;
    if (memcmp(&before, &seen, sizeof(seen)) != 0) web4HwSaveSeen(&seen, sizeof(seen));
    // counts only: what the cards say stays on the screen, never on the serial log
    snprintf(log, sizeof(log), "SYNC taken seq=%u bytes=%u waiting=%u cards=%u now=%u prompts=%u line=%s buzz=%u%s%s",
             (unsigned)seq, (unsigned)syncAsm.len, (unsigned)last->waiting, (unsigned)last->nCards, (unsigned)last->nNow,
             (unsigned)last->nPrompts, m.hasLine ? "yes" : "no", (unsigned)buzz, wasFirst ? " first" : "",
             web4Store.demo ? " demo" : "");
    web4HwLog(log);
    if (web4Store.demo) return 0;  // kept for "demo off"; no buzz over the demo
    applyLast();
    if (lineNew) {
        char text[sizeof(web4Store.line.text)];
        snprintf(text, sizeof(text), "%s%s%s", m.lineText, m.lineMore ? "\n\n" : "", m.lineMore ? MORE_ON_PHONE : "");
        setLine("Your CEO", text, buzz);  // the screens buzz and show it once
    } else if (buzz != WEB4_BUZZ_NONE) {
        web4HwBuzz(buzz);
    }
    return 0;
}

void web4DemoSet(bool on)
{
    // Both ways start from an empty store: the made-up rows never mix with real ones.
    web4Store.nCards = web4Store.nNow = web4Store.nPrompts = 0;
    web4Store.waiting = 0;
    web4Store.line.from[0] = web4Store.line.text[0] = 0;
    web4Store.line.buzz = WEB4_BUZZ_NONE;
    web4Store.demo = on;
    if (on) {
        web4Store.stale = web4Store.overdue = false;
        web4DemoBegin();
    } else {
        web4Store.conn = web4LinkConn();
        applyLast();  // back to real data: the last SYNC, marked "as of" by the loop if it is old
    }
    web4Touch();
    char log[48];
    snprintf(log, sizeof(log), "DEMO %s", on ? "on" : "off");
    web4HwLog(log);
}

void web4BackendLoop(uint32_t nowMs)
{
    lastMs = nowMs;
    if (web4Store.demo) {
        web4DemoLoop(nowMs);
    } else {
        Web4Conn c = web4LinkConn();
        if (c != WEB4_LINKED) firstSinceLink = true;  // the next SYNC is old news: no buzz
        if (c == WEB4_LINKED && web4Store.conn != WEB4_LINKED) linkUpMs = nowMs;
        if (c != web4Store.conn) {
            web4Store.conn = c;
            web4Touch();
        }
        // No SYNC for 3 x nextPollSec while linked: the phone app is not forwarding. Lists are then "as of".
        uint32_t base = haveLast && (int32_t)(syncAtMs - linkUpMs) > 0 ? syncAtMs : linkUpMs;
        bool overdue = c == WEB4_LINKED && nowMs - base > 3 * nextPollSec * 1000;
        bool stale = haveLast && (c != WEB4_LINKED || overdue);
        if (overdue != web4Store.overdue || stale != web4Store.stale) {
            web4Store.overdue = overdue;
            web4Store.stale = stale;
            web4Touch();
        }
    }
    for (int i = 0; i < nWaits; i++) {
        if ((int32_t)(nowMs - waits[i].until) < 0) continue;
        char log[64];
        snprintf(log, sizeof(log), "ACT timeout seq=%u", (unsigned)waits[i].seq);
        web4HwLog(log);
        postResult(waits[i].kind, false, WEB4_WHY_NO_ANSWER);
        unhideIfAnswer(waits[i].kind, waits[i].id);
        dropWait(i--);
    }
    if (nResults) {  // one per loop, so the screens see each in turn
        web4Store.result.seq++;
        web4Store.result.kind = results[0].kind;
        web4Store.result.ok = results[0].ok;
        web4Store.result.why = results[0].why;
        for (int i = 0; i + 1 < nResults; i++) results[i] = results[i + 1];
        nResults--;
        web4Touch();
    }
}

void web4Emit(const Web4Action &a)
{
    const char *id = a.id ? a.id : "", *text = a.text ? a.text : "";
    char log[96];  // never the words themselves: his speech and answers stay off the serial log
    snprintf(log, sizeof(log), "ACTION kind=%u id=%s text_len=%u%s", (unsigned)a.kind, id, (unsigned)strlen(text),
             web4Store.demo ? " demo" : "");
    web4HwLog(log);
    if (web4Store.demo) {
        web4DemoEmit(a);
        if (isSend(a.kind)) postResult(a.kind, true, WEB4_WHY_OK);  // the demo's own made-up acknowledgement
        return;
    }
    if (!isSend(a.kind)) return;
    uint16_t seq = ++actSeq;
    // Only to an app that answers: with it closed the owner hears "open the phone app" at once, not after 10 s.
    Web4Conn lc = web4LinkConn();
    if (lc != WEB4_LINKED || nWaits == WAITS || !web4LinkSendAct(seq, a.kind, id, text)) {
        snprintf(log, sizeof(log), "ACT not_sent seq=%u", (unsigned)seq);
        web4HwLog(log);
        unhideIfAnswer(a.kind, id);
        // v1d read, should 3: linked but not sent (a full queue, a notify refused) is plain "Not sent" (why 0), not "no link"
        postResult(a.kind, false, lc == WEB4_NO_APP ? WEB4_WHY_NO_APP : lc == WEB4_LINKED ? WEB4_WHY_OK : WEB4_WHY_NO_LINK);
        return;
    }
    waits[nWaits].seq = seq;
    waits[nWaits].kind = a.kind;
    waits[nWaits].until = lastMs + ACK_WAIT_MS;
    web4Copy(waits[nWaits].id, id);
    nWaits++;
    snprintf(log, sizeof(log), "ACT sent seq=%u kind=%u", (unsigned)seq, (unsigned)a.kind);
    web4HwLog(log);
}

void web4OnAck(uint16_t seq, uint8_t result)
{
    char log[64];
    for (int i = 0; i < nWaits; i++) {
        if (waits[i].seq != seq) continue;
        bool ok = result == 0;
        if (ok && waits[i].kind == WEB4_ACT_CARD_ANSWER) {  // gone already since the press; kept gone (the demo too)
            web4StoreHide(web4Store, waits[i].id, lastMs);
            web4Touch();
        } else if (!ok) {
            unhideIfAnswer(waits[i].kind, waits[i].id);
        }
        postResult(waits[i].kind, ok, result == 1 ? WEB4_WHY_REFUSED : WEB4_WHY_UNREACHED);
        dropWait(i);
        snprintf(log, sizeof(log), "ACT ack seq=%u result=%u", (unsigned)seq, (unsigned)result);
        web4HwLog(log);
        return;
    }
    snprintf(log, sizeof(log), "ACT ack_unknown seq=%u", (unsigned)seq);  // late (already "Not sent") or never sent
    web4HwLog(log);
}

void web4OnLine(uint8_t buzz, const char *from, const char *text)
{
    setLine(from && from[0] ? from : "Your OS agent", text, (Web4Buzz)(buzz <= WEB4_BUZZ_DOWN ? buzz : WEB4_BUZZ_KNOW));
}

void web4OnNotification(const char *app, const char *title, const char *line, Web4Buzz buzz)
{
    // Who it is from: the notification's title (the sender), else the app id's last part.
    const char *from = title && title[0] ? title : app ? app : "";
    if (!(title && title[0]) && app && strrchr(app, '.')) from = strrchr(app, '.') + 1;
    setLine(from, line, buzz);
}
