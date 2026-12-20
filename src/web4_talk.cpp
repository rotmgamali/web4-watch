// Live talk on the watch (design WATCH-LIVE-TALK-DESIGN-2026-12-19, PIPE.md "Target 4"): between two double presses the
// PDM microphone runs at 16 kHz mono, a task on the other core packs each 20 ms into Opus (fixed point, 24 kbit/s CBR,
// complexity 0) and the loop sends the frames on stream 1 as the phone grants credit. Walls: the microphone driver
// exists only while a talk is on (installed at start, removed at stop); sound is never written to flash, never logged,
// never sent anywhere but the bonded phone over the encrypted link; every buffer is zeroed as sent and at stop.
// Serial lines carry counts only. The pure rules are in web4_talk.h (tested on the host).
#include <Arduino.h>
#include <ESP_I2S.h>
#include <esp_heap_caps.h>
#include <esp_partition.h>
#include <opus.h>
#include <Preferences.h>
#include <esp_random.h>
#include <time.h>
#include "web4_talk.h"
#include "web4_ble.h"
#include "web4_logic.h"
#include "web4_store.h"
#include "web4_ui.h"

#ifndef GLOBAL_STACK_SIZE
#define GLOBAL_STACK_SIZE 60000  // the pinned libopus's opus_config.h
#endif

static const int16_t MIC_GAIN = 10;          // 20 dB, the maker's own figure for this microphone (LilyGoLib AudioDevice.h,
                                            // legacy path); `talk test` prints the peak and clipped counts to tune it
static const size_t PCM_N = 320;             // 20 ms at 16 kHz
// The encode task's stack (FAULTS 437). Need, from update 17's ELF: 11,648 bytes on its deepest path (silk_encode_frame_FIX
// alone 9,504: two silk_nsq_state copies, fixed locals the pseudo-stack does not take), plus the task wrapper, a ROM
// memcpy and an interrupt's frame: about 12.5 KB. 16 KB leaves about 3.8 KB; `talk_stack_min` prints what is left.
// Internal memory, never PSRAM: a flash write (NVS: Bluetooth bonds, the seen list) switches the cache off.
static const uint32_t TALK_STACK = 16384;
static const uint32_t BAR_EVERY_MS = 250, LINE_EVERY_MS = 10000, STOPPED_SHOW_MS = 10000, TEST_MS = 10000;

static I2SClass mic;
static OpusEncoder *enc;                     // PSRAM
static int16_t *pcm;                         // PSRAM, one 20 ms block
static uint8_t *ringBuf;                     // PSRAM, TALK_RING_BYTES: up to 126 s of frames (update 20: a talk holds through a gap)
static TalkRing ring;
static SemaphoreHandle_t lock;               // the ring, between the encode task and the loop
static TaskHandle_t task;
static uint32_t talkStackMin;                // the encode task's stack never used, bytes, read before it is deleted
static volatile bool running, taskDone, micOn, testMode;
static volatile uint32_t pkts, pktBytes, encErr, micShort, clipped, encUsSum, encUsMax;
static volatile int16_t peak;
static uint8_t perFrame;

static bool live;                            // a talk is on (the bar and the driver hang on this and micOn)
static TalkRules rules;
static uint32_t framesSent, lastLineMs, lastBarMs, stoppedAt, testStart;
static uint32_t talkNo, reopenAt;            // this talk's number on every OPEN (PIPE.md update 20); the last try to open again
static bool wasHolding;                      // for one serial line when a hold begins and ends
static TalkPace pace;
static TalkLog talkLog;                      // the last 8 ends, NVS web4talk/ends (no words, no sound)
static uint8_t viewPage = 0xFE, viewRow;
static char viewId[129];
static char words[100];                      // the phone's text, ASCII; cleared at stop

// Set while the microphone is on; a restart with it set (a crash) erases the core dump at the next boot, since the
// encode task's stack and libopus's locals may hold sound (talk read, should 1). Survives a panic, not a power-off.
static const uint32_t MIC_MARK = 0x4D494331;
static RTC_NOINIT_ATTR uint32_t micMark;

