// Web4 watch firmware v1d for the LILYGO T-Watch S3: v1b's screens (web4_ui.cpp) on v1a's link, filled by
// the watch door's answer (SYNC, v1d). The screens read web4Store, filled by web4_backend.cpp from the Bluetooth
// pipe (PIPE.md) and the iPhone's notifications (ANCS); this file keeps v1a's device side: pairing, updates with rollback, Wi-Fi setup,
// the battery log, the self-test and the serial lines. The microphone is opened only for live talk (web4_talk.cpp),
// between two double presses.
#include <LilyGoLib.h>
#include <LV_Helper.h>
#include <WiFi.h>
#include <WebServer.h>
#include <DNSServer.h>
#include <Preferences.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <esp_sntp.h>
#include <esp_mac.h>
#include <esp_task_wdt.h>
#include <time.h>
#include "web4_logic.h"
#include "web4_roots.h"
#include "web4_ble.h"
#include "web4_ota.h"
#include "web4_art.h"
#include "web4_store.h"
#include "web4_ui.h"
#include "web4_talk.h"

#ifndef WEB4_GIT_SHA
#define WEB4_GIT_SHA "unknown"
#endif

static const uint16_t CHARGE_LIMIT_MA = 125;      // maker: under 130 mA or the 470 mAh cell can be damaged
static const uint32_t SCREEN_IDLE_MS = 15000;     // untouched this long: the screen goes dark (a tilt, a tap or the button wakes it)
static const uint32_t TALK_DIM_MS = 20000;        // during a talk the screen never goes dark: it dims after this, the bar still readable
static const uint8_t TALK_DIM_LEVEL = 40;
static const uint32_t SLEEP_IDLE_MS = 60000;      // untouched this long, on battery, with no phone to keep: light sleep
static const uint32_t LINK_GONE_MS = 600000;      // a bonded phone gone this long no longer holds the watch awake
static const uint8_t HAPTIC_SHORT = 14;           // DRV2605 library 1: "Strong Buzz 100%"
static const uint8_t HAPTIC_LONG = 15;            // "750 ms Alert 100%"
static const uint32_t WAKE_IGNORE_MS = 150;       // a button click this soon after a wake is the wake itself
static const uint32_t JOIN_TIMEOUT_MS = 20000;
static const uint32_t RETRY_MS = 60000;           // saved networks are tried again this often while none is joined
static const uint32_t WAKE_WIFI_AFTER_MS = 1000;  // after the saver ends: past the 450 ms double-press window of the waking press
static const char *HEALTH_URL = "https://api.web4guru.com/healthz";
static const uint32_t PORTAL_MS = 300000;         // the open setup network closes after 5 min with no phone on it
static const float BATTERY_MAH = 470;
static const uint32_t POWER_EVERY_MS = 60000;
static const float LOW_MV = 3300;                 // three samples in a row below this on battery: soft power-off
// LVGL draws in strips held in internal DMA memory: the maker's full-screen PSRAM buffers make the SPI driver borrow
// a 38,400-byte internal copy per piece, which fails once Wi-Fi and Bluetooth are up, and the rest of the paint is dropped.
// 16 rows (v1d had 10): 15 sends a full frame instead of 24; two strips take 15,360 bytes, 5,760 more than 10 rows.
// Update 5 read internal_min 33,468 at rest with 10 rows: about 27,700 stays, above the 20,000 Bluetooth and TLS need
// (FAULTS 432; v1d's TLS buffers are in PSRAM besides).
static const uint32_t STRIP_ROWS = 16, STRIP_ROWS_SMALL = 4;  // 4 rows (3,840 bytes) if 16 do not fit
static uint32_t stripRows = STRIP_ROWS;

// ---------- state ----------
static volatile bool buttonClicked = false, tilted = false;
static bool screenOff = false, wakeClick = false, batterySaving = false, talkDimmed = false;
static uint32_t wakeMs = 0, secondBuzzAt = 0, linkSeenMs = 0;
static Web4PressDetector press;
static lv_indev_t *touchIn;
static lv_obj_t *sysLbl;        // over every screen: the pairing digits and update progress (v1a's)
static void *strip[2];          // LVGL's draw strips (STRIP_ROWS); both null: the maker's PSRAM buffers stay in use
static bool strips = false;
static bool sysPairing = false;
static String selftestSummary = "Self-test not run yet";

// ---------- the freeze record (BRIEF-WATCH-FREEZE) ----------
// The step of the loop now running and this boot's worst stall, in memory that survives a restart (not a power-off).
// A loop stuck LOOP_WDT_MS restarts the watch (the task watchdog, panic); the next boot's BOOT line names the step.
enum LoopStep : uint8_t { ST_DEVICE, ST_SERIAL, ST_BUTTON, ST_DARK_TOUCH, ST_BLE, ST_WIFI, ST_SECOND, ST_POWER, ST_BACKEND,
                          ST_TALK, ST_UI, ST_LVGL, ST_SLEEP, ST_PERF, ST_N };
static const char *const STEP_NAMES[ST_N] = {"device", "serial", "button", "dark_touch", "ble", "wifi", "second", "power",
                                             "backend", "talk", "ui", "lvgl", "sleep", "perf"};
static const uint32_t LOOP_WDT_MS = 30000, STALL_MS = 300, STEP_MAGIC = 0x57345354;  // "W4ST"
RTC_NOINIT_ATTR static uint32_t stepMagic, stepBoots, stallMaxMs, crashes;
RTC_NOINIT_ATTR static uint8_t stepNow, stallStep, crashStep, crashReason;  // the last crash or watchdog: kept until the next
static uint32_t stepAt;
bool web4LoopWdtOn = false;  // web4_ota.cpp turns it off for a download
static const char *stepName(uint8_t s) { return s < ST_N ? STEP_NAMES[s] : "none"; }

// Ends the step running (a line if it held the loop STALL_MS or more) and starts the next.
static void loopStep(LoopStep next)
{
    uint32_t now = millis(), ms = now - stepAt;
    if (ms >= STALL_MS && stepNow < ST_N) {
        Serial.printf("LOOP stall ms=%u step=%s\n", (unsigned)ms, STEP_NAMES[stepNow]);
        if (ms > stallMaxMs) {
            stallMaxMs = ms;
            stallStep = stepNow;
        }
    }
    stepNow = next;
    stepAt = now;
}

// The last boot's record, then a fresh one. reason: esp_reset_reason (1 power-on, 3 software, 4 panic, 5 interrupt
// watchdog, 6 task watchdog, 7 other watchdog, 9 brownout, 11 USB). boots counts restarts since the last power-on.
// A crash's step is kept until the next crash: the reset that opening the serial port makes (FAULTS 428) still shows it.
static void bootRecord()
{
    bool kept = stepMagic == STEP_MAGIC;
    esp_reset_reason_t r = esp_reset_reason();
    bool crash = r == ESP_RST_PANIC || r == ESP_RST_INT_WDT || r == ESP_RST_TASK_WDT || r == ESP_RST_WDT;
    stepBoots = kept ? stepBoots + 1 : 0;
    if (!kept) {
        crashes = 0;
        crashReason = 0;
        crashStep = ST_N;
    }
    if (crash) {
        crashes++;
        crashReason = (uint8_t)r;
        crashStep = kept ? stepNow : ST_N;
    }
    Serial.printf("BOOT reason=%d boots=%u last_step=%s worst_stall_ms=%u worst_step=%s crashes=%u last_crash_reason=%u last_crash_step=%s\n",
                  (int)r, (unsigned)stepBoots, kept ? stepName(stepNow) : "none", kept ? (unsigned)stallMaxMs : 0u,
                  kept ? stepName(stallStep) : "none", (unsigned)crashes, (unsigned)crashReason, stepName(crashStep));
    stepMagic = STEP_MAGIC;
    stepNow = stallStep = ST_N;
    stallMaxMs = 0;
}

