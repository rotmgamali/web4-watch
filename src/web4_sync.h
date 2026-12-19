// SYNC (v1d): the watch door's watch_sync answer, forwarded by the phone unchanged (PIPE.md, "Additions (v1d)"),
// read into the store, and the buzz rules for it. Pure (no hardware), so test/logic_test.cpp checks it on any computer.
// Bounds are watch_sync's (the table in PIPE.md): text is folded to ASCII and cut to its
// field, never overflowing; a field of the wrong type is empty; unknown fields are ignored; a missing field is empty.
#pragma once
#include <ArduinoJson.h>
#include "web4_logic.h"
#include "web4_store.h"

#ifdef ESP_PLATFORM
#include <esp_heap_caps.h>
// The parse lives in PSRAM: a 24,000-byte answer needs more than the internal heap should give.
struct Web4PsramAlloc : ArduinoJson::Allocator {
    void *allocate(size_t n) override { return heap_caps_malloc(n, MALLOC_CAP_SPIRAM); }
    void deallocate(void *p) override { heap_caps_free(p); }
    void *reallocate(void *p, size_t n) override { return heap_caps_realloc(p, n, MALLOC_CAP_SPIRAM); }
};
#endif

struct Web4SyncMeta {      // what a SYNC carries besides the store's lists
    bool hasLine;          // line is an object with an integer n
    uint32_t lineN;
    bool lineMore;
    char lineText[401];
    uint32_t nextPollSec;  // 60..3600, 300 when absent or wrong
};

template <size_t N> inline void web4JText(char (&dst)[N], ArduinoJson::JsonVariantConst v)
{
    web4Ascii(dst, N, v.is<const char *>() ? v.as<const char *>() : "");
}

// A handle goes back to the door unchanged, so it is never folded or cut: printable ASCII that fits, else "".
template <size_t N> inline void web4JHandle(char (&dst)[N], ArduinoJson::JsonVariantConst v)
{
    const char *s = v.is<const char *>() ? v.as<const char *>() : "";
    size_t n = strlen(s);
    bool ok = n > 0 && n < N;
    for (size_t i = 0; ok && i < n; i++) ok = s[i] > 0x20 && s[i] < 0x7F;
    web4Copy(dst, ok ? s : "");
}

inline bool web4JBool(ArduinoJson::JsonVariantConst v) { return v.is<bool>() && v.as<bool>(); }

// Reads json (len bytes) into dst's waiting, cards, now, prompts and zone, and into m. False when it is not JSON
// or not an object (ACK 1). dst is a spare copy: the backend swaps it in whole, so the screens never see half.
inline bool web4SyncParse(const char *json, size_t len, Web4Store &dst, Web4SyncMeta &m)
{
    using namespace ArduinoJson;
#ifdef ESP_PLATFORM
    static Web4PsramAlloc psram;
    JsonDocument doc(&psram);
#else
    JsonDocument doc;
#endif
    if (!json || deserializeJson(doc, json, len) != DeserializationError::Ok || !doc.is<JsonObjectConst>()) return false;
    JsonObjectConst r = doc.as<JsonObjectConst>();

    dst.waiting = r["waiting"].is<uint32_t>() ? r["waiting"].as<uint32_t>() : 0;
    dst.nCards = dst.nNow = dst.nPrompts = 0;
    for (JsonVariantConst v : r["cards"].as<JsonArrayConst>()) {
        if (dst.nCards == WEB4_MAX_CARDS) break;  // at most 10: the rest are cut
        if (!v.is<JsonObjectConst>()) continue;
        Web4Card &c = dst.cards[dst.nCards++];
        memset(&c, 0, sizeof(c));
        web4JHandle(c.id, v["handle"]);
        web4JText(c.who, v["from"]);
        web4JText(c.when, v["when"]);
        web4JText(c.title, v["title"]);
        web4JText(c.body, v["text"]);
        c.more = web4JBool(v["more"]);
        // "here" is the door's judgement; anything else, or a wrong type, is phone only (never more on the watch)
        c.watchAnswerable = v["answer"].is<const char *>() && strcmp(v["answer"].as<const char *>(), "here") == 0;
        if (!c.watchAnswerable) continue;
        web4JText(c.yes, v["yes"]);
        if (c.yes[0]) web4JText(c.no, v["no"]);
        JsonArrayConst opts = v["options"].as<JsonArrayConst>();
        bool bad = false;
        for (JsonVariantConst o : opts) {
            if (c.nOptions == WEB4_MAX_OPTIONS) break;  // options are sent back by number: cut the tail, never skip one
            web4JText(c.options[c.nOptions], o);
            bad |= !c.options[c.nOptions++][0];
        }
        if (bad || (c.nOptions && c.yes[0])) {  // a bad option or both kinds of buttons: answer it on the phone
            c.watchAnswerable = false;
            c.yes[0] = c.no[0] = 0;
            c.nOptions = 0;
        }
    }
    for (JsonVariantConst v : r["now"].as<JsonArrayConst>()) {
        if (dst.nNow == WEB4_MAX_NOW) break;
        if (!v.is<JsonObjectConst>()) continue;
        Web4Now &n = dst.now[dst.nNow++];
        memset(&n, 0, sizeof(n));
        web4JText(n.title, v["title"]);
        const char *st = v["state"].is<const char *>() ? v["state"].as<const char *>() : "";
        bool known = !strcmp(st, "working") || !strcmp(st, "waiting") || !strcmp(st, "needs you");
        web4Copy(n.state, known ? st : "");
        n.tone = !strcmp(st, "working") ? WEB4_TONE_WORK : !strcmp(st, "needs you") ? WEB4_TONE_YOU : WEB4_TONE_WAIT;
        web4JHandle(n.card, v["card"]);
    }
    for (JsonVariantConst v : r["prompts"].as<JsonArrayConst>()) {
        if (dst.nPrompts == WEB4_MAX_PROMPTS) break;
        if (!v.is<JsonObjectConst>()) continue;
        Web4Prompt &p = dst.prompts[dst.nPrompts];
        memset(&p, 0, sizeof(p));
        web4JText(p.label, v["label"]);
        web4JText(p.hint, v["hint"]);
        web4JText(p.text, v["text"]);
        if (p.label[0] && p.text[0]) dst.nPrompts++;  // a button with nothing to say or send is left out
    }
    web4JText(dst.zone, r["zone"]);

    memset(&m, 0, sizeof(m));
    JsonVariantConst ln = r["line"];
    m.hasLine = ln.is<JsonObjectConst>() && ln["n"].is<uint32_t>();
    if (m.hasLine) {
        m.lineN = ln["n"].as<uint32_t>();
        web4JText(m.lineText, ln["text"]);
        m.lineMore = web4JBool(ln["more"]);
    }
    uint32_t poll = r["nextPollSec"].is<uint32_t>() ? r["nextPollSec"].as<uint32_t>() : 300;
    m.nextPollSec = poll < 60 ? 60 : poll > 3600 ? 3600 : poll;
    return true;
}

