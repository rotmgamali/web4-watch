// Bluetooth for the watch. The radio's callbacks run in NimBLE's own task: they only copy bytes into queues
// and set flags; everything else (replies, discovery, the screen) runs in loop() through bleLoop().
#include "web4_ble.h"
#include <NimBLEDevice.h>
#include <NimBLEHIDDevice.h>
#include <Preferences.h>
#include <esp_heap_caps.h>
#include <esp_random.h>
#include <freertos/idf_additions.h>  // xQueueCreateWithCaps
#include "nimble/nimble/host/include/host/ble_store.h"
#include "web4_ancs.h"
#include "web4_batt.h"
#include "web4_key.h"
#include "web4_pipe.h"
#include "web4_logic.h"
#include "web4_talk.h"

// PIPE.md, the contract with the Web4 Relay app.
static const char *PIPE_SVC = "4B4B4ECA-8488-452D-B702-5F123379ECD9";
static const char *PIPE_DOWN = "D6F8A73D-885D-48D1-843E-3939D11F4C22";
static const char *PIPE_UP = "2069F8C6-B949-4B37-9DB3-5108D394A0D1";
// Apple's ANCS specification.
static const char *ANCS_SVC = "7905F431-B5CE-4E99-A40F-4B1E122D00D0";
static const char *ANCS_NS = "9FBF120D-6301-42D9-8C58-25E699A21DBD";
static const char *ANCS_CP = "69D1D8F3-45E1-49A8-9821-9BBDFDAAD9D9";
static const char *ANCS_DS = "22EAC6E9-24D6-4BB5-BE44-B36ACE7C7BFB";
static const uint8_t ANCS_SVC_LE[16] = {0xD0, 0x00, 0x2D, 0x12, 0x1E, 0x4B, 0x0F, 0xA4, 0x99, 0x4E, 0xCE, 0xB5, 0x31, 0xF4, 0x05, 0x79};

// Apple QA1931: exact advertising intervals (0.625 ms units) and connection parameters (1.25 ms, timeout 10 ms).
static const uint16_t ADV_FAST = 32, ADV_SLOW = 1636;  // 20 ms, 1022.5 ms
static const uint32_t ADV_FAST_MS = 30000;
static const uint16_t IDLE_MIN = 240, IDLE_MAX = 252, IDLE_LAT = 4, IDLE_TO = 600;  // 300-315 ms, 6 s
static const uint16_t BUSY_MIN = 12, BUSY_MAX = 24, BUSY_LAT = 0, BUSY_TO = 200;    // 15-30 ms, 2 s
static const uint16_t BUSY_TO_6S = 600;  // the pen's ruling 3: if the 2 s timeout is refused, ask again with 6 s
static const uint32_t BUSY_HOLD_MS = 10000;
static const uint8_t TALK_STREAM = 1;    // live talk's stream (PIPE.md "Target 4"); stream 0 stays the test echo
static const uint32_t PAIR_WAIT_MS = 30000;   // the Bluetooth pairing protocol's own 30 s limit (NimBLE enforces it): a longer wait cannot help
static const uint32_t ANCS_REPLY_MS = 3000;
static const uint16_t TITLE_MAX = 32, MSG_MAX = 100;
static const bool PIPE_TEST_ECHO = true;      // v1a: DATA is echoed (no TLS relay yet; build piece 4 replaces this)
static const uint32_t AUTH_WAIT_MS = 40000;   // a link not authenticated by then is dropped: one slot, never held by a stranger
static const uint32_t PING_EVERY_MS = 15000;  // the watch asks the Web4 Relay app; a PONG says it answers
static const uint32_t APP_GONE_MS = 40000;

struct Chunk {
    uint16_t len;
    uint8_t b[251];
    uint32_t at;  // when the radio gave it (the pipe only): HID counts the time it waited here
};
static QueueHandle_t rxQ, nsQ, dsQ;

static NimBLEServer *server;
static NimBLECharacteristic *upChr;
static volatile uint16_t conn = BLE_HS_CONN_HANDLE_NONE;
static volatile uint16_t mtu = 23;
static volatile bool encrypted, upReady, restartAdv = true, authDone, authOk, authBonded, authJustWorks, authPaired, authPressed, pairPending;
static volatile uint32_t pairPin;
static volatile uint16_t pairConn, authConn;
// v1d read, must 1: the link a pairing ran on (NimBLE asked for a passkey or a yes/no), and the link his press
// confirmed. A bond made on a link is kept only if his press confirmed that same link.
static volatile uint16_t pairedOn = BLE_HS_CONN_HANDLE_NONE, confirmedOn = BLE_HS_CONN_HANDLE_NONE;
static uint32_t rxDropped;  // counted from both tasks; a lost count is harmless
static NimBLEAddress authAddr;
static volatile uint32_t connAt;
static uint32_t pairAt, fastUntil, busyUntil, pingAt, pongAt, advHoldUntil, busyAskedAt;
static uint16_t busyTo = BUSY_TO;
static bool talkStreamOpen, mtuAsked;
static uint8_t authFails;
static uint16_t pingSeq;
static bool fastAdv, busy, bleUp, bleOffForUpdate;

static PipeCredits credits[PIPE_STREAMS];
static uint16_t txSeq[PIPE_STREAMS];
static uint32_t rxFrames, txFrames, badFrames, noCredit;
static uint16_t burstLeft, burstSeq;
static uint32_t burstStart, burstBytes;

static NimBLERemoteCharacteristic *ancsCp;
static bool ancsWanted, ancsOn;
static const char *ancsState = "waiting for a paired phone";
static const uint8_t ANCS_FETCH_MAX = 16;  // new notifications waiting for their text
static uint32_t ancsQueue[ANCS_FETCH_MAX];
static uint8_t ancsBuzzQ[ANCS_FETCH_MAX], ancsBuzz;
static volatile uint32_t ancsDropped;  // ANCS only (rxDropped is the pipe's): every lost event or reply piece
static uint8_t ancsHead, ancsCount;
static uint32_t ancsUid, ancsAt;
static bool ancsBusy;
static AncsReply ancsReply;
static volatile bool ancsTaskRunning;
static volatile bool mtuChanged;
static uint32_t notifyFailGen = ~0u;  // the link whose notify failure was logged: once per link
static volatile uint32_t linkGen;  // +1 each time the link is reset: a late ANCS start for an old link is dropped

// update 21: the watch as the phone's keyboard, consumer keys and relative mouse (HID over GATT, PIPE.md "Update 21").
// Report map: ID 1 keyboard (a modifier byte, a reserved byte, 6 keys; 5 LEDs out), ID 2 one 16-bit consumer usage,
// ID 3 mouse (3 buttons, X and Y 16-bit relative, an 8-bit wheel).
static const uint8_t HID_MAP[] = {
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x85, HID_RID_KBD,
    0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x08, 0x81, 0x01,
    0x95, 0x05, 0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02,
    0x95, 0x01, 0x75, 0x03, 0x91, 0x01,
    0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00,
    0xC0,
    0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01, 0x85, HID_RID_CONS,
    0x15, 0x00, 0x26, 0xFF, 0x03, 0x19, 0x00, 0x2A, 0xFF, 0x03, 0x75, 0x10, 0x95, 0x01, 0x81, 0x00,
    0xC0,
    0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, HID_RID_MOUSE, 0x09, 0x01, 0xA1, 0x00,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01, 0x95, 0x03, 0x75, 0x01, 0x81, 0x02,
    0x95, 0x01, 0x75, 0x05, 0x81, 0x01,
    0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x16, 0x01, 0x80, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x02, 0x81, 0x06,
    0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
    0xC0, 0xC0,
};
// update 25: the key he gave one app (PIPE.md; the arithmetic is web4_key.h). In NVS namespace web4key, kept by an update,
// gone with bleForget. No line on the serial port ever holds a key, a digit or a nonce.
static uint8_t keyNow[KEY_LEN];
static bool keyHeld;
static uint8_t linkNonce[KEY_NONCE];  // new at every connection, before anything on it can be sent
static KeyExchange keyEx;
static uint8_t keyOut[KEY_OUT_MAX], keyOutLen;  // a KEY answer the radio had no room for: sent on a later pass
static uint16_t keyOutSeq;
static uint32_t hidUnsealed;  // frames 14 refused for their seal
static volatile bool pingNow;

