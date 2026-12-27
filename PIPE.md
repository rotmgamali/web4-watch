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
| `ACK` | 8 | both | 1 byte. Phone to watch, for an `ACT`: 0 delivered to Web4OS, 1 refused, 2 Web4OS not reached. Watch to phone, for a `SYNC`: 0 taken, 1 could not parse; for a `HID`: sealed, "Update 25" item 3 |
| `LINE` | 9 | phone to watch | `buzz(1) fromlen(1) from text` (buzz 0 none, 1 one short, 2 two short, 3 one long) |
| `SYNC` | 10 | phone to watch | `part(1) json-piece`, bit 7 on the last; the pieces joined are the minified UTF-8 JSON of `watch_sync`'s `result`, at most 24,000 bytes |

- `ACT` kinds: 1 answer a card (`id` = the card's `handle` from the last `SYNC`, text = the CHOICE since the watch's
  v1d: `"yes"`, `"no"`, or the option's number `"1"` to `"3"`) is `watch_card_answer {cardHandle, choice}`: `"yes"` only
  if the card has a `yes`, `"no"` only if it has a `no`, a number (sent as an integer) only within its `options`;
  anything else, the button's words included, is refused on the phone with `ACK 1` and "That choice is not on this
  card." (piece 7; before it the phone matched the words, so no press from update 19 went through); 7 words are `watch_say {text, nonce[, cardHandle]}`, the nonce kept until the door
  answers so a retry is the same turn; 2 puts the card on the phone as a local notification opening
  `https://app.web4guru.com/?card=<handle>` and calls no door.
- **Kind 3, a prompt (piece 6):** the watch sends the prompt's `text` exactly as it holds it (folded to ASCII, cut to its
  300 bytes; `id` empty), as before: **nothing changes on the watch.** The phone finds that text on the menu of the last
  `SYNC` it sent the watch and sends the door only its place and that menu's version:
  `watch_say {fromMenu: <index>, promptsVersion: <the SYNC's promptsVersion>, nonce}`, never the words. A door whose
  `watch_sync` has no `promptsVersion` key gets `fromMenu` alone. Words not on that menu, or the door's `invalid_input`
  ("That prompt is no longer on the menu."), get `ACK 1` and the `LINE` "That prompt is no longer on the menu. Your watch
  has the new menu now.", and the phone sends a fresh `SYNC` at once. `prompts[].text` is for drawing only.
  **Two prompts the watch draws alike** (texts that differ only where the watch folds to `?`: "€" and "£", an accent, an
  emoji) are never sent as either: `ACK 1` and the `LINE` "Two prompts look the same on your watch. Say it instead.",
  no door call (FIX1). Two entries with exactly the same text send the first's place (the same words).
- **A card with `answer` other than `"here"`** is answered on the phone: a kind 1 on it gets `ACK 1` and "Answer this on
  your phone." with no door call. The door's `approve_on_phone`, `change_on_phone` and `open_on_phone` refusals get `ACK 1`
  and the door's own line. The phone never retries a refused `ACT`; the watch must not either.
- The phone answers each `ACT` once, within the watch's 10 s; on a refusal it also sends the door's plain `message` as a
  `LINE` (buzz 1). An answer that comes too late gets no `ACK`.
