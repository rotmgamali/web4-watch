// PIPE.md "Update 25": the key he gives one app on the watch's own screen, and the seal every frame 14 on the pipe carries,
// so no other app on the phone can play keys through the watch. Mbed TLS does the arithmetic; the rest is plain, so
// test/u25_test.cpp runs all of it on any computer.
#pragma once
#include <string.h>
#include <mbedtls/ecdh.h>
#include <mbedtls/ecp.h>
#include <mbedtls/md.h>
#include <mbedtls/platform_util.h>
#include <mbedtls/sha256.h>
#include "web4_pipe.h"

enum PipeKeyKind : uint8_t { KEY_ASK = 1, KEY_OFFER = 2, KEY_SHOW = 3, KEY_ANSWER = 4 };
enum PipeKeyResult : uint8_t { KEY_ALLOWED = 0, KEY_NO = 1, KEY_NOBODY = 2, KEY_WRONG = 3, KEY_BUSY = 4, KEY_OFF = 5 };
static const size_t KEY_LEN = 32, KEY_PUB = 64, KEY_SALT = 16, KEY_NONCE = 16, KEY_SEAL = 8, KEY_PING_LEN = 23, KEY_OUT_MAX = 1 + KEY_PUB,
                    KEY_ACK_LEN = 1 + KEY_SEAL;
static const uint32_t KEY_SHOW_MS = 10000, KEY_PRESS_MS = 60000, KEY_AGAIN_MS = 10000, KEY_OPEN_MS = 120000;

typedef int (*KeyRng)(void *, unsigned char *, size_t);

// HMAC-SHA256 over up to three pieces.
inline bool web4Hmac(const uint8_t *key, uint8_t out[32], const void *a, size_t an, const void *b = nullptr, size_t bn = 0, const void *c = nullptr, size_t cn = 0)
{
    mbedtls_md_context_t m;
    mbedtls_md_init(&m);
    bool ok = !mbedtls_md_setup(&m, mbedtls_md_info_from_type(MBEDTLS_MD_SHA256), 1) && !mbedtls_md_hmac_starts(&m, key, KEY_LEN) &&
              !mbedtls_md_hmac_update(&m, (const uint8_t *)a, an) && (!bn || !mbedtls_md_hmac_update(&m, (const uint8_t *)b, bn)) &&
              (!cn || !mbedtls_md_hmac_update(&m, (const uint8_t *)c, cn)) && !mbedtls_md_hmac_finish(&m, out);
    mbedtls_md_free(&m);
    return ok;
}

inline bool web4Sha256(uint8_t out[32], const void *a, size_t an, const void *b, size_t bn, const void *c, size_t cn)
{
    mbedtls_sha256_context s;
    mbedtls_sha256_init(&s);
    bool ok = !mbedtls_sha256_starts(&s, 0) && !mbedtls_sha256_update(&s, (const uint8_t *)a, an) &&
              !mbedtls_sha256_update(&s, (const uint8_t *)b, bn) && !mbedtls_sha256_update(&s, (const uint8_t *)c, cn) &&
              !mbedtls_sha256_finish(&s, out);
    mbedtls_sha256_free(&s);
    return ok;
}

// All n bytes always looked at.
inline bool web4Same(const uint8_t *a, const uint8_t *b, size_t n)
{
    volatile uint8_t d = 0;
    for (size_t i = 0; i < n; i++) d = d | (a[i] ^ b[i]);
    return !d;
}

// The PING's payload: "w4", version 1, the held key's id (zeros: none), this connection's nonce. key null: none held.
inline void web4KeyPing(uint8_t out[KEY_PING_LEN], const uint8_t *key, const uint8_t *nonce)
{
    uint8_t h[32] = {};
    if (key && !web4Hmac(key, h, "web4 id 25", 10)) memset(h, 0, sizeof(h));
    out[0] = 'w', out[1] = '4', out[2] = 1;
    memcpy(out + 3, h, 4);
    memcpy(out + 7, nonce, KEY_NONCE);
}

