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

## Target 4: live talk, copied from the app's PIPE.md (web4-watch-relay-5 `237d72a`, talk read should 6). The watch builds exactly this (firmware 0.5.0 on); the app's copy is the source.


The watch's microphone streams to the phone between two double presses; the phone turns it into words on the phone
(Apple's on-device recogniser only) and sends each finished phrase to the door. Design:
`wearable/WATCH-LIVE-TALK-DESIGN-2026-12-19.md` sections 1 to 4, with the pen's rulings (quiet limit 10 minutes, cap 60
minutes). Sound never leaves the phone and is never written to disk; only words go on.

### The stream

- **`OPEN`** on stream 0 or 1, `seq` 0, payload `target(1) format(1)`: target **4**; format **1** = Opus, **2** = IMA-ADPCM.
  One talk at a time: a second `OPEN` 4 while one is open gets `CLOSE` reason 1.
  - Live talk switched off in the app, or a format the phone does not know (or no format byte): the phone sends
    `TALK` state 2 (why 9 or 7, below) and then `CLOSE` reason 1. Nothing else is opened.
  - Otherwise the phone grants **`CREDIT 32`** at once (no far end to wait for).
- **Credits:** 32 frames (1.9 s of Opus). A frame is passed on when it is decoded and handed to the recogniser (at once on
  arrival). When the watch's unused credit plus the frames not yet passed on falls to **16** or less, the phone grants
  enough to bring the sum back to 32. A `DATA` beyond its credit, or a `seq` gap, closes the stream with reason 3 (as for
  every stream).
- **`DATA`, format 1 (Opus):** `lost(1)` then 1 to 3 of `len(1) packet`. **More than 3 packets is unreadable**: the phone
  counts the frame as dropped (60 ms of silence), never decodes it. Each packet is one raw Opus packet (no Ogg),
  16 kHz mono, 20 ms, speech mode, CBR 24 kbit/s (60 bytes), no DTX, no FEC. Three packets a frame (184 bytes) every 60 ms.
- **`DATA`, format 2 (IMA-ADPCM, 16 kHz mono):** `lost(1)` then one block in the WAV (Microsoft IMA) layout:
  `sample0(2, int16 little-endian) index(1, 0..88) 0(1)` then 4-bit codes, low nibble first; the block holds
  1 + 2 x (bytes - 4) samples, sample0 first. Suggested: a 164-byte block (321 samples, about 20 ms) per frame.
- **`lost`**: frames the watch dropped from its ring since the previous `DATA` of this stream (0 to 255, saturating). The
  phone feeds `lost` times this frame's length of silence before the frame, so the recogniser's timing holds, **but at
  most 50 frames of silence (about 3 s) for one `DATA`**; it still counts the full `lost`. The phone also never holds more
  than 60 s of sound, by the clock and by the sound's own length. A frame the
  phone cannot read (a `len` past the end, a block under 5 bytes) is counted as dropped and fed as 60 ms of silence.
- An empty `DATA` is ignored (a talk has no utterance end; phrases are found by the phone).
- **`CLOSE` from the watch** on a talk stream ends the talk; its reason byte says why the microphone stopped:
  **0** his double press, **4** quiet for 10 minutes, **5** the 60-minute cap, **6** the watch gave up (no frame accepted for
  3 s), **7** battery or heat. A link drop counts as 6. The phone tells the door the talk ended, with that why.
- After it sends `TALK` state 2 the phone sends `CLOSE` reason 0 on the talk stream; the watch has already stopped the
  microphone on the `TALK`.

### `TALK` = 11, phone to watch (stream `0xFF`, no credit; `seq` is the phone's link counter, shared with `LINE` and `SYNC`)

`state(1) why(1) heard(2) sent(2) taken(2) text`, numbers big-endian, saturating at 65535.

| state | meaning |
|---|---|
| 0 | no talk |
| 1 | live: the phone is making words and sending them to Web4 |
| 2 | **stopped by the phone: switch the microphone off now** and show why (the watch never restarts it by itself) |
| 3 | live, but the words stay on the phone (why 5 or 6): the watch shows it and does **not** apply its 30 s "Web4 not reached" stop |

