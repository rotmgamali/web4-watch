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

    puts("logic_test: all passed");
    return 0;
}
