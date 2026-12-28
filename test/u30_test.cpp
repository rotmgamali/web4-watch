// Update 30, the clock: Utah time before the first SYNC and after a restart. The real backend (web4_backend.cpp) runs here with
// the flash and the link made up. Every line it prints is a rule that is broken.
//   g++ -std=c++17 -I src -I <ArduinoJson>/src test/u30_test.cpp src/web4_fake.cpp -o /tmp/u30_test && /tmp/u30_test
#include "../src/web4_backend.cpp"
#include <map>
#include <string>

static int wrong;
#define CHECK(ok) do { if (!(ok)) { wrong++; printf("WRONG line %d: %s\n", __LINE__, #ok); } } while (0)

static std::map<std::string, std::string> nvs;
static int zoneWrites;
void web4HwLog(const char *) {}
void web4HwBuzz(Web4Buzz) {}
bool web4HwLoadSeen(void *, size_t) { return false; }
void web4HwSaveSeen(const void *, size_t) {}
void web4HwLoadZone(char *z, size_t cap) { snprintf(z, cap, "%s", nvs["zone"].c_str()); }
void web4HwSaveZone(const char *z) { nvs["zone"] = z; zoneWrites++; }
Web4Conn web4LinkConn() { return WEB4_LINKED; }
bool web4LinkSendAct(uint16_t, uint8_t, const char *, const char *) { return true; }

static std::string at(int64_t utc, const char *zone)
{
    char c[8], d[32];
    web4ClockText(utc, zone, c, sizeof(c), d, sizeof(d));
    return std::string(c) + " " + d;
}
static void sync(const char *json)
{
    static uint16_t seq;
    uint8_t p[240];
    size_t n = strlen(json);
    p[0] = 0x80;  // one piece, the last
    memcpy(p + 1, json, n);
    CHECK(web4OnSync(++seq, p, n + 1) == 0);
}
static void restart()
{
    memset(&web4Store, 0, sizeof(web4Store));
    web4BackendBegin();
}

int main()
{
    const int64_t winter = 1797612060, summer = 1784133660;  // 18 Dec 2026 16:41 UTC; 15 Jul 2026 16:41 UTC
    CHECK(at(winter, "") == "9:41 Friday 18 December");
    CHECK(at(summer, "") == "10:41 Wednesday 15 July");
    CHECK(at(winter, nullptr) == "9:41 Friday 18 December");
    CHECK(at(winter, "Europe/Nowhere") == "16:41 Friday 18 December UTC");  // a name the watch does not know still says UTC
    CHECK(at(winter, "UTC") == "16:41 Friday 18 December UTC");

    restart();  // a new watch: no zone yet
    CHECK(at(winter, web4Store.zone) == "9:41 Friday 18 December");
    sync("{\"zone\":\"Asia/Makassar\"}");
    CHECK(at(winter, web4Store.zone) == "0:41 Saturday 19 December");
    restart();
    CHECK(at(winter, web4Store.zone) == "0:41 Saturday 19 December");  // kept
    sync("{\"zone\":\"Asia/Makassar\"}");
    CHECK(zoneWrites == 1);  // the flash is written only when the zone changes, not on every SYNC
    sync("{}");
    CHECK(at(winter, web4Store.zone) == "0:41 Saturday 19 December");  // an answer without a zone changes nothing
    sync("{\"zone\":\"Europe/Nowhere\"}");
    restart();
    CHECK(at(winter, web4Store.zone) == "16:41 Friday 18 December UTC");
    return wrong ? 1 : (puts("u30_test ok"), 0);
}
