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

## Proposed addition, not built (watch firmware builder, v1a, 2026-12-19): updates over the pipe

A hook so the app can carry a firmware update when the watch has no Wi-Fi. Nothing below is in the watch or
the app yet; the app's own `PIPE.md` needs the same lines once the pen rules them.

- **Target 3 = update.** The watch sends `OPEN` target 3 when it wants to check for an update and the phone is
  its only road. The phone fetches the same manifest the watch would fetch over Wi-Fi (`{"seq","version","size",
  "sha256","url"}`) from the address the pen gives the app, and answers on that stream with one `DATA` frame
  holding the manifest's bytes, then the image as `DATA` frames, then `CLOSE` reason 0. If it has nothing, it
  sends `CLOSE` reason 2.
- The watch grants nothing here: as on every stream, only the phone grants credit, and it is the watch that
  sends the `OPEN`, so the image comes phone to watch, paced by write-without-response flow control.
- The watch applies the same rules as over Wi-Fi: only a higher `seq` that has not failed before, size within
  the 3 MB slot, sha256 checked before the slot is switched, rollback if the new image is not healthy.
- Open for the pen: over Wi-Fi the manifest is trusted because it comes over HTTPS from a pinned address; over
  the pipe it would come from the phone, so the sha256 then guards only against a damaged transfer, not against
  a phone that lies. A signature on the manifest, checked on the watch with a public key in the image, closes
  that on every road.

## Additions (v1c, watch firmware 0.3.0, update 4): built in the watch, not yet in the app

Three frame types, numbered after the existing ones, all on the link stream `0xFF` like `PING`/`PONG` (no credit,
no stream state). The app needs all three before any action on the watch can show "Sent".

| type | value | way | payload |
|---|---|---|---|
| `ACT` | 7 | watch to phone | `kind(1) part(1) idlen(1) id text-piece` |
| `ACK` | 8 | phone to watch | 1 byte: 0 delivered to Web4OS, 1 refused, 2 Web4OS not reached |
| `LINE` | 9 | phone to watch | `buzz(1) fromlen(1) from text` |

