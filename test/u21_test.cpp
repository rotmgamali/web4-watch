// Update 21 (BRIEF-WATCH-UPDATE-21-HID.md): the HID frame's parser, the age and order wall, the reports a command plays
// and the serial hex, on the host, beside logic_test.cpp and u20_test.cpp:
//   g++ -std=c++17 -I src test/u21_test.cpp -o /tmp/u21 && /tmp/u21
// Red first: -DBASE keeps only the asserts written in update 20's names (the parser must take type 14), so the file
// builds against update 20's headers and fails there by assertion; the rest has no update 20 names and fails to build.
// Fix round 1 (groups 7 and 8, must 3): red is the file failing to build against fbe2fe89's headers (none of the
// names exist there), not an assertion.
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <string>
#include "web4_pipe.h"

static PipeFrame frame(const std::string &b)
{
    PipeFrame f;
    bool ok = web4PipeParse((const uint8_t *)b.data(), b.size(), f);
    assert(ok);
    return f;
}

int main()
{
    // 1. the frame: type 14 on the link stream only; TALKLOG (13) is still the watch's own and refused
    {
        const uint8_t hid[] = {0xFF, 14, 0, 1, 1, 0, 0, 0x0C, 0, 0, 0x40}, hidOn0[] = {0, 14, 0, 1}, talklog[] = {0xFF, 13, 0, 0};
        PipeFrame f;
        assert(web4PipeParse(hid, sizeof(hid), f) && f.type == 14 && f.seq == 1 && f.len == 7);
        assert(!web4PipeParse(hidOn0, sizeof(hidOn0), f) && !web4PipeParse(talklog, sizeof(talklog), f));
    }
#ifndef BASE
    HidCmd c;
    // 2. the parser: whole and valid, or nothing
    {
        std::string h("\xFF\x0E\x00\x05", 4);
        assert(web4PipeHid(frame(h + std::string("\x01\x00\x10\x07\x02\x00\x16", 7)), c) && c.kind == HID_KEY && c.age == 16 &&
               c.page == 7 && c.mods == 2 && c.usage == 0x16);
        assert(!web4PipeHid(frame(h + std::string("\x01\x00\x00\x07\x00\x00\x66", 7)), c));       // past the map's 0x65
        assert(!web4PipeHid(frame(h + std::string("\x01\x00\x00\x07\x00\x00\x00", 7)), c));       // no key, no modifier
        assert(web4PipeHid(frame(h + std::string("\x01\x00\x00\x0C\x00\x02\x21", 7)), c) && c.usage == 0x221);  // AC Search
        assert(!web4PipeHid(frame(h + std::string("\x01\x00\x00\x0C\x02\x00\x40", 7)), c));       // consumer with a modifier
        assert(!web4PipeHid(frame(h + std::string("\x01\x00\x00\x0C\x00\x04\x00", 7)), c));       // past 0x3FF
        assert(!web4PipeHid(frame(h + std::string("\x01\x00\x00\x09\x00\x00\x40", 7)), c));       // no such page
        assert(!web4PipeHid(frame(h + std::string("\x01\x00\x00\x07\x00\x16", 6)), c));           // short
        assert(web4PipeHid(frame(h + std::string("\x02\x00\x00Settings", 11)), c) && c.kind == HID_TYPE && c.len == 8 &&
               memcmp(c.text, "Settings", 8) == 0);
        assert(!web4PipeHid(frame(h + std::string("\x02\x00\x00", 3)), c));                       // empty text
        assert(!web4PipeHid(frame(h + std::string("\x02\x00\x00" "a\x01", 5)), c));               // a control byte
        assert(!web4PipeHid(frame(h + std::string("\x02\x00\x00\xC3\xA9", 5)), c));               // not ASCII
        assert(web4PipeHid(frame(h + std::string("\x02\x00\x00", 3) + std::string(200, 'a')), c) && c.len == 200);
        assert(!web4PipeHid(frame(h + std::string("\x02\x00\x00", 3) + std::string(201, 'a')), c));
        assert(web4PipeHid(frame(h + std::string("\x03\x00\x00\x01\xFF\x38\x00\xC8\xFF", 9)), c) && c.kind == HID_POINT &&
               c.buttons == 1 && c.dx == -200 && c.dy == 200 && c.wheel == -1);
        assert(!web4PipeHid(frame(h + std::string("\x03\x00\x00\x01\x80\x00\x00\x00\x00", 9)), c));  // -32768
        assert(!web4PipeHid(frame(h + std::string("\x03\x00\x00\x08\x00\x00\x00\x00\x00", 9)), c));  // a fourth button
        assert(!web4PipeHid(frame(h + std::string("\x03\x00\x00\x00\x00\x00\x00\x00\x80", 9)), c));  // wheel -128
        assert(web4PipeHid(frame(h + std::string("\x04\x00\x00\x01\x00\x64\xFF\xCE\x00\x96", 10)), c) && c.kind == HID_GLIDE &&
               c.dx == 100 && c.dy == -50 && c.ms == 150);
        assert(!web4PipeHid(frame(h + std::string("\x04\x00\x00\x01\x00\x64\xFF\xCE\x13\x89", 10)), c));  // 5001 ms
        assert(!web4PipeHid(frame(h + std::string("\x09\x00\x00", 3)), c));                       // no such kind
        assert(!web4PipeHid(frame(h + std::string("\x01\x00", 2)), c));                           // no age
        PipeFrame ping = frame(std::string("\xFF\x05\x00\x01w4", 6));
        assert(!web4PipeHid(ping, c));
    }
    // 3. US layout
    {
        uint8_t m, u;
        assert(web4HidAscii('a', m, u) && u == 0x04 && m == 0 && web4HidAscii('S', m, u) && u == 0x16 && m == HID_MOD_SHIFT);
        assert(web4HidAscii('1', m, u) && u == 0x1E && web4HidAscii('0', m, u) && u == 0x27 && m == 0);
        assert(web4HidAscii('!', m, u) && u == 0x1E && m == HID_MOD_SHIFT && web4HidAscii(')', m, u) && u == 0x27 && m == HID_MOD_SHIFT);
        assert(web4HidAscii(' ', m, u) && u == 0x2C && web4HidAscii('\n', m, u) && u == 0x28 && web4HidAscii('\t', m, u) && u == 0x2B);
        assert(web4HidAscii('?', m, u) && u == 0x38 && m == HID_MOD_SHIFT && web4HidAscii('/', m, u) && u == 0x38 && m == 0);
        assert(web4HidAscii('"', m, u) && u == 0x34 && m == HID_MOD_SHIFT && web4HidAscii('~', m, u) && u == 0x35 && m == HID_MOD_SHIFT);
        assert(!web4HidAscii('\x7F', m, u) && !web4HidAscii('\0', m, u) && !web4HidAscii('\r', m, u));
        for (int ch = 0x20; ch < 0x7F; ch++) assert(web4HidAscii((char)ch, m, u) && u >= 0x04 && u <= 0x65);  // every printable
    }
    // 4. the reports a command plays
    {
        HidPlay p;
        HidReport r;
        std::string h("\xFF\x0E\x00\x01", 4);
        assert(web4PipeHid(frame(h + std::string("\x01\x00\x00\x07\x02\x00\x16", 7)), c) && web4HidReportId(c) == HID_RID_KBD);
        p.start(c);
        assert(p.n == 2 && p.report(r) && r.id == 1 && r.len == 8 && r.b[0] == 2 && r.b[1] == 0 && r.b[2] == 0x16 && p.gapMs() == 0);
        p.next();
        assert(p.report(r) && r.id == 1 && r.b[0] == 0 && r.b[2] == 0);  // the release
        p.next();
        assert(!p.busy() && !p.report(r));
        assert(web4PipeHid(frame(h + std::string("\x01\x00\x00\x0C\x00\x02\x21", 7)), c) && web4HidReportId(c) == HID_RID_CONS);
        p.start(c);
        assert(p.report(r) && r.id == 2 && r.len == 2 && r.b[0] == 0x21 && r.b[1] == 0x02);  // little-endian
        p.next();
        assert(p.report(r) && r.b[0] == 0 && r.b[1] == 0);
        assert(web4PipeHid(frame(h + std::string("\x02\x00\x00" "Ab", 5)), c));
        p.start(c);
        assert(p.n == 4 && p.report(r) && r.b[0] == HID_MOD_SHIFT && r.b[2] == 0x04);
        p.next();
        assert(p.report(r) && r.b[0] == 0 && r.b[2] == 0);
        p.next();
        assert(p.report(r) && r.b[0] == 0 && r.b[2] == 0x05);
        assert(web4PipeHid(frame(h + std::string("\x03\x00\x00\x01\xFF\x38\x00\xC8\xFF", 9)), c) && web4HidReportId(c) == HID_RID_MOUSE);
        p.start(c);
        assert(p.n == 1 && p.report(r) && r.id == 3 && r.len == 6 && r.b[0] == 1 && r.b[1] == 0x38 && r.b[2] == 0xFF && r.b[3] == 0xC8 &&
               r.b[4] == 0 && r.b[5] == 0xFF);
        // a glide of +100, -50 over 150 ms: press in place, 10 moves 15 ms apart that add up exactly, release
        assert(web4PipeHid(frame(h + std::string("\x04\x00\x00\x01\x00\x64\xFF\xCE\x00\x96", 10)), c));
        p.start(c);
        assert(p.n == 12 && p.report(r) && r.b[0] == 1 && !r.b[1] && !r.b[2] && !r.b[3] && !r.b[4] && p.gapMs() == 0);
        int sx = 0, sy = 0;
        for (p.next(); p.i < p.n - 1; p.next()) {
            assert(p.report(r) && r.b[0] == 1 && p.gapMs() == HID_STEP_MS);
            sx += (int16_t)(r.b[1] | r.b[2] << 8);
            sy += (int16_t)(r.b[3] | r.b[4] << 8);
        }
        assert(sx == 100 && sy == -50);
        assert(p.report(r) && r.b[0] == 0 && !r.b[1] && !r.b[3] && p.gapMs() == HID_STEP_MS);  // the release, held to the end
        p.next();
        assert(!p.busy());
        assert(web4PipeHid(frame(h + std::string("\x04\x00\x00\x01\x00\x07\x00\x00\x00\x00", 10)), c));  // 0 ms: one move
        p.start(c);
        assert(p.n == 3);
        // a negative odd glide still lands exactly
        assert(web4PipeHid(frame(h + std::string("\x04\x00\x00\x01\xFF\x9D\x00\x00\x00\x64", 10)), c));  // -99 over 100 ms
        p.start(c);
        sx = 0;
        for (p.next(); p.i < p.n - 1; p.next()) p.report(r), sx += (int16_t)(r.b[1] | r.b[2] << 8);
        assert(p.steps == 6 && sx == -99);
    }
    // 5. the age and order wall: a late tap never lands
    {
        HidGate g;
        assert(g.check(10, 0, 0, 5000) == HID_ACK_TAKEN);
        assert(g.check(11, 1001, 0, 5010) == HID_ACK_LATE);       // too old when it was sent
        assert(g.check(12, 900, 101, 5020) == HID_ACK_LATE);      // old enough once the watch held it
        assert(g.check(13, 900, 100, 5030) == HID_ACK_TAKEN);     // exactly one second: still taken
        assert(g.check(13, 0, 0, 5040) == HID_ACK_LATE);          // a repeat
        assert(g.check(12, 0, 0, 5050) == HID_ACK_LATE);          // an older one overtaken
        assert(g.check(14, 0, 0, 5060) == HID_ACK_TAKEN);
        assert(g.check(1, 0, 0, 6061) == HID_ACK_TAKEN);          // a second of quiet: a restarted sender starts anew
        HidGate w;
        assert(w.check(0xFFFF, 0, 0, 100) == HID_ACK_TAKEN && w.check(0, 0, 0, 110) == HID_ACK_TAKEN);  // the wrap
        assert(w.check(0xFFFF, 0, 0, 120) == HID_ACK_LATE);
        assert(w.check(5, 0xFFFF, 0xFFFFFFF0u, 130) == HID_ACK_LATE);  // no overflow on huge ages
    }
    // 6. the serial line's hex
    {
        uint8_t b[8];
        assert(web4HexBytes("FF0e0001", b, sizeof(b)) == 4 && b[0] == 0xFF && b[1] == 0x0E && b[3] == 1);
        assert(web4HexBytes("FF0", b, sizeof(b)) == 0 && web4HexBytes("FG", b, sizeof(b)) == 0 && web4HexBytes("FF 0E", b, sizeof(b)) == 0);
        assert(web4HexBytes("000102030405060708", b, sizeof(b)) == 0 && web4HexBytes("", b, sizeof(b)) == 0 && web4HexBytes(nullptr, b, 8) == 0);
    }
    // 7. fix round 1, must 3: a release is never dropped for age, order or room (READ-WATCH-UPDATE-21.md)
    {
        std::string h("\xFF\x0E\x00\x05", 4);
        HidCmd down, up, late, hover, all, key, glide;
        assert(web4PipeHid(frame(h + std::string("\x03\x00\x00\x01\x00\x0A\x00\x00\x00", 9)), down));   // button 1, +10
        assert(web4PipeHid(frame(h + std::string("\x03\x00\x00\x00\x00\x14\x00\x00\x00", 9)), up));     // release, +20
        assert(web4PipeHid(frame(h + std::string("\x03\x05\xDC\x00\x00\x14\x00\x00\x00", 9)), late));   // release, age 1500
        assert(web4PipeHid(frame(h + std::string("\x03\x05\xDC\x01\x00\x14\x00\x00\x00", 9)), hover));  // button 1, age 1500
        assert(web4PipeHid(frame(h + std::string("\x03\x00\x00\x07\x00\x00\x00\x00\x00", 9)), all));
        assert(web4PipeHid(frame(h + std::string("\x01\x05\xDC\x07\x00\x00\x28", 7)), key));            // Enter, age 1500
        assert(web4PipeHid(frame(h + std::string("\x04\x05\xDC\x01\x00\x64\x00\x00\x00\x96", 10)), glide));
        // only a point can be a release; one holding all three buttons lowers nothing
        HidCmd t = up;
        assert(web4HidReleaseOnly(t) && t.release && t.dx == 0 && t.dy == 0 && t.wheel == 0 && t.buttons == 0);
        t = all;
        assert(!web4HidReleaseOnly(t));
        t = key;
        assert(!web4HidReleaseOnly(t));
        t = glide;
        assert(!web4HidReleaseOnly(t));
        // age: a late point goes in as a release with no movement, still answered 2; a late key or glide is dropped
        HidGate g;
        HidQueue q;
        bool kept;
        assert(web4HidAdmit(g, q, down, 1, 0, 1000, true, kept) == HID_ACK_TAKEN && !kept && q.count == 1);
        assert(web4HidAdmit(g, q, late, 2, 0, 1010, true, kept) == HID_ACK_LATE && kept && q.count == 2);
        assert(web4HidAdmit(g, q, key, 3, 0, 1020, true, kept) == HID_ACK_LATE && !kept && q.count == 2);
        assert(web4HidAdmit(g, q, glide, 4, 0, 1030, true, kept) == HID_ACK_LATE && !kept && q.count == 2);
        // order: a repeat of the release is still kept (it can only lower buttons)
        assert(web4HidAdmit(g, q, up, 1, 0, 1040, true, kept) == HID_ACK_LATE && kept);
        // no link, no subscription: refused, release or not (with no link the phone has let go itself)
        assert(web4HidAdmit(g, q, late, 9, 0, 1050, false, kept) == HID_ACK_REFUSED && !kept);
        // room: eight waiting refuse a press (4, kept only as a release with no movement), never a release; releases in a
        // row become one, so room never runs out
        HidQueue f;
        HidGate g2;
        for (int i = 0; i < HID_QUEUE; i++) assert(web4HidAdmit(g2, f, down, 10 + i, 0, 2000, true, kept) == HID_ACK_TAKEN);
        HidCmd r3 = up;
        r3.buttons = 3;
        assert(web4HidAdmit(g2, f, r3, 20, 0, 2000, true, kept) == HID_ACK_FULL && kept && f.count == HID_QUEUE + 1);
        for (int i = 0; i < 30; i++) {
            HidCmd r = up;
            r.buttons = i ? 0 : 2;  // the first keeps button 2 at most; the next ones lower all
            assert(web4HidAdmit(g2, f, r, 21 + i, 0, 2000, true, kept) == HID_ACK_FULL && kept && f.count == HID_QUEUE + 1);
            assert(f.q[(f.head + f.count - 1) % (HID_QUEUE + 1)].buttons == (i ? 0 : 2));
        }
        assert(web4HidAdmit(g2, f, down, 60, 0, 2000, true, kept) == HID_ACK_FULL && kept && f.count == HID_QUEUE + 1);
        HidCmd o;
        for (int i = 0; i < HID_QUEUE; i++) assert(f.pop(o) && !o.release && o.buttons == 1 && o.dx == 10);
        assert(f.pop(o) && o.release && o.buttons == 0 && !o.dx && !f.pop(o));  // the merged release, last, as it came
        assert(web4HidAdmit(g2, f, down, 61, 0, 2000, true, kept) == HID_ACK_TAKEN && !kept && f.count == 1);
        // a release kept in its place plays after the press queued before it
        HidQueue q2;
        HidGate g3;
        assert(web4HidAdmit(g3, q2, down, 70, 0, 3000, true, kept) == HID_ACK_TAKEN);
        assert(web4HidAdmit(g3, q2, late, 71, 0, 3000, true, kept) == HID_ACK_LATE && kept);
        assert(q2.pop(o) && !o.release && q2.pop(o) && o.release);
        // played: the buttons held AND its own, no movement; with nothing to lower it plays nothing (a late press never lands)
        HidPlay p;
        HidReport r;
        t = late;
        web4HidReleaseOnly(t);
        p.start(t, 1);
        assert(p.n == 1 && p.report(r) && r.id == HID_RID_MOUSE && r.b[0] == 0 && !r.b[1] && !r.b[2] && !r.b[3] && !r.b[4] && !r.b[5]);
        t.buttons = 2;
        p.start(t, 3);
        assert(p.n == 1 && p.report(r) && r.b[0] == 2);  // a partial release keeps the button still held
        t = hover;
        assert(web4HidReleaseOnly(t));
        p.start(t, 0);
        assert(!p.busy());
        p.start(t, 1);
        assert(!p.busy());  // button 1 is already held: nothing to lower
        p.start(down, 0);
        assert(p.n == 1 && p.report(r) && r.b[0] == 1 && r.b[1] == 10);  // an ordinary point is unchanged
    }
    // 8. fix round 1, must 3: the watch lets go by itself of anything held 1.5 s with no report
    {
        HidHeld k;
        HidReport r, press;
        assert(!k.any() && !k.letGo(r, 100000));
        HidPlay::mouse(press, 1, 5, 0, 0);
        k.sent(press, 1000);
        assert(k.any() && k.buttons == 1);
        assert(!k.letGo(r, 1000 + HID_LETGO_MS - 1));
        assert(k.letGo(r, 1000 + HID_LETGO_MS) && r.id == HID_RID_MOUSE && r.len == 6 && !r.b[0]);
        k.sent(r, 2500, true);
        assert(!k.any() && !k.letGo(r, 100000));
        // a key and a consumer key held too (a stalled press): each let go in turn, at once
        HidReport kb, cs;
        kb.id = HID_RID_KBD, kb.len = 8, kb.b[2] = 0x28;
        cs.id = HID_RID_CONS, cs.len = 2, cs.b[0] = 0x40;
        k.sent(press, 3000), k.sent(kb, 3000), k.sent(cs, 3000);
        int n = 0;
        while (k.letGo(r, 4500)) {
            assert(r.len && !r.b[0] && !r.b[2]);
            k.sent(r, 4500, true);
            n++;
        }
        assert(n == 3 && !k.any());
        // a report still going out keeps it held: no let-go while a drag moves
        k.sent(press, 5000);
        k.sent(press, 6400);
        assert(!k.letGo(r, 7000) && k.letGo(r, 7900));
        // a release report clears it
        HidReport rel;
        HidPlay::mouse(rel, 0, 3, 0, 0);
        k.sent(rel, 8000);
        assert(!k.any());
    }
#endif
    printf("u21_test: all passed%s\n",
#ifdef BASE
           " (BASE)"
#else
           ""
#endif
    );
    return 0;
}