static NimBLEHIDDevice *hid;
static NimBLECharacteristic *hidIn[4];  // input reports by id (1 to 3)
static HidGate hidGate[2];              // 0 the pipe, 1 the serial line: each sender has its own numbers
static HidQueue hidQ;
static HidPlay hidPlay;
static HidHeld hidHeld;  // what the phone holds now, for the let-go and a release's play
static uint32_t hidSent, hidLate, hidRefused, hidKept, hidLetGo;
static int hidBatt = -1;
static bool lowPower;  // battery under 5%
static bool hidOff;  // NVS web4hid "off": the phone keyboard and pointer switched off on the Watch screen (no HID services)

static void push(QueueHandle_t q, const uint8_t *b, size_t n)
{
    Chunk c;
    c.len = n > sizeof(c.b) ? sizeof(c.b) : n;
    memcpy(c.b, b, c.len);
    c.at = millis();
    if (xQueueSend(q, &c, 0) != pdTRUE) rxDropped++;
    web4WakeLoop();
}

// ---------- radio callbacks (NimBLE's task) ----------
class ServerCb : public NimBLEServerCallbacks {
    void onConnect(NimBLEServer *s, NimBLEConnInfo &ci) override
    {
        connAt = millis();  // before conn: bleLoop must never see the new link with an old time
        encrypted = false;
        upReady = false;
        esp_fill_random(linkNonce, sizeof(linkNonce));
        conn = ci.getConnHandle();
        // A phone with a bond encrypts at once, and NimBLE may tell of that before the link itself (it first waits for the
        // phone's features): take it now. Asked again instead, the phone says nothing and a 30 s timer has to end it.
        if (ci.isEncrypted()) onAuthenticationComplete(ci);
        else NimBLEDevice::startSecurity(conn);  // encryption first: the pipe and ANCS both need it
        s->setDataLen(conn, 251);
        s->updatePhy(conn, BLE_GAP_LE_PHY_2M_MASK, BLE_GAP_LE_PHY_2M_MASK, 0);
    }
    void onDisconnect(NimBLEServer *, NimBLEConnInfo &, int reason) override
    {
        conn = BLE_HS_CONN_HANDLE_NONE;
        encrypted = false;
        pairPending = false;
        pairedOn = BLE_HS_CONN_HANDLE_NONE;
        confirmedOn = BLE_HS_CONN_HANDLE_NONE;
        restartAdv = true;
        web4WakeLoop();
        Serial.printf("BLE disconnected reason=%d\n", reason);
    }
    void onMTUChange(uint16_t m, NimBLEConnInfo &) override
    {
        mtu = m;
        mtuChanged = true;  // bleLoop pings again at once: the first PING may have gone before the app listened
        web4WakeLoop();
    }
    // Must 1 of the v1c and v1d reads: a KeyboardOnly peer gets passkey entry with the watch as the displaying side.
    // No static passkey is set, so NimBLE asks here on every attempt: a fresh random one, never shown, so a wrong
    // guess teaches nothing for the next try. Such a bond is refused anyway (no press on the watch).
    uint32_t onPassKeyDisplay() override
    {
        pairedOn = conn;  // one link at a time: the pairing is on it
        return esp_random() % 1000000;
    }
    void onConfirmPassKey(NimBLEConnInfo &ci, uint32_t pin) override
    {
        pairedOn = ci.getConnHandle();
        pairConn = ci.getConnHandle();
        pairPin = pin;
        pairPending = true;
        web4WakeLoop();
    }
    void onAuthenticationComplete(NimBLEConnInfo &ci) override
    {
        authConn = ci.getConnHandle();
        authAddr = ci.getIdAddress();
        authBonded = ci.isBonded();
        // Must 2 of the v1a read: encrypted is not enough (NimBLE does not enforce MITM, so a Just Works peer
        // would pass): only a bond made with the six digits confirmed on both sides counts.
        authOk = ci.isEncrypted() && ci.isAuthenticated() && ci.isBonded();
        authJustWorks = ci.isEncrypted() && !ci.isAuthenticated();  // a bond made with no digits: never kept
        // Smooth read, must 1: taken here, before a drop's onDisconnect can clear pairedOn and confirmedOn.
        authPaired = pairedOn == authConn;
        authPressed = confirmedOn == authConn;
        authDone = true;
        web4WakeLoop();
    }
};

class DownCb : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic *c, NimBLEConnInfo &ci) override
    {
        if (!ci.isEncrypted() || !ci.isAuthenticated()) {  // WRITE_AUTHEN already refuses this; never trust one gate alone
            rxDropped++;
            return;
        }
        NimBLEAttValue v = c->getValue();
        push(rxQ, v.data(), v.length());
    }
};

class UpCb : public NimBLECharacteristicCallbacks {
    void onSubscribe(NimBLECharacteristic *, NimBLEConnInfo &ci, uint16_t sub) override
    {
        // No flag kept here: a bonded iPhone that reconnects need not write the CCCD again, and the watch never
        // PINGed (FAULTS 431). UP is sent whenever the link is held (bleLinkHeld); a fresh PONG says the app is there.
        // No second startSecurity either (v1c read, should 3): onConnect asked once; a surplus request timed out
        // after 30 s and came back as a second auth event.
        (void)ci;
        if (!sub) return;
        pingNow = true;  // the app learns what the watch can do from the PING, so not up to 15 s later (update 25)
        web4WakeLoop();
    }
};

static ServerCb serverCb;
static DownCb downCb;
static UpCb upCb;

// ---------- the link ----------
static void advertise(bool fast)
{
    NimBLEAdvertising *adv = NimBLEDevice::getAdvertising();
    adv->stop();
    adv->setMinInterval(fast ? ADV_FAST : ADV_SLOW);
    adv->setMaxInterval(fast ? ADV_FAST : ADV_SLOW);
    if (!adv->start()) {  // or the phone could not find the watch until a restart
        restartAdv = true;
        advHoldUntil = millis() + 1000;
    }
    fastAdv = fast;
    if (fast) fastUntil = millis() + ADV_FAST_MS;
}

static void setBusy(bool b)
{
    if (b) busyUntil = millis() + BUSY_HOLD_MS;
    if (b == busy || conn == BLE_HS_CONN_HANDLE_NONE) return;
    busy = b;
    if (b) server->updateConnParams(conn, BUSY_MIN, BUSY_MAX, BUSY_LAT, busyTo);
    else server->updateConnParams(conn, IDLE_MIN, IDLE_MAX, IDLE_LAT, IDLE_TO);
    busyAskedAt = millis() ? millis() : 1;  // bleLoop prints what the phone granted 3 s later
}

bool bleLinkHeld() { return conn != BLE_HS_CONN_HANDLE_NONE && encrypted; }

// The stack's own record of the phone's subscription to a characteristic (persisted for a bonded link): UP for the
// self-test, an input report before a HID command is taken.
static bool subscribed(uint16_t h, const NimBLECharacteristic *chr)
{
    if (h == BLE_HS_CONN_HANDLE_NONE || !chr) return false;
    ble_store_key_cccd k = {};
    k.peer_addr = *server->getPeerInfoByHandle(h).getIdAddress().getBase();
    k.chr_val_handle = chr->getHandle();
    ble_store_value_cccd v;
    return ble_store_read_cccd(&k, &v) == 0 && (v.flags & 1);
}

