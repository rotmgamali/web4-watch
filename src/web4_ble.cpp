// Bluetooth for the watch. The radio's callbacks run in NimBLE's own task: they only copy bytes into queues
// and set flags; everything else (replies, discovery, the screen) runs in loop() through bleLoop().
#include "web4_ble.h"
#include <NimBLEDevice.h>
#include "web4_ancs.h"
#include "web4_pipe.h"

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
static const uint32_t BUSY_HOLD_MS = 10000;
static const uint32_t PAIR_WAIT_MS = 30000;   // the pairing protocol's own timeout
static const uint32_t ANCS_REPLY_MS = 3000;
static const uint16_t TITLE_MAX = 32, MSG_MAX = 100;
static const bool PIPE_TEST_ECHO = true;      // v1a: DATA is echoed (no TLS relay yet; build piece 4 replaces this)

struct Chunk {
    uint16_t len;
    uint8_t b[251];
};
static QueueHandle_t rxQ, nsQ, dsQ;

static NimBLEServer *server;
static NimBLECharacteristic *upChr;
static volatile uint16_t conn = BLE_HS_CONN_HANDLE_NONE;
static volatile uint16_t mtu = 23;
static volatile bool encrypted, upSubscribed, restartAdv = true, authDone, authOk, authBonded, pairPending;
static volatile uint32_t pairPin;
static volatile uint16_t pairConn, authConn;
static uint32_t rxDropped;  // counted from both tasks; a lost count is harmless
static NimBLEAddress authAddr;
static uint32_t pairAt, fastUntil, busyUntil;
static bool fastAdv, busy, bleUp;

static PipeCredits credits[PIPE_STREAMS];
static uint16_t txSeq[PIPE_STREAMS];
static uint32_t rxFrames, txFrames, badFrames, noCredit;
static uint16_t burstLeft, burstSeq;
static uint32_t burstStart, burstBytes;

static NimBLERemoteCharacteristic *ancsCp;
static bool ancsWanted, ancsOn;
static const char *ancsState = "waiting for a paired phone";
static uint32_t ancsQueue[8];
static bool ancsBuzzQ[8], ancsBuzz;
static uint8_t ancsHead, ancsCount;
static uint32_t ancsUid, ancsAt;
static bool ancsBusy;
static AncsReply ancsReply;

static void push(QueueHandle_t q, const uint8_t *b, size_t n)
{
    Chunk c;
    c.len = n > sizeof(c.b) ? sizeof(c.b) : n;
    memcpy(c.b, b, c.len);
    if (xQueueSend(q, &c, 0) != pdTRUE) rxDropped++;
}

// ---------- radio callbacks (NimBLE's task) ----------
class ServerCb : public NimBLEServerCallbacks {
    void onConnect(NimBLEServer *s, NimBLEConnInfo &ci) override
    {
        conn = ci.getConnHandle();
        encrypted = false;
        upSubscribed = false;
        NimBLEDevice::startSecurity(conn);  // encryption first: the pipe and ANCS both need it
        s->setDataLen(conn, 251);
        s->updatePhy(conn, BLE_GAP_LE_PHY_2M_MASK, BLE_GAP_LE_PHY_2M_MASK, 0);
    }
    void onDisconnect(NimBLEServer *, NimBLEConnInfo &, int reason) override
    {
        conn = BLE_HS_CONN_HANDLE_NONE;
        encrypted = false;
        upSubscribed = false;
        pairPending = false;
        restartAdv = true;
        Serial.printf("BLE disconnected reason=%d\n", reason);
    }
    void onMTUChange(uint16_t m, NimBLEConnInfo &) override { mtu = m; }
    void onConfirmPassKey(NimBLEConnInfo &ci, uint32_t pin) override
    {
        pairConn = ci.getConnHandle();
        pairPin = pin;
        pairPending = true;
    }
    void onAuthenticationComplete(NimBLEConnInfo &ci) override
    {
        authConn = ci.getConnHandle();
        authAddr = ci.getIdAddress();
        authBonded = ci.isBonded();
        authOk = ci.isEncrypted();
        authDone = true;
    }
};

