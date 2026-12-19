// Updates over Wi-Fi with rollback (the bootloader of the maker's Arduino core has rollback built in:
// CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE). A new image boots as "pending"; it is kept only when it reaches
// healthy (screen up, Bluetooth advertising). If it restarts or hangs first, the old image boots again.
#include "web4_ota.h"
#include <HTTPClient.h>
#include <Preferences.h>
#include <WiFiClientSecure.h>
#include <esp_heap_caps.h>
#include <esp_ota_ops.h>
#include <esp_system.h>
#include <esp_timer.h>
#include <mbedtls/base64.h>
#include <mbedtls/platform.h>
#include <mbedtls/sha256.h>
#include "web4_ble.h"
#include "web4_logic.h"
#include "web4_roots.h"

#ifndef WEB4_FW_SEQ
#error "WEB4_FW_SEQ (the image's update number) must be set in platformio.ini"
#endif

static const uint32_t CHECK_EVERY_MS = 6UL * 3600 * 1000;
static const uint32_t FIRST_CHECK_MS = 30000;   // after joining, once the clock is set
static const uint64_t HEALTH_DEADLINE_US = 90ULL * 1000 * 1000;
static const size_t MANIFEST_MAX = 1024;

static String url, token, ca, lastResult = "no check yet";
static bool healthy, pendingVerify, checkNow;
static uint32_t joinedAt, lastCheck, badSeq;
static esp_timer_handle_t deadline;
static bool tlsInPsram;
static const char *blockWhy;  // set by main.cpp when an update must not start (the screen's strips failed)

// A download that stopped restarts the watch (Bluetooth comes back only that way), and so may a crash during one.
// These survive any restart but a power-on, so the watch does not try the same download again a minute later in a
// loop: the next automatic try is 6 h on; "ota check" on the serial port still tries at once. Set before Bluetooth
// goes, cleared only on a good download.
static const uint32_t HOLD_MAGIC = 0x57344F48;  // "W4OH"
RTC_NOINIT_ATTR static uint32_t holdMagic, holdSeq;
RTC_NOINIT_ATTR static char holdWhy[64];

extern bool web4LoopWdtOn;  // main.cpp: the loop task is on the task watchdog

// Keep the image ourselves, so the Arduino core does not mark it good before we know (esp32-hal-misc.c).
extern "C" bool verifyRollbackLater() { return true; }

static void load()
{
    Preferences p;
    p.begin("web4ota", true);
    url = p.getString("url", "");
    token = p.getString("token", "");
    ca = p.getString("ca", "");
    badSeq = p.getUInt("bad_seq", 0);
    p.end();
}

void otaBegin()
{
    load();
    const esp_partition_t *run = esp_ota_get_running_partition();
    esp_ota_img_states_t st;
    pendingVerify = esp_ota_get_state_partition(run, &st) == ESP_OK && st == ESP_OTA_IMG_PENDING_VERIFY;

    // If the image we last switched to is not the one running, it failed: never take that number again.
    Preferences p;
    p.begin("web4ota", false);
    uint32_t trySeq = p.getUInt("try_seq", 0);
    if (trySeq && trySeq != WEB4_FW_SEQ) {
        badSeq = trySeq;
        p.putUInt("bad_seq", badSeq);
        lastResult = "update " + String(trySeq) + " failed, rolled back";
        p.remove("try_seq");
    }
    // try_seq equal to our own number stays until otaHealthy(): if this image dies first, the old one finds it.
    p.end();
    bool held = holdMagic == HOLD_MAGIC && esp_reset_reason() != ESP_RST_POWERON;
    if (held) {
        holdWhy[sizeof(holdWhy) - 1] = 0;
        lastResult = "update " + String(holdSeq) + " stopped: " + holdWhy + "; next try in 6 h";
        lastCheck = millis() | 1;  // counts as a check just made
        Serial.printf("OTA hold seq=%u why=\"%s\" next_auto_check_h=6\n", (unsigned)holdSeq, holdWhy);
    }
    holdMagic = 0;
    Serial.printf("OTA boot seq=%u slot=%s pending_verify=%s bad_seq=%u%s\n", WEB4_FW_SEQ, run ? run->label : "?",
                  pendingVerify ? "yes" : "no", (unsigned)badSeq, trySeq && trySeq != WEB4_FW_SEQ ? " rolled_back=yes" : "");

    Serial.printf("OTA tls_in_psram=%s\n", tlsInPsram ? "yes" : "no (inside memory)");
    if (pendingVerify) {
        // A new image that hangs before it is healthy gives the watch back to the old one.
        esp_timer_create_args_t a = {};
        a.callback = [](void *) {
            if (!healthy) esp_ota_mark_app_invalid_rollback_and_reboot();
        };
        a.name = "ota_health";
        if (esp_timer_create(&a, &deadline) == ESP_OK) esp_timer_start_once(deadline, HEALTH_DEADLINE_US);
    }
}

