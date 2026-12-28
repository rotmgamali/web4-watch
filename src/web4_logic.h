// Pure helpers with no hardware, so test/logic_test.cpp can check them on any computer.
#pragma once
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

// Wi-Fi rules: a network name is 1-32 bytes; a password is empty (open network) or 8-63 characters.
inline bool web4CredsValid(const char *ssid, const char *pass)
{
    size_t s = ssid ? strlen(ssid) : 0, p = pass ? strlen(pass) : 0;
    return s >= 1 && s <= 32 && (p == 0 || (p >= 8 && p <= 63));
}

// Root mean square of 16-bit samples; 0 for an empty buffer.
inline float web4Rms(const int16_t *s, size_t n)
{
    if (!s || n == 0) return 0;
    double sum = 0;
    for (size_t i = 0; i < n; i++) sum += (double)s[i] * s[i];
    return (float)sqrt(sum / n);
}

// Level meter 0-100: 30 dB (room hush) maps to 0, 80 dB (shouting close) to 100.
inline int web4MicLevel(float rms)
{
    if (rms < 1) return 0;
    float db = 20.0f * log10f(rms);
    int level = (int)((db - 30.0f) * 2.0f);
    return level < 0 ? 0 : level > 100 ? 100 : level;
}

// Network names come from the air: escape them before they go into the setup page.
template <class S> void web4AppendEscaped(S &out, const char *in)
{
    for (; in && *in; ++in) {
        switch (*in) {
        case '&': out += "&amp;"; break;
        case '<': out += "&lt;"; break;
        case '>': out += "&gt;"; break;
        case '"': out += "&quot;"; break;
        case '\'': out += "&#39;"; break;
        default: out += *in;
        }
    }
}

// Average battery current from the gauge's percent drop: the power chip has no current sensor, so this is
// the only reading it gives. -1 until a run is long enough (10 min) and the percent has moved.
inline float web4AvgMa(float pctStart, float pctEnd, uint32_t seconds, float capacityMah)
{
    if (seconds < 600 || pctEnd >= pctStart) return -1;
    return (pctStart - pctEnd) / 100.0f * capacityMah * 3600.0f / seconds;
}

// ---------- the update manifest: {"seq":2,"version":"1.0.1","size":123,"sha256":"<64 hex>","url":"https://..."} ----------
// A tiny reader for our own flat manifest (no nesting, no escapes in values); anything else is refused.
inline const char *web4JsonFind(const char *json, const char *key)
{
    if (!json || !key) return nullptr;
    size_t k = strlen(key);
    for (const char *p = strchr(json, '"'); p; p = strchr(p + 1, '"')) {
        if (strncmp(p + 1, key, k) == 0 && p[k + 1] == '"') {
            p += k + 2;
            while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
            if (*p != ':') return nullptr;
            p++;
            while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
            return p;
        }
    }
    return nullptr;
}

inline bool web4JsonStr(const char *json, const char *key, char *out, size_t cap)
{
    const char *p = web4JsonFind(json, key);
    if (!p || *p != '"' || !cap) return false;
    const char *e = strchr(p + 1, '"');
    if (!e || memchr(p + 1, '\\', e - p - 1) || (size_t)(e - p - 1) >= cap) return false;
    memcpy(out, p + 1, e - p - 1);
    out[e - p - 1] = 0;
    return true;
}

inline bool web4JsonUint(const char *json, const char *key, uint32_t &v)
{
    const char *p = web4JsonFind(json, key);
    if (!p || *p < '0' || *p > '9') return false;
    uint64_t n = 0;
    for (; *p >= '0' && *p <= '9'; p++) {
        n = n * 10 + (*p - '0');
        if (n > 0xFFFFFFFFull) return false;
    }
    v = (uint32_t)n;
    return true;
}

// 64 hex characters into 32 bytes; false for anything else.
inline bool web4HexSha(const char *hex, uint8_t out[32])
{
    if (!hex || strlen(hex) != 64) return false;
    for (int i = 0; i < 64; i++) {
        char c = hex[i];
        int v = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
        if (v < 0) return false;
        out[i / 2] = (uint8_t)((i % 2) ? (out[i / 2] | v) : (v << 4));
    }
    return true;
}