static void upSent()
{
    txFrames++;
    if (!upReady) {
        upReady = true;
        Serial.println("PIPE up ready");
    }
}

bool blePairPending() { return pairPending; }
bool bleAlive() { return bleUp && (NimBLEDevice::getAdvertising()->isAdvertising() || conn != BLE_HS_CONN_HANDLE_NONE); }

void bleConfirm(bool yes)
{
    if (!pairPending) return;
    pairPending = false;
    if (yes) confirmedOn = pairConn;
    NimBLEDevice::injectConfirmPasskey(server->getPeerInfoByHandle(pairConn), yes);
    Serial.printf("BLE pair_confirm %s\n", yes ? "yes" : "no");
    web4OnPairPrompt(0);
}

// One bond, or with null all of them. Advertising stops first (FAULTS 554): NimBLE answers "busy" and keeps an iPhone's
// bond while the watch advertises, which it always does with no phone on the link. bleLoop starts it again.
static bool dropBond(const NimBLEAddress *one)
{
    NimBLEDevice::stopAdvertising();
    bool ok = one ? NimBLEDevice::deleteBond(*one) : NimBLEDevice::deleteAllBonds();
    if (conn == BLE_HS_CONN_HANDLE_NONE) restartAdv = true;
    return ok;
}

// ---------- update 25: the key ----------
static int keyRng(void *, unsigned char *out, size_t n)
{
    esp_fill_random(out, n);  // the chip's true random numbers: Bluetooth is on
    return 0;
}

static void keyLoad()
{
    keyHeld = false;
    Preferences p;
    if (!p.begin("web4key", true)) return;  // never given one
    keyHeld = p.getBytesLength("k") == KEY_LEN && p.getBytes("k", keyNow, KEY_LEN) == KEY_LEN;
    p.end();
}

static bool keySave(const uint8_t *k)
{
    Preferences p;
    if (!p.begin("web4key", false)) return false;
    p.putBytes("k", k, KEY_LEN);
    p.end();
    keyLoad();  // what the flash really holds: this one, or after a failed write the one before
    return keyHeld && web4Same(keyNow, k, KEY_LEN);
}

static void keyForget()
{
    Preferences p;
    bool gone = false;
    if (p.begin("web4key", false)) {
        p.remove("k");
        gone = !p.isKey("k");
        p.end();
    }
    Serial.printf("KEY forget held=%s gone=%s\n", keyHeld ? "yes" : "no", gone ? "yes" : "no");
    keyHeld = false;
    mbedtls_platform_zeroize(keyNow, sizeof(keyNow));
}

static void keyEnd()  // the link or the phone is going: no answer can go, and nothing he presses may count
{
    if (keyEx.asked()) web4OnKeyAsk(false, 0);
    keyEx.reset();
    keyOutLen = 0;
}

// PIPE.md "Update 25": the key goes with the last pairing. Asked at the start and whenever a pairing or a link has ended,
// as NimBLE itself throws a bond away when that phone pairs anew.
static void keyKeep()
{
    if (keyHeld && !NimBLEDevice::getNumBonds()) keyForget();
}

void bleKeyOpen()
{
    keyEx.allowAsks(millis());
    Serial.printf("KEY open_ms=%u\n", (unsigned)KEY_OPEN_MS);
}

void bleForget()
{
    if (!bleUp) return;
    keyEnd();
    keyForget();
    int before = NimBLEDevice::getNumBonds();
    if (conn != BLE_HS_CONN_HANDLE_NONE) server->disconnect(conn);
    bool ok = dropBond(nullptr);
    int after = NimBLEDevice::getNumBonds();  // counted, not assumed
    Serial.printf("BLE forget %s bonds_before=%d bonds_after=%d\n", ok && !after ? "ok" : "fail", before, after);
}

// ---------- the pipe ----------
static bool sendFrame(uint8_t stream, uint8_t type, uint16_t seq, const uint8_t *data, size_t len)
{
    if (!bleLinkHeld()) return false;  // the wall: encrypted, authenticated (digits confirmed) and bonded
    uint8_t out[251];
    size_t n = web4PipeBuild(out, sizeof(out), stream, type, seq, data, len);
    if (!n || n > (size_t)mtu - 3) return false;
    if (!upChr->notify(out, n, conn)) {  // NimBLE sends this whatever the CCCD says
        if (notifyFailGen != linkGen) {
            notifyFailGen = linkGen;
            Serial.printf("BLE notify_fail type=%u len=%u mtu=%u (once per link)\n", (unsigned)type, (unsigned)n, (unsigned)mtu);
        }
        return false;
    }
    upSent();
    return true;
}

static void keySend(uint16_t seq, const uint8_t *p, size_t n)
{
    if (!n || sendFrame(PIPE_PING_STREAM, PIPE_KEY, seq, p, n) || keyOutLen) return;
    memcpy(keyOut, p, n);
    keyOutLen = (uint8_t)n;
    keyOutSeq = seq;
}

static void keyAnswer(uint8_t r)
{
    uint8_t out[KEY_OUT_MAX];
    uint16_t seq = keyEx.seq;
    size_t n = keyEx.answer(r, millis(), out);
    Serial.printf("KEY answer=%u held=%s\n", r, keyHeld ? "yes" : "no");
    keySend(seq, out, n);
}

// His press on the question; false: it was Allow and the key could not be kept.
bool bleKeyPress(bool allow)
{
    if (!keyEx.asked() || !bleLinkHeld()) return !allow;  // a dropped link ended the exchange: nothing is stored
    bool kept = allow && keySave(keyEx.key);
    keyAnswer(kept ? KEY_ALLOWED : allow ? KEY_WRONG : KEY_NO);
    pingNow = true;  // the next PING names the key held now
    return kept || !allow;
}

static void keyLoop()
{
    if (keyEx.tooLate(millis())) {
        keyAnswer(KEY_NOBODY);
        web4OnKeyAsk(false, 0);
    }
    if (keyOutLen && sendFrame(PIPE_PING_STREAM, PIPE_KEY, keyOutSeq, keyOut, keyOutLen)) keyOutLen = 0;
}

// DATA spends a credit of its stream; false (nothing sent, nothing spent) when there is none or the radio is full.
static bool sendData(uint8_t stream, const uint8_t *data, size_t len)
{
    if (!credits[stream].n) return false;
    if (!sendFrame(stream, PIPE_DATA, txSeq[stream], data, len)) return false;
    credits[stream].take();
    txSeq[stream]++;
    return true;
}

// update 21: one HID command from a sender (0 the pipe, 1 the serial line), held ms by the watch so far; the ACK byte.
static uint8_t hidTake(const PipeFrame &f, uint8_t src, uint32_t held)
{
    HidCmd c;
    if (!web4PipeHid(f, c)) return HID_ACK_BAD;
    // Battery under 5%: no pointer. A point goes in as a release only, so no finger is left down; a glide is refused, and
    // a beat says that a pointer move could not play now.
    if (lowPower && (c.kind == HID_BEAT || (web4HidReportId(c) == HID_RID_MOUSE && !web4HidReleaseOnly(c)))) {
        hidRefused++;
        return HID_ACK_REFUSED;
    }
    bool kept;  // a refused point that still lowers buttons went in as a release (must 3: a release is never lost)
    // linked: refused (1) when the phone has not subscribed to that report: it would drop it unseen (a beat asks for both)
    bool linked = bleLinkHeld() && subscribed(conn, hidIn[web4HidReportId(c)]) && (c.kind != HID_BEAT || subscribed(conn, hidIn[HID_RID_MOUSE]));
    uint8_t a = web4HidAdmit(hidGate[src], hidQ, c, f.seq, held, millis(), linked, kept);
    if (a == HID_ACK_LATE) hidLate++;
    if (a == HID_ACK_REFUSED) hidRefused++;
    if (kept) hidKept++;
    if (a != HID_ACK_TAKEN && !kept) return a;
    busyTo = BUSY_TO_6S;  // ADG 57.6: with HID on the link the timeout is 6 s or more, so ask that from the first time
    setBusy(true);
    return a;
}