extern "C" char *scratch_ptr;                // libopus's pseudo-stack (NONTHREADSAFE_PSEUDOSTACK, celt.c): zeroed at stop

// ---------- the encode task (core 0) ----------
static void encodeTask(void *)
{
    uint8_t slot[TALK_SLOT], pkt[TALK_PKT_MAX];
    size_t used = 0;
    uint8_t inSlot = 0;
    while (running) {
        size_t got = mic.readBytes((char *)pcm, PCM_N * 2);  // waits for the next 20 ms (timeout 100 ms)
        if (got != PCM_N * 2) {
            micShort++;
            continue;
        }
        int32_t sq = 0;
        int16_t pk = 0;
        for (size_t i = 0; i < PCM_N; i++) {
            int32_t v = (int32_t)pcm[i] * MIC_GAIN;
            if (v > 32767 || v < -32768) {
                v = v > 0 ? 32767 : -32768;
                clipped++;
            }
            pcm[i] = (int16_t)v;
            int16_t a = v < 0 ? (int16_t)(v == -32768 ? 32767 : -v) : (int16_t)v;
            if (a > pk) pk = a;
            sq += (v / 64) * (v / 64);  // /64 keeps the sum in 32 bits; rms is scaled back below
        }
        if (pk > peak) peak = pk;
        web4Store.talk.level = (uint8_t)web4MicLevel(sqrtf((float)sq / PCM_N) * 64);
        uint32_t t0 = micros();
        int n = opus_encode(enc, pcm, PCM_N, pkt, TALK_PKT_MAX);
        uint32_t dt = micros() - t0;
        encUsSum += dt;
        if (dt > encUsMax) encUsMax = dt;
        if (n <= 0) {
            encErr++;
            continue;
        }
        pkts++;
        pktBytes += n;
        if (testMode) continue;  // the test counts and keeps nothing
        if (!web4TalkAppend(slot, used, pkt, n)) {
            encErr++;
            continue;
        }
        if (++inSlot == perFrame) {
            xSemaphoreTake(lock, portMAX_DELAY);
            ring.push(slot, used);
            xSemaphoreGive(lock);
            memset(slot, 0, sizeof(slot));
            used = 0;
            inSlot = 0;
        }
    }
    memset(slot, 0, sizeof(slot));
    memset(pkt, 0, sizeof(pkt));
    taskDone = true;
    vTaskSuspend(NULL);  // micAndEncoderOff deletes it once it is off both cores (talk read, must 2)
}

// ---------- start and stop ----------
static void micAndEncoderOff()
{
    if (running) {
        running = false;
        // the read times out in 100 ms; suspended = past its last line, so it can be deleted
        for (uint32_t t0 = millis(); task && !(taskDone && eTaskGetState(task) == eSuspended) && millis() - t0 < 1000;) delay(5);
    }
    if (task) {
        talkStackMin = uxTaskGetStackHighWaterMark(task);
        if (taskDone && eTaskGetState(task) == eSuspended) {
            vTaskDelete(task);  // its control block and stack are freed
        } else {
            Serial.println("TALK task_stuck (not deleted)");  // never deleted mid-run: it may hold the ring's lock
        }
    }
    if (micOn) mic.end();  // the driver goes: no clock, no sound data
    micOn = false;
    task = nullptr;
    if (lock) xSemaphoreTake(lock, portMAX_DELAY);
    ring.wipe();
    if (lock) xSemaphoreGive(lock);
    if (pcm) memset(pcm, 0, PCM_N * 2);
    if (enc) {
        memset(enc, 0, opus_encoder_get_size(1));
        heap_caps_free(enc);
        enc = nullptr;
    }
    if (scratch_ptr && !running) memset(scratch_ptr, 0, GLOBAL_STACK_SIZE);
    web4Store.talk.level = 0;
    micMark = 0;
}

