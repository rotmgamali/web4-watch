// Update 30, fault 1: the framework's own HWCDC.cpp (as scripts/web4_hwcdc.py leaves it) under the watch's loop: the 14 steps of
// src/main.cpp, its stall lines, its line a minute and its 30 s watchdog. Red on the maker's file: the watchdog bites in step
// "sleep" some minutes after the Mac stops reading, as it did on his watch.
//   sh host/usb_test.sh <the framework's cores/esp32>
#include HWCDC_CPP
#define Serial HWCDCSerial

static int wrong;
#define CHECK(ok) do { if (!(ok)) { wrong++; printf("WRONG line %d: %s\n", __LINE__, #ok); } } while (0)

// ---------- the loop, as src/main.cpp has it ----------
static const char *const STEPS[] = {"device", "serial", "button", "dark_touch", "ble", "wifi", "second", "power",
                                    "backend", "talk", "ui", "lvgl", "sleep", "perf"};
static const int N = 14, POWER = 7, SLEEP = 12;
static int stepNow;
static uint32_t stepAt, fedAt, lastPower, bittenAt, screenOffAt;
static const char *bittenIn;
static void watchdog()
{
    if (bittenIn || fakeMs - fedAt < 30000) return;
    bittenIn = STEPS[stepNow];
    bittenAt = fakeMs;
}
static void loopStep(int next)
{
    uint32_t now = fakeMs, ms = now - stepAt;
    if (ms >= 300) Serial.printf("LOOP stall ms=%u step=%s\n", (unsigned)ms, STEPS[stepNow]);
    stepNow = next;
    stepAt = now;
}
static uint32_t runLoop(uint32_t ms)  // the longest pass
{
    uint32_t longest = 0;
    for (uint32_t end = fakeMs + ms; fakeMs < end && !bittenIn;) {
        fedAt = fakeMs;
        for (int s = 0; s < N; s++) {
            loopStep(s);
            if (s == POWER && fakeMs - lastPower > 60000) {
                lastPower = fakeMs;
                Serial.printf("POWER t=%u mv=%u pct=%u usb=%s link=%s screen=%s cpu=%u\n", (unsigned)(fakeMs / 1000), 4316u, 100u, "yes", "no", "off", 240u);
            }
            if (s == SLEEP && screenOffAt && fakeMs >= screenOffAt) {
                screenOffAt = 0;
                Serial.println("EVENT screen_off");
            }
        }
        waitMs(20);
        longest = std::max(longest, fakeMs - fedAt);
    }
    return longest;
}
static std::string burst(int lines)  // as "batt": lines of about 150 bytes, one behind the other
{
    std::string all;
    for (int i = 0; i < lines; i++) {
        char b[200];
        snprintf(b, sizeof(b), "BATT n=%d utc=1798417641 seq=30 span_s=602 mv=4286 pct=100 screen_s=0 asleep_s=554 link_s=0 linked=no touch=0 tilt=0 %s\n", i, "...................");
        Serial.printf("%s", b);
        all += b;
    }
    return all;
}

int main()
{
    onMs = watchdog;
    Serial.begin(115200);
    runLoop(180000);
    CHECK(mac.find("POWER t=60") != std::string::npos && !bittenIn);

    // ---- somebody reads: every byte, in order, whatever the burst, also when the Mac is late by a second and a half ----
    mac.clear();
    fedAt = fakeMs;
    std::string all = burst(110);
    waitMs(50);
    CHECK(mac == all);
    mac.clear();
    onMs = [] { watchdog(); static uint32_t at = fakeMs; reading = fakeMs - at < 1 || fakeMs - at > 1500; };
    fedAt = fakeMs;
    all = burst(110);
    waitMs(50);
    CHECK(mac == all);
    onMs = watchdog;
    reading = true;

    // ---- the log is closed on the Mac, the cable stays in: 12 hours ----
    uint32_t closed = fakeMs;
    reading = false;
    uint32_t longest = runLoop(12 * 3600 * 1000);
    if (bittenIn) printf("the log closed; the watchdog bit %u s later in step \"%s\"\n", (unsigned)((bittenAt - closed) / 1000), bittenIn);
    CHECK(!bittenIn);
    CHECK(longest < 3000);  // one write waits its 2 s, once
    CHECK(runLoop(3600 * 1000) < 100 || bittenIn);  // from then on nothing waits

    // ---- the log is opened again: the newest lines are there and the rest follows whole ----
    bittenIn = nullptr;
    mac.clear();
    reading = true;
    waitMs(50);
    CHECK(mac.find("POWER t=") != std::string::npos);
    mac.clear();
    fedAt = fakeMs;
    all = burst(110);
    waitMs(50);
    CHECK(mac == all);

    // ---- a burst that nobody reads, and the screen going dark: one wait in all ----
    reading = false;
    fedAt = stepAt = fakeMs;
    uint32_t t0 = fakeMs;
    burst(1000);
    CHECK(fakeMs - t0 < 3000);
    screenOffAt = fakeMs + 15000;
    runLoop(600000);
    CHECK(!bittenIn);
    // ---- pulled out and back in with nobody reading (his watch, 28 Dec 17:20:50Z) ----
    plugged = false;
    runLoop(5000);
    plugged = true;
    fifo.clear();
    packetWaits = false;
    for (uint32_t i : {USB_SERIAL_JTAG_INTR_BUS_RESET, USB_SERIAL_JTAG_INTR_SERIAL_IN_EMPTY}) {  // the Mac finds it; the port starts empty
        intRaw |= i;
        irq();
    }
    screenOffAt = fakeMs + 15000;
    lastPower = fakeMs;
    CHECK(runLoop(600000) < 3000 && !bittenIn);
    return wrong ? 1 : (puts("usb_test ok"), 0);
}
