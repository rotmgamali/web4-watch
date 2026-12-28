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
| `zone` | 40 | the zone it had, kept through a restart; none yet: America/Denver (update 30). A name the watch does not know: UTC, and says so |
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

## Update 20 (watch firmware 0.6.0, seq 20): a talk holds through a gap; why it ended; the conversation page

Built in the watch (`watch/fw-update-20`), not yet in the app. Brief: `pen/briefs/BRIEF-WATCH-UPDATE-20.md`. Each line
says what today's app (`ios/relay-6` at `ae90214`) does with it, so the firmware works with that app no worse than
update 19 did, and what the next app must do. A new app must also work with update 19 (rule 13).

1. **`OPEN` target 4 is 9 bytes:** `target(1)=4 format(1) talk(4, big-endian, never 0) resume(1) held(2, big-endian)`.
   `talk` is the watch's number for this talk, the same on every `OPEN` of it; `resume` is 0 on the first `OPEN`, 1 on
   every later one; `held` is the seconds of sound the watch holds at that moment. Today's app reads only target and
   format (extra bytes ignored).
2. **A gap never ends a talk before 2 minutes.** No frame accepted for 3 s, or the link dropped: the watch keeps the
   microphone on, keeps up to 126 s of encoded frames in its memory (the oldest dropped and counted in `lost` past
   that), and its bar says "Holding: phone out of reach. N s held" (or "phone not taking sound"). It ends the talk only
   when no frame has been accepted for **120 s**; his double press still ends it at once.
3. **The watch opens the talk again** on stream 1 with the same `talk` and `resume` 1 when its stream is gone (the link
   dropped, or the phone sent `CLOSE` reason 3 on the talk stream) and the link is back with a fresh `PONG`, at most
   every 2 s, and only at an MTU that carries the frames it holds. It then sends `VIEW` again and the held frames in
   order, then live sound, at most **twice real time** after a burst of about 2 s of sound. With the stream still open
   (the app was only suspended), it simply goes on when credit comes back.