// Microphone, encoder and task; false (everything undone) if any part fails.
static bool micAndEncoderOn(bool test)
{
    if (!lock) lock = xSemaphoreCreateMutex();
    if (!pcm) pcm = (int16_t *)heap_caps_calloc(PCM_N, 2, MALLOC_CAP_SPIRAM);
    if (!ringBuf) ringBuf = (uint8_t *)heap_caps_calloc(1, TALK_RING_BYTES, MALLOC_CAP_SPIRAM);
    int sz = opus_encoder_get_size(1);
    enc = (OpusEncoder *)heap_caps_malloc(sz, MALLOC_CAP_SPIRAM);
    if (!lock || !pcm || !ringBuf || !enc || opus_encoder_init(enc, 16000, 1, OPUS_APPLICATION_VOIP) != OPUS_OK) {
        Serial.printf("TALK fail encoder size=%d\n", sz);
        micAndEncoderOff();
        return false;
    }
    opus_encoder_ctl(enc, OPUS_SET_BITRATE(24000));
    opus_encoder_ctl(enc, OPUS_SET_VBR(0));  // fixed rate: every packet is 60 bytes
    opus_encoder_ctl(enc, OPUS_SET_COMPLEXITY(0));
    opus_encoder_ctl(enc, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
    opus_encoder_ctl(enc, OPUS_SET_DTX(0));
    opus_encoder_ctl(enc, OPUS_SET_INBAND_FEC(0));
    // the ring: up to TALK_RING_MS of sound, so a talk holds through 2 minutes out of reach (perFrame 3: 2,100 frames)
    xSemaphoreTake(lock, portMAX_DELAY);
    ring.begin(ringBuf, TALK_RING_BYTES, perFrame ? perFrame : 1);
    xSemaphoreGive(lock);
    micMark = MIC_MARK;
    // The maker's PDM set-up for this watch (LilyGoLib src/audio/AudioDevice.h, the ESP-IDF 5 path).
    mic.setPinsPdmRx(MIC_SCK, MIC_DAT);
    if (!mic.begin(I2S_MODE_PDM_RX, 16000, I2S_DATA_BIT_WIDTH_16BIT, I2S_SLOT_MODE_MONO, I2S_STD_SLOT_LEFT)) {
        Serial.println("TALK fail mic");
        micAndEncoderOff();
        return false;
    }
    mic.setTimeout(100);
    micOn = true;
    pkts = pktBytes = encErr = micShort = clipped = encUsSum = encUsMax = 0;
    peak = 0;
    testMode = test;
    running = true;
    taskDone = false;
    // Core 0, beside NimBLE's host (higher priority) and away from the screen's loop on core 1. libopus's arrays are on
    // its own pseudo-stack (malloc'd once, PSRAM by the 4 KB rule); its fixed locals are on this stack (FAULTS 437).
    task = nullptr;
    BaseType_t ok = xTaskCreatePinnedToCore(encodeTask, "talk", TALK_STACK, NULL, 3, &task, 0);
    if (ok != pdPASS) {
        running = false;
        taskDone = true;
        task = nullptr;
        Serial.println("TALK fail task");
        micAndEncoderOff();
        return false;
    }
    Serial.printf("TALK mic on encoder=%d bytes stack=internal stack_bytes=%u per_frame=%u ring=%u hold_s=%u ring_bytes=%u psram_free=%u largest_psram=%u\n",
                  sz, (unsigned)TALK_STACK, perFrame, ring.cap, (unsigned)web4TalkSeconds(ring.cap, perFrame ? perFrame : 1),
                  (unsigned)TALK_RING_BYTES, (unsigned)heap_caps_get_free_size(MALLOC_CAP_SPIRAM), (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM));
    return true;
}

static void setBar(Web4TalkMode m, const char *text)
{
    Web4TalkBar &b = web4Store.talk;
    b.mode = m;
    web4Copy(b.text, text);
    b.heard = rules.phone.heard;
    b.sent = rules.phone.sent;
    b.taken = rules.phone.taken;
    web4Touch();
}

static void heapLine(const char *what)
{
    // every caller is the loop task (the BLE frames are taken from a queue in bleLoop), so NULL is the loop's own stack
    Serial.printf("TALK %s frames=%u lost=%u held=%u held_ms=%u credit=%u pkts=%u enc_avg_us=%u enc_max_us=%u mic_short=%u enc_err=%u internal_free=%u internal_min=%u largest_internal=%u loop_stack_min=%u talk_stack_min=%u\n",
                  what, (unsigned)framesSent, (unsigned)ring.droppedTotal, (unsigned)ring.count, (unsigned)rules.heldUpTo(millis(), bleLinkHeld()),
                  (unsigned)bleTalkCredit(), (unsigned)pkts,
                  (unsigned)(pkts ? encUsSum / pkts : 0), (unsigned)encUsMax, (unsigned)micShort, (unsigned)encErr,
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL), (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL),
                  (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL), (unsigned)uxTaskGetStackHighWaterMark(NULL),
                  (unsigned)(task ? uxTaskGetStackHighWaterMark(task) : talkStackMin));
}

