// Host check of src/web4_logic.h, web4_pipe.h and web4_ancs.h. Run on a build box: g++ -std=c++17 -I src test/logic_test.cpp -o /tmp/lt && /tmp/lt
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <string>
#include "web4_logic.h"
#include "web4_pipe.h"
#include "web4_ancs.h"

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

    puts("logic_test: all passed");
    return 0;
}