static void hidReset()  // the link is gone: the phone lets go of every key itself
{
    hidPlay = HidPlay();
    hidQ = HidQueue();
    hidHeld = HidHeld();
}

// Plays the HID queue: keys as fast as the radio takes them (4 a pass), a glide one move per 15 ms. A report the radio
// refuses is tried again next pass, so a release is never skipped while the link holds. Anything held 1.5 s with no
// report sent (a release lost before it reached the watch, a stalled loop) is let go, and a stalled command ends there;
// a sender that means to hold longer sends the same point again within the second.
static void hidPump()
{
    for (int k = 0; k < 4; k++) {
        HidReport r;
        bool letGo = hidHeld.letGo(r, millis());
        if (!letGo) {
            if (!hidPlay.busy()) {
                HidCmd c;
                if (!hidQ.pop(c)) return;
                hidPlay.start(c, hidHeld.buttons);
                if (!hidPlay.busy()) continue;  // a release with nothing left to lower
            }
            if (millis() - hidHeld.at < hidPlay.gapMs()) return;
            hidPlay.report(r);
        }
        if (!bleLinkHeld() || !hidIn[r.id]) {
            hidReset();
            return;
        }
        if (!hidIn[r.id]->notify(r.b, r.len, conn)) return;
        hidHeld.sent(r, millis(), letGo);
        hidSent++;
        if (letGo) {
            hidLetGo++;
            hidPlay = HidPlay();
        } else {
            hidPlay.next();
        }
        setBusy(true);
    }
}

static void onFrame(const uint8_t *b, size_t n, uint32_t held)
{
    PipeFrame f;
    if (!web4PipeParse(b, n, f)) {
        badFrames++;
        Serial.printf("PIPE bad len=%u\n", (unsigned)n);
        return;
    }
    rxFrames++;
    uint16_t k;
    uint8_t count;
    switch (f.type) {
    case PIPE_PING:
        sendFrame(PIPE_PING_STREAM, PIPE_PONG, f.seq, f.data, f.len);
        Serial.printf("PIPE ping seq=%u len=%u pong=sent\n", f.seq, (unsigned)f.len);
        break;
    case PIPE_CREDIT:
        k = 0;
        if (web4PipeCreditCount(f, k)) credits[f.stream].grant(k);
        Serial.printf("PIPE credit stream=%u add=%u now=%u\n", f.stream, k, (unsigned)credits[f.stream].n);
        break;
    case PIPE_CLOSE:
        if (f.stream == TALK_STREAM && talkStreamOpen) {  // the phone ended the talk (after a TALK state 2, or refused it)
            talkStreamOpen = false;
            web4OnTalkClosed(f.len ? f.data[0] : 0);
        }
        credits[f.stream].reset();
        txSeq[f.stream] = 0;  // a new stream starts at seq 0 (the app refuses an OPEN that does not)
        if (f.stream == 0) burstLeft = 0;
        Serial.printf("PIPE close stream=%u reason=%d\n", f.stream, f.len ? f.data[0] : 0);
        break;
    case PIPE_OPEN: {  // only the watch opens a stream (PIPE.md)
        uint8_t r = PIPE_CLOSE_PROTOCOL;
        sendFrame(f.stream, PIPE_CLOSE, txSeq[f.stream], &r, 1);
        txSeq[f.stream] = 0;
        Serial.printf("PIPE open_from_phone stream=%u refused\n", f.stream);
        break;
    }
    case PIPE_DATA:
        setBusy(true);
        if (!PIPE_TEST_ECHO || f.stream != 0) break;  // the echo test is stream 0's: never spends the talk's credit (talk read, should 7)
        if (web4PipeBurstCount(f, count)) {
            burstLeft = count;
            burstSeq = 0;
            burstBytes = 0;
            burstStart = millis();
            Serial.printf("PIPE burst start frames=%u credit=%u\n", count, (unsigned)credits[0].n);
        } else if (sendData(f.stream, f.data, f.len)) {
            Serial.printf("PIPE echo stream=%u seq=%u len=%u\n", f.stream, f.seq, (unsigned)f.len);
        } else {
            noCredit++;
            Serial.printf("PIPE echo_dropped stream=%u seq=%u credit=%u\n", f.stream, f.seq, (unsigned)credits[f.stream].n);
        }
        break;
    case PIPE_PONG:
        if (f.seq == pingSeq && f.len >= 2 && f.data[0] == 'w' && f.data[1] == '4') pongAt = millis() | 1;
        break;
    case PIPE_ACK: {
        uint8_t r;
        if (web4PipeAck(f, r)) web4OnAck(f.seq, r);
        else Serial.printf("PIPE ack_bad len=%u\n", (unsigned)f.len);
        break;
    }
    case PIPE_LINE: {
        uint8_t b;
        char from[48], text[480];
        if (web4PipeLine(f, b, from, sizeof(from), text, sizeof(text))) {
            Serial.printf("PIPE line buzz=%u from_len=%u text_len=%u\n", b, (unsigned)strlen(from), (unsigned)strlen(text));
            web4OnLine(b, from, text);
        } else {
            Serial.printf("PIPE line_bad len=%u\n", (unsigned)f.len);
        }
        break;
    }
    case PIPE_SYNC: {  // v1d: watch_sync's answer in pieces; one ACK per SYNC, same seq
        int a = web4OnSync(f.seq, f.data, f.len);
        if (a >= 0) {
            uint8_t r = (uint8_t)a;
            sendFrame(PIPE_PING_STREAM, PIPE_ACK, f.seq, &r, 1);
            // update 20: the last talk ends ride every sync back to the phone (an older app drops type 13 unread)
            uint8_t out[PIPE_HDR + 2 + TALK_LOG_N * 12];
            size_t n = web4TalkLogFrame(out, sizeof(out), f.seq, web4PipeMaxPayload(mtu));
            if (n && bleLinkHeld() && n <= (size_t)mtu - 3 && upChr->notify(out, n, conn)) upSent();
        }
        break;
    }
    case PIPE_HID: {
        // iOS lets every app on the phone write on the bonded link, so the seal of the key he gave comes first (update 25):
        // without it 1, and neither the walls, the busy link nor a release moves.
        bool sealed = web4KeyUnseal(keyHeld ? keyNow : nullptr, linkNonce, f);
        uint8_t a = sealed ? hidTake(f, 0, held) : HID_ACK_REFUSED;
        if (!sealed) hidUnsealed++;
        uint8_t ack[KEY_ACK_LEN] = {a};  // sealed too, only for a right seal: the app believes no other
        if (!sealed || web4KeyAck(ack, keyNow, linkNonce, f.seq, a)) sendFrame(PIPE_PING_STREAM, PIPE_ACK, f.seq, ack, sealed ? sizeof(ack) : 1);
        if (a || f.data[0] != HID_POINT)  // his hand is up to 30 points a second: those taken are only counted (sent=)
            Serial.printf("HID src=pipe seq=%u kind=%u len=%u ack=%u sealed=%s\n", f.seq, f.len ? f.data[0] : 0, (unsigned)f.len, a, sealed ? "yes" : "no");
        break;
    }
    case PIPE_KEY: {
        uint8_t out[KEY_OUT_MAX];
        bool was = keyEx.asked();
        uint32_t t0 = millis();
        size_t n = keyEx.take(f, t0, !hidOff, keyRng, nullptr, out);
        Serial.printf("KEY kind=%u len=%u out=%u result=%d ms=%u\n", f.len ? f.data[0] : 0, (unsigned)f.len, (unsigned)n, n == 2 ? out[1] : -1,
                      (unsigned)(millis() - t0));
        keySend(f.seq, out, n);
        if (!was && keyEx.asked()) web4OnKeyAsk(true, keyEx.number);
        break;
    }
    case PIPE_ACT:   // only the watch sends ACT
    case PIPE_VIEW:  // ... and VIEW
        Serial.printf("PIPE type=%u from_phone ignored\n", f.type);
        break;
    case PIPE_TALK: {  // live talk's state from the phone: counts and a few words, never sound
        TalkState t;
        if (web4PipeTalk(f, t)) web4OnTalk(t);
        else Serial.printf("PIPE talk_bad len=%u\n", (unsigned)f.len);
        break;
    }
    }
}