| why | with state | the watch may say |
|---|---|---|
| 0 | 0, 1 | (nothing) |
| 1 | 2 | "Stopped: unlock your phone" (speech refused while the phone is locked) |
| 2 | 2 | "Stopped: allow speech in Web4 Relay" |
| 3 | 2 | "Stopped: speech is not available on your phone" (no on-device recogniser for English) |
| 4 | 2 | "Stopped: your phone is setting up speech. Try again in a minute." (Apple's model is being fetched) |
| 5 | 3 | "Words stay on your phone: pair Web4 Relay with your account" |
| 6 | 3 | "Words stay on your phone: the watch is switched off for this account" |
| 7 | 2 | "Stopped: the phone cannot read the watch's sound" |
| 8 | 2 | "Stopped: speech failed on your phone" |
| 9 | 2 | "Stopped: live talk is off in Web4 Relay" |
| 10 | 2 | "Stopped: an hour is the most for one talk" (the phone's own backstop at 62 minutes, for a watch that missed its 60) |

- **heard**: phrases the phone made into words. **sent**: phrases the door answered ok. **taken**: phrases the OS agent's
  reader has read (from the door's `taken`). **On the fallback road, below, taken is 0**: nobody confirms reading
  `watch_say` words, so the watch shows "sent", never "taken".
- The phone stops a talk itself (state 2) when its recogniser goes silent: about 20 s of sound above the pause level with
  no word (why 1 if the phone is locked, else 8); when the iOS 26 analyzer falls 30 s behind (why 8); and at 62 minutes
  (why 10).
- **text**, UTF-8, not folded (fold it as for `LINE`): in states 1 and 3 the last 24 characters at most of the words now
  forming, or of the last phrase when none is forming, cut on whole characters; in state 2 the plain sentence above,
  which the watch may show as it is (and must, for a why it does not know).
- Sent on each change, at most twice a second; a state 2 goes at once. An older watch drops type 11 harmlessly.

### `VIEW` = 12, watch to phone (stream `0xFF`, `seq` ignored)

`page(1) row(1) idlen(1) id`

- **page**: the watch's screen number as in `web4_ui.h` (`Web4Screen`): 0 home, 1 needs you, 2 now, 3 say it for me,
  4 the watch, 5 a card, 6 replies; any other number is passed on as "Other".
- **row**: the row shown or opened, as the screens number it: 0 to 9 a card in Needs you, 100 + n the n-th Now item,
  255 none.
- **id**: the card's `handle` from the last `SYNC`, at most 128 bytes; empty when no card.
- Sent right after the talk's `OPEN`, then on every page change and every card opened or closed. The phone stamps each
  phrase with the view at its first word: for the door it sends the page in words, the card's handle, and the title
  (the card's, or the Now item's from the last sync the phone sent). An older phone drops type 12 harmlessly; a `VIEW`
  with no talk open is kept as the current view.

### Where the phrases go (the phone's side, for the door's builder)

- **`watch_talk {talk, seq, op, text?, view, why?}`**, one call at a time, in order. `talk` is made by the phone at the
  `OPEN` (`t` + 16 of `a-z 0-9`). `seq` 0 is `start`, each `phrase` is one more, `end` last (`why`: pressed, silence,
  limit, lost, battery). A retry sends the same `talk`, `seq` and text. The app reads:
  - ok: `{"ok":true,"result":{"ok":true,"taken":<highest seq read>}}`, `duplicate: true` allowed;
  - out of order: `{"ok":false,"error":{"code":"out_of_order","message":"...","expected":<n>}}`: the phone resends from
    `expected` (if the door holds less than the phone thought, the phone starts a new `talk` and sends what it still holds);
  - 501, or `not_implemented`, `unknown_command` or `machine_scope`: the door has no `watch_talk` for this watch; the app
    takes the fallback road for the rest of the talk.
  - `out_of_order` with **`expected: 0`** is the door's word for a talk it closed (10 quiet minutes, the pen's ruling;
    the 60-minute cap; a newer `start`) or that is not on this account: the phone starts a new `talk` and resends what it
    still holds. (Squared with the door's wire, `pen/go-1215/STATE-WATCH-DOOR-TALK.md` §1.)
  - `rate_limited` on a phrase or an `end` (40 phrases a minute, 1,500 an hour), or a 429: the phone waits (60 s, or the
    `Retry-After`) and resends the same `seq`. On a `start` (30 an hour) it takes the fallback road.
  - Any other refusal (`invalid_input`, `seq_conflict`) of a phrase drops that phrase and counts it as not delivered; of a
    `start`, the fallback road.
- **Fallback road:** one `watch_say {text, nonce[, cardHandle]}` per thought: phrases are joined until 4 s with no new
  phrase or 30 s from the thought's first phrase, inside `watch_say`'s 60 an hour (the phone holds a thought rather than
  pass the 60th).
- Phrases not yet sent are kept in memory 10 minutes at most, then dropped and counted.
- During a talk the phone holds `watch_sync {waitMs: 8000, after: <last line.n>}` open back to back, so a reply reaches
  the watch as a `SYNC` within about a second.
