// The real backend (v1c): fills web4Store from the Bluetooth link and sends the screens' actions over it.
// What the pipe carries today: the link state, the iPhone's notifications (ANCS), the OS agent's lines
// (PIPE.md LINE) and the answer to each send (ACK). Cards, the Now list and the prompt menu come from the
// watch door on bb-api, which does not exist yet: until it does they stay empty and the screens say so
// ("Nothing needs you"), never made-up rows. Those appear only after "demo on" (web4_fake.cpp).
// No sound: v1c opens no microphone and streams nothing; "heard" is filled only by the demo.
#include <stdio.h>
#include "web4_store.h"
#include "web4_logic.h"

Web4Store web4Store;

static const uint32_t ACK_WAIT_MS = 10000;  // no ACK by then: "Not sent"
static const int WAITS = 4, RESULTS = 4;

static struct {
    uint16_t seq;
    uint8_t kind;
    uint32_t until;
    char id[24];
} waits[WAITS];
static int nWaits = 0;
static struct {
    uint8_t kind;
    bool ok;
} results[RESULTS];
static int nResults = 0;
static uint16_t actSeq = 0;
static uint32_t lastMs = 0;

static bool isSend(uint8_t k)
{
    return k == WEB4_ACT_CARD_ANSWER || k == WEB4_ACT_CARD_PHONE || k == WEB4_ACT_PROMPT || k == WEB4_ACT_SAY;
}

static void postResult(uint8_t kind, bool ok)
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
    nResults++;
}

static void dropWait(int i)
{
    for (int j = i; j + 1 < nWaits; j++) waits[j] = waits[j + 1];
    nWaits--;
}

static void removeCard(const char *id)
{
    for (int i = 0; i < web4Store.nCards; i++) {
        if (strcmp(web4Store.cards[i].id, id) != 0) continue;
        for (int j = i; j + 1 < web4Store.nCards; j++) web4Store.cards[j] = web4Store.cards[j + 1];
        web4Store.nCards--;
        return;
    }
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
    web4Store.conn = web4LinkConn();
    web4Touch();
}

void web4DemoSet(bool on)
{
    // Both ways start from an empty store: the made-up rows never mix with real ones.
    web4Store.nCards = web4Store.nNow = web4Store.nPrompts = 0;
    web4Store.heard[0] = 0;
    web4Store.line.from[0] = web4Store.line.text[0] = 0;
    web4Store.line.buzz = WEB4_BUZZ_NONE;
    web4Store.demo = on;
    if (on) web4DemoBegin();
    else web4Store.conn = web4LinkConn();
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
        if (c != web4Store.conn) {
            web4Store.conn = c;
            web4Touch();
        }
    }
    for (int i = 0; i < nWaits; i++) {
        if ((int32_t)(nowMs - waits[i].until) < 0) continue;
        char log[64];
        snprintf(log, sizeof(log), "ACT timeout seq=%u", (unsigned)waits[i].seq);
        web4HwLog(log);
        postResult(waits[i].kind, false);
        dropWait(i--);
    }
    if (nResults) {  // one per loop, so the screens see each in turn
        web4Store.result.seq++;
        web4Store.result.kind = results[0].kind;
        web4Store.result.ok = results[0].ok;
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
        if (isSend(a.kind)) postResult(a.kind, true);  // the demo's own made-up acknowledgement
        return;
    }
    if (a.kind == WEB4_ACT_RECORD_CANCEL) {
        web4Store.heard[0] = 0;
        web4Touch();
    }
    if (!isSend(a.kind)) return;  // listening: no microphone in v1c, nothing to send
    uint16_t seq = ++actSeq;
    if (nWaits == WAITS || !web4LinkSendAct(seq, a.kind, id, text)) {
        snprintf(log, sizeof(log), "ACT not_sent seq=%u", (unsigned)seq);
        web4HwLog(log);
        postResult(a.kind, false);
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
        if (ok && waits[i].kind == WEB4_ACT_CARD_ANSWER) {
            removeCard(waits[i].id);
            web4Touch();
        }
        postResult(waits[i].kind, ok);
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
