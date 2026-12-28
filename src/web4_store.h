// The one seam between the watch's screens and whatever feeds them.
// The screens (web4_ui.cpp) only READ web4Store and only EMIT web4Emit().
// A backend fills the store and receives the actions: web4_backend.cpp, fed by the Bluetooth pipe (the
// watch door's watch_sync answer in SYNC frames, v1d) and the iPhone's notifications through the link functions below. The made-up rows of web4_fake.cpp
// appear only after the serial command "demo on" (the screens then say "demo").
//
// Rules for any writer:
//   - text is plain ASCII (the watch's font has no curly quotes, dashes or accents);
//   - copy text in with web4Copy() so it is always cut and terminated;
//   - after any change, call web4Touch() so the screens redraw.
// main.cpp writes only the device part (clock, battery); web4_talk.cpp writes the talk bar. No sound is ever in the store.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <string.h>

// Sizes follow watch_sync's bounds (PIPE.md, "Additions (v1d)"): each text is its bound + 1.
#define WEB4_MAX_CARDS 30   // update 20: up to 10 that need him and the 20 of the conversation release 28 carries
#define WEB4_MAX_NOW 10
#define WEB4_MAX_PROMPTS 8
#define WEB4_MAX_REPLIES 3
#define WEB4_MAX_OPTIONS 3

enum Web4Conn : uint8_t {
    WEB4_LINKED = 0,  // the OS agent can be reached
    WEB4_NO_LINK,     // no Wi-Fi and no phone: "No connection"
    WEB4_NO_APP,      // phone bonded but its relay app does not answer
};

enum Web4Tone : uint8_t {  // the dot beside a Now row
    WEB4_TONE_WORK = 0,    // green: in work
    WEB4_TONE_YOU,         // gold: needs you
    WEB4_TONE_WAIT,        // grey: queued or waiting
};

enum Web4Buzz : uint8_t {
    WEB4_BUZZ_NONE = 0,
    WEB4_BUZZ_KNOW,  // one short: something to know
    WEB4_BUZZ_YOU,   // two short: it needs you
    WEB4_BUZZ_DOWN,  // one long: something is down
};

enum Web4Conv : uint8_t {  // update 20: the conversation has its own page (watch_sync's card `kind`, release 28)
    WEB4_CONV_NO = 0,      // a card that needs him (every other kind)
    WEB4_CONV_ANSWER,      // kind "An answer": his CEO's answer, with one button, Got it
    WEB4_CONV_SAID,        // kind "You said": his own turn, no button
};

struct Web4Card {          // one card that waits on him, or one card of the conversation
    char id[129];          // the door's handle, sent back unchanged in an ACT; never shown ("" = cannot be acted on)
    char who[25];          // who asks, e.g. "Your CEO"
    char when[17];         // "12 min ago"
    char title[161];
    char body[2001];       // the whole card text; paragraphs split by a blank line
    bool more;             // the text was cut: the rest is on the phone
    char yes[41];          // the card's own button words, e.g. "Approve" (answer "here" only)
    char no[41];           // e.g. "Decline"; may be empty on a one-button card
    char options[WEB4_MAX_OPTIONS][61];  // a choice card's options, sent back as their number 1..3
    uint8_t nOptions;
    bool watchAnswerable;  // the door's answer == "here"; false (the default, a zeroed card) is phone only:
                           // one "Open on phone" button, no other, no voice answer
    char replies[WEB4_MAX_REPLIES][64];  // likely replies (the demo only: watch_sync carries none)
    uint8_t conv;          // Web4Conv: 0 needs him (Needs you page), else the Conversation page
};

// A card he pressed (Got it, Approve, ...) leaves the screens at once, before the phone or the next SYNC says so
// (update 20, item 4); it comes back only if the send failed. Handles as hashes, never text.
static const int WEB4_HIDDEN_MAX = 16;
static const uint32_t WEB4_HIDDEN_MS = 600000;  // a server that still lists it after 10 minutes is believed
struct Web4Hidden {
    uint32_t h;            // the hidden card's handle
    uint32_t group;        // the pressed card's handle (an answer hides the turns it answers with it)
    uint32_t atMs;
};

