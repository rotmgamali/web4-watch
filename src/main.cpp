// Web4 watch firmware v1a for the LILYGO T-Watch S3: v0's bring-up, plus the Bluetooth pipe (PIPE.md),
// the iPhone's notification feed (ANCS) on the same link, and a battery log. It does not talk to Web4OS yet.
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
#include "web4_logic.h"
#include "web4_roots.h"
#include "web4_ble.h"
#include "web4_ota.h"

#ifndef WEB4_GIT_SHA
#define WEB4_GIT_SHA "unknown"
#endif

static const uint16_t CHARGE_LIMIT_MA = 125;  // maker: under 130 mA or the 470 mAh cell can be damaged
static const uint32_t IDLE_MS = 30000;
static const uint32_t MIC_RATE = 16000;
static const uint32_t REC_SECONDS = 5;
static const uint8_t HAPTIC_EFFECT = 14;      // DRV2605 library 1: "Strong Buzz 100%"
static const uint32_t JOIN_TIMEOUT_MS = 20000;
static const char *HEALTH_URL = "https://api.web4guru.com/healthz";
static const uint32_t PORTAL_MS = 300000;     // the open setup network closes after 5 min with no phone on it
static const float BATTERY_MAH = 470;
static const uint32_t POWER_EVERY_MS = 60000;
static const char *MIC_HINT = "Press the side button:\nrecord 5 s, then play back";

// ---------- screen ----------
enum Page { P_HOME, P_PHONE, P_SOUND, P_MIC, P_WIFI, P_MOTION, P_POWER, P_COUNT };
static const char *PAGE_TITLES[P_COUNT] = {"Web4 v1a", "Phone", "Tone", "Microphone", "Wi-Fi", "Motion", "Power"};
static lv_obj_t *tileview, *tiles[P_COUNT], *bodies[P_COUNT], *statusLbl, *micBar, *updateLbl;
static bool screenOff = false, batterySaving = false;
static uint32_t wakeMs = 0;
static String lastNotice = "No notification yet";

// ---------- state ----------
static volatile bool buttonPressed = false;
static String lastMotion = "none";
static String selftestSummary = "Press the side button\nto run the self-test";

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

static int pageNow()
{
    lv_obj_t *t = lv_tileview_get_tile_active(tileview);
    for (int i = 0; i < P_COUNT; i++) if (tiles[i] == t) return i;
    return P_HOME;
}

static void setBody(int page, const String &text)
{
    lv_label_set_text(bodies[page], text.c_str());
}

static void buzz()
{
    instance.vibrator();
}

static float battMv() { return instance.getBattVoltage(); }  // SensorLib gives mV (READ-WATCH-FW-V0 should 7)
// The power chip reads 0 V with the battery switched off or absent: say so rather than "0%".
static bool hasBattery() { return battMv() > 2500; }

// ---------- sound ----------
// Why v0 was silent: close() turns the amplifier's supply (DLDO1) off at once, but write() returns while the
// last DMA buffers (4 x 1024 frames, about 0.25 s at 16 kHz) still hold the sound. A 0.3 s tone was cut to
// nothing. So every playback ends with 0.5 s of silence before close(): the whole sound is out first.
static int16_t *toneBuf;  // up to 1 s, in PSRAM: internal memory is kept for Wi-Fi, TLS and Bluetooth

static size_t makeTone(uint32_t ms, int16_t amp)
{
    if (!toneBuf) toneBuf = (int16_t *)ps_malloc(MIC_RATE * 2);
    if (!toneBuf) return 0;
    size_t n = min((size_t)(MIC_RATE * ms / 1000), (size_t)MIC_RATE);
    for (size_t i = 0; i < n; i++) toneBuf[i] = (int16_t)(amp * sinf(2 * PI * 1000 * i / MIC_RATE));
    return n * 2;
}

static void drainAndClose(AudioOutputIf *out)
{
    static const int16_t quiet[1024] = {0};
    for (int i = 0; i < 8; i++) out->write((const uint8_t *)quiet, sizeof(quiet));  // 8192 samples, about 0.5 s
    out->close();
}

