// The iPhone's notification feed (ANCS): the 8-byte event, the attribute request and the reply reassembly.
// Pure, so test/logic_test.cpp checks it on any computer. Apple's ANCS specification; research 2 section 1.2.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum { ANCS_ADDED = 0, ANCS_MODIFIED = 1, ANCS_REMOVED = 2 };
enum { ANCS_SILENT = 1, ANCS_IMPORTANT = 2, ANCS_PREEXISTING = 4, ANCS_POSITIVE = 8, ANCS_NEGATIVE = 16 };
enum { ANCS_ATTR_APP = 0, ANCS_ATTR_TITLE = 1, ANCS_ATTR_MESSAGE = 3 };
static const uint8_t ANCS_REQUEST_ATTRS = 3;  // app id, title, message

struct AncsEvent {
    uint8_t id, flags, cat, count;
    uint32_t uid;
};

// Notification Source: exactly 8 bytes, or it is not an event.
inline bool web4AncsEvent(const uint8_t *b, size_t n, AncsEvent &e)
{
    if (!b || n != 8) return false;
    e.id = b[0];
    e.flags = b[1];
    e.cat = b[2];
    e.count = b[3];
    e.uid = (uint32_t)b[4] | ((uint32_t)b[5] << 8) | ((uint32_t)b[6] << 16) | ((uint32_t)b[7] << 24);
    return true;
}

// Fetch text only for new notifications; old ones replayed on connect are not news.
inline bool web4AncsWanted(const AncsEvent &e) { return e.id == ANCS_ADDED && !(e.flags & ANCS_PREEXISTING); }
// What the Notification Source callback queues: an 8-byte event that is not the connect-time replay (Added with
// PreExisting, never fetched). Removed and Modified events are kept, whatever their flags.
inline bool web4AncsKeep(const uint8_t *d, size_t n) { return d && n == 8 && !(d[0] == ANCS_ADDED && (d[1] & ANCS_PREEXISTING)); }
inline bool web4AncsBuzz(const AncsEvent &e) { return web4AncsWanted(e) && !(e.flags & ANCS_SILENT); }

// Get Notification Attributes (command 0): app id, then title and message with the most bytes we take.
inline size_t web4AncsRequest(uint8_t out[12], uint32_t uid, uint16_t titleMax, uint16_t msgMax)
{
    const uint8_t b[12] = {0, (uint8_t)uid, (uint8_t)(uid >> 8), (uint8_t)(uid >> 16), (uint8_t)(uid >> 24),
                           ANCS_ATTR_APP, ANCS_ATTR_TITLE, (uint8_t)titleMax, (uint8_t)(titleMax >> 8),
                           ANCS_ATTR_MESSAGE, (uint8_t)msgMax, (uint8_t)(msgMax >> 8)};
    memcpy(out, b, sizeof(b));
    return sizeof(b);
}

// The longest prefix of s[0..n) no longer than cap that ends on a whole UTF-8 character
// (Apple may cut a character at the length we ask for, and so may we).
inline size_t web4Utf8Fit(const uint8_t *s, size_t n, size_t cap)
{
    size_t m = n < cap ? n : cap, i = 0;
    while (i < m) {
        uint8_t c = s[i];
        size_t w = c < 0xC0 ? 1 : c < 0xE0 ? 2 : c < 0xF0 ? 3 : 4;
        if (i + w > m) break;
        i += w;
    }
    return i;
}

// The reply arrives on Data Source, cut into pieces when longer than one notification; this joins them.
struct AncsReply {
    uint8_t buf[512];
    size_t len = 0;
    void reset() { len = 0; }
    // 1 complete, 0 needs more, -1 not a reply to uid or too long (then reset and drop it).
    int feed(const uint8_t *b, size_t n, uint32_t uid)
    {
        if (len + n > sizeof(buf)) return -1;
        memcpy(buf + len, b, n);
        len += n;
        if (len < 5) return 0;
        uint32_t got = (uint32_t)buf[1] | ((uint32_t)buf[2] << 8) | ((uint32_t)buf[3] << 16) | ((uint32_t)buf[4] << 24);
        if (buf[0] != 0 || got != uid) return -1;
        size_t at = 5;
        for (uint8_t i = 0; i < ANCS_REQUEST_ATTRS; i++) {
            if (at + 3 > len) return 0;
            at += 3 + (buf[at + 1] | (buf[at + 2] << 8));
            if (at > len) return 0;
        }
        return 1;
    }
    // Copies attribute id as a C string, cut to fit and never mid-character; false if absent.
    bool attr(uint8_t id, char *out, size_t cap) const
    {
        if (!out || !cap) return false;
        out[0] = 0;
        for (size_t at = 5; at + 3 <= len;) {
            size_t n = buf[at + 1] | (buf[at + 2] << 8);
            if (at + 3 + n > len) return false;
            if (buf[at] == id) {
                n = web4Utf8Fit(buf + at + 3, n, cap - 1);
                memcpy(out, buf + at + 3, n);
                out[n] = 0;
                return true;
            }
            at += 3 + n;
        }
        return false;
    }
};