// One end for the record (NVS, the TALKLOG frame): cause, the phone's why, length, time held, sound not sent.
static void logEnd(TalkStop why, uint32_t now, uint32_t unsentS)
{
    TalkEnd e = {};
    e.cause = (uint8_t)why;
    e.phoneWhy = why == TALK_STOP_PHONE ? rules.phone.why : 0;
    e.seconds = web4Sat16((now - rules.startMs) / 1000);
    e.heldS = web4Sat16(rules.heldUpTo(now, bleLinkHeld()) / 1000);
    e.unsentS = web4Sat16(unsentS);
    time_t t = time(nullptr);
    e.at = t > 1700000000 ? (uint32_t)t : 0;  // the clock not set: 0, never a made-up time
    talkLog.add(e);
    Preferences p;  // the microphone and its task are already off: a flash write cannot stall the sound
    if (p.begin("web4talk", false)) {
        p.putBytes("ends", &talkLog, sizeof(talkLog));
        p.end();
    }
    Serial.printf("TALK end cause=%u phone_why=%u seconds=%u held_s=%u unsent_s=%u at=%u\n", e.cause, e.phoneWhy, e.seconds, e.heldS,
                  e.unsentS, (unsigned)e.at);
}

static void stopTalk(TalkStop why)
{
    if (!live) return;
    live = false;
    uint32_t now = millis();
    uint8_t pf = perFrame ? perFrame : 1;
    xSemaphoreTake(lock, portMAX_DELAY);
    uint32_t unsentS = web4TalkSeconds(ring.count + ring.droppedTotal, pf);  // read before the ring is zeroed
    xSemaphoreGive(lock);
    micAndEncoderOff();  // the microphone first, in every case
    int reason = web4TalkCloseReason(why);
    if (reason >= 0) bleTalkClose((uint8_t)reason);
    heapLine("frames");
    heap_caps_monitor_local_minimum_free_size_stop();
    Serial.printf("TALK stop why=%u\n", (unsigned)why);
    char line[100];
    web4TalkStopLine(why, rules, bleLinkHeld(), words, unsentS, line, sizeof(line));
    memset(words, 0, sizeof(words));
    logEnd(why, now, unsentS);
    web4HwTalkEnded();  // main.cpp: Wi-Fi may come back
    if (why == TALK_STOP_PRESSED && !unsentS) {
        setBar(WEB4_TALK_OFF, "");
        web4HwBuzz(WEB4_BUZZ_YOU);  // two short: he stopped it
    } else {
        setBar(WEB4_TALK_STOPPED, line);
        stoppedAt = millis() ? millis() : 1;  // never a time ahead of now (0 = none)
        web4HwBuzz(why == TALK_STOP_PRESSED ? WEB4_BUZZ_YOU : WEB4_BUZZ_DOWN);  // one long: it stopped by itself
    }
}