static void playTone()
{
    size_t bytes = makeTone(1000, 20000);  // 1 s, loud
    AudioOutputIf *out = instance.getAudioOutput();
    out->setVolume(100);
    out->open(16, 1, MIC_RATE);
    int n = out->write((uint8_t *)toneBuf, bytes);
    drainAndClose(out);
    Serial.printf("EVENT tone ms=1000 bytes=%d\n", n);
    setBody(P_SOUND, "Played a 1 kHz tone, 1 s.\nHeard it? The speaker works.\nSilent? Tell the pen.");
}

// Reads n bytes from the microphone; returns bytes read.
static int micRead(uint8_t *buf, size_t n)
{
    size_t got = 0;
    while (got < n) {
        int r = instance.getAudioInput()->read(buf + got, n - got);
        if (r <= 0) break;
        got += r;
    }
    return got;
}

static void recordAndPlay()
{
    const size_t total = REC_SECONDS * MIC_RATE * 2;
    uint8_t *buf = (uint8_t *)ps_malloc(total);
    if (!buf) {
        setBody(P_MIC, "No memory to record");
        return;
    }
    micRead(buf, 4096);  // drop stale samples left in the DMA buffers
    setBody(P_MIC, "Listening");
    lv_obj_set_style_text_font(bodies[P_MIC], &lv_font_montserrat_28, 0);
    lv_bar_set_value(micBar, 0, LV_ANIM_OFF);
    lv_obj_remove_flag(micBar, LV_OBJ_FLAG_HIDDEN);
    lv_timer_handler();
    buzz();
    Serial.println("EVENT mic_record_start");
    const size_t chunk = MIC_RATE / 20 * 2;  // 50 ms per meter update
    size_t got = 0;
    while (got < total) {
        size_t want = min(chunk, total - got);
        int n = micRead(buf + got, want);
        if (n <= 0) break;
        lv_bar_set_value(micBar, web4MicLevel(web4Rms((int16_t *)(buf + got), n / 2)), LV_ANIM_OFF);
        got += n;
        lv_timer_handler();
    }
    buzz();
    Serial.printf("EVENT mic_record_stop bytes=%u rms=%.0f\n", (unsigned)got, web4Rms((int16_t *)buf, got / 2));
    lv_obj_add_flag(micBar, LV_OBJ_FLAG_HIDDEN);
    lv_obj_set_style_text_font(bodies[P_MIC], &lv_font_montserrat_16, 0);
    if (got == 0) {
        setBody(P_MIC, "The microphone gave no sound");
        free(buf);
        return;
    }
    setBody(P_MIC, "Playing back");
    lv_timer_handler();
    AudioOutputIf *out = instance.getAudioOutput();
    out->setVolume(100);
    out->open(16, 1, MIC_RATE);
    for (size_t off = 0; off < got; off += 4096) out->write(buf + off, min((size_t)4096, got - off));
    drainAndClose(out);
    free(buf);
    setBody(P_MIC, MIC_HINT);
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
    WiFi.softAP(name);  // open on purpose: it only takes a network choice, and closes once one is saved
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
    if (!savedCount) {
        portalStart();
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
            Serial.println("EVENT wifi_join_failed");
            portalStart();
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
        if (healthPending && (timeSynced || millis() - joinedMs > 15000)) {
            healthPending = false;
            healthCheck();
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
    default:
        break;
    }
}

static String wifiText()
{
    switch (wifiState) {
    case W_PORTAL:
        return "On your phone, join Wi-Fi\n" + apName + "\nthen open in Safari\nhttp://192.168.4.1";
    case W_JOINING:
        return "Joining " + wSsid + " ...";
    case W_JOINED: {
        char t[32] = "time not set";
        if (timeSynced) {
            time_t now = time(nullptr);
            strftime(t, sizeof(t), "%H:%M UTC", gmtime(&now));
        }
        return wSsid + "\nSignal " + String(WiFi.RSSI()) + " dBm\n" + WiFi.localIP().toString() + "\n" + t + "\n" + healthText;
    }
    default:
        return "Wi-Fi off";
    }
}

// ---------- self-test ----------
static const char *yn(bool b) { return b ? "yes" : "no"; }

static void runSelfTest()
{
    uint32_t probe = instance.getDeviceProbe();
    bool pmu = probe & HW_PMU_ONLINE;
    Serial.printf("SELFTEST pmu %s vbat_mv=%.0f pct=%.0f charging=%s usb=%s battery=%s\n", pmu ? "ok" : "fail",
                  battMv(), instance.getBatteryPercent(), yn(instance.isCharging()), yn(instance.isUsbIn()),
                  hasBattery() ? "present" : "none (switch off or absent)");

    uint16_t ma = instance.getChargeCurrent();
    Serial.printf("SELFTEST charge_limit %s set_ma=%u read_ma=%u\n", (ma > 0 && ma <= CHARGE_LIMIT_MA) ? "ok" : "fail", CHARGE_LIMIT_MA, ma);

    // The display's read line is not wired, so the panel cannot be read back: ok means it was set up.
    Serial.printf("SELFTEST display ok driver=st7789v3 readback=none brightness=%u\n", instance.getBrightness());
    Serial.printf("SELFTEST touch %s chip=ft6336u\n", instance.hasTouch() ? "ok" : "fail");
    Serial.printf("SELFTEST haptic %s chip=drv2605 effect=%u\n", (probe & HW_DRV_ONLINE) ? "ok" : "fail", HAPTIC_EFFECT);

    const char *model = instance.detectedModel == DetectedModel::BMA423 ? "BMA423" : instance.detectedModel == DetectedModel::BMA456H ? "BMA456" : "none";
    Serial.printf("SELFTEST accel %s model=%s steps=%u last=%s\n", (probe & HW_BMA_ONLINE) ? "ok" : "fail", model,
                  (unsigned)instance.getStepCounter(), lastMotion.c_str());

    if (probe & HW_RTC_ONLINE) {
        Serial.printf("SELFTEST rtc ok time=%s integrity=%s synced=%s\n", instance.rtc.strftime(DT_FMT_YMD_HMS),
                      yn(instance.rtc.isClockIntegrityGuaranteed()), yn(timeSynced));
    } else {
        Serial.println("SELFTEST rtc fail chip=pcf8563");
    }

    const size_t half = MIC_RATE;  // half a second of 16-bit mono
    uint8_t *buf = (uint8_t *)ps_malloc(half);
    int got = buf ? micRead(buf, half) : 0;
    float rms = got > 0 ? web4Rms((int16_t *)buf, got / 2) : 0;
    Serial.printf("SELFTEST mic %s rms=%.0f bytes=%d\n", (got == (int)half && rms > 0) ? "ok" : "fail", rms, got);

    // The amplifier gives nothing back and the library's write always reports the full size. So: does the sound
    // channel open (amp), and does the watch's own microphone hear a 0.6 s tone (speaker)? The write returns while
    // the last 0.25 s still plays, so the microphone listens to that tail.
    AudioOutputIf *out = instance.getAudioOutput();
    float quietRms = 0, toneRms = 0;
    bool opened = false;
    if (buf) {
        int q = micRead(buf, 3200);  // 100 ms of the room
        quietRms = q > 0 ? web4Rms((int16_t *)buf, q / 2) : 0;
        out->setVolume(100);
        opened = out->open(16, 1, MIC_RATE);
        if (opened) {
            size_t bytes = makeTone(600, 12000);  // before reading toneBuf: the first call allocates it
            out->write((uint8_t *)toneBuf, bytes);
            micRead(buf, 4096);              // drop samples buffered before the write returned
            int t = micRead(buf, 3200);      // 100 ms during the tone's tail
            toneRms = t > 0 ? web4Rms((int16_t *)buf, t / 2) : 0;
            drainAndClose(out);
        }
    }
    bool heard = opened && toneRms > 3 * quietRms + 200;
    Serial.printf("SELFTEST amp %s chip=max98357a channel_open=%s\n", opened ? "ok" : "fail", yn(opened));
    Serial.printf("SELFTEST speaker %s method=own_mic tone_ms=600 rms_quiet=%.0f rms_tone=%.0f%s\n", heard ? "ok" : "unknown", quietRms,
                  toneRms, heard ? "" : " (not heard by the mic: no speaker, or the mic missed it; listen on the Tone page)");
    free(buf);

    bool saved = savedCount > 0, joined = wifiState == W_JOINED;
    Serial.printf("SELFTEST wifi %s saved=%d joined=%s rssi=%d setup_open=%s web4=%d\n", joined ? "ok" : saved ? "fail" : "absent",
                  savedCount, yn(joined), joined ? WiFi.RSSI() : 0, yn(wifiState == W_PORTAL), lastHealthCode);

    uint32_t ps = ESP.getPsramSize();
    Serial.printf("SELFTEST psram %s size=%u free=%u\n", ps > 0 ? "ok" : "fail", ps, ESP.getFreePsram());
    uint32_t fl = ESP.getFlashChipSize();
    Serial.printf("SELFTEST flash %s size=%u app=%u\n", fl == 16u * 1024 * 1024 ? "ok" : "fail", fl, ESP.getSketchSize());
    bleSelfTest();
    otaSelfTest();
    Serial.printf("SELFTEST heap ok internal_free=%u internal_min=%u psram_free=%u\n", (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                  (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL), (unsigned)ESP.getFreePsram());
    Serial.printf("SELFTEST done fw=%s build=%s\n", WEB4_FW_VERSION, WEB4_GIT_SHA);

    selftestSummary = String("PMU ") + (pmu ? "ok" : "FAIL") + "  touch " + (instance.hasTouch() ? "ok" : "FAIL") +
                      "\nhaptic " + ((probe & HW_DRV_ONLINE) ? "ok" : "FAIL") + "  accel " + model +
                      "\nRTC " + ((probe & HW_RTC_ONLINE) ? "ok" : "FAIL") + "  mic rms " + String((int)rms) +
                      "\ncharge limit " + String(ma) + " mA";
}

// ---------- pages ----------
static void refreshPages()
{
    char st[48];
    float pct = instance.getBatteryPercent();
    bool batt = hasBattery();
    if (batt)
        snprintf(st, sizeof(st), "%s%.0f%% %.2fV%s", instance.isCharging() ? LV_SYMBOL_CHARGE " " : "", pct, battMv() / 1000.0f,
                 wifiState == W_JOINED ? "  " LV_SYMBOL_WIFI : "");
    else
        snprintf(st, sizeof(st), "no battery%s", wifiState == W_JOINED ? "  " LV_SYMBOL_WIFI : "");
    lv_label_set_text(statusLbl, st);

    setBody(P_PHONE, bleText() + "\n\n" + lastNotice);
    setBody(P_WIFI, wifiText());
    setBody(P_MOTION, String("Sensor: ") + (instance.detectedModel == DetectedModel::BMA423 ? "BMA423" :
                      instance.detectedModel == DetectedModel::BMA456H ? "BMA456" : "not found") +
                      "\nSteps: " + String((unsigned)instance.getStepCounter()) + "\nLast: " + lastMotion +
                      "\n(tilt the wrist or double-tap)");
    setBody(P_POWER, (batt ? String("Battery ") + String((int)pct) + "%  " + String(battMv() / 1000.0f, 2) + " V\n"
                           : String("No battery (switch inside is off?)\n")) +
                     (instance.isCharging() ? "Charging" : "Not charging") + " (limit " + String(instance.getChargeCurrent()) + " mA)\n\n" +
                     selftestSummary + "\n" + otaText());
}

static void wakeScreen(const char *source);

static void onTilePressed(lv_event_t *)
{
    lv_point_t pt = {0, 0};
    if (lv_indev_active()) lv_indev_get_point(lv_indev_active(), &pt);
    Serial.printf("EVENT touch x=%d y=%d page=%s\n", (int)pt.x, (int)pt.y, PAGE_TITLES[pageNow()]);
    lv_obj_add_flag(updateLbl, LV_OBJ_FLAG_HIDDEN);  // a tap clears an update message
    if (screenOff) wakeScreen("touch");  // before the release, so this tap does not also turn the page
}

static void onTileTapped(lv_event_t *)
{
    if (millis() - wakeMs < 600) return;  // the tap that woke the screen is not a page change
    lv_tileview_set_tile_by_index(tileview, (pageNow() + 1) % P_COUNT, 0, LV_ANIM_ON);
}

static void buildUi()
{
    lv_obj_t *scr = lv_screen_active();
    lv_obj_set_style_bg_color(scr, lv_color_black(), 0);
    lv_obj_set_style_text_color(scr, lv_color_white(), 0);

    lv_obj_t *logo = lv_label_create(lv_layer_top());
    lv_label_set_text(logo, "Web4");
    lv_obj_set_style_text_font(logo, &lv_font_montserrat_28, 0);
    lv_obj_set_style_text_color(logo, lv_color_white(), 0);
    lv_obj_align(logo, LV_ALIGN_TOP_LEFT, 8, 4);

    statusLbl = lv_label_create(lv_layer_top());
    lv_obj_set_style_text_color(statusLbl, lv_color_white(), 0);
    lv_obj_align(statusLbl, LV_ALIGN_TOP_RIGHT, -8, 12);
    lv_label_set_text(statusLbl, "");

    tileview = lv_tileview_create(scr);
    lv_obj_add_event_cb(tileview, [](lv_event_t *) { Serial.printf("EVENT page %s\n", PAGE_TITLES[pageNow()]); }, LV_EVENT_VALUE_CHANGED, NULL);
    lv_obj_set_size(tileview, 240, 200);
    lv_obj_align(tileview, LV_ALIGN_BOTTOM_MID, 0, 0);
    lv_obj_set_style_bg_opa(tileview, LV_OPA_TRANSP, 0);
    lv_obj_set_scrollbar_mode(tileview, LV_SCROLLBAR_MODE_OFF);
    for (int i = 0; i < P_COUNT; i++) {
        uint8_t dir = (i == 0 ? 0 : LV_DIR_LEFT) | (i == P_COUNT - 1 ? 0 : LV_DIR_RIGHT);
        tiles[i] = lv_tileview_add_tile(tileview, i, 0, (lv_dir_t)dir);
        lv_obj_add_event_cb(tiles[i], onTilePressed, LV_EVENT_PRESSED, NULL);
        lv_obj_add_event_cb(tiles[i], onTileTapped, LV_EVENT_SHORT_CLICKED, NULL);
        lv_obj_t *title = lv_label_create(tiles[i]);
        lv_label_set_text(title, PAGE_TITLES[i]);
        lv_obj_set_style_text_font(title, &lv_font_montserrat_20, 0);
        lv_obj_align(title, LV_ALIGN_TOP_LEFT, 10, 4);
        bodies[i] = lv_label_create(tiles[i]);
        lv_obj_set_width(bodies[i], 220);
        lv_label_set_long_mode(bodies[i], LV_LABEL_LONG_WRAP);
        lv_obj_set_style_text_font(bodies[i], &lv_font_montserrat_16, 0);
        lv_obj_align(bodies[i], LV_ALIGN_TOP_LEFT, 10, 36);
    }
    setBody(P_HOME, String("Version " WEB4_FW_VERSION " (") + WEB4_FW_SEQ + ")\nbuild " WEB4_GIT_SHA
                    "\n\nSwipe or tap: next page\nSide button: action\n(never hold it: 4 s = off)");
    setBody(P_SOUND, "Press the side button\nto play a tone");
    setBody(P_MIC, MIC_HINT);
    micBar = lv_bar_create(tiles[P_MIC]);
    lv_obj_set_size(micBar, 200, 20);
    lv_bar_set_range(micBar, 0, 100);
    lv_obj_align(micBar, LV_ALIGN_BOTTOM_MID, 0, -16);
    lv_obj_add_flag(micBar, LV_OBJ_FLAG_HIDDEN);

    updateLbl = lv_label_create(lv_layer_top());  // over every page while an update runs
    lv_obj_set_size(updateLbl, 240, 200);
    lv_obj_align(updateLbl, LV_ALIGN_BOTTOM_MID, 0, 0);
    lv_obj_set_style_bg_color(updateLbl, lv_color_black(), 0);
    lv_obj_set_style_bg_opa(updateLbl, LV_OPA_COVER, 0);
    lv_obj_set_style_text_font(updateLbl, &lv_font_montserrat_20, 0);
    lv_obj_set_style_pad_all(updateLbl, 12, 0);
    lv_label_set_long_mode(updateLbl, LV_LABEL_LONG_WRAP);
    lv_obj_add_flag(updateLbl, LV_OBJ_FLAG_HIDDEN);
}

// ---------- events, sleep ----------
static void onDeviceEvent(const DeviceEvent &event, void *)
{
    if (event.type == POWER_EVENT && instance.getPMUEventType(event) == PMU_EVENT_KEY_CLICKED) {
        Serial.printf("EVENT button page=%s\n", PAGE_TITLES[pageNow()]);
        buttonPressed = true;
    } else if (event.type == SENSOR_EVENT) {
        switch (instance.getSensorEventType(event)) {
        case SENSOR_TILT_DETECTED: lastMotion = "tilt"; break;
        case SENSOR_DOUBLE_TAP_DETECTED: lastMotion = "double-tap"; break;
        default: return;
        }
        Serial.printf("EVENT motion %s\n", lastMotion.c_str());
    }
}

static void wakeScreen(const char *source)
{
    screenOff = false;
    wakeMs = millis();
    lv_display_trigger_activity(NULL);
    instance.incrementalBrightness(255);
    refreshPages();  // pages are not redrawn while the screen is off
    Serial.printf("EVENT wake source=%s\n", source);
}

// On battery with the screen off: Wi-Fi off and a slower processor; the Bluetooth link stays held, so no
// light sleep (the maker's lightSleep stops the radio, and the prebuilt Arduino core has no automatic light sleep).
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
        wifiStart();
    }
}