// A seal's 32 bytes, of which 8 travel. way: 1 phone to watch, 2 watch to phone. frame: header and payload, without the seal.
inline bool web4KeySeal(uint8_t out[32], const uint8_t *key, const uint8_t *nonce, uint8_t way, const uint8_t *frame, size_t n)
{
    uint8_t head[1 + KEY_NONCE] = {way};
    memcpy(head + 1, nonce, KEY_NONCE);
    return web4Hmac(key, out, head, sizeof(head), frame, n);
}

// The answer to a frame 14 whose seal was right, as an ACK's payload: the result, then the seal of the ACK itself. Never for
// a frame that was not sealed: it would vouch for another app's junk under one of our numbers.
inline bool web4KeyAck(uint8_t out[KEY_ACK_LEN], const uint8_t *key, const uint8_t *nonce, uint16_t seq, uint8_t result)
{
    uint8_t f[PIPE_HDR + 1], h[32];
    size_t n = web4PipeBuild(f, sizeof(f), PIPE_PING_STREAM, PIPE_ACK, seq, &result, 1);
    if (!web4KeySeal(h, key, nonce, 2, f, n)) return false;
    out[0] = result;
    memcpy(out + 1, h, KEY_SEAL);
    return true;
}

// A frame 14 from the pipe: true when its last 8 bytes are the seal of the rest, made with this key on this connection;
// f is then update 21's frame, the seal gone. False: f is as it was, and nothing else of the watch may move.
inline bool web4KeyUnseal(const uint8_t *key, const uint8_t *nonce, PipeFrame &f)
{
    if (!key || f.len < 3 + KEY_SEAL) return false;
    size_t n = f.len - KEY_SEAL;
    uint8_t h[32];
    if (!web4KeySeal(h, key, nonce, 1, f.data - PIPE_HDR, PIPE_HDR + n) || !web4Same(h, f.data + n, KEY_SEAL)) return false;
    f.len = n;
    return true;
}

// One exchange at a time: ASK, OFFER, SHOW, his press, ANSWER. take() and answer() write a KEY payload to send back under
// the exchange's number and return its length (0: nothing to send). Nothing here outlives its exchange.
struct KeyExchange {
    enum Step : uint8_t { IDLE, OFFERED, ASKED } step = IDLE;
    bool saidNo = false, opened = false;  // opened: he pressed "Allow a phone" on the watch, at openAt
    uint16_t seq = 0;
    uint32_t at = 0, noAt = 0, openAt = 0, number = 0;  // number: the six digits, valid while asked()
    uint8_t commit[32], priv[32], pub[KEY_PUB], key[KEY_LEN];  // key: valid while asked()

    bool open() const { return step != IDLE; }
    bool asked() const { return step == ASKED; }
    void allowAsks(uint32_t now)
    {
        opened = true;
        openAt = now;
    }
    bool mayAsk(uint32_t now) const { return opened && now - openAt < KEY_OPEN_MS; }
    void reset()
    {
        step = IDLE;
        number = 0;
        mbedtls_platform_zeroize(priv, sizeof(priv));
        mbedtls_platform_zeroize(key, sizeof(key));
    }
    static size_t result(uint8_t *out, uint8_t r)
    {
        out[0] = KEY_ANSWER;
        out[1] = r;
        return 2;
    }

