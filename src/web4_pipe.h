// The Bluetooth pipe's framing and credit counter, pure so test/logic_test.cpp checks them on any computer.
// Frame, both ways: stream(1) type(1) seq(2, big-endian) then up to MTU-7 payload bytes.
// The contract is PIPE.md (the iPhone app's, ruled by the pen), filling in the relay design's section 3.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum PipeType : uint8_t { PIPE_OPEN = 1, PIPE_DATA = 2, PIPE_CLOSE = 3, PIPE_CREDIT = 4, PIPE_PING = 5, PIPE_PONG = 6,
                          PIPE_ACT = 7, PIPE_ACK = 8, PIPE_LINE = 9,   // 7-9: v1c additions, PIPE.md "Additions (v1c)"
                          PIPE_SYNC = 10,                              // v1d, PIPE.md "Additions (v1d)"
                          PIPE_TALK = 11, PIPE_VIEW = 12,              // live talk, PIPE.md "Target 4"
                          PIPE_TALKLOG = 13,                           // update 20, watch to phone only (never parsed here)
                          PIPE_HID = 14,                               // update 21, phone (or the serial line) to watch
                          PIPE_KEY = 15 };                             // update 25, both ways: giving one app its key (web4_key.h)
static const size_t PIPE_HDR = 4;
static const uint8_t PIPE_STREAMS = 2;        // streams 0 and 1
static const uint8_t PIPE_PING_STREAM = 0xFF; // PING and PONG travel here and only here
static const uint8_t PIPE_TARGET_API = 1;
enum PipeClose : uint8_t { PIPE_CLOSE_NORMAL = 0, PIPE_CLOSE_REFUSED = 1, PIPE_CLOSE_NETWORK = 2, PIPE_CLOSE_PROTOCOL = 3 };

struct PipeFrame {
    uint8_t stream, type;
    uint16_t seq;
    const uint8_t *data;
    size_t len;
};

// False for a frame too short, of an unknown type, or on a stream that does not carry that type.
inline bool web4PipeParse(const uint8_t *b, size_t n, PipeFrame &f)
{
    if (!b || n < PIPE_HDR) return false;
    f.stream = b[0];
    f.type = b[1];
    f.seq = (uint16_t)((b[2] << 8) | b[3]);
    f.data = b + PIPE_HDR;
    f.len = n - PIPE_HDR;
    if (f.type < PIPE_OPEN || (f.type > PIPE_VIEW && f.type != PIPE_HID && f.type != PIPE_KEY)) return false;
    bool link = f.type >= PIPE_PING;  // PING, PONG, ACT, ACK, LINE, SYNC, TALK, VIEW, HID, KEY travel on the link stream only
    return link ? f.stream == PIPE_PING_STREAM : f.stream < PIPE_STREAMS;
}

// Writes one frame into out; returns its length, or 0 if it does not fit.
inline size_t web4PipeBuild(uint8_t *out, size_t cap, uint8_t stream, uint8_t type, uint16_t seq, const uint8_t *data, size_t len)
{
    if (!out || cap < PIPE_HDR + len) return 0;
    out[0] = stream;
    out[1] = type;
    out[2] = seq >> 8;
    out[3] = seq & 0xFF;
    if (len) memcpy(out + PIPE_HDR, data, len);
    return PIPE_HDR + len;
}

// Payload room in one notification or write: the ATT header takes 3 bytes, the frame header 4.
inline size_t web4PipeMaxPayload(uint16_t mtu) { return mtu > 7 ? mtu - 7 : 0; }

// CREDIT carries a 2-byte big-endian count; anything else is not a grant.
inline bool web4PipeCreditCount(const PipeFrame &f, uint16_t &n)
{
    if (f.type != PIPE_CREDIT || f.len != 2) return false;
    n = (uint16_t)((f.data[0] << 8) | f.data[1]);
    return true;
}

// The phone grants frames on a stream; the watch spends one per DATA frame there and never sends DATA beyond them.
// Control frames (PONG, OPEN, CLOSE) are not counted, so a PING is always answered. One counter per stream.
struct PipeCredits {
    uint32_t n = 0;
    void grant(uint16_t k) { n = n + k > 65535 ? 65535 : n + k; }
    bool take()
    {
        if (!n) return false;
        n--;
        return true;
    }
    void reset() { n = 0; }
};