4. **The next app, at a link drop during a talk whose `OPEN` had a `talk` number** (9 bytes): do not end the
   talk. Keep its door talk (`watch_talk`'s `talk` and `seq`), its sender and its recogniser, and wait up to **150 s**
   for an `OPEN` 4 with `resume` 1 and the same `talk`. On it: continue the SAME door talk (same `talk`, next `seq`), grant
   `CREDIT 32` as for any `OPEN`, take the stream's frames from seq 1 as for a new stream, and feed them to the same
   recogniser in order. No such `OPEN` in 150 s: end the talk with why `lost`, as today. An `OPEN` with `resume` 1 and a
   `talk` it does not hold (the app restarted, or it already ended it): start a new talk, as today (the held sound goes
   into it). An `OPEN` of 2 bytes (update 19): end at a link drop at once, exactly as today.
   *Today's app:* ends the talk at the drop (door why `lost`), and takes the reopening as a new talk: the held sound
   reaches his chat as a second talk message. No worse than update 19, where the talk was simply over.
5. **`DATA` on a talk stream the phone does not hold** (the app was restarted while iOS kept the link up for
   notifications): the next app answers `CLOSE` reason 3 on that stream, once; the watch then opens the talk again (rule 3).
   *Today's app* drops such `DATA` without a word; the watch then holds and ends the talk after 2 minutes (cause 6).
6. **Catching up and the recogniser.** Today's app on iOS 26 stops a talk (why 8) when more than 30 s of sound wait for
   the analyzer. Held sound arrives at up to twice real time, so an analyzer slower than that can still trip it on a
   long hold. The next app should, for a resumed talk, allow a backlog as long as the hold (150 s), or grant credit as the
   recogniser takes sound rather than on arrival (the watch never outruns credit).
7. **`CLOSE` reasons from the watch on a talk stream:** 0 his double press, 4 quiet 10 minutes, 5 the 60-minute cap,
   **6 changed: the phone took no sound for 2 minutes** (was 3 s), 7 battery or heat, **8 new: Web4 not reached** (heard
   but not sent for 30 s; update 19 sent it as 6). Today's app maps 8, like any reason it does not know, to door why
   `lost`; the next app should do the same unless the door gains a why for it. A talk that ends while the link is gone
   sends no `CLOSE`: the phone learns it from its own 150 s wait (rule 4) and from `TALKLOG` (rule 9).
8. **`TALK` state 2 whys the watch words itself** when the phone sends no text: 11, 12, 13 as relay 6 sends them, and
   **14 new: "Stopped: your phone put Web4 Relay to sleep"**, for the phone to send when it knows iOS suspended or ended
   it mid-talk and it cannot take the sound. Prefer rule 5 (reopen) whenever the app can take the sound.
9. **`TALKLOG` = 13, watch to phone** (stream `0xFF`, `seq` = the `SYNC`'s), sent right after the watch's `ACK` of every
   `SYNC`: `version(1)=1 count(1)` then `count` x 12 bytes, newest first: `cause(1) phoneWhy(1) seconds(2) held(2)
   unsent(2) at(4)`, big-endian. `cause`: 0 his press, 4 quiet, 5 cap, 6 the phone took no sound for 2 minutes, 7 battery,
   8 the phone stopped it (`phoneWhy` = its `TALK` why), 9 the phone closed the stream, 10 out of reach 2 minutes,
   11 the microphone did not start, 12 the link too small, 13 the app too old, 14 Web4 not reached. `seconds` the talk's
   length, `held` the seconds the watch spent holding in it, `unsent` the seconds of sound that never went, `at` the
   watch's clock (Unix seconds, UTC; 0 when not set). The last 8, kept in the watch's NVS across restarts; as many as fit
   `MTU - 7` (all 8 from MTU 105). No words, no sound. *Today's app* drops type 13 unread. The next app shows the last few
   on its Live talk screen with the time and plain words for the cause, so a lost talk names its cause without the cable.
10. **`VIEW`:** pages 0 to 6 as before; **7 = the conversation page** (new); 8 and up are other screens. `row` 0 to 29 is a
    card's place in the last `SYNC`'s `cards` (was 0 to 9); the handle in `id` is what to trust. Today's app passes page 7
    as "Other" and finds the card by its handle.
11. **`SYNC`:** the watch reads the first **30** `cards` (was 10) and each card's **`kind`**. `"An answer"` and `"You said"`
    go on the conversation page, in the order sent (release 28 sends them newest first); every other kind, or none, on
    Needs you. Needs you's header and its "+N more on your phone" count only those (`waiting` minus the cards on Needs
    you). An answer's `yes` ("Got it") is pressed as any one-button card: `ACT` kind 1, choice `"yes"`, `id` = its handle.
    Buzz: a new card that needs him two short; a new answer one short; a new "You said" none.
12. **A card answer leaves the screen at the press** (the answer and, for an answer card, the "You said" cards listed
    right after it). It comes back if he undoes it, or the `ACK` is 1 or 2, or no `ACK` comes in 10 s; a later `SYNC` that
    still lists it does not bring it back for 10 minutes (one sent before the press landed). So `ACK` 0 must mean the door
    took it, as above.
13. **The new app with update 19:** update 19 sends a 2-byte `OPEN`, so rule 4 does not apply (end at the drop, as
    today); it sends no `TALKLOG` and no `CLOSE` 8; it reads only 10 cards and no `kind`. Nothing in rules 1 to 12 asks
    update 19 for anything it does not send.

## Update 21 (watch firmware 0.7.0, seq 21): the watch as the phone's keyboard, consumer keys and pointer

Built in the watch (`watch/fw-update-21-hid`, on update 20), not in any app. Design: `wearable/PHONE-FROM-WRISTBAND-STEP0.md`
§2. Step 1 drives it from the Mac's USB serial line (`hid <hex>`); step 2's app will carry the same frame.

1. **HID over GATT on the same link.** The watch's GATT server also holds Device Information (0x180A: "Web4", PnP
   0x303A/0x8021), HID (0x1812: report map, information, control point, protocol mode, three input reports and the
   keyboard's LED output) and Battery (0x180F). Only the three input reports and the LED report need encryption (the
   library's defaults); the report map, HID information, PnP, maker's name and battery level read in the clear, and
   protocol mode and the control point can be written in the clear. None holds a secret. The advertisement adds 0x1812 and appearance
   0x03C0. Reports: ID 1 keyboard `mods(1) 0 keys(6)`, ID 2 consumer `usage(2, little-endian)`, ID 3 mouse `buttons(1)
   x(2) y(2) wheel(1)`, little-endian, relative. A watch paired before update 21 is forgotten on the phone and paired
   again once, so iOS reads the new services.
2. **`HID` = 14, phone to watch** (stream `0xFF`, no credit). `seq` is the event's number. Payload `kind(1) age(2)` then,
   big-endian, `dx dy wheel` signed:
   - 1 key: `page(1) mods(1) usage(2)`: page 7 keyboard (usage 0 to 0x65), page 0x0C consumer (1 to 0x3FF, mods 0:
     Menu 0x40 Home, AC Search 0x221, AL Keyboard Layout 0x1AE the on-screen keyboard, Globe 0x29D, Power 0x30, Voice
     Command 0xCF, volume 0xE9 and 0xEA). One press, then the release.
   - 2 type: ASCII, 1 to 200 bytes, printable plus `\n` (Enter) and `\t` (Tab); US layout, one press and release each.
   - 3 point: `buttons(1) dx(2) dy(2) wheel(1)`: one mouse report. A tap is a point with button 1, then one with 0.
     **A release is never lost** (fix round 1): a point that the age, order or room wall refuses is still played as a
     release with no movement, as the buttons then held AND its own, so it can lower buttons but never press one. Its
     answer stays 2 or 4. **The watch lets go by itself** of any button or key held 1.5 s with no report sent; a sender
     that means to hold longer (a slow hold-and-drag) sends the same point again, no movement, within each second.
   - 4 glide: `buttons(1) dx(2) dy(2) ms(2)`, ms at most 5000: the button pressed in place, the move in 15 ms steps that
     add up exactly, then the release. A whole drag in one frame, played by the watch.
3. **`age` is the gesture's time:** how many ms before this frame was written the gesture was made, filled by the last
   hop from its own clock (the watch's clock is set only on the charger and cannot be compared to the sender's). The
   watch adds the time the frame waited in its own queue and **drops anything older than 1,000 ms**. It also drops a
   `seq` not newer than the last one it took within that second (a repeat, or one overtaken); after a second with
   nothing taken any `seq` starts anew. Commands it takes wait in order (8 at most) behind the one playing.
   `age` stops at 0xFFFF and never wraps (a wrapped age makes an old event look new). The wall counts the age written
   and the wait in the radio's queue; it does not count the wait behind other commands (eight 5 s glides: the ninth
   plays 40 s after it was taken) or the Bluetooth hop itself.