struct Web4Now {           // one piece of work in flight
    char title[121];
    char state[16];        // the door's word: "working", "waiting", "needs you"
    Web4Tone tone;
    char card[129];        // the handle of the waiting card about this job, or ""
    char body[240];        // the demo's text for the row, read on tap (watch_sync carries none)
};

struct Web4Prompt {        // the menu the CEO keeps ("Say it for me"), in order
    char label[29];        // what the button says
    char hint[61];         // the line under it, may be ""
    char text[301];        // sent word for word when tapped
};

struct Web4Line {          // the newest line: a phone notification, the OS agent (LINE) or the CEO (SYNC line)
    uint32_t seq;          // bump to show it (the screens buzz and open it once per seq)
    char from[24];
    char text[440];        // watch_sync's line.text is at most 400, plus "The rest is on your phone."
    Web4Buzz buzz;
};

// Phone only unless the door said the watch may answer (answer "here"). A "here" card shows its yes/no or its
// options as buttons; one with neither is answered in words only.
inline bool web4CardPhoneOnly(const Web4Card &c) { return !c.watchAnswerable; }

enum Web4Why : uint8_t {   // why a send did not go (v1c read, should 5: say it)
    WEB4_WHY_OK = 0,
    WEB4_WHY_REFUSED,      // ACK 1: Web4OS refused it (the phone also sends the door's own words as a LINE)
    WEB4_WHY_UNREACHED,    // ACK 2: the phone could not reach Web4OS
    WEB4_WHY_NO_ANSWER,    // no ACK within 10 s: the phone app did not answer
    WEB4_WHY_NO_LINK,      // nothing went: no link to the phone
    WEB4_WHY_NO_APP,       // nothing went: linked, but the phone app does not answer PING (closed)
};

struct Web4Result {        // the phone's answer to one send: bumped once per send, in order
    uint32_t seq;
    uint8_t kind;          // the Web4ActKind that was sent
    bool ok;               // true only when the phone acknowledged delivery
    uint8_t why;           // when not ok: the Web4Why below
};

enum Web4TalkMode : uint8_t {  // the bar on every page while a talk is on (design section 4)
    WEB4_TALK_OFF = 0,          // no bar
    WEB4_TALK_LIVE,             // green: the microphone is on and the words are reaching the team
    WEB4_TALK_AMBER,            // live, but the words are waiting somewhere (text says where)
    WEB4_TALK_STOPPED,          // red, the microphone already off: text says why, for 10 s
};

struct Web4TalkBar {
    Web4TalkMode mode;
    uint8_t level;              // the microphone's own sound level 0-100 (no phone needed); updated without web4Touch
    uint16_t heard, sent, taken;  // as the phone's TALK reports them
    char text[100];             // his last words (ASCII), or where the words are, or why it stopped
};

struct Web4Store {
    // filled by the backend
    Web4Card cards[WEB4_MAX_CARDS];
    uint8_t nCards;
    Web4Now now[WEB4_MAX_NOW];
    uint8_t nNow;
    Web4Prompt prompts[WEB4_MAX_PROMPTS];
    uint8_t nPrompts;
    Web4Line line;
    uint32_t waiting;      // "N need you" (watch_sync waiting: may be more than nCards)
    char zone[41];         // the account's zone, IANA ("America/Denver"); "" = none yet: Utah; kept through a restart (main.cpp's clock)
    bool synced;           // a SYNC has been taken since start
    bool stale;            // the link is gone or SYNC is overdue: the lists show "as of <asOf>"
    bool overdue;          // linked, but no SYNC for 3 x nextPollSec: Home says "Open the phone app"
    char asOf[8];          // the watch's clock when the last SYNC was taken
    Web4Conn conn;
    Web4TalkBar talk;      // web4_talk.cpp (the pictures: host/render.cpp)
    bool demo;             // true while the fake fills the store: the screens say "demo"
    Web4Result result;     // "Sent" is shown only from here, never on the tap
    Web4Hidden hidden[WEB4_HIDDEN_MAX];  // pressed cards kept off the screens (web4_sync.h); not touched by a SYNC
    uint8_t nHidden;
    // filled by main.cpp
    char clock[8];         // "9:41", or "--:--" when the clock is not set
    char date[32];         // "Friday 18 December"
    int8_t battery;        // percent, -1 no battery (the power chip reads none)
    bool charging;
    bool onCable;          // USB power is in, charging or full
    char sys[480];         // the Watch screen: version, Bluetooth, Wi-Fi, updates (main.cpp)
    // bumped by web4Touch() on every change
    uint32_t version;
};

