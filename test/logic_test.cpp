// Host check of src/web4_logic.h, web4_pipe.h, web4_ancs.h, web4_sync.h and web4_talk.h. Run on a build box after the firmware build
// (for ArduinoJson): g++ -std=c++17 -I src -I .pio/libdeps/twatchs3_sx1262/ArduinoJson/src test/logic_test.cpp -o /tmp/lt && /tmp/lt
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <string>
#include "web4_logic.h"
#include "web4_pipe.h"
#include "web4_ancs.h"
#include "web4_store.h"
#include "web4_sync.h"
#include "web4_talk.h"
#include "sync_example.h"

static Web4Store st, st2;  // big: kept off the stack
static char asmBuf[PIPE_SYNC_MAX + 1];

// Joins a whole SYNC as the phone sends it (pieces of `per` bytes after the part byte) and returns the last feed.
static int feedAll(PipeSyncAsm &a, uint16_t seq, const std::string &json, size_t per)
{
    int r = PIPE_SYNC_IGNORED;
    size_t off = 0;
    for (uint8_t part = 0;; part++) {
        size_t k = json.size() - off < per ? json.size() - off : per;
        std::string p(1, (char)((part & 0x7F) | (off + k >= json.size() ? 0x80 : 0)));
        p += json.substr(off, k);
        off += k;
        r = a.feed(seq, (const uint8_t *)p.data(), p.size());
        if (off >= json.size()) return r;
        assert(r == PIPE_SYNC_MORE);
    }
}

static bool parse(const std::string &j, Web4Store &d, Web4SyncMeta &m) { return web4SyncParse(j.c_str(), j.size(), d, m); }

