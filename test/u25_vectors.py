#!/usr/bin/env python3
"""Makes u25_vectors.txt from PIPE.md "Update 25", with nothing but Python's own library.
Its keys are RFC 5903 section 8.1's published test pairs (never real ones), so the curve arithmetic is checked here.
    python3 test/u25_vectors.py > test/u25_vectors.txt"""
import hashlib
import hmac

P = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
G = (0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296,
     0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5)


def add(a, b):
    if a is None or b is None:
        return a or b
    if a[0] == b[0]:
        if a[1] != b[1]:
            return None
        m = (3 * a[0] * a[0] - 3) * pow(2 * a[1], -1, P)
    else:
        m = (b[1] - a[1]) * pow(b[0] - a[0], -1, P)
    x = (m * m - a[0] - b[0]) % P
    return x, (m * (a[0] - x) - a[1]) % P


def mul(k, p):
    out = None
    while k:
        if k & 1:
            out = add(out, p)
        p = add(p, p)
        k >>= 1
    return out


def b(n, size=32):
    return n.to_bytes(size, "big")


def mac(key, *parts):
    return hmac.new(key, b"".join(parts), hashlib.sha256).digest()


phone = 0xC88F01F510D9AC3F70A292DAA2316DE544E9AAB8AFE84049C62A9C57862D1433
watch = 0xC6EF9C5D78AE012A011164ACB397CE2088685D8F06BF9BE0B283AB46476BEE53
pp, wp = mul(phone, G), mul(watch, G)
shared = mul(phone, wp)
assert shared == mul(watch, pp)
assert pp[0] == 0xDAD0B65394221CF9B051E1FECA5787D098DFE637FC90B9EF945D0C3772581180
assert wp[0] == 0xD12DFB5289C8D4F81208B70270398C342296970A0BCCB74C736FC7554494BF63
assert shared[0] == 0xD6840F6B42F6EDAFD13116E0E12565202FEF8E9ECE7DCE03812464D04B9442DE

phone_pub, watch_pub, z = b(pp[0]) + b(pp[1]), b(wp[0]) + b(wp[1]), b(shared[0])


def digits(salt):
    h = hashlib.sha256(phone_pub + watch_pub + salt).digest()
    return h, int.from_bytes(mac(z, b"web4 number 25", h)[:4], "big") % 1_000_000


# the first salt whose number starts with a zero, so a side that drops it fails here
salt = next(s for s in (bytes([i]) * 16 for i in range(256)) if digits(s)[1] < 100_000)
h, number = digits(salt)
key = mac(z, b"web4 key 25", h)
nonce = bytes(range(0x10, 0x20))
keyid, proof = mac(key, b"web4 id 25")[:4], mac(key, b"web4 kept 25")[:8]


def frame(kind, seq, payload):
    return bytes([0xFF, kind]) + b(seq, 2) + payload


def sealed(seq, payload):
    f = frame(14, seq, payload)
    return f + mac(key, b"\x01", nonce, f)[:8]


def ack(seq, result):  # the watch's answer to a HID whose seal was right
    f = frame(8, seq, bytes([result]))
    return f + mac(key, b"\x02", nonce, f)[:8]


rows = [
    ("phone_private", b(phone)), ("watch_private", b(watch)), ("phone_public", phone_pub), ("watch_public", watch_pub),
    ("salt", salt), ("commit", hashlib.sha256(b"web4 commit 25" + phone_pub + salt).digest()), ("shared", z), ("h", h),
    ("number_ascii", b"%06d" % number), ("key", key), ("keyid", keyid), ("nonce", nonce), ("proof", proof),
    ("ping_no_key", frame(5, 7, b"w4\x01" + bytes(4) + nonce)), ("ping_key", frame(5, 8, b"w4\x01" + keyid + nonce)),
    ("ask", frame(15, 0x0102, b"\x01" + hashlib.sha256(b"web4 commit 25" + phone_pub + salt).digest())),
    ("offer", frame(15, 0x0102, b"\x02" + watch_pub)), ("show", frame(15, 0x0102, b"\x03" + phone_pub + salt)),
    ("answer_allowed", frame(15, 0x0102, b"\x04\x00" + proof)), ("answer_no", frame(15, 0x0102, b"\x04\x01")),
    ("hid_beat", sealed(0x0103, bytes.fromhex("000005"))),                      # kind 0, age 5
    ("hid_home", sealed(0x0104, bytes.fromhex("01000c0c000040"))),              # consumer Menu, age 12
    ("hid_point", sealed(0x0105, bytes.fromhex("03004601fffe012cff"))),        # button 1, -2, 300, wheel -1, age 70
    ("hid_type", sealed(0xFFFF, b"\x02\x00\x00" + b"Hi there")),
    ("ack_beat", ack(0x0103, 0)), ("ack_beat_cannot", ack(0x0103, 1)), ("ack_home", ack(0x0104, 0)),
    ("ack_point_old", ack(0x0105, 2)), ("ack_type_full", ack(0xFFFF, 4)),
    ("ack_wrong_seal", frame(8, 0x0104, b"\x01")),                             # unsealed: the app ignores it
]
print("# PIPE.md \"Update 25\": made by test/u25_vectors.py. `name hex`. The keys are RFC 5903's published test keys.")
for name, value in rows:
    print(name, value.hex())