// ---------- the buzz rules (the ruling): two short for a card handle not seen before, one short when line.n
// grows, nothing on the first SYNC after the link comes up. Kept in NVS so a restart does not buzz again. ----------
static const int WEB4_SEEN_MAX = 32;
struct Web4Seen {
    uint32_t lineN;               // the last line number shown (or passed over as old news)
    uint32_t count;
    uint32_t h[WEB4_SEEN_MAX];    // hashes of the handles seen, the current cards first
};

inline uint32_t web4Hash(const char *s)
{
    uint32_t h = 2166136261u;
    for (; *s; s++) h = (h ^ (uint8_t)*s) * 16777619u;
    return h;
}

// Records what st (a SYNC just taken) holds and says how to buzz. lineNew: show the line (n grew, not first).
inline Web4Buzz web4SyncBuzz(Web4Seen &seen, const Web4Store &st, const Web4SyncMeta &m, bool first, bool &lineNew)
{
    Web4Seen next;
    memset(&next, 0, sizeof(next));
    next.lineN = seen.lineN;
    bool newCard = false;
    for (int i = 0; i < st.nCards; i++) {
        if (!st.cards[i].id[0]) continue;
        uint32_t h = web4Hash(st.cards[i].id);
        bool known = false;
        for (uint32_t j = 0; j < seen.count && j < (uint32_t)WEB4_SEEN_MAX && !known; j++) known = seen.h[j] == h;
        newCard |= !known;
        next.h[next.count++] = h;  // the cards present are always kept, so a long-waiting card never buzzes twice
    }
    for (uint32_t j = 0; j < seen.count && j < (uint32_t)WEB4_SEEN_MAX && next.count < (uint32_t)WEB4_SEEN_MAX; j++) {
        bool dup = false;
        for (uint32_t k = 0; k < next.count && !dup; k++) dup = next.h[k] == seen.h[j];
        if (!dup) next.h[next.count++] = seen.h[j];
    }
    lineNew = m.hasLine && m.lineN > seen.lineN;
    if (m.hasLine) next.lineN = m.lineN;  // a lower number (another account) is taken as it is, without a buzz
    seen = next;
    if (first) {
        lineNew = false;
        return WEB4_BUZZ_NONE;
    }
    return newCard ? WEB4_BUZZ_YOU : lineNew ? WEB4_BUZZ_KNOW : WEB4_BUZZ_NONE;
}
