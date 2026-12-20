// Live talk's pure parts (PIPE.md "Target 4: live talk"), so test/logic_test.cpp checks them on any computer:
// how many Opus packets ride in one DATA, the ring of encoded frames with its `lost` count, the TALK and VIEW
// frames, the stop rules and the words on the bar. The microphone, the encoder and the radio are in web4_talk.cpp.
// Sound is never kept: a frame's bytes are zeroed when it is sent, dropped or the talk ends.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "web4_pipe.h"

static const uint8_t PIPE_TARGET_TALK = 4, TALK_FORMAT_OPUS = 1;
static const size_t TALK_PKT_MAX = 60;                     // 20 ms at a fixed 24 kbit/s
static const uint8_t TALK_PKTS_MAX = 3;                    // PIPE.md: 1 to 3 packets per DATA, never more
static const size_t TALK_SLOT = TALK_PKTS_MAX * (1 + TALK_PKT_MAX);  // one DATA's packets, without the lost byte
static const uint32_t TALK_QUIET_MS = 600000;              // the pen's ruling: 10 minutes with no new word
static const uint32_t TALK_CAP_MS = 3600000;               // the pen's ruling: 60 minutes a talk
static const uint32_t TALK_STALL_MS = 3000;                // no frame accepted this long: the watch holds the sound (update 20)
static const uint32_t TALK_HOLD_MS = 120000;               // the pen's number: no frame accepted this long, the talk ends
static const uint32_t TALK_RING_MS = 126000;               // the ring: the 2 minutes, plus 6 s said while the held sound drains
static const size_t TALK_RING_BYTES = 2100 * (1 + TALK_SLOT);  // 386,400 bytes of PSRAM: 126 s at 3 packets a frame
static const uint32_t TALK_REOPEN_MS = 2000;               // between tries to open the talk again after the stream was lost
static const uint32_t TALK_PACE_BURST_MS = 1000;           // held sound drains at twice real time after about 2 s of sound at once
static const uint32_t TALK_DOOR_MS = 30000;                // heard but not sent this long (phone state 1): Web4 not reached
static const int TALK_BATTERY_LOW = 10;                    // percent, on battery (a guess at the number, design §4)

// CLOSE reasons the watch sends on a talk stream (PIPE.md). 6 is, from update 20, "the phone took no sound for 2 minutes".
enum TalkClose : uint8_t { TALK_CLOSE_PRESSED = 0, TALK_CLOSE_QUIET = 4, TALK_CLOSE_CAP = 5, TALK_CLOSE_GAVE_UP = 6, TALK_CLOSE_BATTERY = 7,
                           TALK_CLOSE_DOOR = 8 };

// Packets per DATA at this ATT MTU; 0: no talk can start (MTU 23 gives 16 bytes, not one packet).
inline uint8_t web4TalkPerFrame(uint16_t mtu)
{
    size_t room = web4PipeMaxPayload(mtu);
    if (room < 1 + 1 + TALK_PKT_MAX) return 0;
    size_t k = (room - 1) / (1 + TALK_PKT_MAX);
    return k > TALK_PKTS_MAX ? TALK_PKTS_MAX : (uint8_t)k;
}

// Adds one packet as len(1) packet to a DATA being built; false if it does not fit or is not a packet.
inline bool web4TalkAppend(uint8_t *slot, size_t &used, const uint8_t *pkt, size_t n)
{
    if (!slot || !pkt || n < 1 || n > TALK_PKT_MAX || used + 1 + n > TALK_SLOT) return false;
    slot[used] = (uint8_t)n;
    memcpy(slot + used + 1, pkt, n);
    used += 1 + n;
    return true;
}