4. **The watch answers `ACK` (8), same `seq`, 1 byte:** 0 taken, 1 refused (the link is not held, or the phone has not
   subscribed to that report), 2 late or out of order (dropped, nothing played), 3 not a valid command (nothing played),
   4 eight already waiting. Every taken command asks for the busy link (15-30 ms) with a 6 s timeout (ADG §57.6).
   The order wall moves before the other checks: after a 1 or a 4, send again under a new `seq`.
5. **The serial line** takes `hid <hex>`: the whole frame, header included, as hex pairs with no spaces, through the same
   handler, its sender's `seq` counted apart from the pipe's. It answers `HID src=serial seq= kind= len= ack= sub_kbd=
   sub_cons= sub_mouse= queued=`, never the text. `t` adds `SELFTEST hid sub_kbd= sub_cons= sub_mouse= interval= sent=
   late= refused= queued=`.
6. **Today's app** never sends type 14. An app that does must expect the `ACK` above, not the SYNC's.
7. **Fix round 1: on the pipe, type 14 is refused (`ACK` 1) in updates 21 to 25.** iOS lets every app on the phone with
   Bluetooth permission write on the bonded link. From update 26 it is taken when it is sealed: "Update 25" below.
8. **The Watch screen** has two items: "Show phone keyboard" sends consumer 0x1AE (the on-screen keyboard) to the linked
   phone; "Phone control: On/Off" switches the phone keyboard and pointer off or on, kept in NVS (`web4hid`, `off`)
   across every restart. The watch restarts to apply it: with it off there are no HID services and no 0x1812 in the
   advertisement, and the next start indicates Service Changed so the bonded phone reads the services again. The
   serial line answers `HID src=watch usage= sent=`; `SELFTEST hid` adds `on= kept= letgo=`.

## Update 23 (watch firmware 0.8.0, seq 23): the battery

Nothing on the wire changes: the same frames, the same idle link (300-315 ms, latency 4, 6 s) and the same `PING` every
15 s, which is also what wakes the app in the background.

1. **A sleeping watch answers as before.** With its screen dark on battery the chip sleeps between Bluetooth events, the
   link held. A write from the phone wakes it at the next event the watch listens to: up to 1.6 s on the idle link, as
   in update 21, then 15-30 ms once either side has work.
2. **Under 5% battery** a type 14 point goes in as a release only and a glide is refused (`ACK` 1); keys and typing go on.
3. **Serial:** `batt` prints the battery record kept in flash (one line each 10 minutes on battery), the latest stretch
   added up, and what holds the chip awake. `t` adds `SELFTEST sleep`. `f` answers `BLE forget ok|fail bonds_before=
   bonds_after=`, counted after the delete.