- **Calls and pauses (piece 6, FIX1):** a watch may make 60 door calls a minute; the phone keeps a margin of 2 for
  network jitter. The phone's own calls (sync, live talk) use at most 48 of any 60 s and wait for room; a press finds
  room up to 58, and one that finds none gets `ACK 1` and a plain line and pauses nothing else. A call that waited for
  room is checked against the pause again when it goes: a pause that began meanwhile holds it (never made). A 429 waits
  its `Retry-After` (every call). A 501 on `watch_sync`, `watch_say` or `watch_card_answer` (the account is not on the
  watch's switch, or nobody is) shows "Web4 has not turned the watch on for this account yet", keeps the pairing, and
  stops every call for 10 minutes, then 20, 40, and at most an hour while it lasts; an ok starts over. A press in that
  time gets `ACK 1` and that line with no call. **Opening the app, or a new pairing, asks again at once** (the wait is
  cleared, its doubling kept), so "open the app" is all it takes once Web4 turns the watch on. On a 501 the phone keeps
  no words: what waits is dropped and a live talk stops (`TALK` state 2, why 12, below); a talk opened during the wait
  is refused the same way. (A 501 on `watch_talk` alone means only the talk switch: the fallback road.)
- The phone sends a `SYNC` when the link comes up (the watch's first `PING`), after every delivered `ACT`, and when
  `nextPollSec` has passed (60 to 3600), judged at each `PING`; never the same bytes twice (a hash of the last sent).
- Every `watch_sync` carries `after: <last line.n>` (piece 7; before it only during a talk). The phone's time zone
  (`zone`, its IANA name) goes with a sync only after the door's last sync answer carried `takesZone: true`; a refusal
  of a sync that carried it stops it until the door says so again (today's door refuses an unknown key).

## Target 4: live talk (iPhone relay piece 5, 2026-12-19)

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
- **`DATA`, format 1 (Opus):** `lost(1)` then 1 to 3 of `len(1) packet` (3 at MTU 247; 2 at MTU 185; 1 is fine too:
  each is decoded alike, tested with 1, 2 and 3 real packets, and a `lost` frame is this frame's packets x 20 ms of
  silence). **More than 3 packets is unreadable**: the phone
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
  3 s, or on update 19 also "Web4 not reached" for 30 s), **7** battery or heat. A link drop counts as 6. The phone tells
  the door the talk ended, with that why (`pressed`, `silence`, `limit`, `battery`; `lost` for 6 and for every stop of
  the phone's own: the door takes only those five).
- **Why a talk ended, on the phone** (piece 7, FAULTS 453): the app keeps the last 20 ends (time and cause, never a
  word) in its own storage and shows them newest first under "Why talks ended". It tells reason 6 apart as well as it
  can: the link dropped (the phone saw it), the app suspended (its 1 s talk timer missed 5 s), "Web4 not reached" (words
  heard but not sent, state 1, for 25 s or more: the watch's 30 s rule), else "the watch stopped sending"; a link drop
  is named before a sleep (FIX1). Its own stops are named by their `TALK` why; a talk still open when the app was closed
  (by iOS or his swipe) is named at the next launch. A talk stream whose frames broke order (the phone's `CLOSE` 3) is
  held on a numbered talk (update 20 opens it again) and otherwise named "The phone lost the sound's order".
- After it sends `TALK` state 2 the phone sends `CLOSE` reason 0 on the talk stream; the watch has already stopped the
  microphone on the `TALK`.

### `TALK` = 11, phone to watch (stream `0xFF`, no credit; `seq` is the phone's link counter, shared with `LINE` and `SYNC`)

`state(1) why(1) heard(2) sent(2) taken(2) text`, numbers big-endian, saturating at 65535.

| state | meaning |
|---|---|
| 0 | no talk |
| 1 | live: the phone is making words and sending them to Web4 |
| 2 | **stopped by the phone: switch the microphone off now** and show why (the watch never restarts it by itself) |
| 3 | live, but the words stay on the phone (why 5 or 11): the watch shows it and does **not** apply its 30 s "Web4 not reached" stop |

| why | with state | the watch may say |
|---|---|---|
| 0 | 0, 1 | (nothing) |
| 1 | 2 | "Stopped: unlock your phone" (speech refused while the phone is locked) |
| 2 | 2 | "Stopped: allow speech in Web4 Relay" |
| 3 | 2 | "Stopped: speech is not available on your phone" (no on-device recogniser for English) |
| 4 | 2 | "Stopped: your phone is setting up speech. Try again in a minute." (Apple's model is being fetched) |
| 5 | 3 | "Words stay on your phone: pair Web4 Relay with your account" |
| 6 | 3 | "Words stay on your phone: the watch is switched off for this account" (no longer sent since FIX1: a 501 is why 12) |
| 7 | 2 | "Stopped: the phone cannot read the watch's sound" |
| 8 | 2 | "Stopped: speech failed on your phone" |
| 9 | 2 | "Stopped: live talk is off in Web4 Relay" |
| 10 | 2 | "Stopped: an hour is the most for one talk" (the phone's own backstop at 62 minutes, for a watch that missed its 60) |
| 11 | 3 | "Words wait on your phone until Web4 is ready" (FIX1: held by a 429, the door's rate limit, the 60 messages an hour or the phone's 60 calls a minute; piece 7 FIX1: or the door not reached for 20 s, counted from the first try that failed; they go when it ends, 10 minutes at most; piece 7 FIX2: or words owed 20 s on the watch's own clock, heard above sent unbroken, so a door that is only slow holds too, and that hold lasts until every word is sent, so it cannot flap; only the 10 minutes not reached ends a talk) |
| 12 | 2 | "Stopped: Web4 has not turned the watch on for this account. Unsent words are dropped." (FIX1: a 501; true, the phone keeps none) |
| 13 | 2 | "Stopped: a newer talk took over. Its words went as messages." (FIX1: `closed: "lost"`, sent before the `CLOSE`) |
| 15 | 2 | "Stopped: Web4 was not reached for 10 minutes" (piece 7 FIX1: the end of why 11's hold; 14 is the watch's own) |

- **heard**: phrases the phone made into words and sent or still sending (piece 7 FIX1: never one the door refused or
  the phone dropped, nor a thought still gathering on the message road; the phone's own screen counts every phrase).
  **sent**: phrases the door answered ok. **taken**: phrases the OS agent's
  reader has read (from the door's `taken` on each `watch_talk` answer, and from `watch_sync`'s `talk.taken` when
  `talk.id` is this talk: piece 7, so the count catches up while he is quiet, FAULTS 458). **On the fallback road, below, taken is 0**: nobody confirms reading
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
  - `out_of_order` with **`expected: 0`** is the door's word for a talk it closed or that is not on this account; its
    `closed` says which (`pen/go-1215/STATE-WATCH-DOOR-TALK.md` §1, FIX1):
    - **`closed: "lost"`**: a newer `start` took over. The phone never starts or reopens that talk (two talks would close
      each other): what it holds goes by the fallback road. If it is the talk the watch is in now, the phone sends
      **`TALK` state 2, why 13** ("Stopped: a newer talk took over. Its words went as messages.", which the watch shows)
      and then **`CLOSE` reason 0** on the talk stream; the app's screen says the same.
    - `silence`, `limit`, `pressed`, `battery`, `unknown`: the phone starts a new `talk` and resends what it still holds,
      **unless a newer talk has started on this phone since**: an older talk never starts again; it takes the fallback road.
  - **An older talk whose `start` has not landed** (not reached and waiting to retry, or held by a pause) when a newer
    talk starts on this phone never sends it (it would close the newer talk): its words take the fallback road (FIX1). A
    `start` already out when the newer talk begins can still land second; the door then closes the newer talk once, and
    its words go as messages.
  - `rate_limited` on a phrase or an `end` (40 phrases a minute, 1,500 an hour): the phone waits 60 s and resends the same
    `seq`. A 429 waits its `Retry-After`. On a `start` (30 an hour) `rate_limited` takes the fallback road.
  - Any other refusal (`invalid_input`, including "does not read as words", `seq_conflict`) of a phrase drops that phrase
    and counts it as not delivered; of a `start`, the fallback road.
  - **Sizes are UTF-16 units** (the door counts JavaScript's `.length`): a phrase is cut at 400 units on a word, a
    `watch_say` at 500, a view's title at 160, each on a whole character.
- **Fallback road:** one `watch_say {text, nonce[, cardHandle]}` per thought: phrases are joined until 4 s with no new
  phrase or 30 s from the thought's first phrase, inside `watch_say`'s 60 an hour (the phone holds a thought rather than
  pass the 60th).
- Phrases not yet sent are kept in memory 10 minutes at most, then dropped and counted; on a 501 at once (why 12).
- During a talk the phone holds `watch_sync {waitMs: 8000, after: <last line.n>}` open back to back (about every 10 s
  when nothing new; on a door that refuses `waitMs`, a plain sync every 10 s while sent is ahead of taken), so a reply reaches
  the watch as a `SYNC` within about a second. Never two at once: one sync is out at a time. The door holds one wait a
  watch; when a held sync answers at once with no new line (another call holds the wait), the next waits 15 s.

## Update 20 in the app (iPhone relay piece 7, 2026-12-20)

Built to the watch's contract as `PIPE.md` "Update 20" says it on `watch/fw-update-20` at `0a7f6cfde3de` (13 rules;
being read by a different mind, so it may change). What the app does with each:

- **Rule 1:** a 9-byte `OPEN` 4 gives the watch's talk number (big-endian, 0 counts as none) and `resume`; `held` is
  not used. A 2-byte `OPEN` (update 19) has no number.
- **Rule 4:** at a link drop during a talk with a number, the app keeps the door talk, its sender and its recogniser
  for 150 s (Live talk says "Holding: waiting for the watch to come back"; the held-sync loop goes on, so "taken" keeps
  catching up). An `OPEN` with `resume` 1 and the same number continues it: credit 32, frames from seq 1 to the same
  recogniser, the same `watch_talk` talk and next `seq`. Any other talk `OPEN` first ends the held talk as `lost`; so
  does 150 s with no re-OPEN ("The watch did not come back within 150 seconds"). With no number: ended at the drop.
- **Rule 5:** `DATA` on stream 0 or 1 that the phone does not hold gets `CLOSE` 3 (seq 0), once per stream until its
  next `OPEN` or a link drop; never after the phone's own `CLOSE` of that stream (frames in flight), never on `0xFF`.
  FIX1: also once at the first `PING` after a launch, before its `PONG`, on stream 1 when the app holds no talk, so a
  watch holding one with no credit opens it again at once instead of after 2 minutes.
- **Rule 6:** a resumed talk lets the iOS 26 analyzer fall up to 150 s behind (30 s otherwise; the next fresh talk sets
  30 again). That sound is in memory only, never on disk.
- **Rule 7:** `CLOSE` 8 is "Web4 not reached"; on a numbered talk 6 is "the phone took no sound for 2 minutes" (or "the
  app was suspended by iOS" when its talk timer missed 5 s); both go to the door as `lost`. On update 19, 6 is read as
  in piece 7's own list above.
- **Rule 8:** why 14 is never sent: a phone that can take the sound answers `CLOSE` 3 (rule 5) instead.
- **Rule 9:** `TALKLOG` (13, link stream, version 1) is parsed, kept in the app's storage (the newest copy) and shown
  under "Why talks ended, as the watch saw it", each with its time (or "Watch clock not set"), its cause in words (cause
  8 with the phone's `TALK` why words), its length, its hold and the seconds not sent. Malformed or another version:
  dropped.
- **Rule 10:** `VIEW` page 7 is "Conversation" for the door when the last talk came numbered, else "A notice" (update
  19's notice overlay, FIX1); the card is still found by its handle.
- **Rules 11 and 12:** kind 1 choice `yes` is Got it (item 1); `ACK` 0 only when the door answered ok, as before.
- **Rule 13:** with update 19 nothing changes except rule 5's `CLOSE` 3, which update 19 can only meet after the app was
  restarted mid-talk (it then ends the talk as "the phone closed it" at once instead of after its 3 s stall).

## Update 21 in the app (iPhone relay pieces 8 and 10, 2026-12-27): `HID` = 14, phone control

Built to `PIPE.md` "Update 21" on `watch/fw-update-21-hid` at `eb07e8c9` (fix round 1), and to "Update 25" below. The road:
the glasses' page, a second data channel `hand` (unordered, 200 ms), the broadcast extension, loopback (`ios/Shared/AppRoad.swift`:
a new port and secret each time, every message authenticated), the app (`ControlHost.swift`: the switch, the session, the seal;
`Controls.swift`: the engine and the sink), the watch. Nothing on it is kept for later or sent twice.

- **seq** is the phone's one link counter, shared with `SYNC`, `LINE` and `TALK`, so every `ACK` names exactly one frame:
  the sink claims the `ACK`s of the HID frames it has in flight, and the rest go to the SYNC handling as before. Of those it
  claims only a sealed one counts ("Update 25" item 3); any other is passed over, and the real one may still come.
- **age** is written at the write itself: now minus the gesture's time on the phone's clock. HID frames wait in a queue of
  their own, taken before everything else the relay has for the watch, so a download never makes one late unseen. The page
  keeps the phone's clock itself (it asks `echo` four times a second and the extension answers at once) and stamps each
  event with it. An event over a second old, or over 50 ms ahead, plays nothing. It stops at 0xFFFF.
- **A session** begins only with a fresh `begin`, and only once the watch has answered a beat within 250 ms; it has two lines
  of numbers (steps of the pointer, and everything he does), and an id that has been used never opens again. A pinch carries
  where he aimed and what his strip promised: the pointer goes there first, then the app does exactly that or nothing. Every
  act is answered: `done` is the watch's own 0 to every frame of it, never the app's word.
- **The app's own limits, tighter than the watch's:** nothing over 1,000 ms is sent; movement over 250 ms is dropped, and
  goes with his next (the page sends running totals); a press (Space, Return, any point with a button down) not written
  within 300 ms of reaching the queue is cancelled. A finger goes down only when every move before it was taken: one that
  was refused or dropped takes the tap with it. At most 8 HID frames wait for an answer; one with no answer in a second no
  longer counts, and its number is remembered for ten. A release is never dropped for its age or held back by the 8.
- **Nothing is typed** until his phone has shown that a typed space presses nothing (`Tuning.typing`, off). **Return is never
  sent by words:** once typing is on, "open", "go to" and "search for" type their words and wait 3 s, from the watch's 0 to
  the last of them, for a pinch begun at least 250 ms later, which sends Return; anything else at all ends the wait. The
  flows on Command-L and Full Keyboard Access's Find are off too (`addressKey`, `findKey`).
- **Answers:** 0 taken; 1 ends the session (phone control is off on the watch, or the phone has not subscribed); 2, 3 and 4 are
  told to him. No frame is ever sent again.
- **A held button** (the grab) is only ever a fresh finger-down, never a move. It is reported again every 500 ms, so the
  watch's 1.5 s let-go never fires under a slow hold, even with one report lost. After 1,200 ms without a report, or when its
  own press was refused, the app sends no button down again until a release and a new pinch. It is let go at once on his
  let-go, on the end of the session or a link, on "phone off", and after 1 s without a word of it from the page.
- The app never sends kind 4 (glide): no part of the control map needs it (Clash Royale is tap card, tap arena).
- The app's "Phone control from Lily" switch is off by default.
- **An older watch** is one that sent a second short `PING`, 3 s or more after the first: a new watch sends short ones too, until the MTU rises.
- **A `keyid` that is neither four zeros nor this app's own** (nor the one he took back here) is told to him: something else was allowed.
- "Take back the permission" lets go of a held finger first, sealed, and then deletes the key.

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