    // on: "Phone control" is on. An ASK is taken only within 2 minutes of allowAsks(). The curve's work is two multiplications at most in one call.
    size_t take(const PipeFrame &f, uint32_t now, bool on, KeyRng rng, void *ctx, uint8_t *out)
    {
        if (!f.len) return 0;
        if (f.data[0] == KEY_ASK && f.len == 1 + sizeof(commit)) {
            if (!on) return result(out, KEY_OFF);
            if (open()) return result(out, KEY_BUSY);
            if (!mayAsk(now)) return result(out, KEY_NO);  // he did not ask for this: nothing shown, no 10 s
            if (saidNo && now - noAt < KEY_AGAIN_MS) return result(out, KEY_BUSY);
            saidNo = false;
            if (!curve(nullptr, nullptr, rng, ctx)) return 0;  // no memory: the app's own wait ends it
            memcpy(commit, f.data + 1, sizeof(commit));
            seq = f.seq;
            at = now;
            step = OFFERED;
            out[0] = KEY_OFFER;
            memcpy(out + 1, pub, KEY_PUB);
            return 1 + KEY_PUB;
        }
        if (f.data[0] == KEY_SHOW && step == OFFERED && f.seq == seq) {
            const uint8_t *far = f.data + 1, *salt = far + KEY_PUB;
            uint8_t h[32], z[KEY_LEN], n[32];
            bool ok = f.len == 1 + KEY_PUB + KEY_SALT && web4Sha256(h, "web4 commit 25", 14, far, KEY_PUB, salt, KEY_SALT) &&
                      web4Same(h, commit, sizeof(h)) && curve(far, z, rng, ctx) && web4Sha256(h, far, KEY_PUB, pub, KEY_PUB, salt, KEY_SALT) &&
                      web4Hmac(z, n, "web4 number 25", 14, h, sizeof(h)) && web4Hmac(z, key, "web4 key 25", 11, h, sizeof(h));
            mbedtls_platform_zeroize(z, sizeof(z));
            if (!ok) {
                reset();
                return result(out, KEY_WRONG);
            }
            number = ((uint32_t)n[0] << 24 | n[1] << 16 | n[2] << 8 | n[3]) % 1000000;
            at = now;
            step = ASKED;
        }
        return 0;
    }

    // The end of a question. On KEY_ALLOWED the caller has already stored the key.
    size_t answer(uint8_t r, uint32_t now, uint8_t *out)
    {
        if (!asked()) return 0;
        uint8_t h[32];
        size_t n = result(out, r);
        if (r == KEY_ALLOWED && web4Hmac(key, h, "web4 kept 25", 12)) {
            memcpy(out + n, h, 8);
            n += 8;
        }
        if (r == KEY_ALLOWED) opened = false;
        if (r == KEY_NO) {
            saidNo = true;
            noAt = now;
        }
        reset();
        return n;
    }

    // True: nobody pressed in time, so the caller answers KEY_NOBODY. An OFFER with no SHOW ends here without a word.
    bool tooLate(uint32_t now)
    {
        if (step == OFFERED && now - at >= KEY_SHOW_MS) reset();
        opened = mayAsk(now);  // kept false, or the clock's wrap would open it again
        return asked() && now - at >= KEY_PRESS_MS;
    }

private:
    // far null: makes this exchange's own pair. Else z = the X both sides share, only if far is a point on the curve.
    bool curve(const uint8_t *far, uint8_t *z, KeyRng rng, void *ctx)
    {
        mbedtls_ecp_group g;
        mbedtls_ecp_point q;
        mbedtls_mpi d, x;
        mbedtls_ecp_group_init(&g);
        mbedtls_ecp_point_init(&q);
        mbedtls_mpi_init(&d);
        mbedtls_mpi_init(&x);
        uint8_t b[1 + KEY_PUB] = {4};
        size_t n = 0;
        bool ok = !mbedtls_ecp_group_load(&g, MBEDTLS_ECP_DP_SECP256R1);
        if (far) {
            memcpy(b + 1, far, KEY_PUB);
            ok = ok && !mbedtls_ecp_point_read_binary(&g, &q, b, sizeof(b)) && !mbedtls_ecp_check_pubkey(&g, &q) &&
                 !mbedtls_mpi_read_binary(&d, priv, sizeof(priv)) && !mbedtls_ecdh_compute_shared(&g, &x, &q, &d, rng, ctx) &&
                 !mbedtls_mpi_write_binary(&x, z, KEY_LEN);
        } else {
            ok = ok && !mbedtls_ecp_gen_keypair(&g, &d, &q, rng, ctx) && !mbedtls_mpi_write_binary(&d, priv, sizeof(priv)) &&
                 !mbedtls_ecp_point_write_binary(&g, &q, MBEDTLS_ECP_PF_UNCOMPRESSED, &n, b, sizeof(b)) && n == sizeof(b);
            if (ok) memcpy(pub, b + 1, KEY_PUB);
        }
        mbedtls_mpi_free(&x);
        mbedtls_mpi_free(&d);  // wiped as it goes
        mbedtls_ecp_point_free(&q);
        mbedtls_ecp_group_free(&g);
        return ok;
    }
};