// v1d read, must 1: a link is trusted only if it is encrypted, authenticated and bonded, and a bond made on this
// link (a pairing ran on it) only if his press on the watch confirmed this same link. A bond from before needs no press.
inline bool web4KeepBond(bool authOk, bool pairedHere, bool pressedHere) { return authOk && (!pairedHere || pressedHere); }
// Smooth read, must 1: the bonds to delete, whether the link is still up or already gone: one made with no digits
// (Just Works), or one made on that link that his press did not confirm. A bond from before is never deleted.
inline bool web4DropBond(bool justWorks, bool authOk, bool pairedHere, bool pressedHere)
{
    return justWorks || (authOk && pairedHere && !pressedHere);
}

// An update is taken only if it is newer than what runs, is not the one that already failed, fits the slot,
// and comes over https.
inline bool web4UpdateWanted(uint32_t seq, uint32_t running, uint32_t badSeq, uint32_t size, uint32_t slot, const char *url)
{
    return seq > running && seq != badSeq && size > 0 && size <= slot && url && strncmp(url, "https://", 8) == 0;
}

// Network work (a Wi-Fi scan, the Web4 check, the update check) runs on the screen's loop and stops it for seconds:
// only on the charger, with the screen dark and no talk (BRIEF-WATCH-FREEZE). On the wrist Wi-Fi stays off.
inline bool web4NetQuiet(bool usb, bool screenOff, bool talkLive) { return usb && screenOff && !talkLive; }

// Never start a download that cannot finish (v1c could not open the image's connection after the manifest's):
// nullptr when there is room, else why not, in words for the log. One secure connection needs about 48 KB with two whole ~16.7 KB
// buffers (the framework's mbedTLS has a fixed 16 KB record size and no variable buffers, so they cannot be made
// smaller); tlsInPsram says the updater moved mbedTLS to PSRAM. Wi-Fi and lwIP always take inside memory.
static const uint32_t WEB4_OTA_TLS_FREE = 48u * 1024, WEB4_OTA_TLS_BLOCK = 17u * 1024;
static const uint32_t WEB4_OTA_NET_FREE = 24u * 1024, WEB4_OTA_NET_BLOCK = 8u * 1024;
inline const char *web4OtaNoRoom(uint32_t freeInt, uint32_t bigInt, uint32_t freePsram, uint32_t bigPsram, bool tlsInPsram)
{
    if (tlsInPsram) {
        if (freePsram < WEB4_OTA_TLS_FREE || bigPsram < WEB4_OTA_TLS_BLOCK) return "too little PSRAM for the secure connection";
        if (freeInt < WEB4_OTA_NET_FREE) return "too little inside memory left for Wi-Fi";
        if (bigInt < WEB4_OTA_NET_BLOCK) return "inside memory too broken up for Wi-Fi";
        return nullptr;
    }
    if (freeInt < WEB4_OTA_TLS_FREE + WEB4_OTA_NET_FREE) return "too little inside memory for the secure connection";
    if (bigInt < WEB4_OTA_TLS_BLOCK) return "inside memory too broken up for the secure connection";
    return nullptr;
}

// 24-bit colour to the screen's RGB565 with a 4x4 ordered dither, so the cover art's soft glows
// do not band on a 16-bit panel. x, y pick the threshold; the same pixel always gives the same value.
inline uint16_t web4To565(int x, int y, uint8_t r, uint8_t g, uint8_t b)
{
    static const uint8_t BAYER[16] = {0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5};
    int t = BAYER[(y & 3) * 4 + (x & 3)];  // 0..15
    int r5 = (r + (t >> 1)) >> 3, g6 = (g + (t >> 2)) >> 2, b5 = (b + (t >> 1)) >> 3;
    if (r5 > 31) r5 = 31;
    if (g6 > 63) g6 = 63;
    if (b5 > 31) b5 = 31;
    return (uint16_t)((r5 << 11) | (g6 << 5) | b5);
}

