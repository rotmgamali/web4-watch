// Update 21 (BRIEF-WATCH-UPDATE-21-HID.md): the HID frame's parser, the age and order wall, the reports a command plays
// and the serial hex, on the host, beside logic_test.cpp and u20_test.cpp:
//   g++ -std=c++17 -I src test/u21_test.cpp -o /tmp/u21 && /tmp/u21
// Red first: -DBASE keeps only the asserts written in update 20's names (the parser must take type 14), so the file
// builds against update 20's headers and fails there by assertion; the rest has no update 20 names and fails to build.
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