- **ACT** is one action from the watch's screens. `seq` is the action's own number (the watch counts 1, 2, ...).
  `kind`: 1 answer a card (`id` = the card, text = the button's words in v1c; since v1d the choice, see below), 2 put the card on the phone
  (`id` = the card, no text), 3 a prompt from the menu (no id, text = the prompt word for word), 7 words he said or
  tapped (text = the words, `id` = the card they answer or empty). `part` is the piece's index with bit 7 set on the
  last piece; every piece repeats kind and id, and the phone joins the text pieces of one `seq` in order (a text
  longer than one frame is cut into pieces of MTU - 7 - 3 - idlen bytes). Text is plain ASCII today.
- **ACK** answers one `ACT` (same `seq`), once, after its last piece, when the app knows the outcome. The watch
  shows "Sent" only on result 0; anything else, or no `ACK` within 10 s, shows "Not sent". An `ACK` after the
  10 s is ignored. A watch screen that opens on the phone ("Open on phone") appears only after result 0.
- **LINE** is a line from the OS agent, shown on the watch with its buzz: 0 none, 1 one short (to know), 2 two
  short (needs you), 3 one long (something is down). `from` and `text` are UTF-8; the watch folds them to ASCII.
- Cards, the Now list and the prompt menu have no frame yet: they come from the watch door on bb-api, which is not
  built. Until then the watch shows its empty states ("Nothing needs you").

Not new frames, but behaviour the app must keep:
- **The watch now sends `PING`** (stream `0xFF`, payload `w4`) every 15 s once the link is paired and `UP` is
  subscribed, and calls the app "answering" while a matching `PONG` came within 40 s. The app already answers
  `PING` with `PONG` (`Pipe.swift`). No `PONG`: the watch says "Open the phone app".
- `DOWN` now needs an authenticated link (`WRITE_AUTHEN`): the bond must come from the six-digit numeric
  comparison. A Just Works bond is deleted and dropped.
- The watch resets a stream's `seq` to 0 when it is closed (either side), so a new `OPEN` starts at 0.
- The app shows "connected" before the pairing is accepted on the watch; it should wait for the encrypted,
  bonded link (the first `PONG` is a good sign) before it says so.

## Additions (v1d, watch firmware 0.4.0, update 5): SYNC, built in the watch, not yet in the app

One frame type on the link stream `0xFF`, numbered after v1c's three.

| type | value | way | payload |
|---|---|---|---|
| `SYNC` | 10 | phone to watch | `part(1) json-piece` |

- **What it carries:** the watch door's `watch_sync` answer: the `result` object exactly as the door sent it, minified
  UTF-8 JSON, not re-encoded. At most 24,000 bytes joined.
- **Pieces:** every piece of one `SYNC` has the same `seq`. `part` counts from 0 (bits 0-6) and bit 7 is set on the
  last piece. A piece is at most MTU - 7 - 1 bytes of JSON, and a `SYNC` has at most 128 pieces (a 129th would be
  part 0, which starts anew): at MTU 247 that is 30,592 bytes, room for the 24,000; at a smaller MTU (185: 22,656
  bytes) the largest answers do not fit and are refused with ACK 1.
- **The watch's rules:** a piece with `part` 0 starts a new `SYNC` and drops a half-built one; so does a piece with a
  new `seq`. A piece out of order, or more than 24,000 bytes, drops the `SYNC`. Nothing is drawn until the last piece
  is in and the whole JSON is read; the screens then change all at once.
- **ACK, watch to phone** (same `seq`, payload 1 byte), once per `SYNC`: **0** taken, **1** not taken (not JSON, not an
  object, a piece missing or out of order, or too big); the watch keeps what it had. After a 1 the phone should send
  the answer again (the same bytes are fine: the watch did not take them).
- **Fields read** (anything else is ignored; a missing field is empty; a field of the wrong type is empty; text is
  folded to ASCII and cut to its bound, never overflowing):

| field | watch's bound | if wrong |
|---|---|---|
| `waiting` | integer 0 or more | 0 |
| `cards` | first 10 objects | not an array: none; a non-object item: skipped |
| `cards[].handle` | printable ASCII, at most 128, sent back unchanged | "" (the card is shown, nothing can be sent about it) |
| `cards[].from`, `when`, `title`, `text` | 24, 16, 160, 2000 | "" |
| `cards[].more` | boolean | false |
| `cards[].answer` | exactly `"here"` | anything else is `"phone"` |
| `cards[].yes`, `no` | 40 each, read only when `answer` is `here`; `no` only with a `yes` | "" |
| `cards[].options` | first 3 strings, read only when `answer` is `here` | an option that is not text, or both `yes` and `options`: the card is answered on the phone |
| `now` | first 10 objects; `title` 120, `state` one of `working` / `waiting` / `needs you`, `card` a handle | state "" (grey) |
| `prompts` | first 8 objects; `label` 28, `hint` 60, `text` 300 | a prompt without label or text is left out |
| `line` | object with integer `n` (0 to 4294967295); `text` 400, `more` | no line |
| `zone` | 40 | "" (the clock shows UTC and says so) |
| `nextPollSec` | 60 to 3600 | 300 |

- **Buzz** (the watch's): two short when a card `handle` it has not seen arrives (`answer` either value); one short when
  `line.n` grows, and the line is shown as a notification from "Your CEO" (with "The rest is on your phone." when
  `more`); nothing on the first `SYNC` after the link comes up (old news); the seen handles and the last `n` survive a
  restart. `LINE` (9) stays for lines that are not from a sync.
- **Stale:** no `SYNC` for 3 x `nextPollSec` while linked: Home says "Open the phone app". Without the link, or then,
  the lists show what was last known with "as of <time>".
- **ACT kind 1 now carries the choice** (was: the button's words): `"yes"`, `"no"`, or the option's number `"1"` to
  `"3"`, with `id` = the card's `handle`, ready for `watch_card_answer {cardHandle, choice}` (a number goes to the door
  as an integer). Kind 2 is only for a card the door marked `phone`; kind 3 sends the prompt's `text`.
