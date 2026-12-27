// PIPE.md "Update 25" on the watch's side: the key given on its screen, the seal on frame 14, the beat, all against the
// vectors the app's tests read too (test/u25_vectors.txt), with the watch's own code and Mbed TLS's own arithmetic:
//   sh test/u25_test.sh <an Mbed TLS source folder>
// Red first: -DBASE keeps only the asserts written in update 23's names (the parser takes type 15, the beat is a command,
// the slow advertising waits); it builds against update 23's headers and fails there. The rest has no names there at all.
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include "web4_pipe.h"
#ifndef BASE
#include "web4_batt.h"
#include "web4_key.h"
#include "web4_logic.h"
#endif

typedef std::string S;
static std::map<S, S> V;

static S un(const S &hex)
{
    uint8_t b[256];
    size_t n = web4HexBytes(hex.c_str(), b, sizeof(b));
    assert(n);
    return S((const char *)b, n);
}
static const uint8_t *u8(const S &s) { return (const uint8_t *)s.data(); }
static bool parse(const S &s, PipeFrame &f) { return web4PipeParse(u8(s), s.size(), f); }

#ifndef BASE
// The vectors' private key comes out first, then a count: what the curve's own blinding asks for.
struct Rng {
    S first;
    uint8_t n = 1;
};
static int rng(void *p, unsigned char *out, size_t len)
{
    Rng *r = (Rng *)p;
    for (size_t i = 0; i < len; i++) out[i] = i < r->first.size() ? r->first[i] : r->n++;
    r->first.clear();
    return 0;
}
static S framed(uint16_t seq, const uint8_t *p, size_t n)
{
    uint8_t b[128];
    return S((const char *)b, web4PipeBuild(b, sizeof(b), PIPE_PING_STREAM, PIPE_KEY, seq, p, n));
}
// Hands the exchange a frame; its answer as a whole frame, or "".
static S give(KeyExchange &x, const S &frame, uint32_t now, bool on = true)
{
    PipeFrame f;
    assert(parse(frame, f));
    Rng r{V["watch_private"]};
    uint8_t out[KEY_OUT_MAX];
    size_t n = x.take(f, now, on, rng, &r, out);
    return n ? framed(f.seq, out, n) : "";
}
static S say(uint16_t seq, uint8_t result)
{
    uint8_t p[2] = {4, result};
    return framed(seq, p, 2);
}
static S press(KeyExchange &x, uint8_t result, uint32_t now)
{
    uint8_t out[KEY_OUT_MAX];
    uint16_t seq = x.seq;
    size_t n = x.answer(result, now, out);
    return n ? framed(seq, out, n) : "";
}
#endif