// Encoded DATA frames waiting for credit (update 20: up to TALK_RING_MS of sound, so a talk holds through a gap). When
// full, the OLDEST is dropped and counted; `lost` is what was dropped since the last frame sent (saturating at 255 on
// the wire). A slot is len(1) then the frame's packets. The caller holds a lock around each call.
struct TalkRing {
    uint8_t *buf = nullptr;    // the owner's bytes (PSRAM on the watch)
    size_t bytes = 0, stride = 0;
    uint16_t cap = 0, head = 0, count = 0;
    uint32_t droppedSince = 0, droppedTotal = 0, pushed = 0;
    // perFrame packets a frame; at most `ms` of sound, and never more than `n` bytes hold
    void begin(uint8_t *b, size_t n, uint8_t perFrame, uint32_t ms = TALK_RING_MS)
    {
        buf = b;
        bytes = n;
        stride = 1 + (size_t)(perFrame ? perFrame : 1) * (1 + TALK_PKT_MAX);
        size_t c = perFrame ? ms / (20u * perFrame) : 0, room = stride ? n / stride : 0;
        if (c > room) c = room;
        cap = c > 65535 ? 65535 : (uint16_t)c;
        wipe();
    }
    void wipe()
    {
        if (buf) memset(buf, 0, bytes);
        head = count = 0;
        droppedSince = droppedTotal = pushed = 0;
    }
    uint8_t *at(uint16_t i) const { return buf + (size_t)((head + i) % cap) * stride; }
    void push(const uint8_t *p, size_t n)
    {
        if (!buf || !cap || !n || n + 1 > stride) return;
        if (count == cap) {  // full: the oldest goes
            memset(at(0), 0, stride);
            head = (uint16_t)((head + 1) % cap);
            count--;
            droppedSince++;
            droppedTotal++;
        }
        uint8_t *s = at(count);
        s[0] = (uint8_t)n;
        memcpy(s + 1, p, n);
        count++;
        pushed++;
    }
    // The oldest frame as DATA's payload: lost(1) then its packets. 0 when the ring is empty or out is too small.
    size_t peek(uint8_t *out, size_t cap2) const
    {
        if (!count || !out) return 0;
        const uint8_t *s = at(0);
        size_t n = s[0];
        if (cap2 < 1 + n) return 0;
        out[0] = droppedSince > 255 ? 255 : (uint8_t)droppedSince;
        memcpy(out + 1, s + 1, n);
        return 1 + n;
    }
    void pop()  // after the peeked frame was sent
    {
        if (!count) return;
        memset(at(0), 0, stride);
        head = (uint16_t)((head + 1) % cap);
        count--;
        droppedSince = 0;
    }
};

// Seconds of sound in `frames` frames of perFrame packets (20 ms each), rounded down.
inline uint32_t web4TalkSeconds(uint32_t frames, uint8_t perFrame) { return frames * 20u * perFrame / 1000u; }

// Held sound drains at most twice real time: today's app (ae90214) hands every frame to its recogniser at once and stops
// the talk when 30 s of sound wait for it (iOS 26). A burst of TALK_PACE_BURST_MS of link time (about 2 s of sound) first.
struct TalkPace {
    uint32_t freeAt = 0;
    void begin(uint32_t now) { freeAt = now - TALK_PACE_BURST_MS; }
    bool may(uint32_t now) const { return (int32_t)(now - freeAt) >= 0; }
    void sent(uint32_t now, uint8_t perFrame)
    {
        if ((int32_t)(now - TALK_PACE_BURST_MS - freeAt) > 0) freeAt = now - TALK_PACE_BURST_MS;
        freeAt += 10u * (perFrame ? perFrame : 1);  // half of 20 ms a packet
    }
};

// OPEN target 4's payload (PIPE.md, update 20): target(1) format(1) talk(4, big-endian, never 0) resume(1) held(2, seconds).
// Today's app reads only target and format; a new app continues the same talk when resume is 1 and `talk` is the one it
// holds. Returns the bytes written (9), 0 when out is too small.
static const size_t TALK_OPEN_LEN = 9;
inline size_t web4TalkOpenPayload(uint8_t *out, size_t cap, uint8_t format, uint32_t talk, bool resume, uint32_t heldS)
{
    if (!out || cap < TALK_OPEN_LEN) return 0;
    uint16_t h = heldS > 65535 ? 65535 : (uint16_t)heldS;
    const uint8_t p[TALK_OPEN_LEN] = {PIPE_TARGET_TALK, format, (uint8_t)(talk >> 24), (uint8_t)(talk >> 16), (uint8_t)(talk >> 8),
                                      (uint8_t)talk, (uint8_t)(resume ? 1 : 0), (uint8_t)(h >> 8), (uint8_t)h};
    memcpy(out, p, TALK_OPEN_LEN);
    return TALK_OPEN_LEN;
}

