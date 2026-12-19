// The Bluetooth pipe's framing and credit counter, pure so test/logic_test.cpp checks them on any computer.
// Frame, both ways: stream(1) type(1) seq(2, big-endian) then up to MTU-7 payload bytes.
// The contract is PIPE.md (the iPhone app's, ruled by the pen), filling in the relay design's section 3.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum PipeType : uint8_t { PIPE_OPEN = 1, PIPE_DATA = 2, PIPE_CLOSE = 3, PIPE_CREDIT = 4, PIPE_PING = 5, PIPE_PONG = 6 };
static const size_t PIPE_HDR = 4;
static const uint8_t PIPE_STREAMS = 2;        // streams 0 and 1
static const uint8_t PIPE_PING_STREAM = 0xFF; // PING and PONG travel here and only here
static const uint8_t PIPE_TARGET_API = 1;
enum PipeClose : uint8_t { PIPE_CLOSE_NORMAL = 0, PIPE_CLOSE_REFUSED = 1, PIPE_CLOSE_NETWORK = 2, PIPE_CLOSE_PROTOCOL = 3 };

struct PipeFrame {
    uint8_t stream, type;
    uint16_t seq;
    const uint8_t *data;
    size_t len;
};

// False for a frame too short, of an unknown type, or on a stream that does not carry that type.
inline bool web4PipeParse(const uint8_t *b, size_t n, PipeFrame &f)
{
    if (!b || n < PIPE_HDR) return false;
    f.stream = b[0];
    f.type = b[1];
    f.seq = (uint16_t)((b[2] << 8) | b[3]);
    f.data = b + PIPE_HDR;
    f.len = n - PIPE_HDR;
    if (f.type < PIPE_OPEN || f.type > PIPE_PONG) return false;
    bool ping = f.type == PIPE_PING || f.type == PIPE_PONG;
    return ping ? f.stream == PIPE_PING_STREAM : f.stream < PIPE_STREAMS;
}

// Writes one frame into out; returns its length, or 0 if it does not fit.
inline size_t web4PipeBuild(uint8_t *out, size_t cap, uint8_t stream, uint8_t type, uint16_t seq, const uint8_t *data, size_t len)
{
    if (!out || cap < PIPE_HDR + len) return 0;
    out[0] = stream;
    out[1] = type;
    out[2] = seq >> 8;
    out[3] = seq & 0xFF;
    if (len) memcpy(out + PIPE_HDR, data, len);
    return PIPE_HDR + len;
}

// Payload room in one notification or write: the ATT header takes 3 bytes, the frame header 4.
inline size_t web4PipeMaxPayload(uint16_t mtu) { return mtu > 7 ? mtu - 7 : 0; }

// CREDIT carries a 2-byte big-endian count; anything else is not a grant.
inline bool web4PipeCreditCount(const PipeFrame &f, uint16_t &n)
{
    if (f.type != PIPE_CREDIT || f.len != 2) return false;
    n = (uint16_t)((f.data[0] << 8) | f.data[1]);
    return true;
}

// The phone grants frames on a stream; the watch spends one per DATA frame there and never sends DATA beyond them.
// Control frames (PONG, OPEN, CLOSE) are not counted, so a PING is always answered. One counter per stream.
struct PipeCredits {
    uint32_t n = 0;
    void grant(uint16_t k) { n = n + k > 65535 ? 65535 : n + k; }
    bool take()
    {
        if (!n) return false;
        n--;
        return true;
    }
    void reset() { n = 0; }
};

// Test mode: DATA on stream 0 carrying "BURST" and one count byte asks for that many patterned DATA frames.
inline bool web4PipeBurstCount(const PipeFrame &f, uint8_t &n)
{
    if (f.stream != 0 || f.type != PIPE_DATA || f.len != 6 || memcmp(f.data, "BURST", 5) != 0) return false;
    n = f.data[5];
    return true;
}

// Test burst pattern: byte i of the frame with sequence s is (s + i) & 0xFF, so the phone can check order and content.
inline void web4PipeFill(uint8_t *p, size_t len, uint16_t seq)
{
    for (size_t i = 0; i < len; i++) p[i] = (uint8_t)(seq + i);
}