int main(int argc, char **argv)
{
    std::ifstream in(argc > 1 ? argv[1] : "test/u25_vectors.txt");
    for (S line; std::getline(in, line);) {
        std::istringstream w(line);
        S name, hex;
        if (line.empty() || line[0] == '#' || !(w >> name >> hex)) continue;
        V[name] = un(hex);
    }
    assert(V.size() == 30);
    PipeFrame f;
    HidCmd c;

    // the frames: 15 on the link stream only, 13 and 16 still unknown; the beat is a command with nothing behind its age
    assert(parse(V["ask"], f) && f.type == 15 && f.seq == 0x0102 && f.len == 33);
    assert(!parse(S("\x00\x0F\x01\x02\x01", 5), f) && !parse(S("\xFF\x10\x00\x00", 4), f) && !parse(S("\xFF\x0D\x00\x00", 4), f));
    assert(parse(S("\xFF\x0E\x01\x03\x00\x00\x05", 7), f) && web4PipeHid(f, c) && c.kind == 0 && c.age == 5);
    assert(parse(S("\xFF\x0E\x01\x03\x00\x00\x05\x00", 8), f) && !web4PipeHid(f, c));

#ifndef BASE
    const S key = V["key"], nonce = V["nonce"];

    // the PING
    uint8_t p[KEY_PING_LEN];
    web4KeyPing(p, nullptr, u8(nonce));
    assert(S((char *)p, sizeof(p)) == V["ping_no_key"].substr(4));
    web4KeyPing(p, u8(key), u8(nonce));
    assert(S((char *)p, sizeof(p)) == V["ping_key"].substr(4));

    // the exchange, byte for byte, and what he sees
    {
        KeyExchange x;
        x.allowAsks(900);
        assert(give(x, V["ask"], 1000) == V["offer"] && x.open() && !x.asked());
        assert(give(x, V["show"], 10900) == "" && x.asked());
        char n[8];
        web4KeyDigits(n, x.number);
        assert(S(n) == V["number_ascii"].substr(0, 3) + " " + V["number_ascii"].substr(3));
        assert(S((char *)x.key, KEY_LEN) == key);
        // busy: a second ASK is answered 4 under its own number and changes nothing; a second SHOW is dropped
        S other = V["ask"];
        other[3] = 9;
        assert(give(x, other, 12000) == say(0x0109, 4) && x.asked() && S((char *)x.key, KEY_LEN) == key);
        assert(give(x, V["show"], 12000) == "" && x.asked());
        assert(press(x, 0, 13000) == V["answer_allowed"] && !x.open());
        for (uint8_t b : x.key) assert(!b);  // nothing of it stays behind
        for (uint8_t b : x.priv) assert(!b);
        assert(press(x, 0, 13000) == "");    // a press with no question open says nothing
        // his Allow ended the two minutes: the next ask needs his press again, and then starts at once
        assert(give(x, V["ask"], 13001) == say(0x0102, 1) && !x.open());
        x.allowAsks(13002);
        assert(give(x, V["ask"], 13002) == V["offer"]);
    }
    // No, then ten seconds of 4
    {
        KeyExchange x;
        x.allowAsks(0);
        give(x, V["ask"], 1000);
        give(x, V["show"], 1100);
        assert(press(x, 1, 5000) == V["answer_no"] && !x.open());
        assert(give(x, V["ask"], 14999) == say(0x0102, 4) && !x.open());
        assert(give(x, V["ask"], 15000) == V["offer"]);  // a No does not end the two minutes
    }
    // an ASK only within 2 minutes of his press on the watch: else 1 at once, which starts nothing, not the 10 s either
    {
        KeyExchange x;
        assert(give(x, V["ask"], 5) == say(0x0102, 1) && !x.open());
        x.allowAsks(0xFFFFFF00u);  // over the wrap
        assert(give(x, V["ask"], 6, false) == say(0x0102, 5));
        assert(give(x, V["ask"], 0xFFFFFF00u + 119999) == V["offer"]);
        S other = V["ask"];
        other[3] = 9;
        assert(give(x, other, 0xFFFFFF00u + 120001) == say(0x0109, 4));  // one is open: busy, as inside the two minutes
        // begun inside them, it runs to its own end
        assert(!x.tooLate(0xFFFFFF00u + 120001) && give(x, V["show"], 0xFFFFFF00u + 120002) == "" && x.asked());
        assert(press(x, 1, 0xFFFFFF00u + 130000) == V["answer_no"]);
        assert(give(x, V["ask"], 0xFFFFFF00u + 130001) == say(0x0102, 1) && !x.open());
        x.allowAsks(1000);
        assert(!x.tooLate(1000 + 119999) && x.mayAsk(1000 + 119999) && !x.mayAsk(1000 + 120000));
        x.tooLate(1000 + 120000);
        assert(!x.mayAsk(1001));  // over for good: 49 days on, the clock's wrap does not open it again
        x.allowAsks(2000);
        x.reset();  // a dropped link does not end them
        assert(x.mayAsk(2001));
    }
    // the clocks: 10 s for SHOW, then nothing is said; 60 s for him, then 2
    {
        KeyExchange x;
        x.allowAsks(0xFFFFFF00u);
        give(x, V["ask"], 0xFFFFFF00u);  // over the wrap
        assert(!x.tooLate(0xFFFFFF00u + 9999) && x.open());
        assert(!x.tooLate(0xFFFFFF00u + 10000) && !x.open());
        assert(give(x, V["show"], 20000) == "" && !x.asked());  // no open exchange
        give(x, V["ask"], 20000);
        give(x, V["show"], 25000);
        assert(!x.tooLate(25000 + 59999) && x.asked());
        assert(x.tooLate(25000 + 60000) && press(x, 2, 85000) == say(0x0102, 2) && !x.open());
        assert(give(x, V["ask"], 85001) == V["offer"]);
        x.reset();  // the link dropped
        assert(!x.open() && give(x, V["show"], 85002) == "");
    }
    // 3: another half than the one promised, another salt, a point off the curve, a short SHOW; 5: switched off
    {
        for (int at : {5, 40, 70, 84, -1}) {
            KeyExchange x;
            x.allowAsks(1000);
            give(x, V["ask"], 1000);
            S s = V["show"];
            if (at < 0) s.resize(60);
            else s[at] ^= 1;
            assert(give(x, s, 1100) == say(0x0102, 3) && !x.open());
        }
        KeyExchange x;
        x.allowAsks(1000);
        S pub = V["phone_public"], salt = V["salt"];
        pub[63] ^= 1;  // the promise holds, the point does not
        uint8_t h[32];
        S all = S("web4 commit 25") + pub + salt;
        assert(mbedtls_sha256(u8(all), all.size(), h, 0) == 0);
        give(x, S("\xFF\x0F\x01\x02\x01", 5) + S((char *)h, 32), 1000);
        assert(give(x, S("\xFF\x0F\x01\x02\x03", 5) + pub + salt, 1100) == say(0x0102, 3) && !x.open());
        S late = V["show"];
        late[3] = 7;
        give(x, V["ask"], 2000);
        assert(give(x, late, 2100) == "" && x.open() && !x.asked());  // another exchange's number
        x.reset();
        assert(give(x, V["ask"], 1000, false) == say(0x0102, 5) && !x.open());
        assert(give(x, V["ask"].substr(0, 36), 1000) == "" && !x.open());  // a broken ASK
        assert(give(x, V["offer"], 1000) == "" && give(x, V["answer_no"], 1000) == "");  // the watch's own kinds, sent to it
    }

    // the seal: each vector opens to update 21's frame; a changed byte anywhere, another key, nonce or none does not
    for (const char *name : {"hid_beat", "hid_home", "hid_point", "hid_type"}) {
        S s = V[name];
        assert(parse(s, f) && web4KeyUnseal(u8(key), u8(nonce), f) && f.len == s.size() - 12 && web4PipeHid(f, c));
        assert(parse(s, f) && !web4KeyUnseal(nullptr, u8(nonce), f) && f.len == s.size() - 4);
        assert(!web4KeyUnseal(u8(nonce + nonce), u8(nonce), f) && !web4KeyUnseal(u8(key), u8(V["salt"]), f));
        for (size_t i = 2; i < s.size(); i++) {
            S t = s;
            t[i] ^= 0x80;
            assert(parse(t, f) && !web4KeyUnseal(u8(key), u8(nonce), f));
        }
        assert(parse(s.substr(0, s.size() - 1), f) && !web4KeyUnseal(u8(key), u8(nonce), f));
    }
    {
        S longest = S("\xFF\x0E\x00\x01\x02\x00\x00", 7) + S(HID_TYPE_MAX, 'a'), m = S("\x01") + nonce + longest;
        uint8_t h[32];
        assert(web4Hmac(u8(key), h, m.data(), m.size()));
        longest += S((char *)h, 8);
        assert(parse(longest, f) && f.len == 211 && web4KeyUnseal(u8(key), u8(nonce), f) && web4PipeHid(f, c) && c.len == 200);
    }
    assert(parse(S("\xFF\x0E\x00\x01", 4) + S(10, 0), f) && !web4KeyUnseal(u8(key), u8(nonce), f));  // under 11 bytes

    // the answer to a sealed frame 14 is sealed the other way, over the ACK's own header and the same nonce
    for (auto &a : std::map<S, int>{{"ack_beat", 0}, {"ack_beat_cannot", 1}, {"ack_home", 0}, {"ack_point_old", 2}, {"ack_type_full", 4}}) {
        S s = V[a.first];
        uint8_t o[KEY_ACK_LEN], b[32];
        web4KeyAck(o, u8(key), u8(nonce), (uint16_t)((uint8_t)s[2] << 8 | (uint8_t)s[3]), a.second);
        assert(S((char *)b, web4PipeBuild(b, sizeof(b), PIPE_PING_STREAM, PIPE_ACK, (uint16_t)((uint8_t)s[2] << 8 | (uint8_t)s[3]), o, sizeof(o))) == s);
        assert(parse(s, f) && !web4KeyUnseal(u8(key), u8(nonce), f));  // turned round it opens nothing
    }

    // the beat: the walls hold for it, it is never queued, and it answers whether the phone listens
    {
        HidGate g;
        HidQueue q;
        bool kept;
        c = HidCmd();
        c.age = 5;
        assert(web4HidAdmit(g, q, c, 10, 0, 1000, true, kept) == HID_ACK_TAKEN && !q.count && !kept);
        assert(web4HidAdmit(g, q, c, 10, 0, 1001, true, kept) == HID_ACK_LATE);
        assert(web4HidAdmit(g, q, c, 11, 0, 1002, false, kept) == HID_ACK_REFUSED);
        c.age = 1001;
        assert(web4HidAdmit(g, q, c, 12, 0, 1003, true, kept) == HID_ACK_LATE);
        c.age = 0;
        for (int i = 0; i < HID_QUEUE; i++) q.push(HidCmd());
        assert(web4HidAdmit(g, q, c, 13, 0, 1004, true, kept) == HID_ACK_TAKEN && q.count == HID_QUEUE);  // a full queue is no bar
    }

    // the switch from fast to slow advertising never cuts the wait after a refused pairing short
    assert(web4AdvSlow(false, true, false, 101, 100) && !web4AdvSlow(false, true, false, 100, 100));
    assert(!web4AdvSlow(false, true, true, 101, 100));
    assert(!web4AdvSlow(true, true, false, 101, 100) && !web4AdvSlow(false, false, false, 101, 100));
#endif
    puts("u25_test ok");
    return 0;
}