## Update 25: a key of the app's own, and frame 14 on the pipe (both sides build this)

iOS lets every app on the phone with Bluetooth permission write on the bonded link. So the watch takes `HID` (14) on the
pipe only when it is sealed with a key that he gave to one app, once, by looking at both screens. Test vectors for every
value here: `test/u25_vectors.txt` (one `name hex` a line, `#` a comment; made by `test/u25_vectors.py`, which checks its
own curve arithmetic against RFC 5903 section 8.1). The app's tests and the watch's host tests read the same file.

All numbers big-endian. `HMAC(k, m)` is HMAC-SHA256; `[0..n]` its first n bytes; `|` joins bytes; text is ASCII with no
zero at its end. A public key is `X(32) Y(32)` on P-256, 64 bytes, without the 04 in front.

1. **The watch says it can, in its `PING`.** From update 25 the `PING`'s payload is 23 bytes: `77 34` ("w4", as today)
   `version(1)=1 keyid(4) nonce(16)`.
   - `nonce`: 16 random bytes, new at every connection, the same until the link drops.
   - `keyid`: `HMAC(key, "web4 id 25")[0..4]`, or `00000000` when the watch holds no key.
   - The phone still answers with a `PONG` of the same payload (today's app does so already), and the watch still pings at
     once on a new subscription. A `PING` of 2 bytes is an older watch: the app shows it as `old`, sends it no `KEY` and
     no `HID`, and nothing else about the pipe, sync or talk differs.
2. **`KEY` = 15, both ways** (stream `0xFF`, no credit, no `ACK`). `seq` is the exchange's number: the phone picks it (its
   link counter) in `ASK`, and every frame of that exchange carries it. Payload `kind(1)` then:

   | kind | way | fields |
   |---|---|---|
   | 1 `ASK` | phone to watch | `commit(32)` = `SHA256("web4 commit 25" \| phonePub \| salt)` |
   | 2 `OFFER` | watch to phone | `watchPub(64)` |
   | 3 `SHOW` | phone to watch | `phonePub(64) salt(16)` |
   | 4 `ANSWER` | watch to phone | `result(1)`, then on result 0 only `proof(8)` = `HMAC(key, "web4 kept 25")[0..8]` |

   - He presses "Allow phone control" in the app. Both sides make a fresh key pair for each exchange, never kept or used
     again; `salt` is 16 random bytes. The watch makes its pair only after `ASK`, so neither side can choose its half after
     seeing the other's: another app gets one try in a million, and he sees each one.
   - **The watch takes an `ASK` only within 2 minutes after he opened it on the watch himself:** the row "Allow a phone" on
     its Watch screen. At any other time the answer is 1, at once, with nothing shown, and it does not start the 10 s of a No.
     The two minutes are for the `ASK`: an exchange begun inside them runs to its own end. They also end at his Allow.
     A No does not end them, so he can refuse another app's question and still allow his own.
   - On `SHOW` the watch checks the commitment, and that `phonePub` is a point on the curve. The phone checks `watchPub`.
   - Both: `z` = the ECDH shared secret, X only, 32 bytes; `h` = `SHA256(phonePub | watchPub | salt)`;
     **the six digits** = the first 4 bytes of `HMAC(z, "web4 number 25" | h)` as a number, modulo 1,000,000, always shown as
     six digits, a space after the third; **the key** = `HMAC(z, "web4 key 25" | h)`, all 32 bytes.
   - The app shows its six digits when it sends `SHOW`. The watch shows "Let this phone control itself?" with its own six
     digits, Allow and No. He presses Allow only if they are the same.
   - `ANSWER` results: 0 he pressed Allow (the watch has already stored the key); 1 he pressed No, or he had not opened "Allow a phone" on the watch; 2 nobody answered in 60 s;
     3 the commitment or the point is wrong; 4 busy (another exchange is open, or he pressed No in the last 10 s); 5 "Phone
     control" is off on the watch. The phone keeps the key only if `proof` is right.
   - One exchange at a time. A second `ASK` while one is open is answered 4 under its own `seq` and changes nothing. An
     exchange ends at its `ANSWER`, 10 s after `OFFER` with no `SHOW`, or when the link drops. A `SHOW` for no open
     exchange is dropped. The question is shown only on an unlocked watch; its 60 s run from `SHOW`.
   - **One key at a time:** Allow replaces the key before it. The watch keeps it in NVS and deletes it when the phone is
     forgotten; the app keeps it in the keychain, readable after the first unlock, this device only, in the app's own group
     (the broadcast extension cannot read it). After Allow the next `PING` carries the new `keyid`; the phone does not wait for it.