static void burstPump()
{
    while (burstLeft) {
        uint8_t p[240];
        size_t len = web4PipeMaxPayload(mtu);
        if (len > sizeof(p)) len = sizeof(p);
        web4PipeFill(p, len, txSeq[0]);
        if (!sendData(0, p, len)) return;  // no credit or the radio is full: carry on next loop
        burstBytes += len;
        burstSeq++;
        if (--burstLeft == 0)
            Serial.printf("PIPE burst done frames=%u bytes=%u ms=%u mtu=%u\n", burstSeq, (unsigned)burstBytes,
                          (unsigned)(millis() - burstStart), (unsigned)mtu);
    }
}

// ---------- ANCS ----------
static void ancsStart()
{
    ancsWanted = false;
    ancsOn = false;
    ancsCount = 0;
    ancsBusy = false;
    xQueueReset(nsQ);
    xQueueReset(dsQ);
    NimBLEClient *cl = server->getClient(conn);
    NimBLERemoteService *svc = cl ? cl->getService(ANCS_SVC) : nullptr;
    if (!svc) {
        ancsState = "not shared by the phone";
        Serial.println("ANCS absent (the phone does not share notifications with this watch)");
        return;
    }
    NimBLERemoteCharacteristic *ns = svc->getCharacteristic(ANCS_NS), *ds = svc->getCharacteristic(ANCS_DS);
    ancsCp = svc->getCharacteristic(ANCS_CP);
    // Notification Source: only the 8-byte event is queued (64 deep, 512 bytes). The phone replays every notification
    // it holds on connect (Added + PreExisting, never fetched): those are dropped here, before the queue, so that dump
    // cannot crowd out a fresh one. Removed and Modified events are kept.
    auto onNs = [](NimBLERemoteCharacteristic *, uint8_t *d, size_t n, bool) {
        if (!web4AncsKeep(d, n)) return;
        if (xQueueSend(nsQ, d, 0) != pdTRUE) ancsDropped++;
        web4WakeLoop();
    };
    auto onDs = [](NimBLERemoteCharacteristic *, uint8_t *d, size_t n, bool) {
        Chunk c;
        c.len = n > sizeof(c.b) ? sizeof(c.b) : n;
        memcpy(c.b, d, c.len);
        if (xQueueSend(dsQ, &c, 0) != pdTRUE) ancsDropped++;
        web4WakeLoop();
    };
    // Data Source first, so no reply can arrive before we listen for it.
    if (!ns || !ds || !ancsCp || !ds->subscribe(true, onDs) || !ns->subscribe(true, onNs)) {
        ancsState = "found but could not subscribe";
        Serial.println("ANCS fail subscribe");
        return;
    }
    ancsOn = true;
    ancsState = "on";
    Serial.println("ANCS on");
}

static void ancsTask(void *arg)
{
    ancsStart();
    if ((uint32_t)(uintptr_t)arg != linkGen) {  // the link was reset meanwhile: this start belongs to no one
        ancsOn = false;
        ancsCp = nullptr;
    }
    ancsTaskRunning = false;
    vTaskDelete(NULL);
}

static void ancsLoop()
{
    uint8_t ev[8];
    while (xQueueReceive(nsQ, ev, 0) == pdTRUE) {
        AncsEvent e;
        if (!web4AncsEvent(ev, sizeof(ev), e)) continue;
        Serial.printf("ANCS event id=%u flags=0x%02X cat=%u count=%u uid=%u\n", e.id, e.flags, e.cat, e.count, (unsigned)e.uid);
        if (!web4AncsWanted(e)) continue;
        if (ancsCount >= ANCS_FETCH_MAX) {
            ancsDropped++;
            Serial.printf("ANCS queue_full uid=%u\n", (unsigned)e.uid);
            continue;
        }
        uint8_t i = (ancsHead + ancsCount++) % ANCS_FETCH_MAX;
        ancsQueue[i] = e.uid;
        // silent: no buzz; marked important: two short (it needs you); else one short (to know)
        ancsBuzzQ[i] = !web4AncsBuzz(e) ? WEB4_BUZZ_NONE : (e.flags & ANCS_IMPORTANT) ? WEB4_BUZZ_YOU : WEB4_BUZZ_KNOW;
    }
    Chunk c;
    while (xQueueReceive(dsQ, &c, 0) == pdTRUE) {
        if (!ancsBusy) continue;
        int r = ancsReply.feed(c.b, c.len, ancsUid);
        if (r < 0) {
            Serial.printf("ANCS reply_bad uid=%u\n", (unsigned)ancsUid);
            ancsBusy = false;
        } else if (r == 1) {
            char app[64], title[TITLE_MAX + 1], msg[MSG_MAX + 1];
            ancsReply.attr(ANCS_ATTR_APP, app, sizeof(app));
            ancsReply.attr(ANCS_ATTR_TITLE, title, sizeof(title));
            ancsReply.attr(ANCS_ATTR_MESSAGE, msg, sizeof(msg));
            char *nl = strchr(msg, '\n');
            if (nl) *nl = 0;  // the first line only
            // App id and lengths only on serial: the text itself is shown on the watch, never logged.
            Serial.printf("ANCS notif uid=%u app=%s title_len=%u line_len=%u\n", (unsigned)ancsUid, app, (unsigned)strlen(title),
                          (unsigned)strlen(msg));
            web4OnNotification(app, title, msg, (Web4Buzz)ancsBuzz);
            ancsBusy = false;
        }
    }
    if (ancsBusy && millis() - ancsAt > ANCS_REPLY_MS) {
        Serial.printf("ANCS reply_timeout uid=%u\n", (unsigned)ancsUid);
        ancsBusy = false;
    }
    if (!ancsBusy && ancsCount && ancsCp) {
        ancsUid = ancsQueue[ancsHead];
        ancsBuzz = ancsBuzzQ[ancsHead];
        ancsHead = (ancsHead + 1) % ANCS_FETCH_MAX;
        ancsCount--;
        uint8_t req[12];
        ancsReply.reset();
        // Sent without waiting: NimBLE's writeValue(..., true) holds the loop until the phone answers, with no time
        // limit of its own (taskWait FOREVER; only the 30 s ATT timeout, which also drops the link). The answer is
        // the Data Source reply below, or ANCS_REPLY_MS.
        ancsBusy = ble_gattc_write_flat(conn, ancsCp->getHandle(), req, web4AncsRequest(req, ancsUid, TITLE_MAX, MSG_MAX), nullptr,
                                        nullptr) == 0;
        ancsAt = millis();
        if (!ancsBusy) Serial.printf("ANCS request_fail uid=%u\n", (unsigned)ancsUid);
    }
}

