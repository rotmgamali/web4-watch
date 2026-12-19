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

// An update is taken only if it is newer than what runs, is not the one that already failed, fits the slot,
// and comes over https.
inline bool web4UpdateWanted(uint32_t seq, uint32_t running, uint32_t badSeq, uint32_t size, uint32_t slot, const char *url)
{
    return seq > running && seq != badSeq && size > 0 && size <= slot && url && strncmp(url, "https://", 8) == 0;
}