// Test mode: DATA on stream 0 carrying "BURST" and one count byte asks for that many patterned DATA frames.
inline bool web4PipeBurstCount(const PipeFrame &f, uint8_t &n)
{
    if (f.stream != 0 || f.type != PIPE_DATA || f.len != 6 || memcmp(f.data, "BURST", 5) != 0) return false;
    n = f.data[5];
    return true;
}

// Test burst pattern: byte i of the frame with sequence s is (s + i) & 0xFF, so the phone can check order and content.
inline void web4PipeFill(uint8_t *p, size_t len, uint16_t seq)
{
    for (size_t i = 0; i < len; i++) p[i] = (uint8_t)(seq + i);
}

// ---------- v1c additions (PIPE.md "Additions (v1c)") ----------
// ACT, watch to phone, one action from the watch's screens, on the link stream, seq = the action's number.
// Payload of each piece: kind(1) part(1) idlen(1) id text-piece. part = piece index, bit 7 set on the last
// piece. Every piece repeats kind and id; the phone joins the text pieces of one seq in order.
// Writes piece `part` into out; returns the frame length, 0 when it cannot be built (no room, id too long,
// too many pieces). last tells whether this was the final piece.
static const uint8_t PIPE_ACT_LAST = 0x80;
inline size_t web4PipeActPiece(uint8_t *out, size_t cap, uint16_t seq, uint8_t kind, const char *id, const char *text,
                               size_t room, uint8_t part, bool &last)
{
    size_t idlen = id ? strlen(id) : 0, tlen = text ? strlen(text) : 0;
    if (idlen > 255 || room <= 3 + idlen || part >= PIPE_ACT_LAST) return 0;
    size_t per = room - 3 - idlen, off = (size_t)part * per;
    if (off > tlen || (off == tlen && tlen)) return 0;  // past the end (an empty text has one empty piece)
    size_t n = tlen - off < per ? tlen - off : per;
    last = off + n >= tlen;
    if (!last && part + 1 >= PIPE_ACT_LAST) return 0;
    uint8_t head[3] = {kind, (uint8_t)(part | (last ? PIPE_ACT_LAST : 0)), (uint8_t)idlen};
    if (!out || cap < PIPE_HDR + 3 + idlen + n) return 0;
    size_t len = web4PipeBuild(out, cap, PIPE_PING_STREAM, PIPE_ACT, seq, head, 3);
    memcpy(out + len, id, idlen);
    memcpy(out + len + idlen, text + off, n);
    return len + idlen + n;
}

// ACK, phone to watch: seq = the ACT's, payload 1 byte: 0 delivered to Web4OS, 1 refused, 2 Web4OS not reached.
enum PipeAck : uint8_t { PIPE_ACK_DELIVERED = 0, PIPE_ACK_REFUSED = 1, PIPE_ACK_UNREACHED = 2 };
inline bool web4PipeAck(const PipeFrame &f, uint8_t &result)
{
    if (f.type != PIPE_ACK || f.len != 1 || f.data[0] > PIPE_ACK_UNREACHED) return false;
    result = f.data[0];
    return true;
}

// LINE, phone to watch: a line from the OS agent. Payload buzz(1) fromlen(1) from text (UTF-8);
// buzz 0 none, 1 one short (to know), 2 two short (needs you), 3 one long (down). Copies are cut to fit.
inline bool web4PipeLine(const PipeFrame &f, uint8_t &buzz, char *from, size_t fromCap, char *text, size_t textCap)
{
    if (f.type != PIPE_LINE || f.len < 2 || f.data[0] > 3 || (size_t)f.data[1] > f.len - 2 || !fromCap || !textCap) return false;
    buzz = f.data[0];
    size_t fl = f.data[1], tl = f.len - 2 - fl;
    size_t a = fl < fromCap - 1 ? fl : fromCap - 1, b = tl < textCap - 1 ? tl : textCap - 1;
    memcpy(from, f.data + 2, a);
    from[a] = 0;
    memcpy(text, f.data + 2 + fl, b);
    text[b] = 0;
    return true;
}