// The loop task on the task watchdog, LOOP_WDT_MS, panic: a stuck loop restarts rather than hangs for ever (on 19 Dec it
// hung at least four minutes). Every wait the loop makes is bounded well under it; the update's download turns it off.
static void loopWatchdog()
{
    esp_task_wdt_config_t c = {};
    c.timeout_ms = LOOP_WDT_MS;
    c.idle_core_mask = 1;  // core 0's idle task stays watched, as the framework set it (its 5 s becomes 30 s)
    c.trigger_panic = true;
    esp_err_t e = esp_task_wdt_reconfigure(&c);
    if (e == ESP_ERR_INVALID_STATE) e = esp_task_wdt_init(&c);  // not started by the framework
    if (e == ESP_OK) {
        enableLoopWDT();
        web4LoopWdtOn = true;
    }
    Serial.printf("WEB4 loop_watchdog s=%u on=%s\n", (unsigned)(LOOP_WDT_MS / 1000), web4LoopWdtOn ? "yes" : "no");
}

// ---------- frame timing (serial "speed on" / "speed off") ----------
// While on, the display's own refresh events time every frame and one PERF line a second says what a frame cost:
// render_ms is LVGL drawing (the refresh minus its flushes), flush_ms the time inside the flush callbacks (the SPI
// commands, and the wait for the strip before to leave). Off, the callbacks are removed: nothing is timed.
static bool perfOn = false;
static uint32_t perfFrames, perfFlushes, perfFrameFlushes, perfRefrUs, perfFlushUs, perfRefrAt, perfFlushAt, perfSinceMs;

static void perfEvent(lv_event_t *e)
{
    uint32_t now = micros();
    switch (lv_event_get_code(e)) {
    case LV_EVENT_REFR_START: perfRefrAt = now; perfFrameFlushes = 0; break;
    case LV_EVENT_FLUSH_START: perfFlushAt = now; break;
    case LV_EVENT_FLUSH_FINISH: perfFlushUs += now - perfFlushAt; perfFlushes++; perfFrameFlushes++; break;
    case LV_EVENT_REFR_READY:
        if (perfFrameFlushes) {  // a refresh with nothing to paint is not a frame
            perfFrames++;
            perfRefrUs += now - perfRefrAt;
        }
        break;
    default: break;
    }
}

static void perfSet(bool on)
{
    lv_display_t *d = lv_display_get_default();
    if (on && !perfOn) {
        static const lv_event_code_t CODES[] = {LV_EVENT_REFR_START, LV_EVENT_FLUSH_START, LV_EVENT_FLUSH_FINISH, LV_EVENT_REFR_READY};
        for (lv_event_code_t c : CODES) lv_display_add_event_cb(d, perfEvent, c, NULL);
        perfFrames = perfFlushes = perfRefrUs = perfFlushUs = 0;
        perfSinceMs = millis();
    } else if (!on && perfOn) {
        lv_display_remove_event_cb_with_user_data(d, perfEvent, NULL);
    }
    perfOn = on;
    Serial.printf("PERF %s\n", on ? "on" : "off");
}