// ---------- public ----------
void bleBegin()
{
    // A SYNC is up to ~100 frames in a burst: room for them in PSRAM, so a slow screen redraw drops none.
    rxQ = xQueueCreateWithCaps(128, sizeof(Chunk), MALLOC_CAP_SPIRAM);
    if (!rxQ) rxQ = xQueueCreate(16, sizeof(Chunk));
    nsQ = xQueueCreate(64, 8);  // ANCS events, 8 bytes each
    dsQ = xQueueCreate(16, sizeof(Chunk));
    bleUp = NimBLEDevice::init("Web4 Watch");
    NimBLEDevice::setMTU(247);
    NimBLEDevice::setSecurityAuth(true, true, true);         // bond, MITM, secure connections
    NimBLEDevice::setSecurityIOCap(BLE_HS_IO_DISPLAY_YESNO); // numeric comparison: six digits on both screens

    server = NimBLEDevice::createServer();
    server->setCallbacks(&serverCb, false);  // static: deinit(true) must never delete it (the 19 Dec update crash)
    server->advertiseOnDisconnect(false);  // bleLoop restarts it, fast first
    NimBLEService *svc = server->createService(PIPE_SVC);
    svc->createCharacteristic(PIPE_DOWN, NIMBLE_PROPERTY::WRITE_NR | NIMBLE_PROPERTY::WRITE_ENC | NIMBLE_PROPERTY::WRITE_AUTHEN)
        ->setCallbacks(&downCb);
    upChr = svc->createCharacteristic(PIPE_UP, NIMBLE_PROPERTY::NOTIFY);
    upChr->setCallbacks(&upCb);
    Preferences p;
    bool hidChanged = false;
    if (p.begin("web4hid", true)) {
        hidOff = p.getBool("off", false);
        hidChanged = p.getBool("chg", false);
        p.end();
    }
    keyLoad();
    if (bleUp) keyKeep();  // forgotten under an older image that does not know the key
    if (!hidOff) {
        hid = new NimBLEHIDDevice(server);  // Device Information, HID and Battery, on the same server and the same bonded link
        hid->setManufacturer("Web4");
        hid->setPnp(0x02, 0x303A, 0x8021, 0x0070);  // USB-IF vendor id source, Espressif's vendor id (never Apple's, ADG 14.1); shortcut: a test product id, a real one before Web4 sells it
        hid->setHidInfo(0x00, 0x01);  // country 0, remote wake
        hid->setReportMap((uint8_t *)HID_MAP, sizeof(HID_MAP));
        for (uint8_t id = HID_RID_KBD; id <= HID_RID_MOUSE; id++) hidIn[id] = hid->getInputReport(id);
        hid->getOutputReport(HID_RID_KBD);  // the keyboard's lights, written by the phone and never read
        hid->setBatteryLevel(100);
    }
    server->start();
    if (hidChanged) {  // switched on the Watch screen: the bonded phone is told on its next link to read the services again
        server->sendServiceChangedIndication();
        if (p.begin("web4hid", false)) {
            p.remove("chg");
            p.end();
        }
    }

    NimBLEAdvertisementData ad, sr;
    ad.setFlags(BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP);
    ad.addServiceUUID(NimBLEUUID(PIPE_SVC));
    if (!hidOff) {
        ad.addServiceUUID(NimBLEUUID((uint16_t)0x1812));  // HID, and the appearance below: 29 of 31 bytes, as Apple's example
        ad.setAppearance(GENERIC_HID);
    }
    uint8_t sol[18] = {17, 0x15};  // service solicitation, 128-bit: ANCS
    memcpy(sol + 2, ANCS_SVC_LE, 16);
    sr.addData(sol, sizeof(sol));
    sr.setName("Web4 Watch");
    NimBLEAdvertising *adv = NimBLEDevice::getAdvertising();
    adv->setAdvertisementData(ad);
    adv->setScanResponseData(sr);
    adv->enableScanResponse(true);
    Serial.printf("BLE up=%s addr=%s bonds=%d\n", bleUp ? "yes" : "no", NimBLEDevice::getAddress().toString().c_str(),
                  NimBLEDevice::getNumBonds());
}

void bleLoop()
{
    if (!bleUp) return;
    // After a refused pairing the watch waits before it advertises again (2, 4, 8, 16, then 30 s): a phone that
    // still holds an old bond otherwise reconnects and fails about once a second.
    if (restartAdv && (int32_t)(millis() - advHoldUntil) >= 0) {
        restartAdv = false;
        talkStreamOpen = false;  // the talk module sees the link gone and stops the microphone
        mtuAsked = false;
        busyTo = BUSY_TO;
        for (auto &c : credits) c.reset();
        memset(txSeq, 0, sizeof(txSeq));
        xQueueReset(rxQ);
        burstLeft = 0;
        hidReset();
        hidGate[0] = HidGate();
        keyEnd();
        keyKeep();
        busy = false;
        linkGen++;
        ancsOn = false;
        ancsCp = nullptr;
        ancsState = "waiting for a paired phone";
        web4OnPairPrompt(0);
        pongAt = 0;
        advertise(true);
    }
    // Should 6 of the v1a read: a link that is not authenticated in 40 s gives the one slot back.
    if (conn != BLE_HS_CONN_HANDLE_NONE && !encrypted && millis() - connAt > AUTH_WAIT_MS) {
        Serial.println("BLE drop not_authenticated_in_40s");
        server->disconnect(conn);
        connAt = millis();  // one try per 40 s while the radio closes it
    }
    if (web4AdvSlow(conn != BLE_HS_CONN_HANDLE_NONE, fastAdv, restartAdv, millis(), fastUntil)) advertise(false);

    if (pairPending) {
        if (!pairAt) {
            pairAt = millis();
            Serial.println("BLE pair_prompt (six digits on the watch; press the side button if the phone shows the same)");
            web4OnPairPrompt(pairPin);
        } else if (millis() - pairAt > PAIR_WAIT_MS) {
            bleConfirm(false);
        }
    } else {
        pairAt = 0;
    }

    if (authDone) {
        authDone = false;
        bool live = conn != BLE_HS_CONN_HANDLE_NONE && conn == authConn;
        bool paired = authPaired, pressed = authPressed;  // a new bond on that link, his press on that link
        bool keep = web4KeepBond(authOk, paired, pressed);
        bool drop = web4DropBond(authJustWorks, authOk, paired, pressed) && NimBLEDevice::isBonded(authAddr);
        Serial.printf("BLE auth encrypted=%s bonded=%s mtu=%u live=%s new_bond=%s pressed=%s\n", authOk ? "yes" : "no",
                      authBonded ? "yes" : "no", (unsigned)mtu, live ? "yes" : "no", paired ? "yes" : "no", pressed ? "yes" : "no");
        if (live && keep && encrypted) {
            // the same link again (NimBLE's 30 s security timer, a key refresh): nothing to redo
        } else if (!live) {
            // Must 2 of the v1c read: the link is already gone (a drop with security pending, or a timer); the
            // disconnect path re-advertises. Only a bond made on it without his press goes (smooth read, must 1):
            // his phone's stored bond reconnecting has no pairing on the link, so it is never touched.
            if (drop) {
                bool ok = dropBond(&authAddr);
                Serial.printf("BLE bond_deleted=%s why=new_bond_without_press link=gone\n", ok ? "yes" : "no");
            }
        } else if (keep) {
            encrypted = true;
            authFails = 0;
            pingAt = millis() - PING_EVERY_MS;  // ask the app at once
            setBusy(false);
            server->updateConnParams(conn, IDLE_MIN, IDLE_MAX, IDLE_LAT, IDLE_TO);
            ancsWanted = true;
            if (mtu < 247 && !mtuAsked) {  // v1d read, should 2: at 23 no talk frame fits; ask the phone for more ourselves
                mtuAsked = true;
                int rc = ble_gattc_exchange_mtu(conn, nullptr, nullptr);
                Serial.printf("BLE mtu_ask from=%u rc=%d\n", (unsigned)mtu, rc);
            }
        } else {
            // A pairing refused or timed out on a live link. Only a bond made with no press on the watch is deleted
            // (Just Works, or one made on this link that his press did not confirm): his phone's bond is never
            // deleted by a failed or dropped attempt.
            encrypted = false;
            if (drop) dropBond(&authAddr);
            server->disconnect(authConn);
            if (authFails < 5) authFails++;
            advHoldUntil = millis() + (authFails < 5 ? 1000u << authFails : 30000u);
        }
        keyKeep();
    }
    if (ancsWanted && bleLinkHeld() && !ancsTaskRunning) {
        // Discovery takes 12-30 s on an iPhone (v1c read, should 4): it runs in its own task, the loop goes on.
        ancsWanted = false;
        ancsTaskRunning = true;
        if (xTaskCreate(ancsTask, "ancs", 8192, (void *)(uintptr_t)linkGen, 1, NULL) != pdPASS) {
            ancsTaskRunning = false;
            ancsStart();
        }
    }

    keyLoop();
    Chunk c;
    while (xQueueReceive(rxQ, &c, 0) == pdTRUE)
        if (bleLinkHeld()) onFrame(c.b, c.len, millis() - c.at);  // v1d read, should 1: a link not held (not yet, or no more) is dropped
        else rxDropped++;
    burstPump();
    hidPump();
    if (ancsOn) ancsLoop();
    if (busy && !burstLeft && (int32_t)(millis() - busyUntil) > 0) setBusy(false);
    if (mtuChanged) {
        mtuChanged = false;
        Serial.printf("BLE mtu=%u\n", (unsigned)mtu);  // v1d read, should 2: does iOS raise it past 23?
        pingNow = true;
    }
    if (pingNow) {
        pingNow = false;
        pingAt = millis() - PING_EVERY_MS;
    }
    if (busyAskedAt && millis() - busyAskedAt > 3000) {  // what the phone granted (design section 1, piece 1)
        busyAskedAt = 0;
        uint16_t h = conn;
        if (h != BLE_HS_CONN_HANDLE_NONE) {
            NimBLEConnInfo ci = server->getPeerInfoByHandle(h);
            uint8_t tx = 0, rx = 0;
            ble_gap_read_le_phy(h, &tx, &rx);
            Serial.printf("BLE params busy=%s interval=%u latency=%u timeout=%u asked_timeout=%u phy_tx=%u phy_rx=%u mtu=%u\n", busy ? "yes" : "no",
                          ci.getConnInterval(), ci.getConnLatency(), ci.getConnTimeout(), busy ? busyTo : IDLE_TO, tx, rx, (unsigned)mtu);
            if (busy && ci.getConnInterval() > BUSY_MAX && busyTo != BUSY_TO_6S) {  // refused: ask once more with 6 s
                busyTo = BUSY_TO_6S;
                server->updateConnParams(h, BUSY_MIN, BUSY_MAX, BUSY_LAT, busyTo);
                busyAskedAt = millis() ? millis() : 1;
            }
        }
    }
    if (bleLinkHeld() && millis() - pingAt >= PING_EVERY_MS) {
        pingAt = millis();
        uint8_t p[KEY_PING_LEN];
        web4KeyPing(p, keyHeld ? keyNow : nullptr, linkNonce);
        // Before the MTU is raised (23: 16 bytes of room) the old 2 bytes go, so the app still counts as there; the raise pings again.
        sendFrame(PIPE_PING_STREAM, PIPE_PING, ++pingSeq, p, web4PipeMaxPayload(mtu) < sizeof(p) ? 2 : sizeof(p));
    }
}