static void sleepCheck()
{
    if (!screenOff && lv_display_get_inactive_time(NULL) >= IDLE_MS) {
        screenOff = true;
        instance.decrementBrightness(0);
        Serial.println("EVENT screen_off");
    }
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
    PowerSample p = {millis() / 1000, (uint16_t)battMv(), (uint8_t)instance.getBatteryPercent(),
                     (uint8_t)((instance.isUsbIn() ? 1 : 0) | (bleLinkHeld() ? 2 : 0) | (screenOff ? 4 : 0))};
    powerLog[powerCount % POWER_N] = p;
    powerCount++;
    Serial.printf("POWER t=%u mv=%u pct=%u usb=%s link=%s screen=%s cpu=%u\n", (unsigned)p.s, p.mv, p.pct, yn(p.flags & 1),
                  yn(p.flags & 2), (p.flags & 4) ? "off" : "on", (unsigned)getCpuFrequencyMhz());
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
    float ma = -1;
    uint32_t secs = 0;
    if (start >= 0) {
        const PowerSample &a = powerLog[start % POWER_N], &b = powerLog[end % POWER_N];
        secs = b.s - a.s;
        ma = web4AvgMa(a.pct, b.pct, secs, BATTERY_MAH);
        Serial.printf("POWER estimate held_link_screen_off minutes=%u pct_from=%u pct_to=%u mv_from=%u mv_to=%u avg_ma=%.1f%s\n",
                      (unsigned)(secs / 60), a.pct, b.pct, a.mv, b.mv, ma, ma < 0 ? " (too short or no drop yet)" : "");
    } else {
        Serial.println("POWER estimate none (no samples on battery with the link held and the screen off)");
    }
    Serial.printf("POWER done samples=%u\n", (unsigned)n);
}

