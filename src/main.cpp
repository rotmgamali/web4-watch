// Web4 watch firmware v1b ("screens") for the LILYGO T-Watch S3.
// The watch's own screens (web4_ui.cpp) on made-up data (web4_fake.cpp): every screen can be seen and
// pressed. It does not talk to anything: no Wi-Fi, no Bluetooth, no microphone. v1a brings the link.
#include <LilyGoLib.h>
#include <LV_Helper.h>
#include <time.h>
#include "web4_art.h"
#include "web4_logic.h"
#include "web4_store.h"
#include "web4_ui.h"

#ifndef WEB4_GIT_SHA
#define WEB4_GIT_SHA "unknown"
#endif

static const uint16_t CHARGE_LIMIT_MA = 125;  // maker: under 130 mA or the 470 mAh cell can be damaged
static const uint32_t SCREEN_IDLE_MS = 15000;  // untouched this long: the screen goes dark (a raise of the wrist brings it back)
static const uint32_t SLEEP_IDLE_MS = 60000;   // untouched this long, on battery: light sleep (only the button or a touch wakes it)
static const uint8_t HAPTIC_SHORT = 14;        // DRV2605 library 1: "Strong Buzz 100%"
static const uint8_t HAPTIC_LONG = 15;         // "750 ms Alert 100%"
static const uint32_t WAKE_IGNORE_MS = 150;    // a button click this soon after a wake is the wake itself

static volatile bool buttonClicked = false;
static volatile bool tilted = false;
static bool screenOff = false, wakeClick = false;
static uint32_t wakeMs = 0, secondBuzzAt = 0;
static Web4PressDetector press;

void web4HwLog(const char *line) { Serial.println(line); }