static void refuse(TalkStop why)
{
    char line[100];
    if (why == TALK_STOP_LINK) snprintf(line, sizeof(line), "Not started: phone out of reach");  // no talk to hold yet
    else web4TalkStopLine(why, rules, bleLinkHeld(), "", 0, line, sizeof(line));
    Serial.printf("TALK refused why=%u\n", (unsigned)why);
    setBar(WEB4_TALK_STOPPED, line);
    stoppedAt = millis() ? millis() : 1;  // never a time ahead of now (0 = none)
    web4HwBuzz(WEB4_BUZZ_DOWN);
}

static void startTalk()
{
    if (live || running) return;  // a `talk test` holds the microphone
    perFrame = web4TalkPerFrame(bleMtu());
    Serial.printf("TALK asked mtu=%u per_frame=%u\n", (unsigned)bleMtu(), perFrame);
    memset(&rules, 0, sizeof(rules));
    if (!bleLinkHeld()) return refuse(TALK_STOP_LINK);
    if (!perFrame) return refuse(TALK_STOP_MTU);  // v1d read, should 2: at MTU 23 not one packet fits
    if (!micAndEncoderOn(false)) return refuse(TALK_STOP_MIC);
    do talkNo = esp_random();
    while (!talkNo);
    uint8_t op[TALK_OPEN_LEN];
    if (!bleTalkOpen(op, web4TalkOpenPayload(op, sizeof(op), TALK_FORMAT_OPUS, talkNo, false, 0))) {
        micAndEncoderOff();
        return refuse(TALK_STOP_LINK);
    }
    web4HwTalkStarting();  // main.cpp: Wi-Fi off for the whole talk
    heap_caps_monitor_local_minimum_free_size_start();  // internal_min in the TALK lines is this talk's own low
    live = true;
    framesSent = 0;
    rules.begin(millis());
    pace.begin(millis());
    reopenAt = 0;
    wasHolding = false;
    lastLineMs = lastBarMs = millis();
    stoppedAt = 0;
    viewPage = 0xFE;  // VIEW goes right after the OPEN
    memset(words, 0, sizeof(words));
    setBar(WEB4_TALK_LIVE, "Listening");
    web4HwBuzz(WEB4_BUZZ_KNOW);  // one short: the microphone is on
    Serial.println("TALK start");
}

void web4HwTalk(bool start)
{
    if (testStart) {  // talk read, should 8: the press is not lost without a word
        Serial.println("TALK press_ignored (talk test running)");
        return setBar(WEB4_TALK_AMBER, "Mic test: talk after it");
    }
    if (start) startTalk();
    else stopTalk(TALK_STOP_PRESSED);
}

// ---------- what the phone says ----------
void web4OnTalk(const TalkState &t)
{
    if (!live) return;  // state 0 after a talk, or a late frame: nothing to do
    rules.onTalk(t, millis());
    web4Ascii(words, sizeof(words), t.text);
    if (t.state == TALK_PHONE_STOP) stopTalk(TALK_STOP_PHONE);  // the phone already closes the stream
}

void web4OnTalkClosed(uint8_t reason)
{
    Serial.printf("TALK closed_by_phone reason=%u\n", reason);
    if (!live) return;
    TalkStop why = web4TalkClosedWhy(reason, rules.phone.state == TALK_PHONE_STOP, framesSent, bleTalkCredit());
    if (why != TALK_GO) return stopTalk(why);
    reopenAt = millis();  // the phone lost the stream (reason 3): a gap; the sound is held and the talk opened again
}

