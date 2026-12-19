// Updates over Wi-Fi with rollback (the bootloader of the maker's Arduino core has rollback built in:
// CONFIG_BOOTLOADER_APP_ROLLBACK_ENABLE). A new image boots as "pending"; it is kept only when it reaches
// healthy (screen up, Bluetooth advertising). If it restarts or hangs first, the old image boots again.
#include "web4_ota.h"
#include <HTTPClient.h>
#include <Preferences.h>
#include <WiFiClientSecure.h>
#include <esp_ota_ops.h>
#include <esp_timer.h>
#include <mbedtls/base64.h>
#include <mbedtls/sha256.h>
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
    Serial.printf("OTA boot seq=%u slot=%s pending_verify=%s bad_seq=%u%s\n", WEB4_FW_SEQ, run ? run->label : "?",
                  pendingVerify ? "yes" : "no", (unsigned)badSeq, trySeq && trySeq != WEB4_FW_SEQ ? " rolled_back=yes" : "");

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

static void fail(const String &why)
{
    lastResult = "failed: " + why;
    Serial.printf("OTA fail %s heap_internal=%u\n", why.c_str(), (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
}

static void check()
{
    lastCheck = millis();
    Serial.printf("OTA check heap_internal=%u\n", (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
    char body[MANIFEST_MAX + 1];
    {
        WiFiClientSecure c;
        HTTPClient http;
        int code = get(http, c, url);
        int len = http.getSize();
        if (code != 200 || len <= 0 || len > (int)MANIFEST_MAX) {
            http.end();
            return fail("manifest code=" + String(code) + " len=" + String(len));
        }
        String s = http.getString();
        http.end();
        strlcpy(body, s.c_str(), sizeof(body));
    }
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

    Serial.printf("OTA download seq=%u version=%s size=%u slot=%s\n", (unsigned)seq, ver, (unsigned)size, slot->label);
    web4OnUpdating("Updating, keep on charger\n0%");
    WiFiClientSecure c;
    HTTPClient http;
    int code = get(http, c, img);
    if (code != 200 || http.getSize() != (int)size) {
        http.end();
        return fail("image code=" + String(code) + " len=" + String(http.getSize()));
    }
    esp_ota_handle_t h;
    if (esp_ota_begin(slot, size, &h) != ESP_OK) {
        http.end();
        return fail("ota_begin");
    }
    mbedtls_sha256_context sha;
    mbedtls_sha256_init(&sha);
    mbedtls_sha256_starts(&sha, 0);
    auto *s = http.getStreamPtr();
    static uint8_t buf[4096];
    uint32_t got = 0, lastData = millis();
    int shown = 0;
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
        int pct = (int)((uint64_t)got * 100 / size);
        if (pct / 10 != shown / 10) {
            shown = pct;
            web4OnUpdating("Updating, keep on charger\n" + String(pct) + "%");
        }
    }
    http.end();
    uint8_t have[32];
    mbedtls_sha256_finish(&sha, have);
    mbedtls_sha256_free(&sha);
    if (!ok || got != size) {
        esp_ota_abort(h);
        web4OnUpdating("Update stopped\nThe watch keeps its version");
        return fail("download got=" + String(got) + " of " + String(size));
    }
    if (memcmp(have, want, 32) != 0) {  // checked before the slot is switched
        esp_ota_abort(h);
        web4OnUpdating("Update refused\n(checksum did not match)");
        return fail("sha256 mismatch");
    }
    if (esp_ota_end(h) != ESP_OK || esp_ota_set_boot_partition(slot) != ESP_OK) {
        web4OnUpdating("Update refused\n(image not valid)");
        return fail("image not valid");
    }
    Preferences p;
    p.begin("web4ota", false);
    p.putUInt("try_seq", seq);
    p.end();
    Serial.printf("OTA switch seq=%u sha256=ok slot=%s restarting\n", (unsigned)seq, slot->label);
    web4OnUpdating("Update checked\nRestarting...");
    delay(500);
    esp_restart();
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
    check();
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