// ---------- Bluetooth hooks (called from bleLoop) ----------
static void showPhonePage()
{
    if (screenOff) wakeScreen("phone");
    lv_display_trigger_activity(NULL);
    lv_tileview_set_tile_by_index(tileview, P_PHONE, 0, LV_ANIM_OFF);
    refreshPages();
}

void web4OnPairPrompt(uint32_t pin)
{
    if (!pin) {
        refreshPages();
        return;
    }
    showPhonePage();
    buzz();
}

void web4OnUpdating(const String &text)
{
    if (screenOff) wakeScreen("update");
    lv_display_trigger_activity(NULL);
    lv_label_set_text(updateLbl, text.c_str());
    lv_obj_remove_flag(updateLbl, LV_OBJ_FLAG_HIDDEN);
    lv_timer_handler();
}

void web4OnNotification(const char *app, const char *title, const char *line, bool buzzIt)
{
    lastNotice = String(app) + "\n" + title + "\n" + line;
    showPhonePage();
    if (buzzIt) buzz();
}

static void doAction()
{
    buzz();
    switch (pageNow()) {
    case P_SOUND: playTone(); break;
    case P_MIC: recordAndPlay(); break;
    case P_WIFI: if (wifiState != W_PORTAL) wifiStart(); break;
    case P_POWER: runSelfTest(); break;
    case P_PHONE: break;
    default: break;
    }
    lv_display_trigger_activity(NULL);
}