// ---------- v1d addition (PIPE.md "Additions (v1d)") ----------
// SYNC, phone to watch, on the link stream: payload part(1) json-piece. part counts from 0, bit 7 set on the
// last piece; every piece of one SYNC has the same seq. The pieces joined are watch_sync's result object,
// at most 24,000 bytes. The watch answers once per SYNC with an ACK (same seq): 0 taken, 1 not.
static const size_t PIPE_SYNC_MAX = 24000;
enum PipeSyncFeed { PIPE_SYNC_MORE = 0, PIPE_SYNC_DONE = 1, PIPE_SYNC_FAILED = -1, PIPE_SYNC_IGNORED = -2 };
struct PipeSyncAsm {
    char *buf = nullptr;  // PIPE_SYNC_MAX + 1 bytes, given by the owner (PSRAM on the watch)
    size_t len = 0;
    uint16_t seq = 0, failedSeq = 0;
    uint8_t next = 0;     // the piece index expected next: 0..127 (a part 0 always starts anew, so no wrap)
    bool active = false, failed = false;
    // DONE: buf holds len bytes and a 0. FAILED (answer ACK 1, once per seq): too big, a piece missing, or more
    // than 128 pieces.
    // IGNORED: the rest of a SYNC that already failed, or a piece with no start. A new seq or a part 0 drops a
    // half-built one.
    int feed(uint16_t s, const uint8_t *p, size_t n)
    {
        if (!buf || !p || n < 1) return PIPE_SYNC_IGNORED;
        uint8_t part = p[0] & 0x7F;
        bool last = p[0] & 0x80;
        if (part == 0) {
            active = true;
            failed = false;
            seq = s;
            len = 0;
            next = 0;
        } else if (!active || s != seq) {
            active = false;
            if (failed && s == failedSeq) return PIPE_SYNC_IGNORED;
            return fail(s);  // a piece of a SYNC whose start was lost
        }
        if (part != next || len + (n - 1) > PIPE_SYNC_MAX) return fail(s);
        if (!last && part == 0x7F) return fail(s);  // a 129th piece would be part 0 again
        memcpy(buf + len, p + 1, n - 1);
        len += n - 1;
        next++;
        if (!last) return PIPE_SYNC_MORE;
        buf[len] = 0;
        active = false;
        return PIPE_SYNC_DONE;
    }
    int fail(uint16_t s)
    {
        active = false;
        failed = true;
        failedSeq = s;
        return PIPE_SYNC_FAILED;
    }
};

// ---------- update 21 (PIPE.md "Update 21"): HID = 14, the watch as the phone's keyboard, keys and pointer ----------
// Phone (or the serial line's "hid <hex>") to watch, on the link stream, no credit. seq is the event's number.
// On the pipe an 8-byte seal follows (update 25, web4KeyUnseal takes it off first).
// Payload kind(1) age(2) then by kind, all big-endian, dx dy wheel signed:
//   0 beat   nothing                         plays nothing: asks whether a key and a move could play now, holds the busy link
//   1 key    page(1) mods(1) usage(2)       page 7 keyboard (usage 0 to 0x65), 0x0C consumer (1 to 0x3FF, no mods)
//   2 type   ASCII, 1 to 200 bytes           printable, '\n' Enter, '\t' Tab; one press and release per character
//   3 point  buttons(1) dx(2) dy(2) wheel(1) one mouse report
//   4 glide  buttons(1) dx(2) dy(2) ms(2)    press, the move spread over ms (at most 5000), release
// age is how long ago the gesture was, in ms, when the last hop wrote the frame: the watch has no clock shared with
// the sender (it sets its own only from NTP on the charger), so the sender's clock measures the gesture's time.
// The watch answers ACK (same seq) on the pipe, or a "HID" line on serial: PipeHidAck.
enum PipeHidKind : uint8_t { HID_BEAT = 0, HID_KEY = 1, HID_TYPE = 2, HID_POINT = 3, HID_GLIDE = 4 };
enum PipeHidAck : uint8_t { HID_ACK_TAKEN = 0, HID_ACK_REFUSED = 1, HID_ACK_LATE = 2, HID_ACK_BAD = 3, HID_ACK_FULL = 4 };
enum HidReportId : uint8_t { HID_RID_KBD = 1, HID_RID_CONS = 2, HID_RID_MOUSE = 3 };
static const size_t HID_TYPE_MAX = 200;
static const uint16_t HID_GLIDE_MAX_MS = 5000, HID_STEP_MS = 15;  // a glide moves every 15 ms, the fastest interval asked
static const uint32_t HID_MAX_AGE_MS = 1000;                        // older than this: dropped, never played late
static const uint32_t HID_LETGO_MS = 1500;  // a key or button held this long with no report sent: the watch lets go itself
static const uint8_t HID_QUEUE = 8;         // commands waiting behind the one playing (one place more kept for a release)
static const uint8_t HID_MOD_SHIFT = 0x02;