// ---------- the loop (core 1) ----------
static void sendFrames(uint32_t now)
{
    uint8_t out[1 + TALK_SLOT];
    while (bleTalkCredit() && pace.may(now)) {
        xSemaphoreTake(lock, portMAX_DELAY);  // held across the send, so the encoder cannot drop the frame being sent
        size_t n = ring.peek(out, sizeof(out));
        bool sent = n && bleTalkSend(out, n);
        if (sent) ring.pop();
        uint32_t dropped = ring.droppedTotal;
        xSemaphoreGive(lock);
        memset(out, 0, sizeof(out));
        rules.onDropped(dropped, now);
        if (!sent) return;  // nothing waiting, or the radio is full: next loop
        framesSent++;
        pace.sent(now, perFrame);
        rules.onAccepted(now);
    }
    xSemaphoreTake(lock, portMAX_DELAY);
    uint32_t dropped = ring.droppedTotal;
    xSemaphoreGive(lock);
    rules.onDropped(dropped, now);
}

// After the link came back (or the phone lost the stream), the talk is opened again with the same number, resume 1: a new
// app goes on in the same talk; today's app starts a new talk at its door, and the held sound goes into it.
static void reopen(uint32_t now)
{
    if (bleTalkStreamOpen() || web4LinkConn() != WEB4_LINKED) return;  // the app must answer PING first: it is listening
    if (web4TalkPerFrame(bleMtu()) < perFrame) return;  // the held frames are packed for the first link's MTU: wait for it
    if (reopenAt && now - reopenAt < TALK_REOPEN_MS) return;
    reopenAt = now ? now : 1;
    uint8_t op[TALK_OPEN_LEN];
    xSemaphoreTake(lock, portMAX_DELAY);
    uint32_t heldS = web4TalkSeconds(ring.count, perFrame);
    xSemaphoreGive(lock);
    bool ok = bleTalkOpen(op, web4TalkOpenPayload(op, sizeof(op), TALK_FORMAT_OPUS, talkNo, true, heldS));
    Serial.printf("TALK reopen %s held_s=%u\n", ok ? "sent" : "not_sent", (unsigned)heldS);
    if (ok) {
        viewPage = 0xFE;  // VIEW goes again right after the OPEN
        pace.begin(now);
    }
}

void web4TalkLoop()
{
    uint32_t now = millis();
    if (testStart && now - testStart >= TEST_MS) {
        testStart = 0;
        uint32_t p = pkts, b = pktBytes, s = encUsSum, mx = encUsMax, sh = micShort, er = encErr, cl = clipped;
        int16_t pk = peak;
        micAndEncoderOff();
        setBar(WEB4_TALK_OFF, "");
        // internal_free here against the start line's: equal on a second run (the task's buffers are freed, must 2)
        Serial.printf("TALK test frames=%u bytes=%u enc_avg_us=%u enc_max_us=%u mic_short=%u enc_err=%u peak=%d clipped=%u internal_free=%u internal_min=%u largest_internal=%u loop_stack_min=%u talk_stack_min=%u\n",
                      (unsigned)p, (unsigned)b, (unsigned)(p ? s / p : 0), (unsigned)mx, (unsigned)sh, (unsigned)er, pk, (unsigned)cl,
                      (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL), (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL),
                      (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL), (unsigned)uxTaskGetStackHighWaterMark(NULL),
                      (unsigned)talkStackMin);
        heap_caps_monitor_local_minimum_free_size_stop();
    }
    if (!live) {
        if (stoppedAt && now - stoppedAt >= STOPPED_SHOW_MS) {
            stoppedAt = 0;
            setBar(WEB4_TALK_OFF, "");
        }
        return;
    }
    reopen(now);
    sendFrames(now);
    bool linkHeld = bleLinkHeld(), holding = rules.holding(now, linkHeld);
    if (holding != wasHolding) {
        wasHolding = holding;
        Serial.printf("TALK %s link=%s held=%u\n", holding ? "hold_start" : "hold_end", linkHeld ? "yes" : "no", (unsigned)ring.count);
    }
    // VIEW: what he is looking at, at the start and on every change
    uint8_t page, row;
    const char *id;
    web4UiView(page, row, id);
    if ((page != viewPage || row != viewRow || strcmp(id, viewId)) && bleSendView(page, row, id)) {
        viewPage = page;
        viewRow = row;
        web4Copy(viewId, id);
    }
    web4UiTalkLevel();
    TalkStop why = rules.check(now, linkHeld, web4Store.battery, web4Store.charging);
    if (why != TALK_GO) return stopTalk(why);
    if (now - lastBarMs >= BAR_EVERY_MS) {
        lastBarMs = now;
        char t[100];
        xSemaphoreTake(lock, portMAX_DELAY);
        uint32_t heldS = web4TalkSeconds(ring.count, perFrame);
        xSemaphoreGive(lock);
        bool amber = web4TalkBarWords(rules, now, words, linkHeld, heldS, t, sizeof(t));
        Web4TalkMode m = amber ? WEB4_TALK_AMBER : WEB4_TALK_LIVE;
        const Web4TalkBar &b = web4Store.talk;
        if (b.mode != m || strcmp(b.text, t) || b.heard != rules.phone.heard || b.sent != rules.phone.sent || b.taken != rules.phone.taken)
            setBar(m, t);
    }
    if (now - lastLineMs >= LINE_EVERY_MS) {
        lastLineMs = now;
        heapLine("frames");
    }
}

