// Update 23, the battery: the parts with no hardware in them (test/u23_test.cpp checks them on any computer).
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

// The chip sleeps between Bluetooth moments (the link stays held) only when nothing here needs it awake. Never on the
// cable: the port must answer.
struct Web4Busy {
    bool screenOn = false, usb = false, wifi = false, talk = false, pairing = false, link = false;  // link: a glide, typing, a burst
    uint8_t dozeCrashes = 0;  // two crashes while it slept: awake (a short battery, not a restart loop) until the cable is in
};
inline bool web4MayDoze(const Web4Busy &b) { return !(b.screenOn || b.usb || b.wifi || b.talk || b.pairing || b.link || b.dozeCrashes >= 2); }

// Milliseconds from now to at; 0 once it has come. Both are millis() readings, so the 49-day wrap is safe.
inline uint32_t web4MsTo(uint32_t at, uint32_t now) { return (int32_t)(at - now) > 0 ? at - now : 0; }

// Fast advertising goes slow once its time is up. Never while a new start is still waiting (the wait after a refused
// pairing): advertising then would let a phone link before the old link was cleared away.
inline bool web4AdvSlow(bool linked, bool fast, bool waiting, uint32_t now, uint32_t until)
{
    return !linked && fast && !waiting && (int32_t)(now - until) > 0;
}

// The battery in words: a percent never stands alone where it could be read as a fault ("0%" on the cable).
static const int WEB4_LOW_PCT = 10, WEB4_SAVE_PCT = 5;
inline void web4BattText(char *out, size_t cap, int pct, bool onCable, bool charging)
{
    if (pct < 0) snprintf(out, cap, "no battery");
    else if (charging) snprintf(out, cap, "Charging %d%%", pct);
    else if (onCable) snprintf(out, cap, "%s %d%%", pct >= 95 ? "Charged" : "On cable", pct);
    else snprintf(out, cap, "%s%d%%", pct < WEB4_LOW_PCT ? "Low " : "", pct);
}

// Low battery, one step a minute: under 10% one warning, under 5% saving (no Wi-Fi, no pointer), and off before the
// power chip cuts the watch dead: three readings in a row under offMv.
enum Web4LowStep : uint8_t { WEB4_LOW_NONE, WEB4_LOW_WARN, WEB4_LOW_OFF };
struct Web4Low {
    bool warned = false, saving = false;
    uint8_t under = 0;
    // mayWarn false (a pairing or a talk is on the screen): the warning waits, the rest does not.
    Web4LowStep step(int pct, float mv, float offMv, bool usb, bool mayWarn)
    {
        if (usb || pct < 0) {  // on the cable, or no battery to read: a clean start
            *this = Web4Low();
            return WEB4_LOW_NONE;
        }
        under = mv < offMv ? under + 1 : 0;
        if (under >= 3) return WEB4_LOW_OFF;
        saving = pct < WEB4_SAVE_PCT;
        if (pct >= WEB4_LOW_PCT || warned || !mayWarn) return WEB4_LOW_NONE;
        warned = true;
        return WEB4_LOW_WARN;
    }
};

// ---------- the proof: what the battery really did, kept in flash ----------
// One record every ten minutes on battery, one as it leaves the cable and one as it comes back. The ring is the last
// 32 KB of the unused "ffat" partition: 1,024 records are a week; a sector is erased once in 128 records.
enum { WEB4_BATT_FIRST = 1, WEB4_BATT_LAST = 2, WEB4_BATT_PHONE = 4 };  // flags; PHONE: a phone was linked as it was written
static const uint32_t WEB4_BATT_MAGIC = 0x57344232;  // "W4B2"
static const uint32_t WEB4_BATT_N = 1024, WEB4_BATT_PER_SECTOR = 128, WEB4_BATT_EVERY_MS = 600000;
struct Web4BattRec {
    uint32_t n;                          // running number from 1
    uint32_t utc;                        // 0: the clock was not set
    uint16_t span, screen, asleep, link; // seconds since the record before: all of it, screen on, chip asleep, phone linked
    uint16_t mv;
    uint8_t pct, flags;
    uint16_t touches, tilts;             // what woke it, in the same time
    uint32_t seq;                        // the firmware's update number: before and after
    uint32_t magic;                      // last, so a record cut short is not taken
};
static_assert(sizeof(Web4BattRec) == 32, "a record is 32 bytes: 128 to a flash sector");

// F: read(slot, rec), write(slot, rec), erase(slot of a sector's first record), each false if the flash refused.
template <class F> struct Web4BattRing {
    F &f;
    uint32_t next = 1;
    explicit Web4BattRing(F &flash) : f(flash) {}
    bool get(uint32_t n, Web4BattRec &r) { return n && f.read((n - 1) % WEB4_BATT_N, r) && r.magic == WEB4_BATT_MAGIC && r.n == n; }
    uint32_t oldest() const { return next > WEB4_BATT_N ? next - WEB4_BATT_N : 1; }
    void begin()
    {
        next = 1;
        Web4BattRec r;
        for (uint32_t s = 0; s < WEB4_BATT_N; s++)
            if (f.read(s, r) && r.magic == WEB4_BATT_MAGIC && r.n >= next && (r.n - 1) % WEB4_BATT_N == s) next = r.n + 1;
    }
    bool add(Web4BattRec r)
    {
        // A place that is not blank (a write cut short by the power) is passed over; a new sector is erased first.
        for (uint32_t tries = 0; tries < WEB4_BATT_PER_SECTOR; tries++, next++) {
            uint32_t s = (next - 1) % WEB4_BATT_N;
            if (s % WEB4_BATT_PER_SECTOR == 0) {
                if (!f.erase(s)) return false;
            } else {
                Web4BattRec was;
                if (!f.read(s, was)) return false;
                bool blank = true;
                for (size_t i = 0; i < sizeof(was); i++) blank &= ((const uint8_t *)&was)[i] == 0xFF;
                if (!blank) continue;
            }
            r.n = next++;
            r.magic = WEB4_BATT_MAGIC;
            return f.write(s, r);
        }
        return false;
    }
};

// The latest stretch on battery, added up from the ring: from its FIRST record to the newest.
struct Web4BattSum {
    uint32_t secs = 0, screen = 0, asleep = 0, link = 0;
    int pctFrom = -1, pctTo = -1;
    uint16_t mvFrom = 0, mvTo = 0;
};
template <class F> bool web4BattLatest(Web4BattRing<F> &ring, Web4BattSum &sum)
{
    sum = Web4BattSum();
    Web4BattRec r;
    for (uint32_t n = ring.next - 1; n >= ring.oldest() && n; n--) {
        if (!ring.get(n, r)) continue;
        if (sum.pctTo < 0) {
            sum.pctTo = r.pct;
            sum.mvTo = r.mv;
        }
        sum.pctFrom = r.pct;
        sum.mvFrom = r.mv;
        if (r.flags & WEB4_BATT_FIRST) return sum.secs > 0;
        sum.secs += r.span;
        sum.screen += r.screen;
        sum.asleep += r.asleep;
        sum.link += r.link;
    }
    return sum.secs > 0;  // its first record is already overwritten: what is left of it
}