// TALK = 11, phone to watch: state(1) why(1) heard(2) sent(2) taken(2) text (UTF-8, cut to fit).
enum TalkPhone : uint8_t { TALK_PHONE_NONE = 0, TALK_PHONE_LIVE = 1, TALK_PHONE_STOP = 2, TALK_PHONE_HELD = 3 };
struct TalkState {
    uint8_t state, why;
    uint16_t heard, sent, taken;
    char text[100];
};
inline bool web4PipeTalk(const PipeFrame &f, TalkState &t)
{
    if (f.type != PIPE_TALK || f.len < 8 || f.data[0] > TALK_PHONE_HELD) return false;
    t.state = f.data[0];
    t.why = f.data[1];
    t.heard = (uint16_t)((f.data[2] << 8) | f.data[3]);
    t.sent = (uint16_t)((f.data[4] << 8) | f.data[5]);
    t.taken = (uint16_t)((f.data[6] << 8) | f.data[7]);
    size_t n = f.len - 8 < sizeof(t.text) - 1 ? f.len - 8 : sizeof(t.text) - 1;
    memcpy(t.text, f.data + 8, n);
    t.text[n] = 0;
    return true;
}

// VIEW = 12, watch to phone: page(1) row(1) idlen(1) id; seq ignored. 0 when it cannot be built.
inline size_t web4PipeView(uint8_t *out, size_t cap, uint8_t page, uint8_t row, const char *id)
{
    size_t idlen = id ? strlen(id) : 0;
    if (idlen > 128 || !out || cap < PIPE_HDR + 3 + idlen) return 0;
    uint8_t p[3 + 128] = {page, row, (uint8_t)idlen};
    if (idlen) memcpy(p + 3, id, idlen);
    return web4PipeBuild(out, cap, PIPE_PING_STREAM, PIPE_VIEW, 0, p, 3 + idlen);
}

// Why a talk ended, as the watch's own record, the TALKLOG frame and serial line (`TALK stop why=<n>`): the CLOSE reason
// when the watch sent one (0, 4, 5, 6, 7), else 8 the phone stopped it (TALK state 2: its why is kept beside), 9 the phone
// closed the stream, 10 the link was gone 2 minutes, 11 the microphone or encoder did not start, 12 the link is too small
// for sound, 13 the phone's app is too old for live talk (it refused the OPEN before any credit), 14 Web4 not reached
// (CLOSE reason 8). Update 20: 6 is "the phone took no sound for 2 minutes" (was 3 s); 10 is after 2 minutes (was at once).
enum TalkStop : uint8_t {
    TALK_GO = 255,
    TALK_STOP_PRESSED = 0,
    TALK_STOP_QUIET = 4,
    TALK_STOP_CAP = 5,
    TALK_STOP_GAVE_UP = 6,  // linked, but no frame accepted for 2 minutes
    TALK_STOP_BATTERY = 7,
    TALK_STOP_PHONE = 8,
    TALK_STOP_PHONE_CLOSED = 9,
    TALK_STOP_LINK = 10,    // the link gone, and no frame accepted for 2 minutes
    TALK_STOP_MIC = 11,
    TALK_STOP_MTU = 12,
    TALK_STOP_OLD_APP = 13,
    TALK_STOP_DOOR = 14,    // heard but not sent for 30 s
};