static void wakeScreen(const char *source)
{
    screenOff = false;
    wakeMs = millis();
    lv_display_trigger_activity(NULL);
    lv_indev_t *touch = lv_indev_get_next(NULL);
    if (touch) lv_indev_wait_release(touch);  // the tap that woke the screen presses nothing
    instance.incrementalBrightness(255);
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

static void onDeviceEvent(const DeviceEvent &event, void *)
{
    if (event.type == POWER_EVENT && instance.getPMUEventType(event) == PMU_EVENT_KEY_CLICKED) {
        buttonClicked = true;
    } else if (event.type == SENSOR_EVENT && instance.getSensorEventType(event) == SENSOR_TILT_DETECTED) {
        tilted = true;  // the accelerometer's tilt: the nearest it has to a raise of the wrist
    }
}

// The device half of the store: clock and battery.
static void deviceToStore()
{
    static int lastMinute = -2, lastPct = -2;
    static bool lastCharging = false;
    time_t now = time(nullptr);
    struct tm tm;
    gmtime_r(&now, &tm);  // shortcut: shows UTC; the zone comes with v1a's link (the OS knows his zone)
    int minute = tm.tm_year + 1900 >= 2025 ? tm.tm_hour * 60 + tm.tm_min : -1;
    int pct = (int)instance.getBatteryPercent();
    bool charging = instance.isCharging();
    if (minute == lastMinute && pct == lastPct && charging == lastCharging) return;
    lastMinute = minute;
    lastPct = pct;
    lastCharging = charging;
    if (minute < 0) {
        web4Copy(web4Store.clock, "--:--");
        web4Copy(web4Store.date, "Clock not set");
    } else {
        static const char *DAYS[] = {"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"};
        static const char *MONTHS[] = {"January", "February", "March", "April", "May", "June", "July",
                                       "August", "September", "October", "November", "December"};
        snprintf(web4Store.clock, sizeof(web4Store.clock), "%d:%02d", tm.tm_hour, tm.tm_min);
        snprintf(web4Store.date, sizeof(web4Store.date), "%s %d %s UTC", DAYS[tm.tm_wday], tm.tm_mday, MONTHS[tm.tm_mon]);
    }
    web4Store.battery = pct >= 0 && pct <= 100 ? pct : -1;
    web4Store.charging = charging;
    web4Touch();
}

static void sleepCheck()
{
    uint32_t idle = lv_display_get_inactive_time(NULL);
    if (web4UiCurrent() == WEB4_SCR_LISTEN) {  // never sleep while he is speaking
        lv_display_trigger_activity(NULL);
        return;
    }
    if (!screenOff && idle >= SCREEN_IDLE_MS) {
        screenOff = true;
        instance.decrementBrightness(0);
        Serial.println("EVENT screen_off");
    }
    // On USB the chip stays awake so the serial log still answers and a rescue never needs the buttons.
    if (!screenOff || idle < SLEEP_IDLE_MS || instance.isUsbIn()) return;
    Serial.println("EVENT sleep");  // no flush: on battery no computer is listening
    instance.lightSleep((WakeupSource_t)(WAKEUP_SRC_TOUCH_PANEL | WAKEUP_SRC_POWER_KEY));
    uint64_t pins = esp_sleep_get_ext1_wakeup_status();
    instance.getPoint(nullptr, nullptr, 0);  // drop the touch that woke us
    bool byButton = pins & (1ULL << PMU_INT);
    wakeScreen(byButton ? "button" : (pins & (1ULL << TP_INT)) ? "touch" : "unknown");
    if (byButton) {  // the waking press is the first click: a second one now starts listening
        press.click(millis());
        wakeClick = true;
    }
}

static void buttonLoop()
{
    uint32_t now = millis();
    if (buttonClicked) {
        buttonClicked = false;
        Serial.println("EVENT button");
        if (now - wakeMs < WAKE_IGNORE_MS) {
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

static void selfTest()
{
    uint32_t probe = instance.getDeviceProbe();
    Serial.printf("SELFTEST pmu %s vbat_mv=%u pct=%d charging=%s usb=%s\n", (probe & HW_PMU_ONLINE) ? "ok" : "fail",
                  (unsigned)instance.getBattVoltage(), (int)instance.getBatteryPercent(), instance.isCharging() ? "yes" : "no",
                  instance.isUsbIn() ? "yes" : "no");
    uint16_t ma = instance.getChargeCurrent();
    Serial.printf("SELFTEST charge_limit %s set_ma=%u read_ma=%u\n", (ma > 0 && ma <= CHARGE_LIMIT_MA) ? "ok" : "fail", CHARGE_LIMIT_MA, ma);
    Serial.printf("SELFTEST touch %s\n", instance.hasTouch() ? "ok" : "fail");
    Serial.printf("SELFTEST haptic %s\n", (probe & HW_DRV_ONLINE) ? "ok" : "fail");
    const char *model = instance.detectedModel == DetectedModel::BMA423 ? "BMA423" : instance.detectedModel == DetectedModel::BMA456H ? "BMA456" : "none";
    Serial.printf("SELFTEST accel %s model=%s\n", (probe & HW_BMA_ONLINE) ? "ok" : "fail", model);
    Serial.printf("SELFTEST rtc %s\n", (probe & HW_RTC_ONLINE) ? "ok" : "fail");
    Serial.printf("SELFTEST psram %s free=%u\n", ESP.getPsramSize() ? "ok" : "fail", ESP.getFreePsram());
    Serial.printf("SELFTEST app size=%u\n", ESP.getSketchSize());
    // card art at (8,230) is the plain page colour #16161F: proves the PNG decode and the dither on this chip
    const lv_image_dsc_t *art = web4Art(WEB4_ART_CARD);
    uint16_t px = art ? ((const uint16_t *)art->data)[230 * 240 + 8] : 0;
    Serial.printf("SELFTEST art %s px=%04x want=%04x\n", px == web4To565(8, 230, 0x16, 0x16, 0x1F) ? "ok" : "fail", px,
                  web4To565(8, 230, 0x16, 0x16, 0x1F));
    Serial.printf("SELFTEST done fw=%s build=%s mic=off radio=off\n", WEB4_FW_VERSION, WEB4_GIT_SHA);
}

void setup()
{
    pinMode(IR_SEND, OUTPUT);
    digitalWrite(IR_SEND, LOW);  // IR emitter unused: a shop review reports heat when it is driven

    // begin() first: it sets the 125 mA charge limit before anything waits (v0 read, should 4)
    LilyGoDeviceInitOptions opts = instance.getDefaultInitOptions();
    opts.initFatfs = false;
    opts.initGps = false;
    instance.begin(opts);
    instance.setChargeCurrent(CHARGE_LIMIT_MA);

    Serial.begin(115200);
    for (uint32_t t0 = millis(); !Serial && millis() - t0 < 1500;) delay(10);
    Serial.printf("WEB4 charge_limit set_ma=%u read_ma=%u\n", CHARGE_LIMIT_MA, instance.getChargeCurrent());

    instance.setHapticEffects(HAPTIC_SHORT);
    instance.onEvent(onDeviceEvent);
    beginLvglHelper(instance);
    web4BackendBegin();
    deviceToStore();
    web4UiBegin();
    instance.setBrightness(DEVICE_MAX_BRIGHTNESS_LEVEL);
    lv_timer_handler();
    selfTest();
}

void loop()
{
    static uint32_t lastDevice = 0;
    instance.loop();
    while (Serial.available()) {
        if (Serial.read() == 't') selfTest();
    }
    buttonLoop();
    if (millis() - lastDevice > 1000) {
        lastDevice = millis();
        deviceToStore();
    }
    web4BackendLoop(millis());
    web4UiLoop();
    lv_timer_handler();
    sleepCheck();
    delay(5);
}