class DownCb : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic *c, NimBLEConnInfo &ci) override
    {
        if (!ci.isEncrypted()) {  // WRITE_ENC already refuses this; never trust one gate alone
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
        // The UP characteristic counts as subscribed only on an encrypted link.
        upSubscribed = (sub & 1) && ci.isEncrypted();
        if ((sub & 1) && !ci.isEncrypted()) NimBLEDevice::startSecurity(ci.getConnHandle());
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
    adv->start();
    fastAdv = fast;
    if (fast) fastUntil = millis() + ADV_FAST_MS;
}

static void setBusy(bool b)
{
    if (b) busyUntil = millis() + BUSY_HOLD_MS;
    if (b == busy || conn == BLE_HS_CONN_HANDLE_NONE) return;
    busy = b;
    if (b) server->updateConnParams(conn, BUSY_MIN, BUSY_MAX, BUSY_LAT, BUSY_TO);
    else server->updateConnParams(conn, IDLE_MIN, IDLE_MAX, IDLE_LAT, IDLE_TO);
}

bool bleLinkHeld() { return conn != BLE_HS_CONN_HANDLE_NONE && encrypted; }
bool blePairPending() { return pairPending; }
bool bleAlive() { return bleUp && (NimBLEDevice::getAdvertising()->isAdvertising() || conn != BLE_HS_CONN_HANDLE_NONE); }

void bleConfirm(bool yes)
{
    if (!pairPending) return;
    pairPending = false;
    NimBLEDevice::injectConfirmPasskey(server->getPeerInfoByHandle(pairConn), yes);
    Serial.printf("BLE pair_confirm %s\n", yes ? "yes" : "no");
    web4OnPairPrompt(0);
}

void bleForget()
{
    if (conn != BLE_HS_CONN_HANDLE_NONE) server->disconnect(conn);
    Serial.printf("BLE forget bonds_deleted=%s\n", NimBLEDevice::deleteAllBonds() ? "yes" : "no");
}

// ---------- the pipe ----------
static bool sendFrame(uint8_t stream, uint8_t type, uint16_t seq, const uint8_t *data, size_t len)
{
    if (!bleLinkHeld() || !upSubscribed) return false;
    uint8_t out[251];
    size_t n = web4PipeBuild(out, sizeof(out), stream, type, seq, data, len);
    if (!n || n > (size_t)mtu - 3) return false;
    if (!upChr->notify(out, n, conn)) return false;
    txFrames++;
    return true;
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

static void onFrame(const uint8_t *b, size_t n)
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
        if (web4PipeCreditCount(f, k)) credits[f.stream].grant(k);
        Serial.printf("PIPE credit stream=%u add=%u now=%u\n", f.stream, k, (unsigned)credits[f.stream].n);
        break;
    case PIPE_CLOSE:
        credits[f.stream].reset();
        if (f.stream == 0) burstLeft = 0;
        Serial.printf("PIPE close stream=%u reason=%d\n", f.stream, f.len ? f.data[0] : 0);
        break;
    case PIPE_OPEN: {  // only the watch opens a stream (PIPE.md)
        uint8_t r = PIPE_CLOSE_PROTOCOL;
        sendFrame(f.stream, PIPE_CLOSE, txSeq[f.stream]++, &r, 1);
        Serial.printf("PIPE open_from_phone stream=%u refused\n", f.stream);
        break;
    }
    case PIPE_DATA:
        setBusy(true);
        if (!PIPE_TEST_ECHO) break;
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
        break;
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
    auto toQ = [](QueueHandle_t q) {
        return [q](NimBLERemoteCharacteristic *, uint8_t *d, size_t n, bool) { push(q, d, n); };
    };
    // Data Source first, so no reply can arrive before we listen for it.
    if (!ns || !ds || !ancsCp || !ds->subscribe(true, toQ(dsQ)) || !ns->subscribe(true, toQ(nsQ))) {
        ancsState = "found but could not subscribe";
        Serial.println("ANCS fail subscribe");
        return;
    }
    ancsOn = true;
    ancsState = "on";
    Serial.println("ANCS on");
}

static void ancsLoop()
{
    Chunk c;
    while (xQueueReceive(nsQ, &c, 0) == pdTRUE) {
        AncsEvent e;
        if (!web4AncsEvent(c.b, c.len, e)) continue;
        Serial.printf("ANCS event id=%u flags=0x%02X cat=%u count=%u uid=%u\n", e.id, e.flags, e.cat, e.count, (unsigned)e.uid);
        if (!web4AncsWanted(e)) continue;
        if (ancsCount < 8) {
            uint8_t i = (ancsHead + ancsCount++) % 8;
            ancsQueue[i] = e.uid;
            ancsBuzzQ[i] = web4AncsBuzz(e);  // silent notifications show without a buzz
        }
    }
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
            web4OnNotification(app, title, msg, ancsBuzz);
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
        ancsHead = (ancsHead + 1) % 8;
        ancsCount--;
        uint8_t req[12];
        ancsReply.reset();
        ancsBusy = ancsCp->writeValue(req, web4AncsRequest(req, ancsUid, TITLE_MAX, MSG_MAX), true);
        ancsAt = millis();
        if (!ancsBusy) Serial.printf("ANCS request_fail uid=%u\n", (unsigned)ancsUid);
    }
}