// The clocks of one talk. All times are the caller's milliseconds.
struct TalkRules {
    uint32_t startMs = 0, wordMs = 0, acceptMs = 0, behindMs = 0, unreadMs = 0, gapMs = 0;
    uint32_t heldMs = 0;    // time spent holding (gaps of TALK_STALL_MS or more), for the talk's record
    TalkState phone = {};
    uint32_t textHash = 0, lastDropped = 0;
    void begin(uint32_t now)
    {
        startMs = wordMs = acceptMs = now;
        behindMs = unreadMs = gapMs = heldMs = 0;
        memset(&phone, 0, sizeof(phone));
        textHash = 0;
        lastDropped = 0;
    }
    static uint32_t hash(const char *s)
    {
        uint32_t h = 2166136261u;
        for (; *s; s++) h = (h ^ (uint8_t)*s) * 16777619u;
        return h;
    }
    void onTalk(const TalkState &t, uint32_t now)  // a new word is a new phrase or changed words forming
    {
        uint32_t h = hash(t.text);
        if (t.heard != phone.heard || (h != textHash && t.text[0])) wordMs = now;
        textHash = h;
        phone = t;
        bool behind = t.state == TALK_PHONE_LIVE && t.heard > t.sent;
        if (!behind) behindMs = 0;
        else if (!behindMs) behindMs = now ? now : 1;  // 0 means "not running"; never a time ahead of now
        bool unread = t.taken > 0 && t.sent > t.taken;  // taken 0: the fallback road, nobody confirms reading
        if (!unread) unreadMs = 0;
        else if (!unreadMs) unreadMs = now ? now : 1;  // 0 means "not running"; never a time ahead of now
    }
    void onAccepted(uint32_t now)
    {
        if (now - acceptMs >= TALK_STALL_MS) heldMs += now - acceptMs;  // a hold ends
        acceptMs = now;
    }
    void onDropped(uint32_t totalDropped, uint32_t now)
    {
        if (totalDropped != lastDropped) gapMs = now ? now : 1;  // 0 means "not running"; never a time ahead of now
        lastDropped = totalDropped;
    }
    // The watch keeps the microphone on and the sound in memory: the link is gone, or no frame was accepted for 3 s.
    bool holding(uint32_t now, bool linkHeld) const { return !linkHeld || now - acceptMs >= TALK_STALL_MS; }
    // Time spent holding up to now, the hold under way included.
    uint32_t heldUpTo(uint32_t now, bool linkHeld) const { return heldMs + (holding(now, linkHeld) ? now - acceptMs : 0); }
    // The first rule that ends the talk, or TALK_GO. batteryPct < 0: no battery reading (on USB). A gap never ends a
    // talk before TALK_HOLD_MS; while the watch holds, the quiet clock and the door's wait stand still.
    TalkStop check(uint32_t now, bool linkHeld, int batteryPct, bool charging)
    {
        if (phone.state == TALK_PHONE_STOP) return TALK_STOP_PHONE;
        if (now - startMs >= TALK_CAP_MS) return TALK_STOP_CAP;
        if (now - acceptMs >= TALK_HOLD_MS) return linkHeld ? TALK_STOP_GAVE_UP : TALK_STOP_LINK;
        if (holding(now, linkHeld)) {
            wordMs = now;
            behindMs = 0;
        } else {
            if (behindMs && now - behindMs >= TALK_DOOR_MS) return TALK_STOP_DOOR;
            if (now - wordMs >= TALK_QUIET_MS) return TALK_STOP_QUIET;
        }
        if (batteryPct >= 0 && batteryPct <= TALK_BATTERY_LOW && !charging) return TALK_STOP_BATTERY;
        return TALK_GO;
    }
};

// The CLOSE reason the watch sends for a stop, or -1 when it sends none (the phone stopped it, or the link is gone).
inline int web4TalkCloseReason(TalkStop s)
{
    if (s == TALK_STOP_DOOR) return TALK_CLOSE_DOOR;
    return s == TALK_STOP_PRESSED || s == TALK_STOP_QUIET || s == TALK_STOP_CAP || s == TALK_STOP_GAVE_UP || s == TALK_STOP_BATTERY ? (int)s : -1;
}

// Why a talk ended when the phone closed its stream, or TALK_GO when it did not end: a CLOSE reason 3 (the phone lost the
// stream: a gap broke the frames' order, or the app started again) is a gap, and the watch opens the talk again. An app
// before live talk knows no target 4 and answers the OPEN at once with CLOSE reason 1, before any credit or frame (talk
// read, should 3): say to update it, not "the phone ended".
inline TalkStop web4TalkClosedWhy(uint8_t reason, bool phoneStopped, uint32_t framesSent, uint32_t credit)
{
    if (phoneStopped) return TALK_STOP_PHONE;
    if (reason == PIPE_CLOSE_PROTOCOL) return TALK_GO;
    return reason == PIPE_CLOSE_REFUSED && !framesSent && !credit ? TALK_STOP_OLD_APP : TALK_STOP_PHONE_CLOSED;
}