3. **`HID` = 14 on the pipe is sealed:** update 21's whole frame (header and payload), then `seal(8)` =
   `HMAC(key, 01 | nonce | frame)[0..8]`: 01 says phone to watch (02 is the other way, below), `nonce` is this
   connection's, `frame` is the header and the payload before the seal.
   - The watch checks the seal first, comparing all 8 bytes always, and strips it; then everything is as in update 21
     (parse, age, order, room, `ACK`). No key, fewer than 11 bytes of payload, a wrong seal or an old nonce: **`ACK` 1**,
     nothing plays, **and nothing else moves**: not the order wall, not the busy link, not a release.
   - **The `ACK` of a `HID` is sealed too:** `result(1)` then `seal(8)` = `HMAC(key, 02 | nonce | frame)[0..8]`: 02 says
     watch to phone, `nonce` is the same one, `frame` is the `ACK`'s own header (with the `seq` of the `HID` it answers) and
     its `result`. 13 bytes in all, so it fits a link that is still at 23.
   - **Only a `HID` whose seal was right gets a sealed `ACK`,** whatever its result: 0, 2, 3, 4, and the 1 of
     "off", "not subscribed" or a beat that cannot play now. The `ACK` 1 for no key, a wrong seal or an old nonce stays 1 byte, unsealed.
     Were it sealed, another app could write a junk frame under one of our numbers and have the watch vouch for the refusal.
   - The app believes only a sealed `ACK` for its own `HID` frames, checks all 8 bytes, and ignores any other `ACK` under
     such a number as if it had not come. That its key is no longer the watch's it learns from the `PING`'s `keyid`.
   - `type` keeps its 200 bytes; with the seal the payload is at most 211 of the 240.
4. **The beat, kind 0 of frame 14:** `00 age(2)` and nothing more, then the seal. It plays nothing and takes no place in the
   queue. The age and order walls hold for it. It is answered 0 when the watch could play a key and a pointer move now
   (the link is held and the phone subscribed to the keyboard and pointer reports), else 1. A beat answered 0 asks for the busy link
   (15 to 30 ms, held 10 s after the last taken frame) as any taken command does. The app sends one every 4 s while the lens is looking at this phone and
   its control switch is on: the `ACK` is also what keeps iOS from putting the app to sleep.
   On the serial line kind 0 is taken too, unsealed.
5. **The serial line stays as it is**, unsealed: `hid <hex>`.

### Update 25 in the watch (firmware 0.9.0, update number 26; `src/web4_key.h`, `src/web4_ble.cpp`)

"Update 25" is the contract's name; the first image that keeps it is number 26 (number 25 was today's code under a higher
number). Where the contract leaves room, the watch does this:

1. **Before the MTU is raised from 23** a 23-byte `PING` does not fit, so the 2-byte one goes, as an older watch's. The raise
   sends the full one at once. Neither `OFFER` (69 bytes) nor a sealed key fits before then either: ask after the first full `PING`.
2. **A `PING` also goes at once when the phone subscribes to `UP`,** and after each press on the question.
3. **The order in which an `ASK` is answered:** 5 when "Phone control" is off, 4 while an exchange is open, 1 outside the two minutes,
   4 within 10 s of a No. "Allow a phone" is not on the Watch screen while "Phone control" is off. A dropped link does not end the two
   minutes, a restart does. An Allow that could not be stored does not end them either.
4. **`ANSWER` 3 also means "he pressed Allow, but the watch could not store the key"**; the key before it, if any, still holds.
5. **Under 5% battery a beat is answered 1,** as a pointer move is: neither could play now.
6. **The question is answered No** (1) by No, the side button, or anything else that opens another page. Allow does nothing in the
   first second. A notification waits behind the question, and so does what became of a card answer. The screen stays lit for it.
   A press on Allow after the link dropped stores nothing.
7. **The key goes with the last pairing,** by whatever road it went: looked at when the watch starts and each time a pairing or a link has ended.
8. **Serial:** `KEY open_ms=` at "Allow a phone", `KEY kind= len= out= result= ms=` for each `KEY` frame, `KEY answer= held=`, `KEY forget held= gone=` with `f` or when no pairing is left, and
   `SELFTEST key held= asking= unsealed=` with `t`. `HID src=pipe` adds `sealed=`; a point taken from the pipe prints no line. No
   line holds a key, a digit or a nonce.
