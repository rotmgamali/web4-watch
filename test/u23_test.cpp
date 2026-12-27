// Update 23's battery rules (src/web4_batt.h), on the host:
//   g++ -std=c++17 -I src test/u23_test.cpp -o /tmp/u23 && /tmp/u23
// Red first: update 21 has no web4_batt.h, so the file does not build there.
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <vector>
#include "web4_batt.h"

// A flash part: erased bytes read 0xFF and a write can only clear bits, as the real one.
struct Flash {
    std::vector<uint8_t> b = std::vector<uint8_t>(WEB4_BATT_N * sizeof(Web4BattRec), 0xFF);
    int erases = 0;
    bool dead = false;
    bool read(uint32_t s, Web4BattRec &r) { memcpy(&r, &b[s * sizeof r], sizeof r); return !dead; }
    bool write(uint32_t s, const Web4BattRec &r)
    {
        for (size_t i = 0; i < sizeof r; i++) b[s * sizeof r + i] &= ((const uint8_t *)&r)[i];
        return !dead;
    }
    bool erase(uint32_t s)
    {
        assert(s % WEB4_BATT_PER_SECTOR == 0);
        memset(&b[s * sizeof(Web4BattRec)], 0xFF, WEB4_BATT_PER_SECTOR * sizeof(Web4BattRec));
        erases++;
        return !dead;
    }
};

static Web4BattRec rec(uint8_t pct, uint8_t flags = 0)
{
    Web4BattRec r = {};
    r.pct = pct;
    r.flags = flags;
    r.mv = 3000 + pct * 10;
    r.span = flags & WEB4_BATT_FIRST ? 0 : 600;
    r.asleep = r.span / 2;
    r.link = r.span;
    r.screen = r.span / 60;
    return r;
}

static bool txt(int pct, bool cable, bool charging, const char *want)
{
    char t[24];
    web4BattText(t, sizeof t, pct, cable, charging);
    if (strcmp(t, want)) printf("got \"%s\", want \"%s\"\n", t, want);
    return !strcmp(t, want);
}

int main()
{
    // sleep: dark, on battery, nothing going on; each single reason holds it awake
    assert(web4MayDoze(Web4Busy()));
    for (int i = 0; i < 6; i++) {
        Web4Busy b;
        bool *why[6] = {&b.screenOn, &b.usb, &b.wifi, &b.talk, &b.pairing, &b.link};
        *why[i] = true;
        assert(!web4MayDoze(b));
    }
    Web4Busy c;
    c.dozeCrashes = 1;
    assert(web4MayDoze(c));
    c.dozeCrashes = 2;
    assert(!web4MayDoze(c));
    assert(web4MsTo(500, 400) == 100 && web4MsTo(400, 400) == 0 && web4MsTo(300, 400) == 0);
    assert(web4MsTo(50, 0xFFFFFFF0u) == 66);  // over the wrap

    // the words: never a bare percent on the cable
    assert(txt(0, true, true, "Charging 0%") && txt(82, true, true, "Charging 82%"));
    assert(txt(100, true, false, "Charged 100%") && txt(60, true, false, "On cable 60%"));
    assert(txt(82, false, false, "82%") && txt(10, false, false, "10%") && txt(9, false, false, "Low 9%"));
    assert(txt(-1, true, false, "no battery"));

    // low battery: one warning under 10%, saving under 5%, off after three readings under the cut
    {
        Web4Low l;
        assert(l.step(10, 3600, 3300, false, true) == WEB4_LOW_NONE);
        assert(l.step(9, 3600, 3300, false, false) == WEB4_LOW_NONE && !l.warned);  // a pairing is on the screen: it waits
        assert(l.step(9, 3600, 3300, false, true) == WEB4_LOW_WARN && !l.saving);
        assert(l.step(10, 3600, 3300, false, true) == WEB4_LOW_NONE);
        assert(l.step(9, 3600, 3300, false, true) == WEB4_LOW_NONE);  // once
        l.step(4, 3500, 3300, false, true);
        assert(l.saving);
        assert(l.step(3, 3290, 3300, false, true) == WEB4_LOW_NONE && l.step(3, 3290, 3300, false, true) == WEB4_LOW_NONE);
        assert(l.step(3, 3310, 3300, false, true) == WEB4_LOW_NONE);  // a sag that recovers starts the count again
        assert(l.step(3, 3290, 3300, false, true) == WEB4_LOW_NONE && l.step(3, 3290, 3300, false, true) == WEB4_LOW_NONE);
        assert(l.step(3, 3290, 3300, false, true) == WEB4_LOW_OFF);
        assert(l.step(3, 3290, 3300, true, true) == WEB4_LOW_NONE && !l.saving && !l.warned);  // the cable clears it all
        assert(l.step(9, 3600, 3300, false, true) == WEB4_LOW_WARN);
        assert(l.step(-1, 0, 3300, false, true) == WEB4_LOW_NONE);  // no battery to read: never a power-off
    }

    // the ring: empty, one stretch, a restart, the wrap, a torn write, a dead flash
    {
        Flash f;
        Web4BattRing<Flash> r(f);
        Web4BattSum s;
        r.begin();
        assert(r.next == 1 && !web4BattLatest(r, s));
        assert(r.add(rec(90, WEB4_BATT_FIRST)) && f.erases == 1);
        assert(!web4BattLatest(r, s));  // no time in it yet
        for (int i = 1; i <= 6; i++) assert(r.add(rec(90 - i)));
        assert(r.add(rec(83, WEB4_BATT_LAST)));
        assert(web4BattLatest(r, s) && s.secs == 4200 && s.asleep == 2100 && s.link == 4200 && s.screen == 70);
        assert(s.pctFrom == 90 && s.pctTo == 83 && s.mvFrom == 3900 && s.mvTo == 3830);
        assert(r.add(rec(100, WEB4_BATT_FIRST)) && r.add(rec(99)));
        assert(web4BattLatest(r, s) && s.secs == 600 && s.pctFrom == 100 && s.pctTo == 99);  // the newest only

        Web4BattRing<Flash> again(f);  // a restart finds its place
        again.begin();
        assert(again.next == r.next && again.next == 11);

        memset(&f.b[10 * sizeof(Web4BattRec)], 0x00, 7);  // the power went mid-write in the next place
        assert(again.add(rec(98)));
        Web4BattRec q;
        assert(!again.get(11, q) && again.get(12, q) && q.pct == 98 && again.next == 13);
        assert(web4BattLatest(again, s) && s.secs == 1200 && s.pctTo == 98);

        for (int i = 0; i < 3000; i++) assert(again.add(rec(50)));  // almost three times round
        assert(again.oldest() == again.next - WEB4_BATT_N);
        Web4BattRing<Flash> third(f);
        third.begin();
        assert(third.next == again.next && third.get(third.next - 1, q) && q.pct == 50);
        assert(web4BattLatest(third, s) && s.pctFrom == 50);  // its first record is gone: what is left
        assert(f.erases == (int)((again.next - 2) / WEB4_BATT_PER_SECTOR + 1));  // a sector once in 128 records

        f.dead = true;
        assert(!third.add(rec(1)));
    }
    puts("u23_test ok");
    return 0;
}