// Side button: two clicks within the window are a double press; one click alone is a single press,
// known only once the window has passed. Feed every click and poll every loop.
enum Web4Press { WEB4_PRESS_NONE = 0, WEB4_PRESS_SINGLE, WEB4_PRESS_DOUBLE };
struct Web4PressDetector {
    uint32_t windowMs = 450;
    uint32_t firstMs = 0;
    bool pending = false;
    Web4Press click(uint32_t now)
    {
        if (pending && now - firstMs <= windowMs) {
            pending = false;
            return WEB4_PRESS_DOUBLE;
        }
        pending = true;
        firstMs = now;
        return WEB4_PRESS_NONE;
    }
    Web4Press poll(uint32_t now)
    {
        if (pending && now - firstMs > windowMs) {
            pending = false;
            return WEB4_PRESS_SINGLE;
        }
        return WEB4_PRESS_NONE;
    }
};

// Listening timer text: seconds to "m:ss".
inline void web4Clock(char *out, size_t n, uint32_t seconds)
{
    if (!out || n < 2) return;
    unsigned m = seconds / 60, s = seconds % 60;
    if (m > 99) m = 99;
    out[0] = 0;
    char buf[8] = {(char)('0' + m / 10), (char)('0' + m % 10), ':', (char)('0' + s / 10), (char)('0' + s % 10), 0};
    const char *p = m < 10 ? buf + 1 : buf;
    strncpy(out, p, n - 1);
    out[n - 1] = 0;
}

// UTF-8 to the plain ASCII the watch's font can draw: curly quotes, dashes, the ellipsis and odd spaces become
// their plain forms, control characters become spaces, anything else outside ASCII becomes '?'. Always
// terminated; cut to fit (never in the middle of "...").
inline void web4Ascii(char *out, size_t cap, const char *in)
{
    if (!out || !cap) return;
    size_t o = 0;
    const unsigned char *p = (const unsigned char *)(in ? in : "");
    while (*p && o + 1 < cap) {
        uint32_t c = *p;
        int n = c < 0x80 ? 1 : (c >> 5) == 6 ? 2 : (c >> 4) == 14 ? 3 : (c >> 3) == 30 ? 4 : 0;
        bool ok = n > 0;
        for (int i = 1; ok && i < n; i++) ok = (p[i] & 0xC0) == 0x80;
        if (!ok) n = 1;
        else if (n > 1) {
            c &= 0xFF >> (n + 1);
            for (int i = 1; i < n; i++) c = (c << 6) | (p[i] & 0x3F);
        }
        p += n;
        const char *rep = !ok ? "?" : c == 0x2018 || c == 0x2019 || c == 0x201A || c == 0x2032 ? "'"
                        : c == 0x201C || c == 0x201D || c == 0x201E || c == 0x2033 ? "\""
                        : (c >= 0x2010 && c <= 0x2015) || c == 0x2212 ? "-"
                        : c == 0x2026 ? "..."
                        : c == 0xA0 || (c >= 0x2000 && c <= 0x200A) || c == 0x202F ? " "
                        : c == 0x200B || c == 0x200D || c == 0xFE0F ? ""
                        : c == '\n' ? "\n" : c < 0x20 || c == 0x7F ? " " : c < 0x80 ? nullptr : "?";
        if (!rep) {
            out[o++] = (char)c;
            continue;
        }
        size_t r = strlen(rep);
        if (o + r >= cap) break;
        memcpy(out + o, rep, r);
        o += r;
    }
    out[o] = 0;
}

// ---------- the clock's zone (watch_sync zone, an IANA name) ----------
// Only the few zones Web4's people use; any other name is shown as UTC and says so. None yet is Utah (update 30).
// shortcut: a table, not the tz database; add a row (and its daylight rule) when a new account's zone appears.
inline int64_t web4DaysFromCivil(int y, int m, int d)  // days since 1970-01-01 (H. Hinnant's algorithm)
{
    y -= m <= 2;
    int64_t era = (y >= 0 ? y : y - 399) / 400;
    int yoe = (int)(y - era * 400), doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
    return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468;
}