static void perfLoop()
{
    uint32_t ms = millis() - perfSinceMs;
    if (!perfOn || ms < 1000) return;
    uint32_t n = perfFrames;
    Serial.printf("PERF fps=%u render_ms=%.1f flush_ms=%.1f strips=%u internal_free=%u cpu=%u\n", (unsigned)((n * 1000 + ms / 2) / ms),
                  n ? (perfRefrUs - perfFlushUs) / 1000.0f / n : 0.0f, n ? perfFlushUs / 1000.0f / n : 0.0f,
                  n ? (unsigned)((perfFlushes + n / 2) / n) : 0u, (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                  (unsigned)getCpuFrequencyMhz());
    perfFrames = perfFlushes = perfRefrUs = perfFlushUs = 0;
    perfSinceMs = millis();
}

enum WifiState { W_OFF, W_JOINING, W_JOINED, W_PORTAL };
static WifiState wifiState = W_OFF;
static const int WIFI_MAX = 4;  // home, his phone's hotspot, and two more
static String savedSsid[WIFI_MAX], savedPass[WIFI_MAX];
static int savedCount = 0;
static String wSsid, wPass, apName, healthText = "not tried yet";
static uint32_t portalStartMs = 0, joinStartMs = 0, joinedMs = 0, lastRetryMs = 0, pendingJoinAt = 0;
static bool healthPending = false, rtcWritten = false;
static volatile bool timeSynced = false;
static int lastHealthCode = 0;
static DNSServer dns;
static WebServer server(80);

void web4HwLog(const char *line) { Serial.println(line); }

// The buzz memory of SYNC (the card handles seen, the last line number) lives in NVS namespace web4sync, key
// seen, so a restart does not buzz again. Hashes and a number only: no card text is stored.
bool web4HwLoadSeen(void *buf, size_t len)
{
    Preferences p;
    if (!p.begin("web4sync", true)) return false;
    bool ok = p.getBytesLength("seen") == len && p.getBytes("seen", buf, len) == len;
    p.end();
    return ok;
}

void web4HwSaveSeen(const void *buf, size_t len)
{
    Preferences p;
    if (!p.begin("web4sync", false)) return;
    p.putBytes("seen", buf, len);
    p.end();
}

// The power chip answered at start; if not (pmu_absent), every power-chip call is skipped and the watch is taken to
// be on USB: no battery saver, no sleep, no soft power-off (v1c read, should 8).
static bool pmuOk = false;
static float battMv() { return pmuOk ? instance.getBattVoltage() : 0; }  // SensorLib gives mV
static int battPct() { return pmuOk ? (int)instance.getBatteryPercent() : -1; }
static bool usbIn() { return !pmuOk || instance.isUsbIn(); }
static bool chargingNow() { return pmuOk && instance.isCharging(); }
// The power chip reads 0 V with the battery switched off or absent: say so rather than "0%".
static bool hasBattery() { return battMv() > 2500; }
static const char *yn(bool b) { return b ? "yes" : "no"; }

// ---------- screen and buzz ----------
static void wakeScreen(const char *source)
{
    screenOff = false;
    wakeMs = millis();
    lv_display_trigger_activity(NULL);
    if (touchIn) {
        lv_indev_enable(touchIn, true);
        lv_indev_wait_release(touchIn);  // the tap that woke the screen presses nothing
    }
    // At once: the maker's fade (incrementalBrightness) holds the loop 1.3 s, 255 steps of 5 ms, and loses the presses in it
    instance.setBrightness(DEVICE_MAX_BRIGHTNESS_LEVEL);
    Serial.printf("EVENT wake source=%s\n", source);
}

void web4HwBuzz(Web4Buzz p)
{
    if (p == WEB4_BUZZ_NONE) return;
    instance.setHapticEffects(p == WEB4_BUZZ_DOWN ? HAPTIC_LONG : HAPTIC_SHORT);
    instance.vibrator();
    if (p == WEB4_BUZZ_YOU) secondBuzzAt = (millis() + 300) | 1;
    if (screenOff) wakeScreen("buzz");  // a buzz means "look": show what it is
}

static void sysShow(const char *text, bool pairing)
{
    if (screenOff) wakeScreen(pairing ? "pair" : "update");
    lv_display_trigger_activity(NULL);
    sysPairing = pairing;
    lv_label_set_text(sysLbl, text);
    lv_obj_remove_flag(sysLbl, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(sysLbl);
    lv_timer_handler();
}

// ---------- Wi-Fi ----------
// Saved networks live in the watch's own NVS (namespace web4wifi, keys s0..s3 and p0..p3) and nowhere else.
static void loadCreds()
{
    Preferences p;
    p.begin("web4wifi", true);
    savedCount = 0;
    for (int i = 0; i < WIFI_MAX; i++) {
        String sk = "s" + String(i), pk = "p" + String(i);
        String ss = p.getString(sk.c_str(), "");
        if (ss.isEmpty()) continue;
        savedSsid[savedCount] = ss;
        savedPass[savedCount++] = p.getString(pk.c_str(), "");
    }
    p.end();
}

static void storeCreds()
{
    Preferences p;
    p.begin("web4wifi", false);
    p.clear();
    for (int i = 0; i < savedCount; i++) {
        p.putString(("s" + String(i)).c_str(), savedSsid[i]);
        p.putString(("p" + String(i)).c_str(), savedPass[i]);
    }
    p.end();
}

// Picks the strongest saved network in the last scan, else the next saved one in turn; false if none is saved.
static bool pickNetwork()
{
    if (!savedCount) return false;
    static int turn = 0;
    int best = -1, bestRssi = -1000, n = WiFi.scanComplete();
    for (int i = 0; i < n; i++)
        for (int k = 0; k < savedCount; k++)
            if (WiFi.SSID(i) == savedSsid[k] && WiFi.RSSI(i) > bestRssi) {
                best = k;
                bestRssi = WiFi.RSSI(i);
            }
    if (best < 0) best = turn++ % savedCount;
    wSsid = savedSsid[best];
    wPass = savedPass[best];
    return true;
}

// The setup page is reachable only while the setup network is open, and that opens only on a press on the
// watch (the Watch screen's "Set up Wi-Fi"): that press is what allows /save and /forget (v1a read, should 1).
static void handleRoot()
{
    if (server.hasArg("rescan")) WiFi.scanNetworks();
    String page = F("<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>"
                    "<title>Web4 Watch</title><body style='font-family:-apple-system,sans-serif;max-width:420px;margin:24px auto;padding:0 16px'>"
                    "<h2>Web4 Watch setup</h2><p>Pick your Wi-Fi network and type its password. It is kept on the watch only.</p>"
                    "<p>An iPhone hotspot needs <b>Maximize Compatibility</b> turned on.</p>"
                    "<form method=post action=/save><p><select name=s style='width:100%'>");
    int n = WiFi.scanComplete();
    for (int i = 0; i < n; i++) {
        if (WiFi.SSID(i).isEmpty()) continue;
        page += "<option>";
        web4AppendEscaped(page, WiFi.SSID(i).c_str());
        page += "</option>";
    }
    page += F("</select></p><p>Or type a name: <input name=m maxlength=32></p>"
              "<p>Password: <input name=p type=password maxlength=63></p>"
              "<p><button>Save and join</button></p></form><p><a href='/?rescan=1'>Scan again</a></p>");
    page += "<h3>Saved on the watch (" + String(savedCount) + " of " + String(WIFI_MAX) + ")</h3><p>";
    for (int i = 0; i < savedCount; i++) {
        web4AppendEscaped(page, savedSsid[i].c_str());
        page += "<br>";
    }
    page += F("</p><form method=post action=/forget><button>Forget all saved networks</button></form>"
              "<p>The newest saved network replaces the oldest when all four places are used.</p>");
    server.send(200, "text/html", page);
}

static void handleSave()
{
    String ssid = server.arg("m").length() ? server.arg("m") : server.arg("s");
    String pass = server.arg("p");
    if (!web4CredsValid(ssid.c_str(), pass.c_str())) {
        server.send(400, "text/html", F("<meta charset=utf-8><p>The name must be 1-32 characters and the password empty or 8-63 characters.</p><p><a href=/>Back</a></p>"));
        return;
    }
    int at = 0;  // same name: replace it; otherwise add, dropping the oldest when full
    while (at < savedCount && savedSsid[at] != ssid) at++;
    if (at == savedCount) {
        if (savedCount == WIFI_MAX) {
            for (int i = 1; i < WIFI_MAX; i++) savedSsid[i - 1] = savedSsid[i], savedPass[i - 1] = savedPass[i];
            at = WIFI_MAX - 1;
        } else {
            savedCount++;
        }
    }
    savedSsid[at] = ssid;
    savedPass[at] = pass;
    storeCreds();
    wSsid = ssid;
    wPass = pass;
    String page = F("<meta charset=utf-8><body style='font-family:-apple-system,sans-serif;margin:24px'><h2>Saved</h2><p>The watch is joining ");
    web4AppendEscaped(page, ssid.c_str());
    page += F(". You can leave this network now. If it is your iPhone hotspot, turn the hotspot on: the watch keeps trying.</p>");
    server.send(200, "text/html", page);
    Serial.printf("EVENT wifi_saved count=%d\n", savedCount);  // never a name or a password
    pendingJoinAt = millis() + 1500;
}

static void handleForget()
{
    savedCount = 0;
    storeCreds();
    wSsid = "";
    wPass = "";
    server.send(200, "text/html", F("<meta charset=utf-8><p>Forgotten. <a href=/>Back</a></p>"));
    Serial.println("EVENT wifi_forgotten");
}

static void portalStop()
{
    server.stop();
    dns.stop();
    WiFi.softAPdisconnect(true);
    WiFi.mode(WIFI_STA);
}

static void portalStart()
{
    WiFi.mode(WIFI_AP_STA);
    uint8_t mac[6];
    esp_read_mac(mac, ESP_MAC_WIFI_SOFTAP);  // from the chip itself: WiFi.macAddress() read zeros before the radio started
    char name[24];
    snprintf(name, sizeof(name), "Web4-Watch-%02X%02X", mac[4], mac[5]);
    apName = name;
    WiFi.softAP(name);  // open on purpose: it only takes a network choice, opens only on a press, closes by itself
    WiFi.AP.enableDhcpCaptivePortal();  // DHCP option 114 tells a joining phone where the setup page is
    delay(100);
    dns.start(53, "*", WiFi.softAPIP());  // every name points here, so a phone shows the setup page by itself
    WiFi.scanNetworks();
    server.on("/", HTTP_GET, handleRoot);
    server.on("/save", HTTP_POST, handleSave);
    server.on("/forget", HTTP_POST, handleForget);
    // A phone checks for a captive portal by asking its own address (iOS: captive.apple.com/hotspot-detect.html).
    // Any other host gets sent here, so the phone opens the setup page by itself.
    server.onNotFound([]() {
        if (server.hostHeader() != WiFi.softAPIP().toString()) {
            server.sendHeader("Location", "http://" + WiFi.softAPIP().toString() + "/", true);
            server.send(302, "text/plain", "");
        } else {
            handleRoot();
        }
    });
    server.begin();
    wifiState = W_PORTAL;
    lastRetryMs = millis();
    portalStartMs = millis();
    Serial.printf("EVENT wifi_setup_open name=%s\n", name);
}

static void wifiStart()
{
    loadCreds();
    lastRetryMs = millis();
    if (!savedCount) {  // nothing saved: stay off until he asks for the setup network
        WiFi.mode(WIFI_OFF);
        wifiState = W_OFF;
        return;
    }
    WiFi.mode(WIFI_STA);
    WiFi.scanNetworks();  // about 2 s: find which saved network is here
    pickNetwork();
    WiFi.begin(wSsid.c_str(), wPass.c_str());
    wifiState = W_JOINING;
    joinStartMs = millis();
}

static void wifiOff()
{
    if (wifiState == W_PORTAL) portalStop();
    WiFi.disconnect(true);
    WiFi.mode(WIFI_OFF);
    wifiState = W_OFF;
}

static void healthCheck()
{
    WiFiClientSecure client;
    client.setCACert(WEB4_ROOT_CAS);
    client.setHandshakeTimeout(10);  // seconds; the framework's default is 120, on the loop
    HTTPClient http;
    http.setConnectTimeout(8000);
    http.setTimeout(8000);
    int code = -1;
    if (http.begin(client, HEALTH_URL)) {
        code = http.GET();
        http.end();
    }
    lastHealthCode = code;
    if (code == 200) {
        healthText = "Web4 reached";
    } else if (code > 0) {
        healthText = "Web4 answered " + String(code);
    } else {
        char err[80] = "";
        client.lastError(err, sizeof(err));
        healthText = "Web4 not reached: " + http.errorToString(code) + (err[0] ? String(" / ") + err : "");
    }
    Serial.printf("EVENT web4 code=%d\n", code);
}

static void onJoined()
{
    wifiState = W_JOINED;
    joinedMs = millis();
    healthPending = true;
    Serial.printf("EVENT wifi_joined rssi=%d ip=%s\n", WiFi.RSSI(), WiFi.localIP().toString().c_str());
    configTime(0, 0, "pool.ntp.org", "time.google.com");
}

static void wifiLoop()
{
    switch (wifiState) {
    case W_JOINING:
        if (WiFi.status() == WL_CONNECTED) {
            onJoined();
        } else if (millis() - joinStartMs > JOIN_TIMEOUT_MS) {
            Serial.println("EVENT wifi_join_failed");  // tried again in a minute; the setup network opens only on a press
            WiFi.disconnect(true);
            WiFi.mode(WIFI_OFF);
            wifiState = W_OFF;
            lastRetryMs = millis();
        }
        break;
    case W_JOINED:
        if (WiFi.status() != WL_CONNECTED) {
            wifiState = W_JOINING;
            joinStartMs = millis();
            break;
        }
        if (timeSynced && !rtcWritten) {
            instance.rtc.hwClockWrite();  // keep the watch's clock chip right
            rtcWritten = true;
        }
        if (healthPending && (timeSynced || millis() - joinedMs > 15000) && web4NetQuiet(usbIn(), screenOff, web4TalkLive())) {
            healthPending = false;
            if (web4LoopWdtOn) disableLoopWDT();  // its name lookup, connect, handshake and read can add up past 30 s
            healthCheck();
            if (web4LoopWdtOn) enableLoopWDT();
        }
        break;
    case W_PORTAL:
        dns.processNextRequest();
        server.handleClient();
        if (pendingJoinAt && (int32_t)(millis() - pendingJoinAt) > 0) {
            pendingJoinAt = 0;
            WiFi.begin(wSsid.c_str(), wPass.c_str());  // the network just saved
            lastRetryMs = millis();
        }
        // Retry saved networks only while no phone is on the setup network: joining moves the radio's channel.
        if (savedCount && WiFi.softAPgetStationNum() == 0 && millis() - lastRetryMs > 30000) {
            lastRetryMs = millis();
            pickNetwork();
            WiFi.begin(wSsid.c_str(), wPass.c_str());
        }
        if (WiFi.status() == WL_CONNECTED) {
            portalStop();
            onJoined();
        } else if (WiFi.softAPgetStationNum() == 0 && millis() - portalStartMs > PORTAL_MS) {
            Serial.println("EVENT wifi_setup_closed (5 min, no phone on it)");  // so the watch can save battery
            wifiOff();
        }
        break;
    default:  // W_OFF; never during a talk (the design: Wi-Fi off for the whole talk, the radio and memory to Bluetooth)
        // wifiStart's scan holds the loop 2 to 4 s: on the charger with the screen dark only (BRIEF-WATCH-FREEZE)
        if (savedCount && millis() - lastRetryMs > RETRY_MS && web4NetQuiet(usbIn(), screenOff, web4TalkLive())) wifiStart();
        break;
    }
}

static String wifiText()
{
    switch (wifiState) {
    case W_PORTAL:
        return "On your phone, join Wi-Fi " + apName + ", then open in Safari http://192.168.4.1";
    case W_JOINING:
        return "Joining " + wSsid + " ...";
    case W_JOINED:
        return wSsid + ", signal " + String(WiFi.RSSI()) + " dBm, " + healthText;
    default:
        return savedCount ? String("off (") + savedCount + " saved)" : String("none saved: tap Set up Wi-Fi");
    }
}

void web4HwWifiSetup()
{
    Serial.println("EVENT wifi_setup_pressed");
    if (web4TalkLive()) Serial.println("EVENT wifi_setup_refused (a talk is on: Wi-Fi stays off)");
    else if (wifiState != W_PORTAL) portalStart();
}

void web4HwTalkStarting()
{
    if (wifiState != W_OFF) Serial.println("EVENT wifi_off talk");
    wifiOff();  // updates over Wi-Fi cannot start either: otaLoop runs only on a joined network
}

void web4HwTalkEnded() { lastRetryMs = millis() - RETRY_MS; }  // saved networks are tried again at once

// ---------- self-test ----------
static void runSelfTest()
{
    uint32_t probe = instance.getDeviceProbe();
    bool pmu = probe & HW_PMU_ONLINE;
    Serial.printf("SELFTEST pmu %s vbat_mv=%.0f pct=%.0f charging=%s usb=%s battery=%s batt_connect=%s\n", pmu ? "ok" : "fail",
                  battMv(), (float)battPct(), yn(chargingNow()), yn(usbIn()),
                  hasBattery() ? "present" : "none (switch off or absent)", pmu ? yn(instance.pmic.isBatteryConnect()) : "?");

    uint16_t ma = pmuOk ? instance.getChargeCurrent() : 0;
    Serial.printf("SELFTEST charge_limit %s set_ma=%u read_ma=%u\n", (ma > 0 && ma <= CHARGE_LIMIT_MA) ? "ok" : "fail", CHARGE_LIMIT_MA, ma);

    // The display's read line is not wired, so the panel cannot be read back: ok means it was set up.
    Serial.printf("SELFTEST display ok driver=st7789v3 readback=none brightness=%u strips=%s rows=%u\n", instance.getBrightness(),
                  yn(strips), strips ? (unsigned)stripRows : 240u);
    Serial.printf("SELFTEST touch %s chip=ft6336u\n", instance.hasTouch() ? "ok" : "fail");
    Serial.printf("SELFTEST haptic %s chip=drv2605 effect=%u\n", (probe & HW_DRV_ONLINE) ? "ok" : "fail", HAPTIC_SHORT);

    const char *model = instance.detectedModel == DetectedModel::BMA423 ? "BMA423" : instance.detectedModel == DetectedModel::BMA456H ? "BMA456" : "none";
    Serial.printf("SELFTEST accel %s model=%s steps=%u\n", (probe & HW_BMA_ONLINE) ? "ok" : "fail", model, (unsigned)instance.getStepCounter());

    if (probe & HW_RTC_ONLINE) {
        Serial.printf("SELFTEST rtc ok time=%s integrity=%s synced=%s\n", instance.rtc.strftime(DT_FMT_YMD_HMS),
                      yn(instance.rtc.isClockIntegrityGuaranteed()), yn(timeSynced));
    } else {
        Serial.println("SELFTEST rtc fail chip=pcf8563");
    }

    // The maker's audio set-up stays off (opts.initAudio = false): the microphone's driver exists only during a talk.
    web4TalkSelfTest();
    Serial.println("SELFTEST amp off driver=not_installed");
    Serial.printf("SELFTEST lora %s (the maker's start-up leaves the radio in standby; v1c does not use it)\n",
                  (probe & HW_RADIO_ONLINE) ? "standby" : "absent");

    bool saved = savedCount > 0, joined = wifiState == W_JOINED;
    Serial.printf("SELFTEST wifi %s saved=%d joined=%s rssi=%d setup_open=%s web4=%d\n", joined ? "ok" : saved ? "fail" : "absent",
                  savedCount, yn(joined), joined ? WiFi.RSSI() : 0, yn(wifiState == W_PORTAL), lastHealthCode);

    uint32_t ps = ESP.getPsramSize();
    Serial.printf("SELFTEST psram %s size=%u free=%u\n", ps > 0 ? "ok" : "fail", ps, ESP.getFreePsram());
    uint32_t fl = ESP.getFlashChipSize();
    Serial.printf("SELFTEST flash %s size=%u app=%u\n", fl == 16u * 1024 * 1024 ? "ok" : "fail", fl, ESP.getSketchSize());
    // a 4x4 block of the card art's plain corner: proves the PNG decode and the dither on this chip
    int bad = web4ArtCheck();
    Serial.printf("SELFTEST art %s bad_px=%d of 16\n", bad == 0 ? "ok" : "fail", bad);
    bleSelfTest();
    bleHidSelfTest();
    otaSelfTest();
    // largest_internal: the biggest single block left inside the chip (DMA and the radio need whole blocks)
    Serial.printf("SELFTEST heap ok internal_free=%u internal_min=%u largest_internal=%u psram_free=%u\n",
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL), (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL),
                  (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL), (unsigned)ESP.getFreePsram());
    Serial.printf("SELFTEST loop worst_stall_ms=%u step=%s watchdog=%s boots=%u crashes=%u last_crash_reason=%u last_crash_step=%s\n",
                  (unsigned)stallMaxMs, stepName(stallStep), yn(web4LoopWdtOn), (unsigned)stepBoots, (unsigned)crashes,
                  (unsigned)crashReason, stepName(crashStep));
    Serial.printf("SELFTEST done fw=%s seq=%u build=%s\n", WEB4_FW_VERSION, (unsigned)WEB4_FW_SEQ, WEB4_GIT_SHA);

    selftestSummary = String("Self-test: PMU ") + (pmu ? "ok" : "FAIL") + ", touch " + (instance.hasTouch() ? "ok" : "FAIL") +
                      ", haptic " + ((probe & HW_DRV_ONLINE) ? "ok" : "FAIL") + ", accel " + model + ", RTC " +
                      ((probe & HW_RTC_ONLINE) ? "ok" : "FAIL") + ", art " + (bad ? "FAIL" : "ok") + ", charge limit " + String(ma) + " mA";
}

void web4HwSelfTest() { runSelfTest(); }

// Fix round 1 (must 1): the Watch screen's way back to the phone's own keyboard. 0x1AE: AL Keyboard Layout, which iOS
// takes as "show or hide the on-screen keyboard" (ADG Table 14-3).
bool web4HwPhoneKeyboard() { return bleHidKey(0x1AE); }
bool web4HwHidOn() { return bleHidOn(); }
bool web4HwHidSet(bool on)
{
    if (web4TalkLive()) {
        Serial.println("EVENT hid_switch_refused (a talk is on)");
        return false;
    }
    bleHidSetOn(on);  // NVS: it holds across this restart and every later one
    Serial.printf("EVENT hid_switch on=%s restarting\n", yn(on));
    sysShow(on ? "Phone keyboard and pointer on. Restarting..." : "Phone keyboard and pointer off. Restarting...", false);
    delay(500);
    esp_restart();  // the services are made once, at start: with the switch off the phone sees no keyboard at all
    return true;
}

// ---------- the device half of the store ----------
static void deviceToStore()
{
    static int lastPct = -2;
    static bool lastCharging = false;
    static char lastClock[sizeof(web4Store.clock)], lastDate[sizeof(web4Store.date)];
    // the account's zone from the last SYNC (web4_logic.h knows a few; any other is UTC and says so)
    char clock[sizeof(web4Store.clock)], date[sizeof(web4Store.date)];
    web4ClockText((int64_t)time(nullptr), web4Store.zone, clock, sizeof(clock), date, sizeof(date));
    int pct = hasBattery() ? battPct() : -1;
    bool charging = chargingNow();
    if (!strcmp(clock, lastClock) && !strcmp(date, lastDate) && pct == lastPct && charging == lastCharging) return;
    web4Copy(lastClock, clock);
    web4Copy(lastDate, date);
    lastPct = pct;
    lastCharging = charging;
    web4Copy(web4Store.clock, clock);
    web4Copy(web4Store.date, date);
    web4Store.battery = pct >= 0 && pct <= 100 ? pct : -1;
    web4Store.charging = charging;
    web4Touch();
}

// The Watch screen's text: what v1a showed on its Home, Phone, Wi-Fi and Power pages.
static void sysToStore()
{
    float pct = battPct();
    String s = String("Version " WEB4_FW_VERSION " (") + WEB4_FW_SEQ + "), build " WEB4_GIT_SHA "\n" +
               (hasBattery() ? String("Battery ") + String((int)pct) + "%, " + String(battMv() / 1000.0f, 2) + " V"
                             : String("No battery (switch inside off?)")) +
               (chargingNow() ? ", charging" : "") + "\n\nPhone: " + bleText() + "\n\nWi-Fi: " + wifiText() + "\n\n" +
               otaText() + "\n" + selftestSummary;
    char buf[sizeof(web4Store.sys)];
    web4Ascii(buf, sizeof(buf), s.c_str());
    if (strcmp(buf, web4Store.sys) == 0) return;
    memcpy(web4Store.sys, buf, sizeof(buf));
    web4Touch();
}

// ---------- battery log ----------
// One sample a minute in memory that survives a reset (not a power-off), read back over serial with 'p'.
struct PowerSample {
    uint32_t s;
    uint16_t mv;
    uint8_t pct, flags;  // 1 usb, 2 link held, 4 screen off
};
static const uint32_t POWER_MAGIC = 0x57345057;
static const int POWER_N = 480;  // 8 hours
RTC_NOINIT_ATTR uint32_t powerMagic, powerCount;
RTC_NOINIT_ATTR PowerSample powerLog[POWER_N];

static void powerSample()
{
    if (powerMagic != POWER_MAGIC || powerCount > 1000000) {
        powerMagic = POWER_MAGIC;
        powerCount = 0;
    }
    PowerSample p = {millis() / 1000, (uint16_t)battMv(), (uint8_t)battPct(),
                     (uint8_t)((usbIn() ? 1 : 0) | (bleLinkHeld() ? 2 : 0) | (screenOff ? 4 : 0))};
    powerLog[powerCount % POWER_N] = p;
    powerCount++;
    Serial.printf("POWER t=%u mv=%u pct=%u usb=%s link=%s screen=%s cpu=%u\n", (unsigned)p.s, p.mv, p.pct, yn(p.flags & 1),
                  yn(p.flags & 2), (p.flags & 4) ? "off" : "on", (unsigned)getCpuFrequencyMhz());
    // v1a read, should 7: power off softly before the power chip's own cut at 2.6 V
    static int low = 0;
    low = hasBattery() && !(p.flags & 1) && p.mv < LOW_MV ? low + 1 : 0;
    if (low >= 3) {
        Serial.printf("EVENT power_off low_battery mv=%u\n", p.mv);
        Serial.flush();
        delay(200);
        instance.shutdown();
    }
}

// Prints the log and the average current over the latest unbroken stretch on battery, link held, screen off.
static void powerDump()
{
    if (powerMagic != POWER_MAGIC) powerCount = 0;
    uint32_t n = powerCount < POWER_N ? powerCount : POWER_N, first = powerCount - n;
    int end = -1, start = -1;
    uint32_t prevS = 0;
    for (uint32_t i = first; i < powerCount; i++) {
        const PowerSample &p = powerLog[i % POWER_N];
        Serial.printf("POWERLOG t=%u mv=%u pct=%u usb=%s link=%s screen=%s\n", (unsigned)p.s, p.mv, p.pct, yn(p.flags & 1),
                      yn(p.flags & 2), (p.flags & 4) ? "off" : "on");
        if (p.flags == 6) {  // battery, link held, screen off; a restart (time going back) starts a new stretch
            if (end != (int)i - 1 || p.s <= prevS) start = i;
            end = i;
        }
        prevS = p.s;
    }
    if (start >= 0) {
        const PowerSample &a = powerLog[start % POWER_N], &b = powerLog[end % POWER_N];
        uint32_t secs = b.s - a.s;
        float ma = web4AvgMa(a.pct, b.pct, secs, BATTERY_MAH);
        Serial.printf("POWER estimate held_link_screen_off minutes=%u pct_from=%u pct_to=%u mv_from=%u mv_to=%u avg_ma=%.1f%s\n",
                      (unsigned)(secs / 60), a.pct, b.pct, a.mv, b.mv, ma, ma < 0 ? " (too short or no drop yet)" : "");
    } else {
        Serial.println("POWER estimate none (no samples on battery with the link held and the screen off)");
    }
    Serial.printf("POWER done samples=%u\n", (unsigned)n);
}

// ---------- Bluetooth and update hooks ----------
void web4OnPairPrompt(uint32_t pin)
{
    if (!pin) {
        if (sysPairing) lv_obj_add_flag(sysLbl, LV_OBJ_FLAG_HIDDEN);
        sysPairing = false;
        return;
    }
    char t[160];
    snprintf(t, sizeof(t), "Pair with this phone?\n\n%06u\n\nSame number on your phone?\nPress the side button\n(within 30 s).", (unsigned)pin);
    sysShow(t, true);
    web4HwBuzz(WEB4_BUZZ_KNOW);
}

void web4OnUpdating(const String &text) { sysShow(text.c_str(), false); }

// ---------- buttons, touch, sleep ----------
static void onDeviceEvent(const DeviceEvent &event, void *)
{
    if (event.type == POWER_EVENT && instance.getPMUEventType(event) == PMU_EVENT_KEY_CLICKED) {
        buttonClicked = true;
    } else if (event.type == SENSOR_EVENT && instance.getSensorEventType(event) == SENSOR_TILT_DETECTED) {
        tilted = true;  // the accelerometer's tilt: the nearest it has to a raise of the wrist
    }
}

static void onTouchPressed(lv_event_t *)
{
    lv_point_t pt = {0, 0};
    lv_indev_get_point(touchIn, &pt);
    Serial.printf("EVENT touch x=%d y=%d page=%s\n", (int)pt.x, (int)pt.y, web4UiName(web4UiCurrent()));
}

static void buttonLoop()
{
    uint32_t now = millis();
    if (buttonClicked) {
        buttonClicked = false;
        Serial.printf("EVENT button page=%s\n", web4UiName(web4UiCurrent()));
        if (blePairPending()) {
            bleConfirm(true);  // the watch's half of numeric comparison: this press is only that
        } else if (now - wakeMs < WAKE_IGNORE_MS) {
            // the click that woke the chip, reported late: already counted
        } else if (screenOff) {
            wakeScreen("button");
            press.click(now);
            wakeClick = true;
        } else if (press.click(now) == WEB4_PRESS_DOUBLE) {
            wakeClick = false;
            web4UiPressDouble();
        }
    }
    if (press.poll(now) == WEB4_PRESS_SINGLE) {
        if (wakeClick) wakeClick = false;  // one press on a dark screen only wakes it
        else web4UiPressSingle();
    }
    if (tilted) {
        tilted = false;
        if (screenOff) wakeScreen("tilt");
    }
    if (secondBuzzAt && (int32_t)(now - secondBuzzAt) >= 0) {
        secondBuzzAt = 0;
        instance.setHapticEffects(HAPTIC_SHORT);
        instance.vibrator();
    }
}

// v1b read, must 1: while the screen is dark LVGL gets no touch at all; a touch only wakes the screen.
static void darkTouchLoop()
{
    if (!screenOff) return;
    int16_t x, y;
    if (instance.getPoint(&x, &y, 1)) wakeScreen("touch");
}

// On battery with the screen off: Wi-Fi off and a slower processor; the Bluetooth link stays held.
static void saveBattery(bool on)
{
    if (on == batterySaving) return;
    batterySaving = on;
    Serial.printf("EVENT battery_saver %s\n", on ? "on" : "off");
    if (on) {
        wifiOff();
        setCpuFrequencyMhz(80);
    } else {
        setCpuFrequencyMhz(240);
        // Not wifiStart() here: its scan blocks the loop 2 to 4 s. wifiLoop starts Wi-Fi once the waking press's
        // double-press window has passed, and never while a talk is live (talk read, must 1 and should 9).
        lastRetryMs = millis() - RETRY_MS + WAKE_WIFI_AFTER_MS;
    }
}

static void sleepCheck()
{
    uint32_t idle = lv_display_get_inactive_time(NULL);
    if (web4TalkLive()) {  // never dark and no sleep during a talk: dimmed after 20 s untouched, bright again on a touch
        if (screenOff) wakeScreen("talk");
        bool dim = idle >= TALK_DIM_MS;
        if (dim != talkDimmed) {
            talkDimmed = dim;
            instance.setBrightness(dim ? TALK_DIM_LEVEL : DEVICE_MAX_BRIGHTNESS_LEVEL);
        }
        return;
    }
    if (talkDimmed) {
        talkDimmed = false;
        instance.setBrightness(DEVICE_MAX_BRIGHTNESS_LEVEL);
    }
    if (!screenOff && idle >= SCREEN_IDLE_MS) {
        screenOff = true;
        if (touchIn) lv_indev_enable(touchIn, false);
        instance.setBrightness(0);  // at once, as the wake (the fade held the loop 1.3 s)
        Serial.println("EVENT screen_off");
    }
    // Light sleep stops the radio: the pen's ruling is that the link and the buzz come before battery life, so
    // never while a phone is linked, or bonded and gone less than 10 minutes. On USB never (rescue, serial).
    if (!screenOff || idle < SLEEP_IDLE_MS || usbIn() || wifiState == W_PORTAL || blePairPending()) return;
    int bonds = bleBonds();
    if (bleLinkHeld() || (bonds > 0 && millis() - linkSeenMs < LINK_GONE_MS)) return;
    Serial.printf("EVENT sleep reason=%s\n", bonds ? "link_gone_10min" : "no_phone_bonded");
    if (web4LoopWdtOn) disableLoopWDT();  // asleep for hours by design: not a stall
    instance.lightSleep((WakeupSource_t)(WAKEUP_SRC_TOUCH_PANEL | WAKEUP_SRC_POWER_KEY));
    if (web4LoopWdtOn) enableLoopWDT();
    stepAt = millis();
    uint64_t pins = esp_sleep_get_ext1_wakeup_status();
    instance.getPoint(nullptr, nullptr, 0);  // drop the touch that woke us
    bool byButton = pins & (1ULL << PMU_INT);
    wakeScreen(byButton ? "button" : (pins & (1ULL << TP_INT)) ? "touch" : "unknown");
    bleWake();
    linkSeenMs = millis();  // ten more minutes for the phone to come back before the next sleep
    if (byButton) {  // the waking press is the first click: a second one now starts a talk
        press.click(millis());
        wakeClick = true;
    }
}

// A warm restart can leave a chip on the shared I2C bus holding SDA low mid-byte; the maker's begin() then
// fails to find the power chip and aborts (seen on his watch, LilyGoWatchS3.cpp:215, 19 Dec). Clock the bus
// free and look for the power chip ourselves first; if it still does not answer, start without it rather
// than abort (an abort on a new image's first boot is a rollback).
static void i2cFree(int sda, int scl)
{
    pinMode(sda, INPUT_PULLUP);
    pinMode(scl, OUTPUT_OPEN_DRAIN);
    for (int i = 0; i < 16 && digitalRead(sda) == LOW; i++) {  // up to 16 clocks until the slave lets go
        digitalWrite(scl, LOW);
        delayMicroseconds(10);
        digitalWrite(scl, HIGH);
        delayMicroseconds(10);
    }
    // a true STOP (v1c read, should 7): SCL low first, then SDA low, then SCL high, then SDA rises
    digitalWrite(scl, LOW);
    delayMicroseconds(10);
    pinMode(sda, OUTPUT_OPEN_DRAIN);
    digitalWrite(sda, LOW);
    delayMicroseconds(10);
    digitalWrite(scl, HIGH);
    delayMicroseconds(10);
    digitalWrite(sda, HIGH);
    delayMicroseconds(10);
}

static bool pmuReachable()
{
    for (int attempt = 0; attempt < 5; attempt++) {
        i2cFree(SDA, SCL);
        Wire.begin(SDA, SCL);
        Wire.beginTransmission(0x34);  // AXP2101
        bool ok = Wire.endTransmission() == 0;
        Wire.end();
        if (ok) return true;
        delay(50 * (attempt + 1));
    }
    return false;
}

// The update's download runs on this task and repaints its progress under check()'s frame: 8 KB overflowed on the
// first paint (FAULTS 436). 16 KB, in internal memory like every task stack (flash writes switch the cache off).
SET_LOOP_TASK_STACK_SIZE(16 * 1024);

void setup()
{
    otaTlsToPsram();  // before any secure connection; never changed afterwards
    // first, before the drivers, Bluetooth and Wi-Fi split the internal heap
    for (uint32_t rows : {STRIP_ROWS, STRIP_ROWS_SMALL}) {
        stripRows = rows;
        strip[0] = heap_caps_aligned_alloc(16, 240 * rows * 2, MALLOC_CAP_DMA | MALLOC_CAP_INTERNAL);
        strip[1] = heap_caps_aligned_alloc(16, 240 * rows * 2, MALLOC_CAP_DMA | MALLOC_CAP_INTERNAL);
        if (strip[0] && strip[1]) break;
        heap_caps_free(strip[0]);
        heap_caps_free(strip[1]);
        strip[0] = strip[1] = nullptr;
    }
    pinMode(IR_SEND, OUTPUT);
    digitalWrite(IR_SEND, LOW);  // IR emitter unused: a shop review reports heat when it is driven

    Serial.begin(115200);
    web4TalkBoot();  // a crash with the microphone on: its core dump is erased before anything else runs
    bootRecord();
    otaBegin();  // first: a new image that never gets healthy hands the watch back to the old one
    LilyGoDeviceInitOptions opts = instance.getDefaultInitOptions();
    opts.initFatfs = false;  // no USB drive: Wi-Fi settings live in NVS
    opts.initGps = false;    // not fitted on the plain T-Watch S3
    opts.initAudio = false;  // v1b read, must 4: no microphone driver unless the pipe streams sound (it does not)
    pmuOk = pmuReachable();
    opts.initPmu = pmuOk;
    // The touch chip has its own bus and the same trap: after the 19 Dec freeze's restart it did not answer (touch fail).
    i2cFree(TP_SDA, TP_SCL);
    instance.begin(opts);    // before the serial wait, so the charge limit lands at once
    if (pmuOk) instance.setChargeCurrent(CHARGE_LIMIT_MA);
    for (uint32_t t0 = millis(); !Serial && millis() - t0 < 1500;) delay(10);

    if (pmuOk) Serial.printf("WEB4 charge_limit set_ma=%u read_ma=%u\n", CHARGE_LIMIT_MA, instance.getChargeCurrent());
    else Serial.println("WEB4 pmu_absent (did not answer after 5 tries; started without it: no button, no battery, the chip keeps its last charge limit)");

    instance.setHapticEffects(HAPTIC_SHORT);
    instance.onEvent(onDeviceEvent);
    beginLvglHelper(instance);
    // Two strips, never one: the panel sends while LVGL draws the next strip into the other; esp_lcd waits for the
    // earlier colour transfer before the next draw's commands, so a strip is never rewritten while it is still going out.
    // The helper's rounder (an event on the display) and colour format (read here into the new buffers) both stay.
    strips = strip[0] && strip[1];
    if (strips) {
        lv_display_set_buffers(lv_display_get_default(), strip[0], strip[1], 240 * stripRows * 2, LV_DISPLAY_RENDER_MODE_PARTIAL);
    } else {
        // The maker's PSRAM buffers make each paint borrow up to 76,800 bytes inside: no room left for an update.
        Serial.println("WEB4 display strips=no");
        otaBlock("the screen has no strips (strips=no)");
    }
    touchIn = lv_indev_get_next(NULL);
    if (touchIn) lv_indev_add_event_cb(touchIn, onTouchPressed, LV_EVENT_PRESSED, NULL);

    WiFi.persistent(false);  // the watch's own NVS namespace holds the network, nowhere else
    sntp_set_time_sync_notification_cb([](struct timeval *) { timeSynced = true; });
    bleBegin();
    web4BackendBegin();
    deviceToStore();
    sysToStore();
    web4UiBegin();

    sysLbl = lv_label_create(lv_layer_top());  // pairing digits and update progress, over every screen
    lv_obj_set_size(sysLbl, 240, 240);
    lv_obj_set_style_bg_color(sysLbl, lv_color_hex(0x16161F), 0);
    lv_obj_set_style_bg_opa(sysLbl, LV_OPA_COVER, 0);
    lv_obj_set_style_text_color(sysLbl, lv_color_hex(0xE8E8ED), 0);
    lv_obj_set_style_text_font(sysLbl, &lv_font_montserrat_20, 0);
    lv_obj_set_style_text_align(sysLbl, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_style_pad_all(sysLbl, 16, 0);
    lv_obj_set_style_pad_top(sysLbl, 36, 0);
    lv_label_set_long_mode(sysLbl, LV_LABEL_LONG_MODE_WRAP);
    lv_obj_add_flag(sysLbl, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(sysLbl, [](lv_event_t *) {  // a tap clears an update message; pairing waits for the button
        if (!sysPairing) lv_obj_add_flag(sysLbl, LV_OBJ_FLAG_HIDDEN);
    }, LV_EVENT_CLICKED, NULL);
    lv_obj_add_flag(sysLbl, LV_OBJ_FLAG_HIDDEN);

    instance.setBrightness(DEVICE_MAX_BRIGHTNESS_LEVEL);
    loadCreds();
    if (usbIn()) wifiStart();  // on the wrist Wi-Fi stays off (web4NetQuiet); a restart there must not scan
    linkSeenMs = millis();
    lv_timer_handler();
    runSelfTest();
    sysToStore();
    loopWatchdog();
    stepAt = millis();
}

void loop()
{
    static uint32_t lastSecond = 0, lastPower = 0;
    static String line;
    loopStep(ST_DEVICE);
    instance.loop();
    loopStep(ST_SERIAL);
    // Serial: one letter on its own acts at once (t self-test, p battery log, f forget bonds); lines ending in a
    // newline: "ota ...", "demo on", "demo off", "speed on", "speed off", "talk test", "hid <hex>" (update 21: one HID
    // frame for the phone, PIPE.md "Update 21"). Nothing typed is ever echoed back.
    while (Serial.available()) {
        char ch = Serial.read();
        // a letter right behind it makes a word ("talk test"), not a one-letter command; send such lines whole
        if (line.isEmpty() && (ch == 't' || ch == 'p' || ch == 'f') && !(Serial.available() && isalpha(Serial.peek()))) {
            if (ch == 't') runSelfTest();
            else if (ch == 'p') powerDump();
            else bleForget();
        } else if (ch == '\n' || ch == '\r') {
            line.trim();
            if (line.startsWith("ota")) otaCommand(line.substring(3));
            else if (line == "demo on") web4DemoSet(true);
            else if (line == "demo off") web4DemoSet(false);
            else if (line == "speed on") perfSet(true);  // not "perf": a 'p' first is the battery log, at once
            else if (line == "speed off") perfSet(false);
            else if (line == "talk test") web4TalkTest();
            else if (line.startsWith("hid ")) bleHidSerial(line.c_str() + 4);
            line = "";
        } else if (line.length() < 4096) {
            line += ch;
        }
    }
    loopStep(ST_BUTTON);
    buttonLoop();
    loopStep(ST_DARK_TOUCH);
    darkTouchLoop();
    loopStep(ST_BLE);
    bleLoop();
    if (bleLinkHeld()) linkSeenMs = millis();
    loopStep(ST_WIFI);
    wifiLoop();
#ifdef WEB4_OTA_TEST_CRASH
    // Test image only (env ota_test_crash): restarts before it is healthy, so the bootloader must roll back.
    if (millis() > 10000) {
        Serial.println("OTA test_crash restarting before healthy");
        delay(100);
        esp_restart();
    }
#else
    if (bleAlive()) otaHealthy();  // the screens were built in setup(); Bluetooth now advertises or holds a link
#endif
    loopStep(ST_SECOND);
    if (millis() - lastSecond > 1000) {
        lastSecond = millis();
        deviceToStore();
        bleBattery(web4Store.battery);  // read by deviceToStore just now; -1 (no battery) is ignored
        if (!screenOff) sysToStore();
        bool usb = usbIn();
        saveBattery(screenOff && !usb && wifiState != W_PORTAL);  // also catches USB pulled out
        if (!usb && (wifiState == W_JOINING || wifiState == W_JOINED)) wifiOff();  // off the charger: no Wi-Fi (web4NetQuiet)
        otaLoop(wifiState == W_JOINED && web4NetQuiet(usb, screenOff, web4TalkLive()), usb);
    }
    loopStep(ST_POWER);
    if (millis() - lastPower > POWER_EVERY_MS) {
        lastPower = millis();
        powerSample();
    }
    loopStep(ST_BACKEND);
    web4BackendLoop(millis());
    loopStep(ST_TALK);
    web4TalkLoop();  // sound goes out on every pass, sliding or not
    // A page sliding or settling: only the two pages redraw (the store's news is put on the screens when it stops),
    // and the loop waits 1 ms, not 5, so each 16 ms frame starts on time. At rest the loop is as before.
    bool moving = !screenOff && (lv_anim_count_running() || (touchIn && lv_indev_get_scroll_obj(touchIn)));
    loopStep(ST_UI);
    if (!moving) web4UiLoop();
    loopStep(ST_LVGL);
    lv_timer_handler();
    loopStep(ST_SLEEP);
    sleepCheck();
    loopStep(ST_PERF);
    perfLoop();
    delay(screenOff ? 20 : moving ? 1 : 5);
}