// The phone's sentences for TALK state 2 and 3 (PIPE.md); the phone's own text is used for a why not listed.
inline const char *web4TalkPhoneLine(uint8_t why)
{
    switch (why) {
    case 1: return "Stopped: unlock your phone";
    case 2: return "Stopped: allow speech in Web4 Relay";
    case 3: return "Stopped: speech is not available on your phone";
    case 4: return "Stopped: your phone is setting up speech. Try again in a minute.";
    case 5: return "Words stay on your phone: pair Web4 Relay with your account";
    case 6: return "Words stay on your phone: the watch is switched off for this account";
    case 7: return "Stopped: the phone cannot read the watch's sound";
    case 8: return "Stopped: speech failed on your phone";
    case 9: return "Stopped: live talk is off in Web4 Relay";
    case 10: return "Stopped: an hour is the most for one talk";
    case 11: return "Words wait on your phone until Web4 is ready";
    case 12: return "Stopped: Web4 has not turned the watch on for this account";
    case 13: return "Stopped: a newer talk took over";
    case 14: return "Stopped: your phone put Web4 Relay to sleep";
    default: return nullptr;
    }
}

// The plain line for a stop. phoneText is the phone's TALK text (already ASCII); unsentS the seconds of sound that never
// went (held when it ended, or dropped from a full ring). His own press says nothing unless sound was lost.
inline void web4TalkStopLine(TalkStop s, const TalkRules &r, bool linkHeld, const char *phoneText, uint32_t unsentS, char *out, size_t cap)
{
    if (!out || !cap) return;
    (void)linkHeld;
    char head[100];
    const char *t = "";
    switch (s) {
    case TALK_STOP_PRESSED: t = unsentS ? "Ended" : ""; break;
    case TALK_STOP_QUIET: t = "Stopped: quiet for 10 minutes"; break;
    case TALK_STOP_CAP: t = "Stopped: 60 minutes. Double press to go on."; break;
    case TALK_STOP_GAVE_UP: t = "Stopped: your phone took no sound for 2 minutes. Open Web4 Relay."; break;
    case TALK_STOP_DOOR: {
        unsigned w = r.phone.heard > r.phone.sent ? r.phone.heard - r.phone.sent : 0;
        snprintf(head, sizeof(head), "Stopped: Web4 not reached. %u phrase%s waiting.", w, w == 1 ? "" : "s");
        t = head;
        break;
    }
    case TALK_STOP_BATTERY: t = "Stopped: battery low"; break;
    case TALK_STOP_PHONE: {
        const char *l = web4TalkPhoneLine(r.phone.why);
        t = phoneText && phoneText[0] ? phoneText : l ? l : "Stopped by your phone";
        break;
    }
    case TALK_STOP_PHONE_CLOSED: t = "Stopped: the phone ended the talk"; break;
    case TALK_STOP_LINK: t = "Stopped: phone out of reach for 2 minutes"; break;
    case TALK_STOP_MIC: t = "Stopped: the microphone did not start"; break;
    case TALK_STOP_MTU: t = "Not started: the link to your phone is still setting up. Try again in a minute."; break;
    case TALK_STOP_OLD_APP: t = "Not started: update Web4 Relay on your phone"; break;
    default: break;
    }
    if (unsentS && t[0]) snprintf(out, cap, "%s. %u s not sent.", t, (unsigned)unsentS);
    else snprintf(out, cap, "%s", t);
    // "Ended. 4 s not sent." reads once; a sentence that already ends in a full stop keeps one
    for (char *p = strstr(out, ".. "); p; p = strstr(p, ".. ")) memmove(p, p + 1, strlen(p + 1) + 1);
}

// What the bar says while a talk is live: false green (text = his last words, or "Listening"), true amber (text =
// where the words are, or that the watch holds the sound). words is the phone's text, already ASCII; heldS the seconds
// of sound the watch holds now.
inline bool web4TalkBarWords(const TalkRules &r, uint32_t now, const char *words, bool linkHeld, uint32_t heldS, char *out, size_t cap)
{
    if (!out || !cap) return false;
    const TalkState &p = r.phone;
    if (r.holding(now, linkHeld)) {
        snprintf(out, cap, "Holding: %s. %u s held", linkHeld ? "phone not taking sound" : "phone out of reach", (unsigned)heldS);
        return true;
    }
    if (heldS >= 3) {  // the held sound is going: it drains at twice real time
        snprintf(out, cap, "Sending held sound: %u s", (unsigned)heldS);
        return true;
    }
    if (p.state == TALK_PHONE_HELD) {
        const char *l = web4TalkPhoneLine(p.why);
        snprintf(out, cap, "%s", l ? l : "Words stay on your phone");
        return true;
    }
    if (r.behindMs && now - r.behindMs >= 5000) {
        snprintf(out, cap, "Phone holding %u", (unsigned)(p.heard - p.sent));
        return true;
    }
    if (r.unreadMs && now - r.unreadMs >= 60000) {
        snprintf(out, cap, "Sent, team not reading");
        return true;
    }
    if (r.gapMs && now - r.gapMs < 10000) {
        snprintf(out, cap, "Sound gaps");
        return true;
    }
    snprintf(out, cap, "%s", words && words[0] ? words : "Listening");
    return false;
}