void setup()
{
    pinMode(IR_SEND, OUTPUT);
    digitalWrite(IR_SEND, LOW);  // IR emitter unused: a shop review reports heat when it is driven

    Serial.begin(115200);
    otaBegin();  // first: a new image that never gets healthy hands the watch back to the old one
    LilyGoDeviceInitOptions opts = instance.getDefaultInitOptions();
    opts.initFatfs = false;  // no USB drive: Wi-Fi settings live in NVS
    opts.initGps = false;    // not fitted on the plain T-Watch S3
    instance.begin(opts);    // before the serial wait, so the charge limit lands at once (READ should 4)
    instance.setChargeCurrent(CHARGE_LIMIT_MA);
    for (uint32_t t0 = millis(); !Serial && millis() - t0 < 1500;) delay(10);

    Serial.printf("WEB4 charge_limit set_ma=%u read_ma=%u\n", CHARGE_LIMIT_MA, instance.getChargeCurrent());

    instance.setHapticEffects(HAPTIC_EFFECT);
    instance.onEvent(onDeviceEvent);
    beginLvglHelper(instance);
    buildUi();
    instance.setBrightness(DEVICE_MAX_BRIGHTNESS_LEVEL);

    WiFi.persistent(false);  // the watch's own NVS namespace holds the network, nowhere else
    sntp_set_time_sync_notification_cb([](struct timeval *) { timeSynced = true; });
    bleBegin();
    wifiStart();
    refreshPages();
    lv_timer_handler();
    runSelfTest();
    refreshPages();
}

