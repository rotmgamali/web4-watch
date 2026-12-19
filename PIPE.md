# The Bluetooth pipe between the watch and the Web4 Relay iPhone app (v1)

Proposed by the iPhone relay builder, 2026-12-19, for the pen to rule. It fills in what
`WATCH-BLUETOOTH-RELAY-2026-12-19.md` section 3 leaves open (UUIDs, byte order, numbers).
The app in `ios/` implements exactly this; the firmware must match it byte for byte.

## GATT

| What | UUID | Properties |
|---|---|---|
| Pipe service | `4B4B4ECA-8488-452D-B702-5F123379ECD9` | advertised |
| `DOWN` (phone to watch) | `D6F8A73D-885D-48D1-843E-3939D11F4C22` | `WRITE_NR \| WRITE_ENC` |
| `UP` (watch to phone) | `2069F8C6-B949-4B37-9DB3-5108D394A0D1` | `NOTIFY`, encrypted link only |

## Frame (both ways)

`stream(1) type(1) seq(2, big-endian)` then the payload, at most ATT MTU - 7 bytes
(240 at MTU 247; the phone uses `maximumWriteValueLength(.withoutResponse) - 4`).

| type | value | payload |
|---|---|---|
| `OPEN` | 1 | 1 byte: target |
| `DATA` | 2 | bytes |
| `CLOSE` | 3 | 0 or 1 byte: reason (0 normal, 1 target refused, 2 network failed, 3 protocol error) |
| `CREDIT` | 4 | 2 bytes big-endian: frames added (phone to watch only) |
| `PING` | 5 | any (echoed) |
| `PONG` | 6 | the `PING`'s payload |

- **Streams:** 0 and 1 only. `PING`/`PONG` use stream `0xFF` and ignore `seq` (a `PONG` echoes it).
- **seq:** per stream and per direction, starting at 0 with `OPEN` (watch) or the first frame (phone), +1 per frame, wrapping at 65536. A gap from the watch closes the stream with reason 3.
- **Targets:** 1 = the API: the phone opens plain TCP to `api.web4guru.com:443` and copies bytes both ways (the watch runs TLS itself). 2 = the phone's speech test (below), accepted only while the app's hidden test switch is on. Anything else: `CLOSE` reason 1.
- **Credits:** only the phone grants. After the TCP connection is ready the phone sends `CREDIT 16`. Each watch `DATA` uses one. When the watch's unused credit plus the frames the phone has not yet passed on falls to 8 or less, the phone grants enough to bring that sum back to 16 (so a slow server slows the watch). A `DATA` beyond its credit closes the stream with reason 3. The phone paces its own writes by iOS's write-without-response flow control.
- **CLOSE** from either side ends the stream; the phone drops the TCP connection.

## Target 2: the speech test (an experiment, relay design build 9)

- Watch `DATA`: one raw Opus packet each (no Ogg), 16 kHz mono, 20 ms (320 samples).
- An empty `DATA` ends an utterance. The phone finishes recognition, sends the final words back as UTF-8 in one or more `DATA` frames, then one empty `DATA`, and wipes the utterance's sound from memory.
- Sound is never written to disk and never sent anywhere but Apple's on-device recogniser. Only words leave the app, and only to the watch; the watch decides whether to send them on.

## The link stream's actions and sync (watch firmware 0.3.0 and the app's relay)

All on stream `0xFF`, no credit, no stream state.

| type | value | way | payload |
|---|---|---|---|
| `ACT` | 7 | watch to phone | `kind(1) part(1) idlen(1) id text-piece`; `seq` = the action's number; bit 7 of `part` on the last piece |
| `ACK` | 8 | both | 1 byte. Phone to watch, for an `ACT`: 0 delivered to Web4OS, 1 refused, 2 Web4OS not reached. Watch to phone, for a `SYNC`: 0 taken, 1 could not parse |
| `LINE` | 9 | phone to watch | `buzz(1) fromlen(1) from text` (buzz 0 none, 1 one short, 2 two short, 3 one long) |
| `SYNC` | 10 | phone to watch | `part(1) json-piece`, bit 7 on the last; the pieces joined are the minified UTF-8 JSON of `watch_sync`'s `result`, at most 24,000 bytes |

- `ACT` kinds: 1 answer a card (`id` = the card's `handle` from the last `SYNC`, text = the button's words) is
  `watch_card_answer {cardHandle, choice}`, the words matched against the card's `yes`, `no` or `options` as the watch
  folds them to ASCII; 3 a prompt and 7 words are `watch_say {text, nonce[, cardHandle]}`, the nonce kept until the door
  answers so a retry is the same turn; 2 puts the card on the phone as a local notification opening
  `https://app.web4guru.com/?card=<handle>` and calls no door.
- The phone answers each `ACT` once, within the watch's 10 s; on a refusal it also sends the door's plain `message` as a
  `LINE` (buzz 1). An answer that comes too late gets no `ACK`.
- The phone sends a `SYNC` when the link comes up (the watch's first `PING`), after every delivered `ACT`, and when
  `nextPollSec` has passed, judged at each `PING`; never the same bytes twice (a hash of the last sent).
