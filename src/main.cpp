// Web4 watch firmware v0 ("bring-up") for the LILYGO T-Watch S3.
// Proves each part of the watch works. It does not talk to Web4OS yet.
#include <LilyGoLib.h>
#include <LV_Helper.h>
#include <WiFi.h>
#include <WebServer.h>
#include <DNSServer.h>
#include <Preferences.h>
#include <WiFiClientSecure.h>
#include <HTTPClient.h>
#include <esp_sntp.h>
#include "web4_logic.h"
#include "web4_roots.h"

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
static const char *MIC_HINT = "Press the side button:\nrecord 5 s, then play back";

// ---------- screen ----------
enum Page { P_HOME, P_SOUND, P_MIC, P_WIFI, P_MOTION, P_POWER, P_COUNT };
static const char *PAGE_TITLES[P_COUNT] = {"Web4 v0", "Tone", "Microphone", "Wi-Fi", "Motion", "Power"};
static lv_obj_t *tileview, *tiles[P_COUNT], *bodies[P_COUNT], *statusLbl, *micBar;
static bool screenOff = false;
static uint32_t wakeMs = 0;

// ---------- state ----------
static volatile bool buttonPressed = false;
static String lastMotion = "none";
static String selftestSummary = "Press the side button\nto run the self-test";

enum WifiState { W_OFF, W_JOINING, W_JOINED, W_PORTAL };
static WifiState wifiState = W_OFF;
static String wSsid, wPass, apName, healthText = "not tried yet";
static uint32_t joinStartMs = 0, joinedMs = 0, lastRetryMs = 0, pendingJoinAt = 0;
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

static float battMv()
{
    float mv = instance.getBattVoltage();
    if (mv > 0 && mv < 10) mv *= 1000;  // shortcut: unit not stated by the maker (its example prints mV); remove once read on the watch
    return mv;
}

// ---------- sound ----------
static void playTone()
{
    static int16_t tone[MIC_RATE * 3 / 10];  // 300 ms of 1 kHz
    for (size_t i = 0; i < sizeof(tone) / 2; i++) tone[i] = (int16_t)(16000 * sinf(2 * PI * 1000 * i / MIC_RATE));
    AudioOutputIf *out = instance.getAudioOutput();
    out->setVolume(100);
    out->open(16, 1, MIC_RATE);
    int n = out->write((uint8_t *)tone, sizeof(tone));
    out->close();
    Serial.printf("EVENT tone bytes=%d\n", n);
    setBody(P_SOUND, "Played a 1 kHz tone.\nHeard it? A speaker is fitted.\nSilent? No speaker, or a fault.");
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
    out->close();
    free(buf);
    setBody(P_MIC, MIC_HINT);
}

// ---------- Wi-Fi ----------
static void loadCreds()
{
    Preferences p;
    p.begin("web4wifi", true);
    wSsid = p.getString("ssid", "");
    wPass = p.getString("pass", "");
    p.end();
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
    Preferences p;
    p.begin("web4wifi", false);
    p.putString("ssid", ssid);
    p.putString("pass", pass);
    p.end();
    String page = F("<meta charset=utf-8><body style='font-family:-apple-system,sans-serif;margin:24px'><h2>Saved</h2><p>The watch is joining ");
    web4AppendEscaped(page, ssid.c_str());
    page += F(". You can leave this network now. If it is your iPhone hotspot, turn the hotspot on: the watch keeps trying.</p>");
    server.send(200, "text/html", page);
    Serial.println("EVENT wifi_saved");  // never the password
    pendingJoinAt = millis() + 1500;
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
    WiFi.macAddress(mac);
    char name[24];
    snprintf(name, sizeof(name), "Web4-Watch-%02X%02X", mac[4], mac[5]);
    apName = name;
    WiFi.softAP(name);  // open on purpose: it only takes a network choice, and closes once one is saved
    delay(100);
    dns.start(53, "*", WiFi.softAPIP());  // every name points here, so a phone shows the setup page by itself
    WiFi.scanNetworks();
    server.on("/", HTTP_GET, handleRoot);
    server.on("/save", HTTP_POST, handleSave);
    server.onNotFound(handleRoot);
    server.begin();
    wifiState = W_PORTAL;
    lastRetryMs = millis();
    Serial.printf("EVENT wifi_setup_open name=%s\n", name);
}