struct HidCmd {
    uint8_t kind = 0, page = 0, mods = 0, buttons = 0, len = 0;
    uint16_t age = 0, usage = 0, ms = 0;
    int16_t dx = 0, dy = 0;
    int8_t wheel = 0;
    bool release = false;  // a point the walls refused, kept only to lower buttons (web4HidReleaseOnly)
    char text[HID_TYPE_MAX];
};

// US layout: one ASCII character to its key and modifiers; false for one the layout cannot type.
inline bool web4HidAscii(char c, uint8_t &mods, uint8_t &usage)
{
    static const char plain[] = "-=[]\\;'`,./", shifted[] = "_+{}|:\"~<>?", numShift[] = "!@#$%^&*()";
    static const uint8_t punct[] = {0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38};
    mods = 0;
    if (c >= 'a' && c <= 'z') usage = 0x04 + (c - 'a');
    else if (c >= 'A' && c <= 'Z') usage = 0x04 + (c - 'A'), mods = HID_MOD_SHIFT;
    else if (c >= '1' && c <= '9') usage = 0x1E + (c - '1');
    else if (c == '0') usage = 0x27;
    else if (c == '\n') usage = 0x28;
    else if (c == '\t') usage = 0x2B;
    else if (c == ' ') usage = 0x2C;
    else if (c && strchr(plain, c)) usage = punct[strchr(plain, c) - plain];
    else if (c && strchr(shifted, c)) usage = punct[strchr(shifted, c) - shifted], mods = HID_MOD_SHIFT;
    else if (c && strchr(numShift, c)) usage = 0x1E + (strchr(numShift, c) - numShift), mods = HID_MOD_SHIFT;
    else return false;
    return true;
}

// False for a frame that is not a whole, valid HID command (nothing of it is played).
inline bool web4PipeHid(const PipeFrame &f, HidCmd &c)
{
    if (f.type != PIPE_HID || f.len < 3) return false;
    const uint8_t *d = f.data + 3;
    size_t n = f.len - 3;
    c = HidCmd();
    c.kind = f.data[0];
    c.age = (uint16_t)((f.data[1] << 8) | f.data[2]);
    switch (c.kind) {
    case HID_BEAT:
        return !n;
    case HID_KEY:
        if (n != 4) return false;
        c.page = d[0];
        c.mods = d[1];
        c.usage = (uint16_t)((d[2] << 8) | d[3]);
        if (c.page == 0x07) return c.usage <= 0x65 && (c.usage || c.mods);
        return c.page == 0x0C && !c.mods && c.usage && c.usage <= 0x3FF;
    case HID_TYPE: {
        if (!n || n > HID_TYPE_MAX) return false;
        uint8_t m, u;
        for (size_t i = 0; i < n; i++)
            if (!web4HidAscii((char)d[i], m, u)) return false;
        memcpy(c.text, d, n);
        c.len = (uint8_t)n;
        return true;
    }
    case HID_POINT:
    case HID_GLIDE:
        if (n != (c.kind == HID_POINT ? 6u : 7u) || d[0] > 7) return false;
        c.buttons = d[0];
        c.dx = (int16_t)((d[1] << 8) | d[2]);
        c.dy = (int16_t)((d[3] << 8) | d[4]);
        if (c.dx == -32768 || c.dy == -32768) return false;  // the report's range is -32767 to 32767
        if (c.kind == HID_POINT) c.wheel = (int8_t)d[5];
        else c.ms = (uint16_t)((d[5] << 8) | d[6]);
        return c.ms <= HID_GLIDE_MAX_MS && c.wheel != -128;
    }
    return false;
}

// Which input report a command plays on (so the watch can ask whether the phone listens to it).
inline uint8_t web4HidReportId(const HidCmd &c)
{
    if (c.kind == HID_KEY && c.page == 0x0C) return HID_RID_CONS;
    return c.kind == HID_POINT || c.kind == HID_GLIDE ? HID_RID_MOUSE : HID_RID_KBD;
}