bool web4TalkLive() { return live; }

void web4TalkBoot()
{
    Preferences prefs;
    if (prefs.begin("web4talk", true)) {
        if (prefs.getBytesLength("ends") != sizeof(talkLog) || prefs.getBytes("ends", &talkLog, sizeof(talkLog)) != sizeof(talkLog))
            memset(&talkLog, 0, sizeof(talkLog));
        prefs.end();
    }
    if (talkLog.n > TALK_LOG_N) memset(&talkLog, 0, sizeof(talkLog));
    if (micMark != MIC_MARK) return;
    micMark = 0;
    const esp_partition_t *p = esp_partition_find_first(ESP_PARTITION_TYPE_DATA, ESP_PARTITION_SUBTYPE_DATA_COREDUMP, NULL);
    esp_err_t e = p ? esp_partition_erase_range(p, 0, p->size) : ESP_ERR_NOT_FOUND;
    Serial.printf("TALK boot_after_mic_on coredump_erased=%s\n", e == ESP_OK ? "yes" : "no");
}

// `talk test`: 10 s of microphone through the encoder with no link; prints counts. Nothing is sent or kept.
void web4TalkTest()
{
    if (live || running) {
        Serial.println("TALK test refused (the microphone is in use)");
        return;
    }
    perFrame = TALK_PKTS_MAX;
    unsigned before = heap_caps_get_free_size(MALLOC_CAP_INTERNAL);
    heap_caps_monitor_local_minimum_free_size_start();
    if (!micAndEncoderOn(true)) {
        heap_caps_monitor_local_minimum_free_size_stop();
        Serial.println("TALK test fail");
        return;
    }
    testStart = millis() ? millis() : 1;
    Serial.printf("TALK test start seconds=10 internal_free=%u\n", before);
    memset(&rules, 0, sizeof(rules));
    stoppedAt = 0;
    setBar(WEB4_TALK_AMBER, "Mic test, nothing sent");  // talk read, should 2: he sees the microphone is on
}

void web4TalkSelfTest()
{
    Serial.printf("SELFTEST mic %s driver=%s talk=%s test=%s\n", micOn ? "on" : "off", micOn ? "installed" : "not_installed",
                  live ? "live" : "off", testStart ? "running" : "no");
    for (uint8_t i = 0; i < talkLog.n && i < TALK_LOG_N; i++) {
        const TalkEnd &e = talkLog.e[i];
        Serial.printf("SELFTEST talk_end %u cause=%u phone_why=%u seconds=%u held_s=%u unsent_s=%u at=%u\n", i, e.cause, e.phoneWhy,
                      e.seconds, e.heldS, e.unsentS, (unsigned)e.at);
    }
}

size_t web4TalkLogFrame(uint8_t *out, size_t cap, uint16_t seq, size_t maxPayload) { return web4PipeTalkLog(out, cap, seq, talkLog, maxPayload); }