static void wifiStart()
{
    loadCreds();
    if (wSsid.isEmpty()) {
        portalStart();
        return;
    }
    WiFi.mode(WIFI_STA);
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
            loadCreds();
            WiFi.begin(wSsid.c_str(), wPass.c_str());
            lastRetryMs = millis();
        }
        // Retry the saved network only while no phone is on the setup network: joining moves the radio's channel.
        if (wSsid.length() && WiFi.softAPgetStationNum() == 0 && millis() - lastRetryMs > 30000) {
            lastRetryMs = millis();
            WiFi.begin(wSsid.c_str(), wPass.c_str());
        }
        if (WiFi.status() == WL_CONNECTED) {
            portalStop();
            onJoined();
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
        return "Setup: on your phone join\n" + apName + "\nThe setup page opens by itself\n(or go to 192.168.4.1)";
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
    Serial.printf("SELFTEST pmu %s vbat_mv=%.0f pct=%.0f charging=%s usb=%s\n", pmu ? "ok" : "fail",
                  battMv(), instance.getBatteryPercent(), yn(instance.isCharging()), yn(instance.isUsbIn()));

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

    // The amplifier gives nothing back: ok means it took the audio. Whether a speaker is fitted needs an ear (Tone page).
    int wrote = 0;
    if (buf) {
        memset(buf, 0, 3200);
        AudioOutputIf *out = instance.getAudioOutput();
        out->open(16, 1, MIC_RATE);
        wrote = out->write(buf, 3200);  // 100 ms of silence
        out->close();
    }
    Serial.printf("SELFTEST amp %s chip=max98357a i2s_bytes=%d speaker=unknown\n", wrote == 3200 ? "ok" : "fail", wrote);
    free(buf);

    bool saved = wSsid.length() > 0, joined = wifiState == W_JOINED;
    Serial.printf("SELFTEST wifi %s saved=%s joined=%s rssi=%d setup_open=%s web4=%d\n", joined ? "ok" : saved ? "fail" : "absent",
                  yn(saved), yn(joined), joined ? WiFi.RSSI() : 0, yn(wifiState == W_PORTAL), lastHealthCode);

    uint32_t ps = ESP.getPsramSize();
    Serial.printf("SELFTEST psram %s size=%u free=%u\n", ps > 0 ? "ok" : "fail", ps, ESP.getFreePsram());
    uint32_t fl = ESP.getFlashChipSize();
    Serial.printf("SELFTEST flash %s size=%u app=%u\n", fl == 16u * 1024 * 1024 ? "ok" : "fail", fl, ESP.getSketchSize());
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
    snprintf(st, sizeof(st), "%s%.0f%% %.2fV%s", instance.isCharging() ? LV_SYMBOL_CHARGE " " : "", pct, battMv() / 1000.0f,
             wifiState == W_JOINED ? "  " LV_SYMBOL_WIFI : "");
    lv_label_set_text(statusLbl, st);

    setBody(P_WIFI, wifiText());
    setBody(P_MOTION, String("Sensor: ") + (instance.detectedModel == DetectedModel::BMA423 ? "BMA423" :
                      instance.detectedModel == DetectedModel::BMA456H ? "BMA456" : "not found") +
                      "\nSteps: " + String((unsigned)instance.getStepCounter()) + "\nLast: " + lastMotion +
                      "\n(tilt the wrist or double-tap)");
    setBody(P_POWER, String("Battery ") + String((int)pct) + "%  " + String(battMv() / 1000.0f, 2) + " V\n" +
                     (instance.isCharging() ? "Charging" : "Not charging") + " (limit " + String(instance.getChargeCurrent()) + " mA)\n\n" +
                     selftestSummary);
}

static void wakeScreen(const char *source);