// The last 8 talk ends, newest first: kept in NVS (no words, no sound) and sent to the phone after every SYNC as
// TALKLOG = 13 (PIPE.md, update 20), so a lost talk names its cause without the serial cable.
struct TalkEnd {
    uint8_t cause;      // TalkStop
    uint8_t phoneWhy;   // the phone's TALK why when the phone stopped it (cause 8), else 0
    uint16_t seconds;   // the talk's length
    uint16_t heldS;     // time the watch spent holding in this talk
    uint16_t unsentS;   // sound that never went
    uint32_t at;        // the watch's clock (Unix seconds, UTC) when it ended; 0 when the clock was not set
};
static const uint8_t TALK_LOG_N = 8;
struct TalkLog {
    uint8_t n;
    TalkEnd e[TALK_LOG_N];
    void add(const TalkEnd &t)
    {
        if (n > TALK_LOG_N) n = TALK_LOG_N;  // a damaged record from NVS is cut, never overrun
        memmove(&e[1], &e[0], sizeof(TalkEnd) * (TALK_LOG_N - 1));
        e[0] = t;
        if (n < TALK_LOG_N) n++;
    }
};
inline uint16_t web4Sat16(uint32_t v) { return v > 65535 ? 65535 : (uint16_t)v; }

// TALKLOG = 13, watch to phone, stream 0xFF, seq = the SYNC's: version(1)=1 count(1), then count x 12 bytes, newest first:
// cause(1) phoneWhy(1) seconds(2) held(2) unsent(2) at(4), big-endian. As many as fit in maxPayload. 0 when none fit.
inline size_t web4PipeTalkLog(uint8_t *out, size_t cap, uint16_t seq, const TalkLog &l, size_t maxPayload)
{
    uint8_t p[2 + TALK_LOG_N * 12];
    size_t k = l.n > TALK_LOG_N ? TALK_LOG_N : l.n;
    if (maxPayload < 2) return 0;
    if (2 + k * 12 > maxPayload) k = (maxPayload - 2) / 12;
    p[0] = 1;
    p[1] = (uint8_t)k;
    for (size_t i = 0; i < k; i++) {
        const TalkEnd &t = l.e[i];
        uint8_t *q = p + 2 + i * 12;
        q[0] = t.cause;
        q[1] = t.phoneWhy;
        q[2] = (uint8_t)(t.seconds >> 8), q[3] = (uint8_t)t.seconds;
        q[4] = (uint8_t)(t.heldS >> 8), q[5] = (uint8_t)t.heldS;
        q[6] = (uint8_t)(t.unsentS >> 8), q[7] = (uint8_t)t.unsentS;
        q[8] = (uint8_t)(t.at >> 24), q[9] = (uint8_t)(t.at >> 16), q[10] = (uint8_t)(t.at >> 8), q[11] = (uint8_t)t.at;
    }
    return web4PipeBuild(out, cap, PIPE_PING_STREAM, PIPE_TALKLOG, seq, p, 2 + k * 12);
}

// ---------- the watch's side (web4_talk.cpp), called from main.cpp ----------
void web4TalkLoop();      // every loop: frames out, VIEW, the stop rules, the bar
bool web4TalkLive();      // a talk is on: Wi-Fi stays off, the screen never goes dark, no sleep
void web4TalkTest();      // serial "talk test": 10 s of microphone through the encoder, no link, counts printed
void web4TalkSelfTest();  // one SELFTEST line: the microphone driver and the talk flag
void web4TalkBoot();      // setup(): after a restart with the microphone on, the core dump is erased; the talk log is read
size_t web4TalkLogFrame(uint8_t *out, size_t cap, uint16_t seq, size_t maxPayload);  // TALKLOG after a SYNC (web4_ble.cpp)
// ... and provided by main.cpp:
void web4HwTalkStarting();  // Wi-Fi off for the whole talk
void web4HwTalkEnded();     // Wi-Fi may come back
