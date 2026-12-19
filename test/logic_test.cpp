// Host check of src/web4_logic.h. Run on a build box: g++ -std=c++17 -I src test/logic_test.cpp -o /tmp/lt && /tmp/lt
#include <assert.h>
#include <stdio.h>
#include <string>
#include "web4_logic.h"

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

    puts("logic_test: all passed");
    return 0;
}