// The UTC second of US daylight time's start (second Sunday of March, 2:00 standard) or end (first Sunday of
// November, 2:00 daylight) in year y, for a zone stdMin minutes from UTC.
inline int64_t web4UsDstEdge(int y, bool start, int stdMin)
{
    int64_t first = web4DaysFromCivil(y, start ? 3 : 11, 1);
    int dow = (int)((first + 4) % 7);  // 1970-01-01 was a Thursday; 0 = Sunday
    int64_t sunday = first + (7 - dow) % 7 + (start ? 7 : 0);
    return sunday * 86400 + 2 * 3600 - (int64_t)(stdMin + (start ? 0 : 60)) * 60;
}

// Minutes from UTC at utc for zone (none yet: Utah); false (and 0) for a zone the watch does not know.
inline bool web4ZoneOffset(const char *zone, int64_t utc, int &offMin)
{
    static const struct { const char *name; int16_t stdMin; bool usDst; } Z[] = {
        {"UTC", 0, false},           {"Etc/UTC", 0, false},          {"America/Denver", -420, true},
        {"America/Phoenix", -420, false}, {"America/Los_Angeles", -480, true}, {"America/Chicago", -360, true},
        {"America/New_York", -300, true}, {"Asia/Makassar", 480, false},
    };
    offMin = 0;
    if (!zone || !zone[0]) zone = "America/Denver";
    for (const auto &z : Z) {
        if (strcmp(zone, z.name) != 0) continue;
        offMin = z.stdMin;
        if (z.usDst) {
            int64_t days = utc >= 0 ? utc / 86400 : (utc - 86399) / 86400;
            int y = 1970 + (int)(days / 365);  // close enough to find the year, then fixed below
            while (web4DaysFromCivil(y, 1, 1) > days) y--;
            while (web4DaysFromCivil(y + 1, 1, 1) <= days) y++;
            if (utc >= web4UsDstEdge(y, true, z.stdMin) && utc < web4UsDstEdge(y, false, z.stdMin)) offMin += 60;
        }
        return true;
    }
    return false;
}

// Home's clock and date for utc in zone: "9:41" and "Friday 18 December", with " UTC" after the date when the
// time shown is UTC (zone "UTC", or one the watch does not know). Before 2025 the clock is not set.
inline void web4ClockText(int64_t utc, const char *zone, char *clock, size_t clockCap, char *date, size_t dateCap)
{
    static const char *DAYS[] = {"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"};
    static const char *MONTHS[] = {"January", "February", "March", "April", "May", "June", "July",
                                   "August", "September", "October", "November", "December"};
    if (utc < 1735689600) {  // 2025-01-01: the clock chip was never set
        snprintf(clock, clockCap, "--:--");
        snprintf(date, dateCap, "Clock not set");
        return;
    }
    int off = 0;
    bool known = web4ZoneOffset(zone, utc, off);
    int64_t t = utc + (int64_t)off * 60, days = t / 86400;
    int secs = (int)(t % 86400);
    // civil from days (H. Hinnant)
    int64_t z = days + 719468, era = z / 146097;
    int doe = (int)(z - era * 146097), yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    int doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153;
    int d = doy - (153 * mp + 2) / 5 + 1, m = mp + (mp < 10 ? 3 : -9);
    snprintf(clock, clockCap, "%d:%02d", secs / 3600, secs / 60 % 60);
    snprintf(date, dateCap, "%s %d %s%s", DAYS[(days + 4) % 7], d, MONTHS[m - 1], !known || off == 0 ? " UTC" : "");  // only UTC is 0
}

// Update 25: the six digits as both screens show them, a space after the third.
inline void web4KeyDigits(char out[8], uint32_t number) { snprintf(out, 8, "%03u %03u", (unsigned)(number / 1000 % 1000), (unsigned)(number % 1000)); }