void otaHealthy()
{
    if (healthy) return;
    healthy = true;
    Preferences p;
    p.begin("web4ota", false);
    p.remove("try_seq");  // only now: a new image that never gets here leaves it for the old one to mark bad
    p.end();
    if (pendingVerify) {
        esp_ota_mark_app_valid_cancel_rollback();
        if (deadline) esp_timer_stop(deadline);
        Serial.printf("OTA healthy seq=%u kept=yes\n", WEB4_FW_SEQ);
    } else {
        Serial.printf("OTA healthy seq=%u\n", WEB4_FW_SEQ);
    }
}

static void attach(WiFiClientSecure &c)
{
    c.setCACert(ca.length() ? ca.c_str() : WEB4_ROOT_CAS);  // a saved certificate (tonight's Mac) or the public ISRG roots
    c.setHandshakeTimeout(10);  // seconds; the framework's default is 120, and this runs on the screen's loop
}

static int get(HTTPClient &http, WiFiClientSecure &c, const String &u)
{
    attach(c);
    http.setConnectTimeout(8000);
    http.setTimeout(15000);
    if (!http.begin(c, u)) return -1;
    if (token.length()) http.addHeader("Authorization", "Bearer " + token);
    return http.GET();
}

// A connection's failure carries mbedTLS's own words (lastError: the error text, never a secret).
static void fail(const String &why, WiFiClientSecure *c = nullptr)
{
    lastResult = "failed: " + why;
    char tls[100] = "";
    int err = c ? c->lastError(tls, sizeof(tls)) : 0;
    Serial.printf("OTA fail %s tls_err=%d tls=\"%s\" heap_internal=%u largest_internal=%u\n", why.c_str(), err, tls,
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL), (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL));
}

struct Mem {
    uint32_t freeInt, bigInt, freePs, bigPs;
};
static Mem mem(const char *step)
{
    Mem m = {(uint32_t)heap_caps_get_free_size(MALLOC_CAP_INTERNAL), (uint32_t)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
             (uint32_t)heap_caps_get_free_size(MALLOC_CAP_SPIRAM), (uint32_t)heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM)};
    // stack_free_min: the least free stack the task doing the download (the loop task) has ever had, in bytes.
    Serial.printf("OTA mem step=%s heap_internal=%u largest_internal=%u internal_min=%u psram_free=%u largest_psram=%u stack_free_min=%u\n", step,
                  (unsigned)m.freeInt, (unsigned)m.bigInt, (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL), (unsigned)m.freePs,
                  (unsigned)m.bigPs, (unsigned)uxTaskGetStackHighWaterMark(NULL));
    return m;
}

// After Bluetooth is down, every way out restarts: it comes back only that way. The reason survives the restart.
static void hold(uint32_t seq, const char *why)
{
    holdSeq = seq;
    strlcpy(holdWhy, why, sizeof(holdWhy));
    holdMagic = HOLD_MAGIC;
}
[[noreturn]] static void restartAfter(uint32_t seq, const char *why)
{
    if (why) {
        hold(seq, why);
        Serial.printf("OTA restart seq=%u why=\"%s\" (Bluetooth comes back with the restart)\n", (unsigned)seq, why);
    } else {
        holdMagic = 0;
    }
    delay(500);
    esp_restart();
    for (;;) {}
}

