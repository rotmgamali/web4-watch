// The Bluetooth file itself (src/web4_ble.cpp), with the chip and NimBLE made up (ble_fakes.h): the test is the phone, the
// owner and the flash. It proves the joints the header tests cannot see: the seal before the walls, the sealed answer, the
// row "Allow a phone" before the question, the key in flash, what a drop and a lost pairing take with them, and that an app
// without the key is served as before. The frames are the contract's own (test/u25_vectors.txt).
//   sh host/ble_test.sh <Mbed TLS source folder>
// Red first: -DBASE against the first update 26 (8f1be7d8), which has no row: every line it prints is a rule that was missing.
#include "../src/web4_ble.cpp"
#include <fstream>
#include <sstream>

typedef std::string S;
static std::map<S, S> V;
static int wrong;
#define CHECK(ok) do { if (!(ok)) { wrong++; printf("WRONG line %d: %s\n", __LINE__, #ok); } } while (0)
#ifdef BASE
void bleKeyOpen() {}
#endif

// ---------- the rest of the watch ----------
static bool asking;
static uint32_t askedNumber, asks, wakes;
static S notif;
static uint8_t syncAnswer;
void web4OnKeyAsk(bool on, uint32_t n) { asking = on; asks += on; if (on) askedNumber = n; }
void web4WakeLoop() { wakes++; }
void web4OnPairPrompt(uint32_t) {}
void web4OnTalk(const TalkState &) {}
void web4OnTalkClosed(uint8_t) {}
void web4OnAck(uint16_t, uint8_t) {}
void web4OnLine(uint8_t, const char *, const char *t) { notif = t; }
void web4OnNotification(const char *, const char *, const char *, Web4Buzz) {}
int web4OnSync(uint16_t, const uint8_t *, size_t) { return syncAnswer; }
size_t web4TalkLogFrame(uint8_t *, size_t, uint16_t, size_t) { return 0; }

// ---------- the phone ----------
static S un(const S &hex)
{
    uint8_t b[256];
    return S((const char *)b, web4HexBytes(hex.c_str(), b, sizeof(b)));
}
static S hexOf(const S &s)
{
    S o;
    char t[3];
    for (unsigned char c : s) snprintf(t, sizeof(t), "%02x", c), o += t;
    return o;
}
static void run(uint32_t ms = 0)  // the watch's loop for that long
{
    for (uint32_t end = fakeMs + ms;; fakeMs += 5) {
        bleLoop();
        if ((int32_t)(fakeMs - end) >= 0) return;
    }
}
static S put(const S &frame, uint32_t ms = 0)  // the phone writes; what the watch sent back, without its own PINGs
{
    up.clear();
    downFake->v.s = frame;
    downFake->cb->onWrite(downFake, phone);
    run(ms);
    S all;
    for (auto &f : up) if (f[1] != PIPE_PING) all += f;
    return all;
}
static S frame(uint8_t type, uint16_t seq, const S &p) { return S({(char)0xFF, (char)type, (char)(seq >> 8), (char)seq}) + p; }
static S seal(const S &key, const S &nonce, char way, const S &f)
{
    uint8_t h[32];
    S m = way + nonce + f;
    web4Hmac((const uint8_t *)key.data(), h, m.data(), m.size());
    return f + S((char *)h, 8);
}
static uint16_t links;
static void link(uint8_t who, const S &nonce)  // connects; the watch's nonce for it is the test's
{
    rngNext = nonce;
    phone.h = ++links;
    phone.who = NimBLEAddress(who);
    phone.enc = phone.auth = phone.bond = false;
    serverFake->cb->onConnect(serverFake, phone);
}
static void secured(bool good, bool bonded = true)  // the pairing or the encryption ended
{
    phone.enc = phone.auth = good;
    phone.bond = bonded;
    if (good && bonded && !NimBLEDevice::isBonded(phone.who)) bonds.push_back(phone.who.a.val[0]);
    serverFake->cb->onAuthenticationComplete(phone);
    run();
}
static void raise(uint16_t m) { serverFake->cb->onMTUChange(m, phone); run(); }
static void drop() { serverFake->gone(); run(); }
static S lastPing()
{
    for (size_t i = up.size(); i--;) if (up[i][1] == PIPE_PING) return up[i].substr(4);
    return "";
}
static S ask() { rngNext = V["watch_private"]; return put(V["ask"]); }
static void question() { ask(); put(V["show"]); }
static S sayNo(uint8_t r) { return frame(PIPE_KEY, 0x0102, S({4, (char)r})); }
static bool inFlash() { return nvs.count("web4key/k"); }