extern Web4Store &web4Store;  // in PSRAM on the watch (web4_backend.cpp)

inline void web4Touch() { web4Store.version++; }

// Copy with a cut: never overflows, always terminated.
template <size_t N> inline void web4Copy(char (&dst)[N], const char *src)
{
    size_t n = src ? strlen(src) : 0;
    if (n > N - 1) n = N - 1;
    memcpy(dst, src ? src : "", n);
    dst[n] = 0;
}

// What the screens send. Every action goes to the OS agent through the backend.
enum Web4ActKind : uint8_t {  // numbers are on the wire too (PIPE.md ACT kind)
    WEB4_ACT_CARD_ANSWER = 1,  // id = card handle, text = the choice: "yes", "no", or the option's number "1".."3"
    WEB4_ACT_CARD_PHONE,       // id = card: put this card on his phone
    WEB4_ACT_PROMPT,           // text = the prompt, word for word
    WEB4_ACT_SAY = 7,          // text = words to say (a reply); id = the card they answer, or "" (4-6 were listening, gone)
};

struct Web4Action {
    Web4ActKind kind;
    const char *id;
    const char *text;
};

// Provided by main.cpp (the watch) or host/render.cpp (pictures): one line to the serial log.
void web4HwLog(const char *line);
// ... and the saved buzz memory (NVS on the watch), so a restart does not buzz again for what was seen.
bool web4HwLoadSeen(void *buf, size_t len);  // false: nothing saved (or another size)
void web4HwSaveSeen(const void *buf, size_t len);
// ... and the last zone a SYNC gave, so the clock is right from the start ("": none yet).
void web4HwLoadZone(char *zone, size_t cap);
void web4HwSaveZone(const char *zone);

// The backend: these three, in one file.
void web4BackendBegin();                  // fill the store once
void web4BackendLoop(uint32_t nowMs);     // called every loop; may change the store
void web4Emit(const Web4Action &action);  // an action from the screens
void web4HideNow(const char *id);         // the screens: a card answer was pressed, take the card off at once
void web4UnhideNow(const char *id);       // ... and put it back (undo, or nothing went)

// The link (web4_ble.cpp on the watch, host/render.cpp for the pictures).
Web4Conn web4LinkConn();  // no bonded link: NO_LINK; linked but the Web4 Relay app does not answer: NO_APP
bool web4LinkSendAct(uint16_t seq, uint8_t kind, const char *id, const char *text);  // false: nothing went
// ... and what the link hands the backend (web4_backend.cpp):
void web4OnAck(uint16_t seq, uint8_t result);                                         // PIPE.md ACK
void web4OnLine(uint8_t buzz, const char *from, const char *text);                    // PIPE.md LINE (UTF-8)
void web4OnNotification(const char *app, const char *title, const char *line, Web4Buzz buzz);  // ANCS (UTF-8)
int web4OnSync(uint16_t seq, const uint8_t *data, size_t len);  // PIPE.md SYNC piece: -1 no answer yet, else the ACK byte
void web4DemoSet(bool on);  // serial "demo on" / "demo off"

// The made-up rows (web4_fake.cpp), used by the backend only while demo is on.
void web4DemoBegin();
void web4DemoLoop(uint32_t nowMs);
void web4DemoEmit(const Web4Action &action);
