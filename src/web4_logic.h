// Pure helpers with no hardware, so test/logic_test.cpp can check them on any computer.
#pragma once
#include <math.h>
#include <stddef.h>
#include <stdint.h>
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