// The age wall and the order wall: an event older than HID_MAX_AGE_MS (its age plus the time the watch held it) is
// dropped, and so is one whose seq is not newer than the last taken within that time (a repeat or a late overtaker).
// After a second with nothing taken any seq starts anew, so a restarted sender is never locked out.
struct HidGate {
    uint16_t last = 0;
    uint32_t lastAt = 0;
    bool any = false;
    uint8_t check(uint16_t seq, uint16_t age, uint32_t heldMs, uint32_t now)
    {
        if (heldMs > HID_MAX_AGE_MS || age + heldMs > HID_MAX_AGE_MS) return HID_ACK_LATE;  // the first test keeps the sum from wrapping
        if (any && now - lastAt <= HID_MAX_AGE_MS && (int16_t)(seq - last) <= 0) return HID_ACK_LATE;
        last = seq;
        lastAt = now;
        any = true;
        return HID_ACK_TAKEN;
    }
};

// A point that a wall refuses (age, order or room) may still lower buttons: it is kept as a release with no movement,
// played as the buttons then held AND its own, so it can never press anything and never leaves a finger down.
// False for a command that cannot lower a button (a key, a type, a glide, a point holding all three).
inline bool web4HidReleaseOnly(HidCmd &c)
{
    if (c.kind != HID_POINT || c.buttons == 7) return false;
    c.dx = c.dy = 0;
    c.wheel = 0;
    c.release = true;
    return true;
}

// Commands waiting in order behind the one playing: HID_QUEUE taken ones, and one place more that only a release may
// use. A release after a release becomes one (their buttons ANDed, as each says "at most these stay down"), so the
// last place is held by a release whenever it is used and a release is never refused for room.
struct HidQueue {
    HidCmd q[HID_QUEUE + 1];
    uint8_t head = 0, count = 0;
    bool push(const HidCmd &c)
    {
        HidCmd &tail = q[(head + count + HID_QUEUE) % (HID_QUEUE + 1)];
        if (c.release && count && tail.release) {
            tail.buttons &= c.buttons;
            return true;
        }
        if (count >= HID_QUEUE + (c.release ? 1 : 0)) return false;
        q[(head + count++) % (HID_QUEUE + 1)] = c;
        return true;
    }
    bool pop(HidCmd &c)
    {
        if (!count) return false;
        c = q[head];
        head = (head + 1) % (HID_QUEUE + 1);
        count--;
        return true;
    }
};

// The walls for one parsed command, then the queue. The answer is the walls' (2 late or out of order, 4 no room) even
// when a refused point goes in as a release; kept says it did. linked: the link is held and the phone subscribed to
// the command's report (with no link the phone has let go of everything itself).
inline uint8_t web4HidAdmit(HidGate &g, HidQueue &q, HidCmd c, uint16_t seq, uint32_t heldMs, uint32_t now, bool linked, bool &kept)
{
    kept = false;
    uint8_t a = g.check(seq, c.age, heldMs, now);
    if (a != HID_ACK_TAKEN && !web4HidReleaseOnly(c)) return a;
    if (!linked) return HID_ACK_REFUSED;
    if (c.kind == HID_BEAT) return a;  // nothing to play, so no place taken
    if (!c.release && !q.push(c)) {
        if (!web4HidReleaseOnly(c)) return HID_ACK_FULL;
        a = HID_ACK_FULL;
    }
    if (c.release) kept = q.push(c);  // never false: the place kept for releases
    return a;
}

// One input report: id and its bytes as the report map lays them out (keyboard 8, consumer 2, mouse 6; little-endian).
struct HidReport {
    uint8_t id = 0, len = 0;
    uint8_t b[8] = {};
};