bool bleWorking() { return hidPlay.busy() || hidQ.count || hidHeld.any() || burstLeft; }
void bleLowPower(bool on) { lowPower = on; }

// Every wait bleLoop itself keeps, so the sleeping loop is back in time for it. News from the phone wakes it at once.
uint32_t bleDueMs()
{
    uint32_t now = millis(), due = 5000;
    if (!bleUp) return due;
    auto by = [&](uint32_t at) {
        uint32_t ms = web4MsTo(at, now);
        if (ms < due) due = ms;
    };
    if (restartAdv) by(advHoldUntil);
    if (fastAdv && !restartAdv && conn == BLE_HS_CONN_HANDLE_NONE) by(fastUntil + 1);
    if (busy && conn != BLE_HS_CONN_HANDLE_NONE) by(busyUntil + 1);
    if (busyAskedAt) by(busyAskedAt + 3001);
    if (bleLinkHeld()) by(pingAt + PING_EVERY_MS);
    return due;
}

// For an update's download: no advertising, no link, no ANCS, and NimBLE's memory (host and controller) handed back,
// so the image's secure connection has room (v1c could not open it beside Bluetooth). Only a restart brings
// Bluetooth back; the updater restarts after every download, good or not. The bond stays in NVS.
// One line before each step of the release, flushed, so a crash inside a step names it on the serial log.
static void quietStep(int n, const char *what)
{
    Serial.printf("BLE quiet step=%d %s\n", n, what);
    Serial.flush();
}
bool bleQuiet()
{
    if (!bleUp) return !bleOffForUpdate;
    quietStep(1, "stop_advertising");
    NimBLEDevice::stopAdvertising();
    keyEnd();
    quietStep(2, pairPending ? "refuse_pairing" : "no_pairing");
    if (pairPending) bleConfirm(false);
    uint16_t h = conn;
    quietStep(3, h != BLE_HS_CONN_HANDLE_NONE ? "disconnect" : "no_link");
    if (h != BLE_HS_CONN_HANDLE_NONE) server->disconnect(h);
    quietStep(4, "wait_link_and_ancs");
    uint32_t t0 = millis();
    while ((conn != BLE_HS_CONN_HANDLE_NONE || ancsTaskRunning) && millis() - t0 < 3000) delay(20);
    Serial.printf("BLE quiet waited_ms=%u link=%s ancs_task=%s\n", (unsigned)(millis() - t0), conn != BLE_HS_CONN_HANDLE_NONE ? "open" : "closed",
                  ancsTaskRunning ? "running" : "done");
    linkGen++;  // a late ANCS start belongs to no one
    ancsWanted = false;
    ancsOn = false;
    ancsCp = nullptr;
    ancsState = "off for an update";
    restartAdv = false;
    bleUp = false;  // bleLoop and every caller stop here
    bleOffForUpdate = true;
    if (ancsTaskRunning) {
        // ANCS discovery still holds the client: tearing NimBLE down under it could crash, so keep its memory.
        Serial.println("BLE quiet link=closed nimble=kept (ANCS discovery still running)");
        return false;
    }
    quietStep(5, "deinit");
    bool released = NimBLEDevice::deinit(true);  // false: nimble_port_stop failed (the room check then decides)
    server = nullptr;  // deleted by deinit: a late caller faults at a fixed address, not in freed memory
    upChr = nullptr;
    hid = nullptr;  // its characteristics went with the server
    memset(hidIn, 0, sizeof(hidIn));
    conn = BLE_HS_CONN_HANDLE_NONE;
    encrypted = false;
    Serial.println(released ? "BLE quiet link=closed nimble=released" : "BLE quiet link=closed nimble=deinit_failed");
    return released;
}

Web4Conn web4LinkConn()
{
    if (!bleLinkHeld()) return WEB4_NO_LINK;
    return pongAt && millis() - pongAt < APP_GONE_MS ? WEB4_LINKED : WEB4_NO_APP;
}

// ---------- live talk (PIPE.md "Target 4"); the microphone and encoder are in web4_talk.cpp ----------
uint16_t bleMtu() { return mtu; }