int main()
{
    assert(web4CredsValid("home", ""));
    assert(web4CredsValid("home", "12345678"));
    assert(!web4CredsValid("home", "1234567"));
    assert(!web4CredsValid("", "12345678"));
    assert(!web4CredsValid("123456789012345678901234567890123", ""));
    assert(web4CredsValid("12345678901234567890123456789012", std::string(63, 'x').c_str()));
    assert(!web4CredsValid("home", std::string(64, 'x').c_str()));

    int16_t silent[4] = {0, 0, 0, 0}, loud[4] = {1000, -1000, 1000, -1000};
    assert(web4Rms(silent, 4) == 0 && web4Rms(nullptr, 0) == 0);
    assert(web4Rms(loud, 4) > 999.9f && web4Rms(loud, 4) < 1000.1f);
    assert(web4MicLevel(0) == 0 && web4MicLevel(10) == 0);
    assert(web4MicLevel(1000) == 60);      // 60 dB
    assert(web4MicLevel(32767) == 100);

    std::string out;
    web4AppendEscaped(out, "<b>Bob's \"net\" & co</b>");
    assert(out == "&lt;b&gt;Bob&#39;s &quot;net&quot; &amp; co&lt;/b&gt;");

    // battery estimate: 4% of 470 mAh over 4 h is 4.7 mA
    assert(web4AvgMa(100, 96, 4 * 3600, 470) > 4.69f && web4AvgMa(100, 96, 4 * 3600, 470) < 4.71f);
    assert(web4AvgMa(100, 100, 4 * 3600, 470) < 0 && web4AvgMa(100, 90, 599, 470) < 0);

    // bonds: a stored bond reconnects; a new one needs his press on that link; nothing unauthenticated
    assert(web4KeepBond(true, false, false));
    assert(web4KeepBond(true, true, true));
    assert(!web4KeepBond(true, true, false));
    assert(!web4KeepBond(false, false, false) && !web4KeepBond(false, true, true));
    // smooth read, must 1: the link dropped before bleLoop read the auth (paired and pressed were taken at auth time)
    assert(web4DropBond(false, true, true, false));    // a new bond, no press, link gone: deleted
    assert(!web4DropBond(false, true, true, true));    // a new bond he pressed for: kept
    assert(!web4DropBond(false, true, false, false));  // his phone's old bond reconnecting, link gone: never deleted
    assert(!web4DropBond(false, false, false, false)); // a failed reconnect of an old bond: never deleted
    assert(web4DropBond(true, false, false, false));   // Just Works: deleted

    // pipe framing
    PipeFrame f;
    const uint8_t ping[] = {0xFF, PIPE_PING, 0x12, 0x34, 'h', 'i'};
    assert(web4PipeParse(ping, sizeof(ping), f) && f.stream == 0xFF && f.type == PIPE_PING && f.seq == 0x1234 && f.len == 2 && f.data[1] == 'i');
    const uint8_t shortf[] = {0xFF, PIPE_PING, 1}, badType[] = {0, 7, 0, 0}, badStream[] = {2, PIPE_DATA, 0, 0}, zeroType[] = {0, 0, 0, 0};
    const uint8_t pingOn0[] = {0, PIPE_PING, 0, 0}, dataOnFF[] = {0xFF, PIPE_DATA, 0, 0}, data1[] = {1, PIPE_DATA, 0, 0};
    assert(!web4PipeParse(shortf, 3, f) && !web4PipeParse(badType, 4, f) && !web4PipeParse(badStream, 4, f) && !web4PipeParse(zeroType, 4, f));
    assert(!web4PipeParse(pingOn0, 4, f) && !web4PipeParse(dataOnFF, 4, f) && web4PipeParse(data1, 4, f));
    assert(!web4PipeParse(nullptr, 4, f));
    uint8_t fr[247];
    assert(web4PipeParse(ping, sizeof(ping), f));  // build the PONG from the PING's payload
    size_t n = web4PipeBuild(fr, sizeof(fr), 0xFF, PIPE_PONG, 0xBEEF, f.data, f.len);
    assert(n == 6 && fr[0] == 0xFF && fr[1] == PIPE_PONG && fr[2] == 0xBE && fr[3] == 0xEF && fr[4] == 'h');
    assert(web4PipeBuild(fr, 5, 0, PIPE_DATA, 0, ping, 2) == 0);
    assert(web4PipeMaxPayload(247) == 240 && web4PipeMaxPayload(23) == 16 && web4PipeMaxPayload(7) == 0);
    uint16_t k;
    const uint8_t cr[] = {0, PIPE_CREDIT, 0, 0, 0x01, 0x02}, crBad[] = {0, PIPE_CREDIT, 0, 0, 100};
    assert(web4PipeParse(cr, 6, f) && web4PipeCreditCount(f, k) && k == 0x0102);
    assert(web4PipeParse(crBad, 5, f) && !web4PipeCreditCount(f, k));
    PipeCredits c;
    assert(!c.take());
    c.grant(2);
    assert(c.take() && c.take() && !c.take());
    c.grant(65535); c.grant(10);
    assert(c.n == 65535);
    uint8_t bc;
    const uint8_t burst[] = {0, PIPE_DATA, 1, 0, 'B', 'U', 'R', 'S', 'T', 100}, burst1[] = {1, PIPE_DATA, 1, 0, 'B', 'U', 'R', 'S', 'T', 100};
    assert(web4PipeParse(burst, 10, f) && web4PipeBurstCount(f, bc) && bc == 100);
    assert(web4PipeParse(burst1, 10, f) && !web4PipeBurstCount(f, bc));  // only on the test stream
    assert(web4PipeParse(ping, 6, f) && !web4PipeBurstCount(f, bc));
    uint8_t pat[4];
    web4PipeFill(pat, 4, 254);
    assert(pat[0] == 254 && pat[1] == 255 && pat[2] == 0 && pat[3] == 1);

    // ANCS event, request, reply
    AncsEvent e;
    const uint8_t ev[] = {ANCS_ADDED, ANCS_SILENT, 4, 1, 0x78, 0x56, 0x34, 0x12};
    assert(web4AncsEvent(ev, 8, e) && e.uid == 0x12345678 && e.cat == 4 && web4AncsWanted(e) && !web4AncsBuzz(e));
    assert(!web4AncsEvent(ev, 7, e));
    const uint8_t old[] = {ANCS_ADDED, ANCS_PREEXISTING, 0, 1, 1, 0, 0, 0}, gone[] = {ANCS_REMOVED, 0, 0, 0, 1, 0, 0, 0}, news[] = {ANCS_ADDED, ANCS_IMPORTANT, 0, 1, 1, 0, 0, 0};
    assert(web4AncsEvent(old, 8, e) && !web4AncsWanted(e) && !web4AncsBuzz(e));
    assert(web4AncsEvent(gone, 8, e) && !web4AncsWanted(e));
    assert(web4AncsEvent(news, 8, e) && web4AncsWanted(e) && web4AncsBuzz(e));
    // what the radio callback queues: never the connect-time replay, always a fresh one or a removal
    const uint8_t goneOld[] = {ANCS_REMOVED, ANCS_PREEXISTING, 0, 0, 1, 0, 0, 0};
    assert(!web4AncsKeep(old, 8) && web4AncsKeep(news, 8) && web4AncsKeep(ev, 8) && web4AncsKeep(gone, 8) && web4AncsKeep(goneOld, 8));
    assert(!web4AncsKeep(news, 7) && !web4AncsKeep(nullptr, 8));
    {  // a dump of 200 old ones and one fresh one in the middle: only the fresh one and nothing else is queued (depth 64)
        int kept = 0, fresh = 0;
        for (int i = 0; i < 201; i++) {
            const uint8_t *d = i == 100 ? news : old;
            if (web4AncsKeep(d, 8)) kept++, fresh += d == news;
        }
        assert(kept == 1 && fresh == 1);
    }
    uint8_t req[12];
    assert(web4AncsRequest(req, 0x12345678, 32, 0x0164) == 12);
    const uint8_t reqWant[12] = {0, 0x78, 0x56, 0x34, 0x12, 0, 1, 32, 0, 3, 0x64, 0x01};
    assert(memcmp(req, reqWant, 12) == 0);
    // reply: cmd 0, uid 7, app "com.x" (5), title "Hi" (2), message "a\nb" (3), split in three pieces
    const uint8_t rep[] = {0, 7, 0, 0, 0, 0, 5, 0, 'c', 'o', 'm', '.', 'x', 1, 2, 0, 'H', 'i', 3, 3, 0, 'a', '\n', 'b'};
    AncsReply r;
    assert(r.feed(rep, 4, 7) == 0);
    assert(r.feed(rep + 4, 10, 7) == 0);
    assert(r.feed(rep + 14, sizeof(rep) - 14, 7) == 1);
    char s[32];
    assert(r.attr(ANCS_ATTR_APP, s, sizeof(s)) && std::string(s) == "com.x");
    assert(r.attr(ANCS_ATTR_TITLE, s, sizeof(s)) && std::string(s) == "Hi");
    assert(r.attr(ANCS_ATTR_MESSAGE, s, sizeof(s)) && std::string(s) == "a\nb");
    assert(r.attr(ANCS_ATTR_APP, s, 4) && std::string(s) == "com");  // cut to fit
    assert(!r.attr(2, s, sizeof(s)));
    r.reset();
    assert(r.feed(rep, sizeof(rep), 8) == -1);  // a reply to another notification
    r.reset();
    // a title cut by Apple in the middle of "e-acute" (C3 A9): the lone lead byte is dropped
    const uint8_t cut[] = {0, 1, 0, 0, 0, 0, 0, 0, 1, 3, 0, 'C', 'a', 0xC3, 3, 0, 0};
    assert(r.feed(cut, sizeof(cut), 1) == 1 && r.attr(ANCS_ATTR_TITLE, s, sizeof(s)) && std::string(s) == "Ca");
    const uint8_t whole[] = {0xC3, 0xA9, 'x'};
    assert(web4Utf8Fit(whole, 3, 3) == 3 && web4Utf8Fit(whole, 3, 1) == 0 && web4Utf8Fit(whole, 3, 2) == 2);
    uint8_t big[600] = {0};
    r.reset();
    assert(r.feed(big, sizeof(big), 0) == -1);  // longer than the buffer

    // update manifest
    const char *man = "{ \"seq\": 2, \"version\":\"1.0.1\", \"size\":1900000,\n \"sha256\":\"00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ff00ffABCD\", \"url\":\"https://10.0.0.2:8443/app.bin\"}";
    uint32_t u32;
    char str[128];
    assert(web4JsonUint(man, "seq", u32) && u32 == 2);
    assert(web4JsonUint(man, "size", u32) && u32 == 1900000);
    assert(web4JsonStr(man, "version", str, sizeof(str)) && std::string(str) == "1.0.1");
    assert(web4JsonStr(man, "url", str, sizeof(str)) && std::string(str) == "https://10.0.0.2:8443/app.bin");
    assert(!web4JsonStr(man, "url", str, 10));              // does not fit: refused, not cut
    assert(!web4JsonUint(man, "version", u32));            // a string is not a number
    assert(!web4JsonStr(man, "missing", str, sizeof(str)));
    assert(!web4JsonUint("{\"seq\":99999999999}", "seq", u32));
    assert(!web4JsonStr("{\"url\":\"a\\\"b\"}", "url", str, sizeof(str)));  // escapes refused
    uint8_t sha[32];
    assert(web4JsonStr(man, "sha256", str, sizeof(str)) && web4HexSha(str, sha) && sha[0] == 0x00 && sha[1] == 0xFF && sha[30] == 0xAB && sha[31] == 0xCD);
    assert(!web4HexSha("abc", sha) && !web4HexSha(std::string(63, 'a').append("g").c_str(), sha));
    assert(web4UpdateWanted(2, 1, 0, 1900000, 0x300000, "https://x/a.bin"));
    assert(!web4UpdateWanted(1, 1, 0, 1900000, 0x300000, "https://x/a.bin"));   // not newer
    assert(!web4UpdateWanted(3, 1, 3, 1900000, 0x300000, "https://x/a.bin"));   // already failed once
    assert(!web4UpdateWanted(2, 1, 0, 0x300001, 0x300000, "https://x/a.bin"));  // too big for the slot
    assert(!web4UpdateWanted(2, 1, 0, 1900000, 0x300000, "http://x/a.bin"));    // not https
    assert(!web4UpdateWanted(2, 1, 0, 0, 0x300000, "https://x/a.bin"));
    // network work only on the charger, screen dark, no talk (BRIEF-WATCH-FREEZE)
    assert(web4NetQuiet(true, true, false));
    assert(!web4NetQuiet(false, true, false));  // on the wrist: never
    assert(!web4NetQuiet(true, false, false));  // he is looking at the screen
    assert(!web4NetQuiet(true, true, true));    // a talk is live
    // room before a download: v1c's numbers (69 KB inside after the manifest) refuse with TLS inside, pass with it in PSRAM
    assert(web4OtaNoRoom(69000, 30000, 0, 0, false) != nullptr);
    assert(web4OtaNoRoom(69000, 30000, 7000000, 4000000, true) == nullptr);
    assert(web4OtaNoRoom(107000, 40000, 0, 0, false) == nullptr);
    assert(web4OtaNoRoom(107000, 16000, 0, 0, false) != nullptr);              // enough in all, no whole 17 KB block
    assert(web4OtaNoRoom(20000, 30000, 7000000, 4000000, true) != nullptr);    // Wi-Fi still needs inside memory
    assert(web4OtaNoRoom(90000, 4000, 7000000, 4000000, true) != nullptr);
    assert(web4OtaNoRoom(90000, 30000, 40000, 40000, true) != nullptr);        // PSRAM nearly full
    assert(std::string(web4OtaNoRoom(107000, 16000, 0, 0, false)).find("broken up") != std::string::npos);

    // dither: black and white stay exact; mid grey lands on neighbouring 565 steps only
    assert(web4To565(0, 0, 0, 0, 0) == 0 && web4To565(3, 3, 0, 0, 0) == 0);
    for (int y = 0; y < 4; y++)
        for (int x = 0; x < 4; x++) assert(web4To565(x, y, 255, 255, 255) == 0xFFFF);
    for (int y = 0; y < 4; y++)
        for (int x = 0; x < 4; x++) {
            uint16_t c = web4To565(x, y, 0x16, 0x16, 0x1F);
            int r = c >> 11, b = c & 31;
            assert(r >= 2 && r <= 3 && b >= 3 && b <= 4);
        }

    // button: single only after the window; double on the second click inside it
    Web4PressDetector d;
    assert(d.click(1000) == WEB4_PRESS_NONE && d.poll(1200) == WEB4_PRESS_NONE && d.poll(1451) == WEB4_PRESS_SINGLE);
    assert(d.poll(2000) == WEB4_PRESS_NONE);
    assert(d.click(3000) == WEB4_PRESS_NONE && d.click(3300) == WEB4_PRESS_DOUBLE && d.poll(4000) == WEB4_PRESS_NONE);
    assert(d.click(5000) == WEB4_PRESS_NONE && d.click(5600) == WEB4_PRESS_NONE && d.poll(6100) == WEB4_PRESS_SINGLE);

    char t[8];
    web4Clock(t, sizeof(t), 6); assert(std::string(t) == "0:06");
    web4Clock(t, sizeof(t), 75); assert(std::string(t) == "1:15");
    web4Clock(t, sizeof(t), 600); assert(std::string(t) == "10:00");


    // v1c pipe additions: ACT pieces, ACK, LINE; the link stream carries them, streams 0/1 do not
    {
        const uint8_t ack[] = {0xFF, PIPE_ACK, 0, 9, 0}, ackOn0[] = {0, PIPE_ACK, 0, 9, 0}, ackBad[] = {0xFF, PIPE_ACK, 0, 9, 7};
        uint8_t res = 9;
        assert(web4PipeParse(ack, 5, f) && web4PipeAck(f, res) && res == 0 && f.seq == 9);
        assert(!web4PipeParse(ackOn0, 5, f));
        assert(web4PipeParse(ackBad, 5, f) && !web4PipeAck(f, res));
        const uint8_t ten[] = {0xFF, 10, 0, 0}, tenOn0[] = {0, 10, 0, 0}, twelve[] = {0xFF, 12, 0, 0}, thirteen[] = {0xFF, 13, 0, 0};
        assert(web4PipeParse(ten, 4, f) && f.type == PIPE_SYNC);  // v1d: SYNC on the link stream only
        // live talk: TALK (11) and VIEW (12) are link frames; 13 is still unknown
        assert(!web4PipeParse(tenOn0, 4, f) && web4PipeParse(twelve, 4, f) && !web4PipeParse(thirteen, 4, f));
        const uint8_t line[] = {0xFF, PIPE_LINE, 0, 0, 2, 2, 'O', 'S', 'h', 'i'};
        uint8_t b;
        char from[8], text[8], tiny[2];
        assert(web4PipeParse(line, sizeof(line), f) && web4PipeLine(f, b, from, sizeof(from), text, sizeof(text)));
        assert(b == 2 && std::string(from) == "OS" && std::string(text) == "hi");
        assert(web4PipeLine(f, b, tiny, sizeof(tiny), text, sizeof(text)) && std::string(tiny) == "O");  // cut, terminated
        const uint8_t lineBad[] = {0xFF, PIPE_LINE, 0, 0, 1, 9, 'x'}, lineBuzz[] = {0xFF, PIPE_LINE, 0, 0, 4, 0};
        assert(web4PipeParse(lineBad, sizeof(lineBad), f) && !web4PipeLine(f, b, from, sizeof(from), text, sizeof(text)));
        assert(web4PipeParse(lineBuzz, sizeof(lineBuzz), f) && !web4PipeLine(f, b, from, sizeof(from), text, sizeof(text)));

        // one piece: kind 3, last, empty id
        uint8_t fr2[260];
        bool last = false;
        size_t m = web4PipeActPiece(fr2, sizeof(fr2), 7, 3, "", "Pause", 240, 0, last);
        assert(m == 4 + 3 + 5 && last && fr2[0] == 0xFF && fr2[1] == PIPE_ACT && fr2[3] == 7 && fr2[4] == 3 && fr2[5] == 0x80 && fr2[6] == 0);
        assert(memcmp(fr2 + 7, "Pause", 5) == 0);
        assert(web4PipeParse(fr2, m, f) && f.type == PIPE_ACT);
        assert(web4PipeActPiece(fr2, sizeof(fr2), 7, 3, "", "Pause", 240, 1, last) == 0);  // no second piece
        // empty text: one empty last piece
        assert(web4PipeActPiece(fr2, sizeof(fr2), 1, 2, "c1", "", 240, 0, last) == 4 + 3 + 2 && last);
        // 500 bytes of text, id "c1", room 240: 235 per piece -> 3 pieces, joined back whole
        std::string words(500, 'a');
        for (size_t i = 0; i < words.size(); i++) words[i] = 'a' + i % 26;
        std::string joined;
        int pieces = 0;
        last = false;
        for (uint8_t part = 0; !last; part++) {
            m = web4PipeActPiece(fr2, sizeof(fr2), 5, 7, "c1", words.c_str(), 240, part, last);
            assert(m > 0 && m <= 244 && fr2[4] == 7 && (fr2[5] & 0x7F) == part && ((fr2[5] & 0x80) != 0) == last);
            assert(fr2[6] == 2 && fr2[7] == 'c' && fr2[8] == '1');
            joined.append((const char *)fr2 + 9, m - 9);
            pieces++;
        }
        assert(pieces == 3 && joined == words);
        assert(web4PipeActPiece(fr2, sizeof(fr2), 5, 7, "c1", "x", 5, 0, last) == 0);  // no room for the id
        assert(web4PipeActPiece(fr2, 10, 5, 7, "c1", words.c_str(), 240, 0, last) == 0);  // buffer too small
    }

    // UTF-8 to plain ASCII for the watch's font
    {
        char a[64];
        web4Ascii(a, sizeof(a), "\xE2\x80\x9CHi\xE2\x80\x9D \xE2\x80\x94 it\xE2\x80\x99s 5\xC2\xA0pm\xE2\x80\xA6");
        assert(std::string(a) == "\"Hi\" - it's 5 pm...");
        web4Ascii(a, sizeof(a), "caf\xC3\xA9 \xF0\x9F\x98\x80!");
        assert(std::string(a) == "caf? ?!");
        web4Ascii(a, sizeof(a), "bad \xC3 x\ttab");
        assert(std::string(a) == "bad ? x tab");
        web4Ascii(a, 5, "abcdef");
        assert(std::string(a) == "abcd");
        web4Ascii(a, 6, "ab\xE2\x80\xA6");  // "..." needs 3 and fits
        assert(std::string(a) == "ab...");
        web4Ascii(a, 5, "ab\xE2\x80\xA6");  // never half of "..."
        assert(std::string(a) == "ab");
        web4Ascii(a, sizeof(a), nullptr);
        assert(a[0] == 0);
    }

    // a card is phone only unless the data opts in (v1b read, must 2); v1d: the door's answer "here" is the opt-in,
    // and a "here" card may have one button (no "no") or none (words only)
    {
        Web4Card c;
        memset(&c, 0, sizeof(c));
        assert(web4CardPhoneOnly(c));
        web4Copy(c.yes, "Approve");
        web4Copy(c.no, "Decline");
        assert(web4CardPhoneOnly(c));
        c.watchAnswerable = true;
        assert(!web4CardPhoneOnly(c));
        c.no[0] = 0;
        assert(!web4CardPhoneOnly(c));
    }

    // ---------- v1d: SYNC ----------
    // reassembly: in order; a part 0 or a new seq drops a half-built one; a gap or more than 24,000 bytes fails once
    {
        PipeSyncAsm a;
        a.buf = asmBuf;
        std::string ex = WEB4_SYNC_EXAMPLE;
        assert(feedAll(a, 7, ex, 239) == PIPE_SYNC_DONE && a.len == ex.size() && std::string(a.buf) == ex);
        assert(feedAll(a, 8, ex, 20) == PIPE_SYNC_DONE && std::string(a.buf) == ex);  // 90 small pieces
        {
            std::string s128(128, 'x'), s129(129, 'x');  // at most 128 pieces: a 129th would be part 0 again
            assert(feedAll(a, 20, s128, 1) == PIPE_SYNC_DONE && a.len == 128);
            size_t i = 0;
            int r = PIPE_SYNC_MORE;
            for (; i < s129.size() && r == PIPE_SYNC_MORE; i++) {
                uint8_t pc[2] = {(uint8_t)((i & 0x7F) | (i + 1 == s129.size() ? 0x80 : 0)), 'x'};
                r = a.feed(21, pc, 2);
            }
            assert(r == PIPE_SYNC_FAILED && i == 128);
        }
        const uint8_t p0[] = {0x00, '{', '"'}, p1[] = {0x01, 'a'}, p2last[] = {0x82, '}'}, solo[] = {0x80, '{', '}'};
        assert(a.feed(9, p0, 3) == PIPE_SYNC_MORE);
        assert(a.feed(9, solo, 3) == PIPE_SYNC_DONE && std::string(a.buf) == "{}");      // part 0 again: the half is dropped
        assert(a.feed(10, p0, 3) == PIPE_SYNC_MORE && a.feed(11, p1, 2) == PIPE_SYNC_FAILED);  // new seq mid-way
        assert(a.feed(11, p2last, 2) == PIPE_SYNC_IGNORED);                                  // its rest: no second ACK
        assert(a.feed(12, p0, 3) == PIPE_SYNC_MORE && a.feed(12, p2last, 2) == PIPE_SYNC_FAILED);  // piece 1 lost
        assert(a.feed(13, p1, 2) == PIPE_SYNC_FAILED);                                      // no start at all
        const uint8_t empty[] = {0};
        assert(a.feed(14, empty, 0) == PIPE_SYNC_IGNORED);
        std::string big = "{\"x\":\"" + std::string(PIPE_SYNC_MAX, 'a') + "\"}";
        assert(feedAll(a, 15, std::string(PIPE_SYNC_MAX - 2, ' ') + "{}", 239) == PIPE_SYNC_DONE && a.len == PIPE_SYNC_MAX);
        size_t off = 0;
        int r = PIPE_SYNC_MORE;
        for (uint8_t part = 0; r == PIPE_SYNC_MORE; part++, off += 239) {  // over 24,000: fails, never overflows
            std::string pc(1, (char)(part & 0x7F));
            pc += big.substr(off, 239);
            r = a.feed(16, (const uint8_t *)pc.data(), pc.size());
        }
        assert(r == PIPE_SYNC_FAILED && off <= PIPE_SYNC_MAX + 239);
        PipeSyncAsm none;
        assert(none.feed(1, solo, 3) == PIPE_SYNC_IGNORED);  // no buffer: nothing taken
    }

    // the contract's example answer, end to end into the store
    {
        Web4SyncMeta m;
        assert(parse(WEB4_SYNC_EXAMPLE, st, m));
        assert(st.waiting == 3 && st.nCards == 3 && st.nNow == 3 && st.nPrompts == 2);
        const Web4Card &a = st.cards[0], &b = st.cards[1], &c = st.cards[2];
        assert(std::string(a.id) == "evt_7f3a91c2" && std::string(a.who) == "Your CEO" && std::string(a.when) == "12 min ago");
        assert(std::string(a.title) == "Land the new chat page tonight?" && !a.more && a.watchAnswerable);
        assert(std::string(a.yes) == "Yes, land it now" && std::string(a.no) == "Wait until morning" && a.nOptions == 0);
        assert(std::string(a.body).find("one switch.") != std::string::npos && !web4CardPhoneOnly(a));
        assert(b.watchAnswerable && b.nOptions == 3 && std::string(b.options[2]) == "Thursday" && !b.yes[0]);
        assert(!c.watchAnswerable && web4CardPhoneOnly(c) && !c.yes[0] && std::string(c.id) == "evt_9e8d7c6b");
        assert(std::string(st.now[0].title) == "Fix the watch pairing page" && st.now[0].tone == WEB4_TONE_WORK && !st.now[0].card[0]);
        assert(st.now[1].tone == WEB4_TONE_WAIT && std::string(st.now[2].state) == "needs you" && st.now[2].tone == WEB4_TONE_YOU);
        assert(std::string(st.now[2].card) == "evt_7f3a91c2");
        assert(std::string(st.prompts[0].label) == "Where are we?" && std::string(st.prompts[0].hint) == "Everything in one line");
        assert(std::string(st.prompts[1].text) == "Yes, land the new chat page tonight.");
        assert(m.hasLine && m.lineN == 4182 && !m.lineMore && std::string(m.lineText).find("2 am your time.") != std::string::npos);
        assert(std::string(st.zone) == "America/Denver" && m.nextPollSec == 300);
        assert(!parse("{\"waiting\":", st2, m) && !parse("[1,2]", st2, m) && !parse("", st2, m) && !parse("null", st2, m));
        assert(parse("{}", st2, m) && st2.nCards == 0 && st2.waiting == 0 && !m.hasLine && m.nextPollSec == 300 && !st2.zone[0]);
    }

    // bounds: clipped, never overflowed; at most 30 cards, 10 rows, 8 prompts, 3 options; curly text folded
    {
        std::string longT(5000, 'x'), cards = "[", rows = "[", prompts = "[";
        for (int i = 0; i < WEB4_MAX_CARDS + 2; i++)  // update 20: 30 cards (10 that need him and the conversation's 20)
            cards += std::string(i ? "," : "") + "{\"handle\":\"h" + std::to_string(i) + "\",\"title\":\"" + longT + "\",\"text\":\"" + longT +
                     "\",\"from\":\"" + longT + "\",\"when\":\"" + longT + "\",\"answer\":\"here\",\"options\":[\"a\",\"b\",\"c\",\"d\"]}";
        for (int i = 0; i < 12; i++) {
            rows += std::string(i ? "," : "") + "{\"title\":\"" + longT + "\",\"state\":\"working\"}";
            prompts += std::string(i ? "," : "") + "{\"label\":\"" + longT + "\",\"hint\":\"" + longT + "\",\"text\":\"" + longT + "\"}";
        }
        std::string j = "{\"waiting\":12,\"cards\":" + cards + "],\"now\":" + rows + "],\"prompts\":" + prompts +
                        "],\"line\":{\"n\":5,\"text\":\"" + longT + "\",\"more\":true},\"zone\":\"" + longT + "\",\"nextPollSec\":5}";
        Web4SyncMeta m;
        assert(parse(j, st, m));
        assert(st.nCards == WEB4_MAX_CARDS && st.nNow == WEB4_MAX_NOW && st.nPrompts == WEB4_MAX_PROMPTS && st.waiting == 12);
        assert(strlen(st.cards[9].title) == 160 && strlen(st.cards[9].body) == 2000 && strlen(st.cards[9].who) == 24);
        assert(strlen(st.cards[9].when) == 16 && st.cards[9].nOptions == 3 && std::string(st.cards[9].options[2]) == "c");
        assert(strlen(st.now[0].title) == 120 && strlen(st.prompts[7].label) == 28 && strlen(st.prompts[7].hint) == 60);
        assert(strlen(st.prompts[7].text) == 300 && strlen(m.lineText) == 400 && m.lineMore && strlen(st.zone) == 40);
        assert(m.nextPollSec == 60);  // clamped to 60..3600
        std::string h129 = "{\"cards\":[{\"handle\":\"" + std::string(129, 'h') + "\",\"answer\":\"here\"},{\"handle\":\"a b\"},"
                           "{\"handle\":\"" + std::string(128, 'h') + "\",\"title\":\"\\u201cHi\\u201d \\u2014 ok\\u2026\"}],\"nextPollSec\":99999}";
        assert(parse(h129, st, m) && st.nCards == 3 && !st.cards[0].id[0] && !st.cards[1].id[0] && strlen(st.cards[2].id) == 128);
        assert(std::string(st.cards[2].title) == "\"Hi\" - ok..." && m.nextPollSec == 3600);
    }

    // a wrong type means that field is empty; never more power on the watch than the door gave
    {
        Web4SyncMeta m;
        std::string j = "{\"waiting\":\"3\",\"cards\":[7,{\"handle\":5,\"title\":true,\"text\":[\"x\"],\"more\":\"yes\","
                        "\"answer\":1,\"yes\":\"Approve\"},{\"handle\":\"k\",\"answer\":\"here\",\"yes\":\"Go\",\"options\":[\"a\"]},"
                        "{\"handle\":\"o\",\"answer\":\"here\",\"options\":[\"a\",2]},{\"handle\":\"p\",\"answer\":\"HERE\"},"
                        "{\"handle\":\"q\",\"answer\":\"here\",\"no\":\"Decline\"}],"
                        "\"now\":{\"title\":\"x\"},\"prompts\":[{\"label\":\"L\",\"text\":3},{\"label\":\"M\",\"text\":\"go\"}],"
                        "\"line\":{\"n\":-4,\"text\":\"t\"},\"zone\":7,\"nextPollSec\":\"60\",\"extra\":{\"x\":1}}";
        assert(parse(j, st, m));
        assert(st.waiting == 0 && st.nCards == 5 && st.nNow == 0 && st.nPrompts == 1 && std::string(st.prompts[0].label) == "M");
        const Web4Card &a = st.cards[0];
        assert(!a.id[0] && !a.title[0] && !a.body[0] && !a.more && !a.watchAnswerable && !a.yes[0]);  // answer 1: phone only
        assert(!st.cards[1].watchAnswerable && !st.cards[1].yes[0] && !st.cards[1].nOptions);  // both kinds of buttons: phone
        assert(!st.cards[2].watchAnswerable && !st.cards[2].nOptions);  // an option that is not text: phone
        assert(!st.cards[3].watchAnswerable);                           // "HERE" is not "here"
        assert(st.cards[4].watchAnswerable && !st.cards[4].yes[0] && !st.cards[4].no[0]);  // a "no" without a "yes": words only
        assert(!m.hasLine && !st.zone[0] && m.nextPollSec == 300);
        assert(parse("{\"cards\":\"x\",\"now\":[1],\"prompts\":null,\"line\":null}", st, m) && !st.nCards && !st.nNow && !st.nPrompts && !m.hasLine);
    }

    // buzz rules: nothing on the first SYNC after the link; two short for a handle not seen; one short when line.n
    // grows; kept across a restart (the saved Web4Seen)
    {
        Web4Seen seen;
        memset(&seen, 0, sizeof(seen));
        Web4SyncMeta m;
        bool lineNew = true;
        assert(parse(WEB4_SYNC_EXAMPLE, st, m));
        assert(web4SyncBuzz(seen, st, m, true, lineNew) == WEB4_BUZZ_NONE && !lineNew && seen.count == 3 && seen.lineN == 4182);
        assert(web4SyncBuzz(seen, st, m, false, lineNew) == WEB4_BUZZ_NONE && !lineNew);  // the same again: nothing
        Web4Seen saved = seen;  // as written to NVS; a restart reads it back
        std::string ex = WEB4_SYNC_EXAMPLE, j = ex;
        j.replace(j.find("4182"), 4, "4183");
        assert(parse(j, st, m) && web4SyncBuzz(seen, st, m, false, lineNew) == WEB4_BUZZ_KNOW && lineNew);  // one short
        j.replace(j.find("evt_9e8d7c6b"), 12, "evt_00000001");
        assert(parse(j, st, m) && web4SyncBuzz(seen, st, m, false, lineNew) == WEB4_BUZZ_YOU && !lineNew);  // a new card
        j.replace(j.find("4183"), 4, "4184");
        j.replace(j.find("evt_00000001"), 12, "evt_00000002");
        assert(parse(j, st, m) && web4SyncBuzz(seen, st, m, false, lineNew) == WEB4_BUZZ_YOU && lineNew);  // both: two short
        Web4Seen r = saved;  // after a restart, the first SYNC is old news even with new things in it
        assert(web4SyncBuzz(r, st, m, true, lineNew) == WEB4_BUZZ_NONE && !lineNew && r.lineN == 4184);
        assert(parse(ex, st, m) && web4SyncBuzz(r, st, m, false, lineNew) == WEB4_BUZZ_NONE);  // seen before the restart
        // a card answered "phone" buzzes too ("answer either value"); a card with no handle never does
        assert(parse("{\"cards\":[{\"handle\":\"new1\",\"answer\":\"phone\"},{\"title\":\"x\"}]}", st, m));
        assert(web4SyncBuzz(r, st, m, false, lineNew) == WEB4_BUZZ_YOU);
        assert(parse("{\"cards\":[{\"title\":\"x\"}]}", st, m) && web4SyncBuzz(r, st, m, false, lineNew) == WEB4_BUZZ_NONE);
        // a card still waiting is never forgotten, however many others come and go
        Web4Seen k;
        memset(&k, 0, sizeof(k));
        assert(parse("{\"cards\":[{\"handle\":\"keep\"}]}", st, m) && web4SyncBuzz(k, st, m, false, lineNew) == WEB4_BUZZ_YOU);
        for (int i = 0; i < 40; i++) {
            std::string c = "{\"cards\":[{\"handle\":\"keep\"},{\"handle\":\"t" + std::to_string(i) + "\"}]}";
            assert(parse(c, st, m) && web4SyncBuzz(k, st, m, false, lineNew) == WEB4_BUZZ_YOU && k.count <= (uint32_t)WEB4_SEEN_MAX);
        }
        assert(parse("{\"cards\":[{\"handle\":\"keep\"}]}", st, m) && web4SyncBuzz(k, st, m, false, lineNew) == WEB4_BUZZ_NONE);
        // a lower line number (another account) is taken without a buzz; the next higher one buzzes
        assert(parse("{\"line\":{\"n\":5000,\"text\":\"a\"}}", st, m) && web4SyncBuzz(k, st, m, false, lineNew) == WEB4_BUZZ_KNOW && lineNew);
        assert(parse("{\"line\":{\"n\":3,\"text\":\"a\"}}", st, m) && web4SyncBuzz(k, st, m, false, lineNew) == WEB4_BUZZ_NONE && !lineNew && k.lineN == 3);
        assert(parse("{\"line\":{\"n\":4,\"text\":\"b\"}}", st, m) && web4SyncBuzz(k, st, m, false, lineNew) == WEB4_BUZZ_KNOW && lineNew);
    }

    // the clock's zone: UTC, Denver with daylight time (US rule), Makassar; anything else is UTC and says so
    {
        char ck[8], dt[32];
        int off = 0;
        const int64_t dec18 = 1797612060;  // 2026-12-18 16:41 UTC, a Friday
        web4ClockText(dec18, "America/Denver", ck, sizeof(ck), dt, sizeof(dt));
        assert(std::string(ck) == "9:41" && std::string(dt) == "Friday 18 December");
        web4ClockText(dec18, "Asia/Makassar", ck, sizeof(ck), dt, sizeof(dt));
        assert(std::string(ck) == "0:41" && std::string(dt) == "Saturday 19 December");
        web4ClockText(dec18, "UTC", ck, sizeof(ck), dt, sizeof(dt));
        assert(std::string(ck) == "16:41" && std::string(dt) == "Friday 18 December UTC");
        web4ClockText(dec18, "Europe/Nowhere", ck, sizeof(ck), dt, sizeof(dt));
        assert(std::string(ck) == "16:41" && std::string(dt) == "Friday 18 December UTC");
        web4ClockText(dec18, "", ck, sizeof(ck), dt, sizeof(dt));
        assert(std::string(dt) == "Friday 18 December UTC");
        web4ClockText(1000, "America/Denver", ck, sizeof(ck), dt, sizeof(dt));
        assert(std::string(ck) == "--:--" && std::string(dt) == "Clock not set");
        // 2026: daylight from 8 March 09:00 UTC (2 am MST) to 1 November 08:00 UTC (2 am MDT)
        const int64_t start = 1772960400, end = 1793520000;
        assert(web4ZoneOffset("America/Denver", start - 1, off) && off == -420);
        assert(web4ZoneOffset("America/Denver", start, off) && off == -360);
        assert(web4ZoneOffset("America/Denver", end - 1, off) && off == -360);
        assert(web4ZoneOffset("America/Denver", end, off) && off == -420);
        web4ClockText(start, "America/Denver", ck, sizeof(ck), dt, sizeof(dt));
        assert(std::string(ck) == "3:00" && std::string(dt) == "Sunday 8 March");  // 2 am does not exist that night
        web4ClockText(end - 1, "America/Denver", ck, sizeof(ck), dt, sizeof(dt));
        assert(std::string(ck) == "1:59" && std::string(dt) == "Sunday 1 November");
        assert(web4ZoneOffset("America/Phoenix", start, off) && off == -420);  // no daylight time there
        assert(web4ZoneOffset("Asia/Makassar", start, off) && off == 480 && !web4ZoneOffset("Asia/Tokyo", start, off) && off == 0);
        assert(web4DaysFromCivil(1970, 1, 1) == 0 && web4DaysFromCivil(2000, 3, 1) == 11017);
    }

    // ---------- live talk (PIPE.md "Target 4") ----------
    {
        // packets per DATA: 3 at MTU 247 (184 bytes), 2 at 185, none at 23 (should 2 of the v1d read: refuse the talk)
        assert(web4TalkPerFrame(247) == 3 && web4TalkPerFrame(185) == 2 && web4TalkPerFrame(23) == 0);
        assert(web4TalkPerFrame(7 + 1 + 61) == 1 && web4TalkPerFrame(7 + 1 + 60) == 0 && web4TalkPerFrame(512) == 3);
        uint8_t slot[TALK_SLOT], pkt[TALK_PKT_MAX + 1];
        size_t used = 0;
        for (int i = 0; i < 3; i++) {
            memset(pkt, 0x10 + i, sizeof(pkt));
            assert(web4TalkAppend(slot, used, pkt, 60));
        }
        assert(used == 183 && slot[0] == 60 && slot[1] == 0x10 && slot[61] == 60 && slot[62] == 0x11 && slot[122] == 60);
        assert(!web4TalkAppend(slot, used, pkt, 1));        // a 4th never fits: more than 3 is unreadable to the phone
        size_t u2 = 0;
        assert(!web4TalkAppend(slot, u2, pkt, 61) && !web4TalkAppend(slot, u2, pkt, 0) && u2 == 0);

        // the ring: oldest dropped when full, lost = dropped since the last frame sent, saturating at 255 on the wire
        static uint8_t rb[64 * (1 + TALK_SLOT)];
        TalkRing ring;
        ring.begin(rb, sizeof(rb), 3, 34 * 60);  // 34 frames of 60 ms (update 19's 2 s ring, now sized by time)
        assert(ring.cap == 34);
        uint8_t out[1 + TALK_SLOT], fr[247];
        assert(ring.peek(out, sizeof(out)) == 0);
        for (int i = 0; i < 36; i++) {  // 36 frames into 34 places: frames 0 and 1 dropped
            uint8_t s3[3] = {1, (uint8_t)i, 0};
            ring.push(s3, 3);
        }
        assert(ring.count == 34 && ring.droppedTotal == 2 && ring.droppedSince == 2);
        size_t n2 = ring.peek(out, sizeof(out));
        assert(n2 == 4 && out[0] == 2 && out[2] == 2);       // lost 2, then the oldest kept frame (frame 2)
        ring.pop();
        assert(ring.peek(out, sizeof(out)) == 4 && out[0] == 0 && out[2] == 3);  // lost resets once a frame went
        for (int i = 0; i < 400; i++) {
            uint8_t s3[3] = {1, 9, 9};
            ring.push(s3, 3);
        }
        assert(ring.peek(out, sizeof(out)) == 4 && out[0] == 255 && ring.droppedSince > 255);  // saturates
        // DATA as it goes on stream 1: one credit per DATA; none left means nothing is sent and the frame waits
        PipeCredits cr;
        cr.grant(32);
        int sentN = 0;
        while (ring.count && cr.take()) {
            size_t m = ring.peek(out, sizeof(out));
            size_t fl = web4PipeBuild(fr, sizeof(fr), 1, PIPE_DATA, (uint16_t)(1 + sentN), out, m);
            assert(fl == 4 + m && fl <= 247 - 3 && fr[0] == 1 && fr[1] == PIPE_DATA);
            ring.pop();
            sentN++;
        }
        assert(sentN == 32 && ring.count == 2 && !cr.take());
        // a whole Opus frame at MTU 247: header 4 + lost 1 + 3 x 61 = 188, inside the 244 a notification carries
        used = 0;
        for (int i = 0; i < 3; i++) assert(web4TalkAppend(slot, used, pkt, 60));
        ring.wipe();
        ring.push(slot, used);
        assert(ring.peek(out, sizeof(out)) == 184 && web4PipeBuild(fr, sizeof(fr), 1, PIPE_DATA, 1, out, 184) == 188);
        ring.pop();
        bool zero = true;  // a sent frame's bytes are gone from the ring
        for (size_t i = 0; i < sizeof(rb); i++) zero = zero && rb[i] == 0;
        assert(zero);

        // TALK = 11 and VIEW = 12 on the link stream
        const uint8_t talk[] = {0xFF, PIPE_TALK, 0, 7, 1, 0, 0, 12, 0, 11, 0, 9, 'h', 'i'};
        TalkState ts;
        assert(web4PipeParse(talk, sizeof(talk), f) && web4PipeTalk(f, ts));
        assert(ts.state == 1 && ts.heard == 12 && ts.sent == 11 && ts.taken == 9 && !strcmp(ts.text, "hi"));
        const uint8_t talkShort[] = {0xFF, PIPE_TALK, 0, 0, 1, 0, 0, 1, 0, 1, 0}, talkOn1[] = {1, PIPE_TALK, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0};
        const uint8_t talkBadState[] = {0xFF, PIPE_TALK, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0};
        assert(web4PipeParse(talkShort, sizeof(talkShort), f) && !web4PipeTalk(f, ts));
        assert(!web4PipeParse(talkOn1, sizeof(talkOn1), f));
        assert(web4PipeParse(talkBadState, sizeof(talkBadState), f) && !web4PipeTalk(f, ts));
        size_t vn = web4PipeView(fr, sizeof(fr), 5, 1, "evt_1a2b");
        assert(vn == 4 + 3 + 8 && fr[0] == 0xFF && fr[1] == PIPE_VIEW && fr[4] == 5 && fr[5] == 1 && fr[6] == 8 && !memcmp(fr + 7, "evt_1a2b", 8));
        assert(web4PipeParse(fr, vn, f) && f.type == PIPE_VIEW);
        assert(web4PipeView(fr, sizeof(fr), 0, 255, "") == 7 && fr[6] == 0);
        assert(web4PipeView(fr, sizeof(fr), 5, 1, std::string(129, 'a').c_str()) == 0);

        // the stop rules
        TalkRules r;
        r.begin(1000);
        assert(r.check(1000, true, 80, false) == TALK_GO);
        assert(r.check(1000, false, 80, false) == TALK_GO);  // update 20: the link gone is a hold, not a stop
        assert(r.check(1000 + TALK_STALL_MS, true, 80, false) == TALK_GO);  // ... and so is 3 s with no frame
        r.onAccepted(3500);
        assert(r.check(4000, true, 80, false) == TALK_GO);
        assert(r.check(4000, true, 10, false) == TALK_STOP_BATTERY && r.check(4000, true, 10, true) == TALK_GO);
        assert(r.check(4000, true, -1, false) == TALK_GO);  // no battery reading: never stopped for it
        TalkState t = {};
        t.state = TALK_PHONE_LIVE;
        t.heard = 3;
        t.sent = 1;
        r.onTalk(t, 4000);
        char line[100];
        assert(web4TalkBarWords(r, 4000, "my words", true, 0, line, sizeof(line)) == false && !strcmp(line, "my words"));
        r.onAccepted(9000);
        assert(web4TalkBarWords(r, 9001, "", true, 0, line, sizeof(line)) && !strcmp(line, "Phone holding 2"));  // 5 s behind
        r.onAccepted(34000);
        assert(r.check(34001, true, 80, false) == TALK_STOP_DOOR);  // 30 s heard but not sent (update 20: its own cause)
        web4TalkStopLine(TALK_STOP_DOOR, r, true, "", 0, line, sizeof(line));
        assert(!strcmp(line, "Stopped: Web4 not reached. 2 phrases waiting."));
        t.state = TALK_PHONE_HELD;  // words stay on the phone: no "not reached" stop
        t.why = 5;
        r.onTalk(t, 34001);
        assert(r.check(34001, true, 80, false) == TALK_GO);
        assert(web4TalkBarWords(r, 34001, "", true, 0, line, sizeof(line)) && !strncmp(line, "Words stay on your phone", 24));
        // quiet: 10 minutes with no new word stops it; a word restarts the clock
        TalkRules q;
        q.begin(0);
        for (uint32_t now = 0; now < TALK_QUIET_MS; now += 1000) q.onAccepted(now);
        assert(q.check(TALK_QUIET_MS - 1, true, 80, false) == TALK_GO);
        q.onAccepted(TALK_QUIET_MS);
        assert(q.check(TALK_QUIET_MS, true, 80, false) == TALK_STOP_QUIET);
        TalkState w = {};
        w.state = TALK_PHONE_LIVE;
        strcpy(w.text, "hello");
        q.onTalk(w, TALK_QUIET_MS - 1);
        assert(q.check(TALK_QUIET_MS, true, 80, false) == TALK_GO);
        // the cap: 60 minutes on the watch itself
        q.onAccepted(TALK_CAP_MS);
        q.onTalk(w, TALK_CAP_MS);
        strcpy(w.text, "more");
        q.onTalk(w, TALK_CAP_MS);
        assert(q.check(TALK_CAP_MS, true, 80, false) == TALK_STOP_CAP);
        web4TalkStopLine(TALK_STOP_CAP, q, true, "", 0, line, sizeof(line));
        assert(!strcmp(line, "Stopped: 60 minutes. Double press to go on."));
        // the phone stops it (state 2): its own sentence, else the table's
        w.state = TALK_PHONE_STOP;
        w.why = 1;
        w.text[0] = 0;
        q.onTalk(w, 10);
        assert(q.check(10, true, 80, false) == TALK_STOP_PHONE);
        web4TalkStopLine(TALK_STOP_PHONE, q, true, "", 0, line, sizeof(line));
        assert(!strcmp(line, "Stopped: unlock your phone"));
        web4TalkStopLine(TALK_STOP_PHONE, q, true, "Stopped: something new", 0, line, sizeof(line));
        assert(!strcmp(line, "Stopped: something new"));
        web4TalkStopLine(TALK_STOP_LINK, TalkRules(), false, "", 0, line, sizeof(line));
        assert(!strcmp(line, "Stopped: phone out of reach for 2 minutes"));
        // the CLOSE reason only for the watch's own stops
        assert(web4TalkCloseReason(TALK_STOP_PRESSED) == 0 && web4TalkCloseReason(TALK_STOP_QUIET) == 4 && web4TalkCloseReason(TALK_STOP_CAP) == 5);
        assert(web4TalkCloseReason(TALK_STOP_GAVE_UP) == 6 && web4TalkCloseReason(TALK_STOP_BATTERY) == 7);
        assert(web4TalkCloseReason(TALK_STOP_PHONE) == -1 && web4TalkCloseReason(TALK_STOP_LINK) == -1 && web4TalkCloseReason(TALK_STOP_MTU) == -1);
        // the phone closed the stream: an old app refuses the OPEN (reason 1) before any credit or frame
        assert(web4TalkClosedWhy(PIPE_CLOSE_REFUSED, false, 0, 0) == TALK_STOP_OLD_APP && web4TalkCloseReason(TALK_STOP_OLD_APP) == -1);
        assert(web4TalkClosedWhy(PIPE_CLOSE_REFUSED, false, 0, 32) == TALK_STOP_PHONE_CLOSED);  // credit given: a new app
        assert(web4TalkClosedWhy(PIPE_CLOSE_REFUSED, false, 5, 0) == TALK_STOP_PHONE_CLOSED);   // frames went: not the old app
        assert(web4TalkClosedWhy(PIPE_CLOSE_NORMAL, false, 0, 0) == TALK_STOP_PHONE_CLOSED);
        assert(web4TalkClosedWhy(PIPE_CLOSE_REFUSED, true, 0, 0) == TALK_STOP_PHONE);           // after TALK state 2
        web4TalkStopLine(TALK_STOP_OLD_APP, TalkRules(), true, "", 0, line, sizeof(line));
        assert(!strcmp(line, "Not started: update Web4 Relay on your phone"));
        // the fallback road: taken stays 0, so "team not reading" never shows
        TalkRules fb;
        fb.begin(0);
        TalkState s0 = {};
        s0.state = TALK_PHONE_LIVE;
        s0.heard = s0.sent = 4;
        fb.onTalk(s0, 0);
        fb.onAccepted(120000);  // frames flowing: no hold
        assert(!web4TalkBarWords(fb, 120000, "x", true, 0, line, sizeof(line)));
        s0.taken = 2;
        fb.onTalk(s0, 120000);
        fb.onAccepted(180000);
        assert(web4TalkBarWords(fb, 180000, "x", true, 0, line, sizeof(line)) && !strcmp(line, "Sent, team not reading"));
        fb.onDropped(3, 180000);
        s0.taken = 4;
        fb.onTalk(s0, 180000);
        fb.onAccepted(185000);
        assert(web4TalkBarWords(fb, 185000, "x", true, 0, line, sizeof(line)) && !strcmp(line, "Sound gaps"));
        fb.onAccepted(190001);
        assert(!web4TalkBarWords(fb, 190001, "x", true, 0, line, sizeof(line)));
    }

    puts("logic_test: all passed");
    return 0;
}
