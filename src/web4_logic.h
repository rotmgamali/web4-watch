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