bool bleTalkOpen(const uint8_t *p, size_t n)
{
    credits[TALK_STREAM].reset();
    txSeq[TALK_STREAM] = 0;  // OPEN is seq 0 (PIPE.md)
    if (!n || !sendFrame(TALK_STREAM, PIPE_OPEN, 0, p, n)) return false;
    txSeq[TALK_STREAM] = 1;
    talkStreamOpen = true;
    setBusy(true);
    return true;
}

bool bleTalkSend(const uint8_t *p, size_t n)
{
    if (!talkStreamOpen || !sendData(TALK_STREAM, p, n)) return false;
    setBusy(true);  // 15-30 ms while sound flows, back to the idle link 10 s after the talk
    return true;
}

uint16_t bleTalkCredit() { return talkStreamOpen ? (uint16_t)credits[TALK_STREAM].n : 0; }
bool bleTalkStreamOpen() { return talkStreamOpen; }

void bleTalkClose(uint8_t reason)
{
    if (!talkStreamOpen) return;
    talkStreamOpen = false;
    sendFrame(TALK_STREAM, PIPE_CLOSE, txSeq[TALK_STREAM], &reason, 1);
    credits[TALK_STREAM].reset();
    txSeq[TALK_STREAM] = 0;
}

bool bleSendView(uint8_t page, uint8_t row, const char *id)
{
    uint8_t out[PIPE_HDR + 3 + 128];
    size_t n = web4PipeView(out, sizeof(out), page, row, id);
    if (!n || !bleLinkHeld() || n > (size_t)mtu - 3 || !upChr->notify(out, n, conn)) return false;
    upSent();
    return true;
}

bool web4LinkSendAct(uint16_t seq, uint8_t kind, const char *id, const char *text)
{
    size_t room = web4PipeMaxPayload(mtu);
    if (room > 244) room = 244;
    bool last = false;
    for (uint8_t part = 0; !last; part++) {
        uint8_t out[251];
        size_t n = web4PipeActPiece(out, sizeof(out), seq, kind, id, text, room, part, last);
        if (!n || !bleLinkHeld() || !upChr->notify(out, n, conn)) return false;
        upSent();
    }
    return true;
}

String bleText()
{
    if (bleOffForUpdate) return "Bluetooth is off while the watch updates";
    if (!bleUp) return "Bluetooth failed to start";
    if (pairPending) {
        char t[96];
        snprintf(t, sizeof(t), "Pair with this phone? %06u. Same number on your phone? Press the side button.", (unsigned)pairPin);
        return t;
    }
    String s;
    if (conn == BLE_HS_CONN_HANDLE_NONE) s = String("waiting for the phone (") + NimBLEDevice::getNumBonds() + " bonded)";
    else if (!encrypted) s = "connected, pairing...";
    else s = String("paired, Web4 Relay app ") + (web4LinkConn() == WEB4_LINKED ? "answers" : "not answering");
    s += String(". Pipe in ") + rxFrames + " out " + txFrames + ", MTU " + mtu + ". Notifications: " + ancsState;
    return s;
}

void bleSelfTest()
{
    if (bleOffForUpdate) {
        Serial.println("SELFTEST ble off (updating)");
        return;
    }
    uint16_t h = conn;  // read once: the radio task can drop the link meanwhile
    bool c = h != BLE_HS_CONN_HANDLE_NONE;
    Serial.printf("SELFTEST ble %s addr=%s bonds=%d conn=%s encrypted=%s authed=%s up_sub=%s mtu=%u pipe_rx=%u pipe_tx=%u bad=%u dropped=%u no_credit=%u ancs=%s ancs_dropped=%u\n",
                  bleUp ? "ok" : "fail", NimBLEDevice::getAddress().toString().c_str(), NimBLEDevice::getNumBonds(),
                  c ? "yes" : "no", encrypted ? "yes" : "no", c && server->getPeerInfoByHandle(h).isAuthenticated() ? "yes" : "no",
                  subscribed(h, upChr) ? "yes" : "no", (unsigned)mtu, (unsigned)rxFrames,
                  (unsigned)txFrames, (unsigned)badFrames, (unsigned)rxDropped, (unsigned)noCredit, ancsOn ? "on" : "off",
                  (unsigned)ancsDropped);
}

// update 21: the Mac's proof on the USB serial line. The same bytes as a pipe HID frame (header included) go into the
// same handler; the answer is lengths and codes only, never the typed text.
void bleHidSerial(const char *hex)
{
    uint8_t b[PIPE_HDR + 3 + HID_TYPE_MAX];
    size_t n = web4HexBytes(hex, b, sizeof(b));
    PipeFrame f;
    bool ok = bleUp && n && web4PipeParse(b, n, f) && f.type == PIPE_HID;
    uint8_t a = ok ? hidTake(f, 1, 0) : HID_ACK_BAD;
    uint16_t h = conn;
    Serial.printf("HID src=serial seq=%u kind=%u len=%u ack=%u sub_kbd=%s sub_cons=%s sub_mouse=%s queued=%u\n", ok ? f.seq : 0,
                  ok && f.len ? f.data[0] : 0, (unsigned)n, a, subscribed(h, hidIn[HID_RID_KBD]) ? "yes" : "no",
                  subscribed(h, hidIn[HID_RID_CONS]) ? "yes" : "no", subscribed(h, hidIn[HID_RID_MOUSE]) ? "yes" : "no",
                  (unsigned)hidQ.count);
}

// Fix round 1 (must 1): the Watch screen's two items. A key the watch sends itself (no gate: the press is now).
bool bleHidKey(uint16_t usage)
{
    HidCmd c;
    c.kind = HID_KEY;
    c.page = 0x0C;
    c.usage = usage;
    if (!bleUp || !bleLinkHeld() || !subscribed(conn, hidIn[HID_RID_CONS]) || !hidQ.push(c)) {
        Serial.printf("HID src=watch usage=0x%03X sent=no on=%s\n", usage, hidOff ? "no" : "yes");
        return false;
    }
    busyTo = BUSY_TO_6S;
    setBusy(true);
    Serial.printf("HID src=watch usage=0x%03X sent=yes queued=%u\n", usage, (unsigned)hidQ.count);
    return true;
}

bool bleHidOn() { return !hidOff; }

void bleHidSetOn(bool on)
{
    Preferences p;
    if (!p.begin("web4hid", false)) return;
    p.putBool("off", !on);
    p.putBool("chg", true);  // the next start tells the bonded phone that the services changed
    p.end();
}

void bleBattery(int pct)
{
    if (!bleUp || !hid || pct < 0 || pct > 100 || pct == hidBatt) return;
    hidBatt = pct;
    hid->setBatteryLevel((uint8_t)pct);  // read by the phone when it asks; no notify
}

void bleHidSelfTest()
{
    if (!bleUp) return;
    uint16_t h = conn;
    Serial.printf("SELFTEST hid on=%s sub_kbd=%s sub_cons=%s sub_mouse=%s interval=%u sent=%u late=%u refused=%u kept=%u letgo=%u queued=%u\n",
                  hidOff ? "no" : "yes", subscribed(h, hidIn[HID_RID_KBD]) ? "yes" : "no", subscribed(h, hidIn[HID_RID_CONS]) ? "yes" : "no",
                  subscribed(h, hidIn[HID_RID_MOUSE]) ? "yes" : "no",
                  h != BLE_HS_CONN_HANDLE_NONE ? server->getPeerInfoByHandle(h).getConnInterval() : 0, (unsigned)hidSent,
                  (unsigned)hidLate, (unsigned)hidRefused, (unsigned)hidKept, (unsigned)hidLetGo, (unsigned)hidQ.count);
    Serial.printf("SELFTEST key held=%s asking=%s unsealed=%u\n", keyHeld ? "yes" : "no", keyEx.asked() ? "yes" : "no", (unsigned)hidUnsealed);
}