// ---------- public ----------
void bleBegin()
{
    rxQ = xQueueCreate(16, sizeof(Chunk));
    nsQ = xQueueCreate(8, sizeof(Chunk));
    dsQ = xQueueCreate(16, sizeof(Chunk));
    bleUp = NimBLEDevice::init("Web4 Watch");
    NimBLEDevice::setMTU(247);
    NimBLEDevice::setSecurityAuth(true, true, true);         // bond, MITM, secure connections
    NimBLEDevice::setSecurityIOCap(BLE_HS_IO_DISPLAY_YESNO); // numeric comparison: six digits on both screens

    server = NimBLEDevice::createServer();
    server->setCallbacks(&serverCb);
    server->advertiseOnDisconnect(false);  // bleLoop restarts it, fast first
    NimBLEService *svc = server->createService(PIPE_SVC);
    svc->createCharacteristic(PIPE_DOWN, NIMBLE_PROPERTY::WRITE_NR | NIMBLE_PROPERTY::WRITE_ENC)->setCallbacks(&downCb);
    upChr = svc->createCharacteristic(PIPE_UP, NIMBLE_PROPERTY::NOTIFY);
    upChr->setCallbacks(&upCb);
    server->start();

    NimBLEAdvertisementData ad, sr;
    ad.setFlags(BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP);
    ad.addServiceUUID(NimBLEUUID(PIPE_SVC));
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
    if (restartAdv) {
        restartAdv = false;
        for (auto &c : credits) c.reset();
        memset(txSeq, 0, sizeof(txSeq));
        xQueueReset(rxQ);
        burstLeft = 0;
        busy = false;
        ancsOn = false;
        ancsCp = nullptr;
        ancsState = "waiting for a paired phone";
        web4OnPairPrompt(0);
        advertise(true);
    }
    if (conn == BLE_HS_CONN_HANDLE_NONE && fastAdv && (int32_t)(millis() - fastUntil) > 0) advertise(false);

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
        encrypted = authOk;
        Serial.printf("BLE auth encrypted=%s bonded=%s mtu=%u\n", authOk ? "yes" : "no", authBonded ? "yes" : "no", (unsigned)mtu);
        if (authOk) {
            setBusy(false);
            server->updateConnParams(conn, IDLE_MIN, IDLE_MAX, IDLE_LAT, IDLE_TO);
            ancsWanted = true;
        } else {
            // A phone that forgot us, or a pairing refused: forget its bond so a fresh pairing can start.
            NimBLEDevice::deleteBond(authAddr);
            server->disconnect(authConn);
        }
    }
    if (ancsWanted && bleLinkHeld()) ancsStart();

    Chunk c;
    while (xQueueReceive(rxQ, &c, 0) == pdTRUE) onFrame(c.b, c.len);
    burstPump();
    if (ancsOn) ancsLoop();
    if (busy && !burstLeft && (int32_t)(millis() - busyUntil) > 0) setBusy(false);
}

String bleText()
{
    if (!bleUp) return "Bluetooth failed to start";
    if (pairPending) return String("Pair with this phone?\n") + String(pairPin) + "\nSame on the phone? Press\nthe side button.";
    String s;
    if (conn == BLE_HS_CONN_HANDLE_NONE) s = String("Waiting for the phone\n(advertising ") + (fastAdv ? "fast)" : "slow)");
    else if (!encrypted) s = "Connected, pairing...";
    else s = String("Paired. MTU ") + mtu + (busy ? " busy" : " idle");
    s += String("\nPipe in ") + rxFrames + " out " + txFrames + " credit " + (unsigned)credits[0].n + "/" + (unsigned)credits[1].n;
    s += String("\nNotifications: ") + ancsState;
    return s;
}

void bleSelfTest()
{
    Serial.printf("SELFTEST ble %s addr=%s bonds=%d conn=%s encrypted=%s mtu=%u pipe_rx=%u pipe_tx=%u bad=%u dropped=%u no_credit=%u ancs=%s\n",
                  bleUp ? "ok" : "fail", NimBLEDevice::getAddress().toString().c_str(), NimBLEDevice::getNumBonds(),
                  conn != BLE_HS_CONN_HANDLE_NONE ? "yes" : "no", encrypted ? "yes" : "no", (unsigned)mtu, (unsigned)rxFrames,
                  (unsigned)txFrames, (unsigned)badFrames, (unsigned)rxDropped, (unsigned)noCredit, ancsOn ? "on" : "off");
}