// mbedTLS's two 16 KB record buffers and its handshake live in PSRAM, set once in the first lines of setup() and
// never changed: the secure connection then leaves the inside memory to Bluetooth, Wi-Fi and the screen (the framework
// fixes the record size, so the buffers cannot be made smaller, only moved). Inside memory is only the fallback.
static void *psramCalloc(size_t n, size_t size)
{
    void *p = heap_caps_calloc(n, size, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    return p ? p : heap_caps_calloc(n, size, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
}

void otaTlsToPsram()
{
    tlsInPsram = mbedtls_platform_set_calloc_free(psramCalloc, heap_caps_free) == 0 && heap_caps_get_total_size(MALLOC_CAP_SPIRAM) > 0;
}

void otaBlock(const char *why) { blockWhy = why; }

static void check()
{
    lastCheck = millis();
    Serial.printf("OTA check tls_in_psram=%s loop_stack=%u\n", tlsInPsram ? "yes" : "no", (unsigned)getArduinoLoopTaskStackSize());
    Mem m0 = mem("check");
    char body[MANIFEST_MAX + 1];
    {
        // The manifest's connection is closed in full (no keep-alive, socket and mbedTLS freed) before the image's:
        // one secure connection at a time.
        WiFiClientSecure c;
        HTTPClient http;
        http.setReuse(false);
        int code = get(http, c, url);
        int len = http.getSize();
        String s;
        if (code == 200 && len > 0 && len <= (int)MANIFEST_MAX) s = http.getString();
        http.end();
        if (!s.length()) {
            fail("manifest code=" + String(code) + " len=" + String(len), &c);
            c.stop();
            return;
        }
        c.stop();
        strlcpy(body, s.c_str(), sizeof(body));
    }
    Mem m1 = mem("manifest_closed");
    // A leak across the two connections shows here: what the manifest's connection did not give back.
    Serial.printf("OTA leak_check internal_kept=%d psram_kept=%d\n", (int)m0.freeInt - (int)m1.freeInt, (int)m0.freePs - (int)m1.freePs);
    uint32_t seq = 0, size = 0;
    char ver[32] = "", shaHex[65] = "", img[256] = "";
    uint8_t want[32];
    const esp_partition_t *slot = esp_ota_get_next_update_partition(nullptr);
    if (!web4JsonUint(body, "seq", seq) || !web4JsonUint(body, "size", size) || !web4JsonStr(body, "sha256", shaHex, sizeof(shaHex)) ||
        !web4HexSha(shaHex, want) || !web4JsonStr(body, "url", img, sizeof(img)) || !slot)
        return fail("manifest unreadable");
    web4JsonStr(body, "version", ver, sizeof(ver));
    if (!web4UpdateWanted(seq, WEB4_FW_SEQ, badSeq, size, slot->size, img)) {
        lastResult = "up to date (offered " + String(seq) + ")";
        Serial.printf("OTA none offered_seq=%u running_seq=%u bad_seq=%u size=%u\n", (unsigned)seq, WEB4_FW_SEQ, (unsigned)badSeq, (unsigned)size);
        return;
    }

    // Never start a download that cannot finish: first with Bluetooth still up (nothing lost if it says no)...
    const char *why = blockWhy ? blockWhy : web4OtaNoRoom(m1.freeInt, m1.bigInt, m1.freePs, m1.bigPs, tlsInPsram);
    if (why) {
        lastResult = "update " + String(seq) + " not tried: " + why;
        Serial.printf("OTA not_tried seq=%u why=\"%s\"\n", (unsigned)seq, why);
        return;
    }
    Serial.printf("OTA download seq=%u version=%s size=%u slot=%s\n", (unsigned)seq, ver, (unsigned)size, slot->label);
    // ...then Bluetooth and ANCS go for the length of the download, and the watch restarts after it, good or not.
    hold(seq, "the watch restarted during the download");
    bool freed = bleQuiet();
    Mem m2 = mem(freed ? "bluetooth_released" : "bluetooth_closed");
    if ((why = web4OtaNoRoom(m2.freeInt, m2.bigInt, m2.freePs, m2.bigPs, tlsInPsram))) {
        web4OnUpdating("Update not started\nThe watch keeps its version");
        restartAfter(seq, why);
    }
    WiFiClientSecure c;
    HTTPClient http;
    http.setReuse(false);
    int code = get(http, c, img);
    mem("image_open");
    if (code != 200 || http.getSize() != (int)size) {
        String w = "image code=" + String(code) + " len=" + String(http.getSize());
        http.end();
        fail(w, &c);
        c.stop();
        web4OnUpdating("Update stopped\nThe watch keeps its version");
        restartAfter(seq, w.c_str());
    }
    // Sequential writes: each sector is erased as the download reaches it, never the whole 3 MB slot up front
    // (that erase holds the loop for seconds: the likely mid-download restart, the task watchdog). The size was
    // checked against the slot by web4UpdateWanted; got == size is checked at the end.
    esp_ota_handle_t h;
    if (esp_ota_begin(slot, OTA_WITH_SEQUENTIAL_WRITES, &h) != ESP_OK) {
        http.end();
        c.stop();
        fail("ota_begin");
        restartAfter(seq, "ota_begin");
    }
    web4OnUpdating("Updating, keep on charger\n0%");  // only now: no paint while the image's handshake ran
    mbedtls_sha256_context sha;
    mbedtls_sha256_init(&sha);
    mbedtls_sha256_starts(&sha, 0);
    auto *s = http.getStreamPtr();
    static uint8_t buf[4096];
    uint32_t got = 0, lastData = millis();
    int shown = 0, quarter = 0;
    bool ok = true;
    while (got < size) {
        size_t avail = s->available();
        if (!avail) {
            if (!http.connected() || millis() - lastData > 20000) {
                ok = false;
                break;
            }
            delay(5);
            continue;
        }
        int n = s->readBytes(buf, min(avail, min(sizeof(buf), (size_t)(size - got))));
        if (n <= 0) continue;
        lastData = millis();
        mbedtls_sha256_update(&sha, buf, n);
        if (esp_ota_write(h, buf, n) != ESP_OK) {
            ok = false;
            break;
        }
        got += n;
        delay(1);  // the idle task and the watchdog get their turn on every piece
        int pct = (int)((uint64_t)got * 100 / size);
        if (pct / 10 != shown / 10) {
            shown = pct;
            web4OnUpdating("Updating, keep on charger\n" + String(pct) + "%");
            if (pct / 25 > quarter) {
                quarter = pct / 25;
                mem("download");
            }
        }
    }
    http.end();
    c.stop();
    mem("image_closed");
    uint8_t have[32];
    mbedtls_sha256_finish(&sha, have);
    mbedtls_sha256_free(&sha);
    if (!ok || got != size) {
        esp_ota_abort(h);
        web4OnUpdating("Update stopped\nThe watch keeps its version");
        String w = "download got=" + String(got) + " of " + String(size);
        fail(w, &c);
        restartAfter(seq, w.c_str());
    }
    if (memcmp(have, want, 32) != 0) {  // checked before the slot is switched
        esp_ota_abort(h);
        web4OnUpdating("Update refused\n(checksum did not match)");
        fail("sha256 mismatch");
        restartAfter(seq, "sha256 mismatch");
    }
    if (esp_ota_end(h) != ESP_OK || esp_ota_set_boot_partition(slot) != ESP_OK) {
        web4OnUpdating("Update refused\n(image not valid)");
        fail("image not valid");
        restartAfter(seq, "image not valid");
    }
    Preferences p;
    p.begin("web4ota", false);
    p.putUInt("try_seq", seq);
    p.end();
    Serial.printf("OTA switch seq=%u sha256=ok slot=%s stack_free_min=%u restarting\n", (unsigned)seq, slot->label,
                  (unsigned)uxTaskGetStackHighWaterMark(NULL));
    web4OnUpdating("Update checked\nRestarting...");
    restartAfter(seq, nullptr);
}

void otaLoop(bool wifiJoined, bool onCharger)
{
    if (!wifiJoined) {
        joinedAt = 0;
        return;
    }
    if (!joinedAt) joinedAt = millis();
    bool due = checkNow || (millis() - joinedAt > FIRST_CHECK_MS && (!lastCheck || millis() - lastCheck > CHECK_EVERY_MS));
    if (!due) return;
    if (!healthy || !url.length() || !onCharger || time(nullptr) < 1700000000) {  // TLS needs the clock set
        if (checkNow) Serial.printf("OTA wait healthy=%d url=%s charger=%d clock=%d\n", healthy, url.length() ? "set" : "none", onCharger,
                                    time(nullptr) >= 1700000000);
        checkNow = false;
        if (!lastCheck) lastCheck = millis() - CHECK_EVERY_MS + 60000;  // try again in a minute
        return;
    }
    checkNow = false;
    // The download runs inside this one pass for minutes: the loop's watchdog (main.cpp) is off for it; the
    // connection's own timeouts bound it, and a stuck download already restarts under the hold.
    if (web4LoopWdtOn) disableLoopWDT();
    check();
    if (web4LoopWdtOn) enableLoopWDT();
}

void otaCommand(const String &args)
{
    String a = args;
    a.trim();
    int sp = a.indexOf(' ');
    String cmd = sp < 0 ? a : a.substring(0, sp), val = sp < 0 ? "" : a.substring(sp + 1);
    val.trim();
    Preferences p;
    if (cmd == "url" || cmd == "token" || cmd == "ca") {
        if (cmd == "url" && val != "-" && !val.startsWith("https://")) {
            Serial.println("OTA set refused (the address must start with https://)");
            return;
        }
        String store = val;
        if (cmd == "ca" && val != "-") {
            size_t n = 0;
            static unsigned char pem[3072];
            if (mbedtls_base64_decode(pem, sizeof(pem) - 1, &n, (const unsigned char *)val.c_str(), val.length()) != 0 ||
                !strstr((char *)pem, "-----BEGIN CERTIFICATE-----")) {
                Serial.println("OTA set refused (ca must be the base64 of one PEM certificate)");
                return;
            }
            pem[n] = 0;
            store = (char *)pem;
        }
        p.begin("web4ota", false);
        if (val == "-") p.remove(cmd.c_str());
        else p.putString(cmd.c_str(), store);
        p.end();
        load();
        Serial.printf("OTA set %s %s len=%u\n", cmd.c_str(), val == "-" ? "cleared" : "saved", (unsigned)(val == "-" ? 0 : store.length()));  // never the value
    } else if (cmd == "check") {
        checkNow = true;
        Serial.println("OTA check requested");
    } else {
        otaSelfTest();
    }
}

String otaText()
{
    return String("Version " WEB4_FW_VERSION " (") + WEB4_FW_SEQ + ")\nUpdates: " + (url.length() ? lastResult : "no address set");
}

void otaSelfTest()
{
    const esp_partition_t *run = esp_ota_get_running_partition(), *next = esp_ota_get_next_update_partition(nullptr);
    // The address is not a secret but is shown only as set or not; the token and certificate only by length.
    Serial.printf("SELFTEST ota %s seq=%u slot=%s next=%s next_size=%u url=%s token_len=%u ca_len=%u bad_seq=%u healthy=%s last=\"%s\"\n",
                  run && next ? "ok" : "fail", WEB4_FW_SEQ, run ? run->label : "?", next ? next->label : "?", next ? (unsigned)next->size : 0,
                  url.length() ? "set" : "none", (unsigned)token.length(), (unsigned)ca.length(), (unsigned)badSeq, healthy ? "yes" : "no",
                  lastResult.c_str());
}