void loop()
{
    static uint32_t lastRefresh = 0, lastPower = 0;
    static String line;
    instance.loop();
    lv_timer_handler();
    // Serial: one letter on its own acts at once (t self-test, p battery log, f forget bonds);
    // "ota ..." lines end with a newline. Nothing typed is ever echoed back.
    while (Serial.available()) {
        char ch = Serial.read();
        if (line.isEmpty() && (ch == 't' || ch == 'p' || ch == 'f')) {
            if (ch == 't') runSelfTest();
            else if (ch == 'p') powerDump();
            else bleForget();
        } else if (ch == '\n' || ch == '\r') {
            if (line.startsWith("ota")) otaCommand(line.substring(3));
            line = "";
        } else if (line.length() < 4096) {
            line += ch;
        }
    }
    if (buttonPressed) {
        buttonPressed = false;
        if (blePairPending()) bleConfirm(true);  // the watch's half of numeric comparison
        else if (screenOff) wakeScreen("button");
        else doAction();
    }
    bleLoop();
    wifiLoop();
#ifdef WEB4_OTA_TEST_CRASH
    // Test image only (env ota_test_crash): restarts before it is healthy, so the bootloader must roll back.
    if (millis() > 10000) {
        Serial.println("OTA test_crash restarting before healthy");
        delay(100);
        esp_restart();
    }
#else
    if (bleAlive()) otaHealthy();  // the screen came up in setup(); Bluetooth now advertises or holds a link
#endif
    if (millis() - lastRefresh > 1000) {
        lastRefresh = millis();
        if (!screenOff) refreshPages();
        bool usb = instance.isUsbIn();
        saveBattery(screenOff && !usb && wifiState != W_PORTAL);  // also catches USB pulled out (READ should 5)
        otaLoop(wifiState == W_JOINED, usb);
    }
    if (millis() - lastPower > POWER_EVERY_MS) {
        lastPower = millis();
        powerSample();
    }
    sleepCheck();
    delay(screenOff ? 20 : 5);
}