// Plays one command as reports, one at a time: report(r) is report i, gapMs() the wait before it, next() moves on.
struct HidPlay {
    HidCmd c;
    uint16_t i = 0, n = 0, steps = 0;
    // heldButtons: the mouse buttons the phone holds now; a release plays them AND its own, or nothing if none would drop.
    void start(const HidCmd &cmd, uint8_t heldButtons = 0)
    {
        c = cmd;
        i = 0;
        steps = c.kind == HID_GLIDE ? (c.ms / HID_STEP_MS ? c.ms / HID_STEP_MS : 1) : 0;
        n = c.kind == HID_KEY ? 2 : c.kind == HID_TYPE ? 2 * c.len : c.kind == HID_POINT ? 1 : c.kind == HID_GLIDE ? steps + 2 : 0;
        if (c.release) {
            n = (heldButtons & ~c.buttons) ? 1 : 0;
            c.buttons &= heldButtons;
        }
    }
    bool busy() const { return i < n; }
    void next() { i++; }
    uint32_t gapMs() const { return c.kind == HID_GLIDE && i > 0 ? HID_STEP_MS : 0; }
    static void mouse(HidReport &r, uint8_t buttons, int32_t dx, int32_t dy, int8_t wheel)
    {
        r.id = HID_RID_MOUSE;
        r.len = 6;
        uint8_t b[6] = {buttons, (uint8_t)(dx & 0xFF), (uint8_t)((dx >> 8) & 0xFF), (uint8_t)(dy & 0xFF), (uint8_t)((dy >> 8) & 0xFF), (uint8_t)wheel};
        memcpy(r.b, b, 6);
    }
    bool report(HidReport &r) const
    {
        if (!busy()) return false;
        r = HidReport();
        bool press = (i & 1) == 0;
        switch (c.kind) {
        case HID_KEY:
            if (c.page == 0x0C) {
                r.id = HID_RID_CONS;
                r.len = 2;
                if (press) r.b[0] = c.usage & 0xFF, r.b[1] = c.usage >> 8;
            } else {
                r.id = HID_RID_KBD;
                r.len = 8;
                if (press) r.b[0] = c.mods, r.b[2] = (uint8_t)c.usage;
            }
            return true;
        case HID_TYPE:
            r.id = HID_RID_KBD;
            r.len = 8;
            if (press) web4HidAscii(c.text[i / 2], r.b[0], r.b[2]);
            return true;
        case HID_POINT:
            mouse(r, c.buttons, c.dx, c.dy, c.wheel);
            return true;
        case HID_GLIDE:
            if (i == 0) mouse(r, c.buttons, 0, 0, 0);            // the press, where the pointer is
            else if (i == n - 1) mouse(r, 0, 0, 0, 0);           // the release, where the move ended
            else mouse(r, c.buttons, (int32_t)c.dx * i / steps - (int32_t)c.dx * (i - 1) / steps,
                       (int32_t)c.dy * i / steps - (int32_t)c.dy * (i - 1) / steps, 0);
            return true;
        }
        return false;
    }
};

// What the phone holds now, from the reports sent (a key, a consumer key, mouse buttons), and the let-go: when
// something is held and no report has gone for HID_LETGO_MS (a lost release, a stalled loop), the zero report to send.
struct HidHeld {
    bool kbd = false, cons = false;
    uint8_t buttons = 0;
    uint32_t at = 0;  // when the last report went (a let-go's own release does not move it)
    void sent(const HidReport &r, uint32_t now, bool letGo = false)
    {
        bool any = false;
        for (uint8_t k = 0; k < r.len && k < sizeof(r.b); k++) any |= r.b[k] != 0;
        if (r.id == HID_RID_KBD) kbd = any;
        else if (r.id == HID_RID_CONS) cons = any;
        else if (r.id == HID_RID_MOUSE) buttons = r.b[0];
        if (!letGo) at = now;
    }
    bool any() const { return kbd || cons || buttons; }
    bool letGo(HidReport &r, uint32_t now) const
    {
        if (!any() || now - at < HID_LETGO_MS) return false;
        r = HidReport();
        if (buttons) HidPlay::mouse(r, 0, 0, 0, 0);
        else if (kbd) r.id = HID_RID_KBD, r.len = 8;
        else r.id = HID_RID_CONS, r.len = 2;
        return true;
    }
};

// "hid <hex>" on the serial line: hex pairs (either case, no spaces) into out; the byte count, or 0 if not clean hex or too long.
inline size_t web4HexBytes(const char *hex, uint8_t *out, size_t cap)
{
    size_t n = 0;
    auto nib = [](char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1; };
    for (; hex && hex[0]; hex += 2) {
        int h = nib(hex[0]), l = hex[1] ? nib(hex[1]) : -1;
        if (h < 0 || l < 0 || n >= cap) return 0;
        out[n++] = (uint8_t)(h << 4 | l);
    }
    return n;
}