int main()
{
    std::ifstream in("test/u25_vectors.txt");
    for (S line; std::getline(in, line);) {
        std::istringstream w(line);
        S name, hex;
        if (!line.empty() && line[0] != '#' && (w >> name >> hex)) V[name] = un(hex);
    }
    CHECK(V.size() == 30);
    const S key = V["key"], nonce = V["nonce"], other(16, 0x55);

    // ---- a new watch: paired by his press, the app without a key ----
    bleBegin();
    run();
    link(1, nonce);
    serverFake->cb->onConfirmPassKey(phone, 123456);
    run();
    bleConfirm(true);
    up.clear();
    secured(true);
    CHECK(bleLinkHeld() && lastPing() == "w4");  // 23 bytes of room: the old PING
    up.clear();
    raise(247);
    CHECK(lastPing() == V["ping_no_key"].substr(4));
    CHECK(web4LinkConn() == WEB4_NO_APP);
    put(frame(PIPE_PONG, pingSeq, "w4"));  // today's app may answer with 2 bytes or all
    run(5);
    CHECK(web4LinkConn() == WEB4_LINKED);
    CHECK(put(frame(PIPE_PING, 9, "x")) == frame(PIPE_PONG, 9, "x"));
    CHECK(put(frame(PIPE_SYNC, 5, S("\x80") + "{}")) == frame(PIPE_ACK, 5, S(1, 0)));  // a SYNC's answer stays 1 byte
    syncAnswer = 1;
    CHECK(put(frame(PIPE_SYNC, 6, S("\x80") + "{")) == frame(PIPE_ACK, 6, S(1, 1)));
    put(frame(PIPE_LINE, 7, S("\x01\x02", 2) + "SaHello"));
    CHECK(notif == "Hello");
    CHECK(put(V["hid_home"]) == V["ack_wrong_seal"] && played.empty() && hidUnsealed == 1);
    CHECK(put(V["hid_home"].substr(0, 11)) == V["ack_wrong_seal"] && !busy);

    // ---- an ASK he did not open the watch for: 1 at once, nothing shown, no 10 s ----
    CHECK(ask() == sayNo(1) && !keyEx.open());
    put(V["show"]);
    CHECK(!asks && !asking);
    keyEnd();

    // ---- the row, the question, No; then Allow ----
    bleKeyOpen();
    CHECK(ask() == V["offer"]);
    CHECK(put(V["show"]) == "" && asking && asks == 1);
    CHECK(askedNumber == (uint32_t)atoi(V["number_ascii"].c_str()));
    up.clear();
    CHECK(bleKeyPress(false) && up.back() == V["answer_no"] && !inFlash());
    asking = false;
    CHECK(ask() == sayNo(4));
    run(10000);
    question();
    CHECK(asking);
    CHECK(put(V["hid_beat"]) == frame(PIPE_ACK, 0x0103, S(1, 1)));  // not a key until he allowed it
    up.clear();
    CHECK(bleKeyPress(true) && up.back() == V["answer_allowed"] && inFlash() && nvs["web4key/k"] == key);
    asking = false;
    up.clear();
    run();
    CHECK(lastPing() == V["ping_key"].substr(4));
    CHECK(ask() == sayNo(1) && !keyEx.open());  // his Allow ended the two minutes
    keyEnd();

    // ---- frame 14: the seal first, then the walls; the answer is sealed only for a right seal ----
    CHECK(put(V["hid_beat"]) == V["ack_beat"] && busy && played.empty());
    {
        S bad = V["hid_home"];
        bad[bad.size() - 1] ^= 1;
        uint32_t held = busyUntil;
        run(100);
        CHECK(put(bad) == V["ack_wrong_seal"] && played.empty() && busyUntil == held);
        CHECK(put(V["hid_home"]) == V["ack_home"]);  // the junk under its number moved no wall
        run(50);
        CHECK(played.size() == 2 && played[0].chr == 102 && played[0].b == S("\x40\x00", 2) && played[1].b == S(2, 0));
        CHECK(put(V["hid_home"]) == seal(key, nonce, 2, frame(PIPE_ACK, 0x0104, S(1, 2))));  // twice: late, and sealed
        CHECK(put(seal(key, nonce, 2, V["hid_point"].substr(0, V["hid_point"].size() - 8))) == frame(PIPE_ACK, 0x0105, S(1, 1)));  // the other way's seal
        CHECK(put(seal(key, nonce, 1, frame(PIPE_HID, 0x0106, S("\x09\x00\x00", 3)))) == seal(key, nonce, 2, frame(PIPE_ACK, 0x0106, S(1, 3))));
    }
    run(1100);
    bleLowPower(true);
    CHECK(put(V["hid_beat"]) == V["ack_beat_cannot"]);
    bleLowPower(false);
    subscribedAll = false;
    CHECK(put(V["hid_beat"]) == V["ack_beat_cannot"]);
    subscribedAll = true;
    run(1100);  // the same number again: the order wall forgets after a second
    CHECK(put(V["hid_beat"]) == V["ack_beat"]);
    run(9900);
    CHECK(busy);
    run(200);
    CHECK(!busy);
    raise(23);
    CHECK(put(V["hid_beat"]) == V["ack_beat"]);  // 13 bytes fit a link still at 23
    raise(247);

    // ---- the cable's line: unsealed, and word for word as before ----
    Serial.out.clear();
    bleHidSerial("ff0e0001000000");
    CHECK(Serial.out == "HID src=serial seq=1 kind=0 len=7 ack=0 sub_kbd=yes sub_cons=yes sub_mouse=yes queued=0\n");

    // ---- the two minutes run out; an exchange begun inside them does not ----
    bleKeyOpen();
    run(119990);
    question();
    CHECK(asking);
    run(59000);
    CHECK(asking && ask() == sayNo(4));
    up.clear();
    run(1100);
    CHECK(!asking && S(up.empty() ? "" : up[0]).substr(0, 1) == "\xFF");
    CHECK(Serial.out.find("KEY answer=2") != S::npos);
    CHECK(ask() == sayNo(1));
    keyEnd();

    // ---- the link drops under the question: it goes, and a tap on Allow in that moment stores nothing ----
    nvs["web4key/k"] = S(32, 7);
    keyLoad();
    bleKeyOpen();
    question();
    CHECK(asking);
    serverFake->gone();
    CHECK(!bleKeyPress(true) && nvs["web4key/k"] == S(32, 7));
    run();
    CHECK(!asking && !keyEx.open());
    nvs["web4key/k"] = key;
    keyLoad();

    // ---- the next connection: another nonce, so what was sealed for the last one is refused; his row still counts ----
    link(1, other);
    secured(true);
    raise(247);
    CHECK(put(V["hid_beat"]) == frame(PIPE_ACK, 0x0103, S(1, 1)));
    {
        S beat = V["hid_beat"].substr(0, 7);
        CHECK(put(seal(key, other, 1, beat)) == seal(key, other, 2, frame(PIPE_ACK, 0x0103, S(1, 0))));
    }
    CHECK(ask() == V["offer"]);
    keyEnd();

    // ---- the flash refuses the new key: 3, and the one before still holds ----
    bleKeyOpen();
    nvs["web4key/k"] = S(32, 7);
    keyLoad();
    nvsBroken = true;
    question();
    up.clear();
    CHECK(!bleKeyPress(true) && up.back() == sayNo(3) && keyHeld && !memcmp(keyNow, S(32, 7).data(), 32));
    nvsBroken = false;
    CHECK(ask() == V["offer"]);  // the two minutes still run, so he can try again
    keyEnd();

    // ---- the key goes with the last pairing, by whatever road, and only then ----
    auto restart = [&] {
        serverFake->gone();
        run();
        Serial.out.clear();
        bleBegin();
        run();
    };
    auto give = [&](std::vector<uint8_t> b) {
        nvs["web4key/k"] = key;
        bonds = b;
        restart();
    };
    give({1});
    CHECK(keyHeld && inFlash());  // a restart keeps it
    give({});                     // forgotten under an older image that does not know the key
    CHECK(!keyHeld && !inFlash() && Serial.out.find("KEY forget held=yes gone=yes") != S::npos);
    restart();
    CHECK(Serial.out.find("KEY") == S::npos);  // none held: nothing to say
    give({1});
    link(1, nonce);
    bonds.clear();  // NimBLE throws the old bond away when his phone pairs anew ...
    serverFake->cb->onConfirmPassKey(phone, 123456);
    run();
    bleConfirm(false);  // ... and this pairing is refused
    secured(false, false);
    CHECK(!keyHeld && !inFlash());
    give({1});
    link(1, nonce);
    bonds.clear();
    drop();  // the same, but the link just ends
    run(3000);  // seen when the watch advertises again
    CHECK(!keyHeld && !inFlash());
    give({1, 2});
    link(3, nonce);
    phone.enc = true;  // a stranger's pairing with no digits: its bond is deleted, his stay
    phone.bond = true;
    bonds.push_back(3);
    serverFake->cb->onAuthenticationComplete(phone);
    run();
    CHECK(bonds.size() == 2 && keyHeld && inFlash());
    give({1});
    link(1, nonce);
    bonds.clear();
    serverFake->cb->onConfirmPassKey(phone, 123456);
    run();
    bleConfirm(true);
    secured(true);
    CHECK(bleLinkHeld() && keyHeld);  // paired anew by his press: a pairing is left when it is over
    bleKeyOpen();
    raise(247);
    question();
    CHECK(asking);
    bleForget();
    run();
    CHECK(!asking && !keyHeld && !inFlash() && bonds.empty());

    // ---- the pairing question stands 30 s and no longer: main.cpp holds the screen on for as long ----
    give({});
    link(1, nonce);
    serverFake->cb->onConfirmPassKey(phone, 123456);
    run(29000);
    CHECK(blePairPending());
    run(1100);
    CHECK(!blePairPending());

    // ---- a phone with a bond comes back so fast that NimBLE tells of the encryption before the link (update 30) ----
    // NimBLE's connect event waits for the answer about the phone's features; the encryption does not wait for it.
    give({1});
    rngNext = nonce;
    phone.h = ++links;
    phone.who = NimBLEAddress(1);
    secured(true);
    CHECK(!bleLinkHeld());
    serverFake->cb->onConnect(serverFake, phone);
    run(100);
    CHECK(bleLinkHeld());

    // ---- "Phone control" off: 5, whatever he opened ----
    bleHidSetOn(false);
    give({1});
    link(1, nonce);
    secured(true);
    raise(247);
    bleKeyOpen();
    CHECK(ask() == sayNo(5));
    CHECK(keyHeld);

    // ---- an update starts with the question up ----
    bleHidSetOn(true);
    hidOff = false;
    give({1});
    link(1, nonce);
    secured(true);
    raise(247);
    bleKeyOpen();
    question();
    CHECK(asking);
    CHECK(bleQuiet() && !asking);

    // ---- nothing secret on the serial line, in any of it ----
    char n6[8], n33[8], low[12];
    snprintf(n6, sizeof(n6), "%06u", (unsigned)askedNumber);
    web4KeyDigits(n33, askedNumber);
    snprintf(low, sizeof(low), "%u", (unsigned)askedNumber);
    for (const S &secret : {hexOf(key).substr(0, 8), hexOf(nonce).substr(0, 8), hexOf(V["keyid"]), hexOf(V["proof"]).substr(0, 8), S(n6), S(n33), S(low)})
        CHECK(secret.size() > 4 && Serial.all.size() > 1000 && Serial.all.find(secret) == S::npos);
    return wrong ? 1 : (puts("ble_test ok"), 0);
}