static void onTilePressed(lv_event_t *)
{
    Serial.println("EVENT touch");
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
    setBody(P_HOME, "Every part of the watch,\none page each.\n\nSwipe or tap: next page\nSide button: action\n(never hold it: 6 s = off)");
    setBody(P_SOUND, "Press the side button\nto play a tone");
    setBody(P_MIC, MIC_HINT);
    micBar = lv_bar_create(tiles[P_MIC]);
    lv_obj_set_size(micBar, 200, 20);
    lv_bar_set_range(micBar, 0, 100);
    lv_obj_align(micBar, LV_ALIGN_BOTTOM_MID, 0, -16);
    lv_obj_add_flag(micBar, LV_OBJ_FLAG_HIDDEN);
}

// ---------- events, sleep ----------
static void onDeviceEvent(const DeviceEvent &event, void *)
{
    if (event.type == POWER_EVENT && instance.getPMUEventType(event) == PMU_EVENT_KEY_CLICKED) {
        Serial.println("EVENT button");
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
    Serial.printf("EVENT wake source=%s\n", source);
}

static void sleepCheck()
{
    if (screenOff || lv_display_get_inactive_time(NULL) < IDLE_MS) return;
    screenOff = true;
    instance.decrementBrightness(0);
    // On USB the chip stays awake so the serial self-test still answers; the setup network needs the radio.
    if (instance.isUsbIn() || wifiState == W_PORTAL) return;
    Serial.println("EVENT sleep");  // no flush: on battery no computer is listening
    wifiOff();
    instance.lightSleep((WakeupSource_t)(WAKEUP_SRC_TOUCH_PANEL | WAKEUP_SRC_POWER_KEY));
    uint64_t pins = esp_sleep_get_ext1_wakeup_status();
    instance.getPoint(nullptr, nullptr, 0);  // drop the touch that woke us
    wakeScreen((pins & (1ULL << PMU_INT)) ? "button" : (pins & (1ULL << TP_INT)) ? "touch" : "unknown");
    wifiStart();
}

static void doAction()
{
    buzz();
    switch (pageNow()) {
    case P_SOUND: playTone(); break;
    case P_MIC: recordAndPlay(); break;
    case P_WIFI: if (wifiState != W_PORTAL) wifiStart(); break;
    case P_POWER: runSelfTest(); break;
    default: break;
    }
    lv_display_trigger_activity(NULL);
}

void setup()
{
    pinMode(IR_SEND, OUTPUT);
    digitalWrite(IR_SEND, LOW);  // IR emitter unused: a shop review reports heat when it is driven

    Serial.begin(115200);
    for (uint32_t t0 = millis(); !Serial && millis() - t0 < 1500;) delay(10);

    LilyGoDeviceInitOptions opts = instance.getDefaultInitOptions();
    opts.initFatfs = false;  // no USB drive: Wi-Fi settings live in NVS
    opts.initGps = false;    // not fitted on the plain T-Watch S3
    instance.begin(opts);

    instance.setChargeCurrent(CHARGE_LIMIT_MA);
    Serial.printf("WEB4 charge_limit set_ma=%u read_ma=%u\n", CHARGE_LIMIT_MA, instance.getChargeCurrent());

    instance.setHapticEffects(HAPTIC_EFFECT);
    instance.onEvent(onDeviceEvent);
    beginLvglHelper(instance);
    buildUi();
    instance.setBrightness(DEVICE_MAX_BRIGHTNESS_LEVEL);

    WiFi.persistent(false);  // the watch's own NVS namespace holds the network, nowhere else
    sntp_set_time_sync_notification_cb([](struct timeval *) { timeSynced = true; });
    wifiStart();
    refreshPages();
    lv_timer_handler();
    runSelfTest();
    refreshPages();
}

void loop()
{
    static uint32_t lastRefresh = 0;
    instance.loop();
    lv_timer_handler();
    while (Serial.available()) {
        if (Serial.read() == 't') runSelfTest();
    }
    if (buttonPressed) {
        buttonPressed = false;
        if (screenOff) wakeScreen("button");
        else doAction();
    }
    wifiLoop();
    if (millis() - lastRefresh > 1000) {
        lastRefresh = millis();
        refreshPages();
    }
    sleepCheck();
    delay(5);
}
